import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A regular file opened for reading.
final class BootFile {
    private let fd: Int32
    let size: Int

    init?(_ path: String) {
        // O_NONBLOCK keeps a FIFO in the folder from hanging the open.
        fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            if fd >= 0 { close(fd) }
            return nil
        }
        size = Int(info.st_size)
    }
    deinit { close(fd) }

    func read(at offset: Int, count: Int) -> [UInt8]? {
        let want = max(0, min(count, size - offset))
        var failed = false
        let bytes = [UInt8](unsafeUninitializedCapacity: want) { buffer, filled in
            while filled < want {
                let got = pread(fd, buffer.baseAddress! + filled, want - filled, off_t(offset + filled))
                if got <= 0 { failed = true; break }
                filled += got
            }
        }
        return failed ? nil : bytes
    }
}

/// Static HTTP/1.1 file server: GET, HEAD, single ranges (needed by iPXE sanboot), folder listings.
final class HTTPService {
    private let settings: ServerSettings
    private let events: Events
    private let lifetime: Lifetime
    private let lock = NSLock()
    private var connections = 0
    private static let maxConnections = 64

    init(_ settings: ServerSettings, events: Events, lifetime: Lifetime) throws {
        self.settings = settings
        self.events = events
        self.lifetime = lifetime
        let listener = try Socket(.tcp, bind: Endpoint(ip: .zero, port: UInt16(settings.config.httpPort)), interface: settings.interface.name)
        guard listen(listener.fd, 64) == 0 else {
            throw NetError("TCP port \(settings.config.httpPort) is already in use by another program.")
        }
        lifetime.spawn("http") { [self] in
            while !lifetime.isStopped {
                guard listener.waitReadable(milliseconds: 250) else { continue }
                let (fd, peer) = capturingPeer { Int(accept(listener.fd, $0, $1)) }
                guard fd >= 0 else { continue }
                let client = Socket(fd: Int32(fd))
                let admitted = lock.withLock { () -> Bool in
                    guard connections < Self.maxConnections else { return false }
                    connections += 1
                    return true
                }
                guard admitted else { continue }
                #if canImport(Darwin)
                client.set(SOL_SOCKET, SO_NOSIGPIPE, 1)
                #endif
                client.setTimeouts(seconds: 30)
                lifetime.spawn("http-connection") { [self] in
                    converse(client, peer.ip)
                    lock.withLock { connections -= 1 }
                }
            }
        }
    }

    struct Request {
        var method: String
        var path: String
        var headers: [String: String] = [:]
        var keepAlive: Bool

        init?(_ head: String) {
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines[0].split(separator: " ")
            guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
            method = String(parts[0])
            var target = String(parts[1])
            if target.hasPrefix("http://") { // absolute form
                target = target.dropFirst(7).firstIndex(of: "/").map { String(target[$0...]) } ?? "/"
            }
            guard let decoded = String(target.prefix { $0 != "?" }).removingPercentEncoding, decoded.hasPrefix("/") else { return nil }
            path = decoded
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let connection = headers["connection"]?.lowercased() ?? ""
            keepAlive = parts[2] == "HTTP/1.1" ? connection != "close" : connection == "keep-alive"
        }
    }

