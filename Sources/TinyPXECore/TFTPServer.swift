import Foundation

/// Read-only TFTP (RFC 1350) with blksize, tsize, timeout (RFC 2348/2349) and windowsize (RFC 7440).
final class TFTPService {
    private let settings: ServerSettings
    private let events: Events
    private let lifetime: Lifetime
    private let lock = NSLock()
    private var active: Set<Endpoint> = []
    private static let maxTransfers = 64

    init(_ settings: ServerSettings, events: Events, lifetime: Lifetime, port: UInt16 = 69) throws {
        self.settings = settings
        self.events = events
        self.lifetime = lifetime
        let socket = try Socket(.udp, bind: Endpoint(ip: .zero, port: port), interface: settings.interface.name)
        lifetime.spawn("tftp") { [self] in
            while !lifetime.isStopped {
                guard socket.waitReadable(milliseconds: 250), let (data, peer) = socket.receive() else { continue }
                accept(data, peer)
            }
        }
    }

    private func accept(_ data: [UInt8], _ peer: Endpoint) {
        // A client resends its request while the first transfer is starting; ignore repeats.
        let admitted = lock.withLock { active.count < Self.maxTransfers && active.insert(peer).inserted }
        guard admitted else { return }
        lifetime.spawn("tftp-transfer") { [self] in
            serve(data, peer)
            _ = lock.withLock { active.remove(peer) }
        }
    }

    static func error(_ code: UInt8, _ message: String) -> [UInt8] { [0, 5, 0, code] + Array(message.utf8) + [0] }

    struct Request {
        var opcode: UInt8
        var file: String
        var options: [String: String] = [:]

        init?(_ data: [UInt8]) {
            guard data.count >= 4, data[0] == 0 else { return nil }
            opcode = data[1]
            let fields = data[2...].split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard fields.count >= 2, !fields[0].isEmpty else { return nil }
            file = fields[0]
            var index = 2
            while index + 1 < fields.count {
                options[fields[index].lowercased()] = fields[index + 1]
                index += 2
            }
        }
    }

    private func serve(_ data: [UInt8], _ peer: Endpoint) {
        guard let request = Request(data), request.opcode == 1 || request.opcode == 2,
              let socket = try? Socket(.udp, bind: Endpoint(ip: settings.interface.ip, port: 0), interface: nil)
        else { return }
        guard request.opcode == 1 else {
            socket.send(Self.error(2, "Read-only server"), to: peer)
            events.log(.warning, "TFTP", "\(peer.ip) tried to upload \(request.file); refused")
            return
        }
        guard let path = FileResolver(root: settings.root).resolve(request.file), let file = BootFile(path) else {
            socket.send(Self.error(1, "File not found"), to: peer)
            events.log(.warning, "TFTP", "\(peer.ip) asked for \(request.file): not found")
            events.activity(peer.ip, "Not found: \(request.file)")
            return
        }

        var blockSize = 512, window = 1, timeout = 1
        var accepted: [(String, String)] = []
        if let value = request.options["blksize"].flatMap(Int.init), value >= 8 {
            blockSize = min(value, 1468) // fits an Ethernet frame, avoids fragmentation
            accepted.append(("blksize", String(blockSize)))
        }
        if request.options["tsize"] != nil { accepted.append(("tsize", String(file.size))) }
        if let value = request.options["timeout"].flatMap(Int.init), (1...255).contains(value) {
            timeout = min(value, 10)
            if value <= 10 { accepted.append(("timeout", String(value))) }
        }
        if let value = request.options["windowsize"].flatMap(Int.init), value >= 1 {
            window = min(value, 32)
            accepted.append(("windowsize", String(window)))
        }

        let started = Date()
        if !accepted.isEmpty {
            let oack: [UInt8] = [0, 6] + accepted.flatMap { Array("\($0.0)\0\($0.1)\0".utf8) }
            switch exchange(socket, peer, timeout, acknowledge: { $0 == 0 ? 0 : nil }, send: { socket.send(oack, to: peer) }) {
            case .acknowledged: break
            case .aborted: return // ROMs probe the size this way, then ask again
            case .timedOut: events.log(.warning, "TFTP", "\(peer.ip) stopped answering (\(request.file))"); return
            }
        }

        events.log(.info, "TFTP", "\(peer.ip) loading \(request.file) (\(formatBytes(file.size)))")
        events.activity(peer.ip, "Loading \(request.file)")
        let lastBlock = file.size / blockSize + 1 // a short, possibly empty, block ends the transfer
        var done = 0
        while done < lastBlock {
            let first = done + 1, last = min(done + window, lastBlock)
            let outcome = exchange(socket, peer, timeout, acknowledge: { ack in
                // Block numbers wrap at 65536; find the matching one in this window.
                (first...last).first { UInt16(truncatingIfNeeded: $0) == ack }
            }, send: {
                for block in first...last {
                    guard let chunk = file.read(at: (block - 1) * blockSize, count: blockSize) else { return }
                    let number = UInt16(truncatingIfNeeded: block)
                    socket.send([0, 3, UInt8(number >> 8), UInt8(number & 255)] + chunk, to: peer)
                }
            })
            switch outcome {
            case .acknowledged(let block): done = block
            case .aborted(let message):
                events.log(.warning, "TFTP", "\(peer.ip) cancelled \(request.file)\(message.isEmpty ? "" : ": \(message)")")
                events.activity(peer.ip, "Cancelled \(request.file)")
                return
            case .timedOut:
                if lifetime.isStopped { return }
                events.log(.warning, "TFTP", "\(peer.ip) stopped answering during \(request.file)")
                events.activity(peer.ip, "Lost contact")
                return
            }
        }
        let seconds = max(Date().timeIntervalSince(started), 0.001)
        events.log(.info, "TFTP", "\(peer.ip) loaded \(request.file) in \(String(format: "%.1f", seconds)) s (\(formatBytes(Int(Double(file.size) / seconds)))/s)")
        events.activity(peer.ip, "Loaded \(request.file)")
    }

    private enum Outcome { case acknowledged(Int), aborted(String), timedOut }

    /// Sends, then waits for a matching ACK, resending on timeout.
    private func exchange(_ socket: Socket, _ peer: Endpoint, _ timeout: Int,
                          acknowledge: (UInt16) -> Int?, send: () -> Void) -> Outcome {
        for _ in 0..<6 {
            send()
            let deadline = Date() + TimeInterval(timeout)
            while !lifetime.isStopped {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { break }
                guard socket.waitReadable(milliseconds: Int32(min(left * 1000 + 1, 250))),
                      let (data, from) = socket.receive() else { continue }
                guard from == peer else { socket.send(Self.error(5, "Unknown transfer ID"), to: from); continue }
                guard data.count >= 4, data[0] == 0 else { continue }
                if data[1] == 5 { return .aborted(String(decoding: data[4...].prefix { $0 != 0 }, as: UTF8.self)) }
                // Stale ACKs are ignored rather than answered (Sorcerer's Apprentice bug).
                if data[1] == 4, let block = acknowledge(UInt16(data[2]) << 8 | UInt16(data[3])) { return .acknowledged(block) }
            }
            if lifetime.isStopped { break }
        }
        return .timedOut
    }
}

func formatBytes(_ count: Int) -> String {
    var value = Double(count)
    for unit in ["B", "KB", "MB", "GB"] {
        if value < 1000 { return unit == "B" ? "\(count) B" : String(format: "%.1f %@", value, unit as NSString) }
        value /= 1000
    }
    return String(format: "%.1f TB", value)
}