    /// nil: no usable range, send everything. Empty range: not satisfiable.
    static func range(_ header: String?, size: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix >= 0 else { return nil }
            return max(0, size - suffix)..<size
        }
        guard let first = Int(parts[0]), first >= 0 else { return nil }
        if first >= size { return 0..<0 }
        if parts[1].isEmpty { return first..<size }
        guard let last = Int(parts[1]), last >= first else { return nil }
        return first..<(min(last, size - 1) + 1)
    }

    private func converse(_ socket: Socket, _ peer: IPv4) {
        var pending: [UInt8] = []
        while !lifetime.isStopped {
            guard let head = readHead(socket, &pending) else { return }
            guard let request = Request(head) else {
                _ = respond(socket, 400, "Bad Request", body: "Bad request")
                return
            }
            // Bodies are never expected; closing keeps the stream in sync.
            let hasBody = request.headers["transfer-encoding"] != nil || (request.headers["content-length"] ?? "0") != "0"
            guard answer(socket, peer, request, close: !request.keepAlive || hasBody), request.keepAlive, !hasBody else { return }
        }
    }

    private func readHead(_ socket: Socket, _ pending: inout [UInt8]) -> String? {
        let end = Data([13, 10, 13, 10])
        let deadline = Date() + 30
        while true {
            if let range = Data(pending).range(of: end) {
                let head = String(decoding: pending[..<range.lowerBound], as: UTF8.self)
                pending.removeFirst(range.upperBound)
                return head
            }
            guard pending.count < 16384, !lifetime.isStopped, Date() < deadline else { return nil }
            guard socket.waitReadable(milliseconds: 250) else { continue }
            guard let (data, _) = socket.receive(max: 8192), !data.isEmpty else { return nil }
            pending += data
        }
    }

    private func answer(_ socket: Socket, _ peer: IPv4, _ request: Request, close: Bool) -> Bool {
        let head = request.method == "HEAD"
        guard head || request.method == "GET" else {
            return respond(socket, 405, "Method Not Allowed", headers: ["Allow": "GET, HEAD"], body: "Method not allowed", close: close)
        }
        let resolver = FileResolver(root: settings.root)
        var target = resolver.resolve(request.path)
        if let path = target, Self.isDirectory(path) {
            guard request.path.hasSuffix("/") else {
                return respond(socket, 301, "Moved Permanently", headers: ["Location": Self.encode(request.path) + "/"], body: "", head: head, close: close)
            }
            if let index = resolver.resolve(request.path + "index.html") { target = index } else {
                return respond(socket, 200, "OK", headers: ["Content-Type": "text/html; charset=utf-8"],
                               body: Self.listing(path, request.path), head: head, close: close)
            }
        }
        guard let path = target, let file = BootFile(path) else {
            events.log(.warning, "HTTP", "\(peer) asked for \(request.path): not found")
            events.activity(peer, "Not found: \(request.path)")
            return respond(socket, 404, "Not Found", body: "Not found", head: head, close: close)
        }

        let partial = Self.range(request.headers["range"], size: file.size)
        if let partial, partial.isEmpty {
            return respond(socket, 416, "Range Not Satisfiable", headers: ["Content-Range": "bytes */\(file.size)"], body: "", head: head, close: close)
        }
        let range = partial ?? 0..<file.size
        var headers = ["Accept-Ranges": "bytes", "Content-Type": "application/octet-stream"]
        if partial != nil { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(file.size)" }
        guard sendHead(socket, partial == nil ? 200 : 206, partial == nil ? "OK" : "Partial Content", headers, length: range.count, close: close) else { return false }
        if head { return true }

        // sanboot reads disks as thousands of small ranges; only log the first of them.
        let logged = range.lowerBound == 0
        if logged {
            events.log(.info, "HTTP", "\(peer) loading \(request.path) (\(formatBytes(range.count)))")
            events.activity(peer, "Loading \(request.path)")
        }
        var offset = range.lowerBound
        while offset < range.upperBound {
            guard !lifetime.isStopped, let chunk = file.read(at: offset, count: min(262_144, range.upperBound - offset)),
                  sendAll(socket, chunk) else {
                if !lifetime.isStopped { events.log(.warning, "HTTP", "\(peer) disconnected during \(request.path)") }
                return false
            }
            offset += chunk.count
        }
        if logged { events.activity(peer, "Loaded \(request.path)") }
        return true
    }

    private func respond(_ socket: Socket, _ status: Int, _ reason: String, headers: [String: String] = [:],
                         body: String, head: Bool = false, close: Bool = true) -> Bool {
        let bytes = Array(body.utf8)
        return sendHead(socket, status, reason, ["Content-Type": "text/plain; charset=utf-8"].merging(headers) { $1 }, length: bytes.count, close: close)
            && (head || sendAll(socket, bytes))
    }

    private func sendHead(_ socket: Socket, _ status: Int, _ reason: String, _ headers: [String: String], length: Int, close: Bool) -> Bool {
        var text = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(length)\r\nConnection: \(close ? "close" : "keep-alive")\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        return sendAll(socket, Array((text + "\r\n").utf8))
    }

    private func sendAll(_ socket: Socket, _ bytes: [UInt8]) -> Bool {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        return bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = send(socket.fd, buffer.baseAddress! + sent, buffer.count - sent, flags)
                if count <= 0 { return false }
                sent += count
            }
            return true
        }
    }

    private static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    private static func encode(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ";:")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? "/"
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func listing(_ path: String, _ title: String) -> String {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        let rows = names.map { name -> String in
            let shown = isDirectory(path + "/" + name) ? name + "/" : name
            return "<li><a href=\"\(escape(encode(shown)))\">\(escape(shown))</a></li>"
        }
        return "<!DOCTYPE html><title>\(escape(title))</title><h1>\(escape(title))</h1><ul>"
            + (title == "/" ? "" : "<li><a href=\"../\">../</a></li>") + rows.joined() + "</ul>"
    }
}
