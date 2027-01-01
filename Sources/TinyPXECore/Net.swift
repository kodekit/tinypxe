import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct NetError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// IPv4 address in host byte order.
public struct IPv4: Hashable, Comparable, CustomStringConvertible, Sendable {
    public var raw: UInt32
    public init(raw: UInt32) { self.raw = raw }

    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part) else { return nil }
            value = value << 8 | UInt32(byte)
        }
        raw = value
    }

    public static let zero = IPv4(raw: 0)
    public static let broadcast = IPv4(raw: .max)
    public var bytes: [UInt8] { [UInt8(raw >> 24), UInt8(raw >> 16 & 255), UInt8(raw >> 8 & 255), UInt8(raw & 255)] }
    public var description: String { bytes.map(String.init).joined(separator: ".") }
    public static func < (a: IPv4, b: IPv4) -> Bool { a.raw < b.raw }
}

public struct NetInterface: Hashable, Identifiable, Sendable {
    public let name: String
    public let ip: IPv4
    public let mask: IPv4
    public var id: String { name }
    public var subnetBroadcast: IPv4 { IPv4(raw: ip.raw | ~mask.raw) }

    public init(name: String, ip: IPv4, mask: IPv4) { self.name = name; self.ip = ip; self.mask = mask }

    /// Active IPv4 interfaces; the first address of each interface wins.
    public static func all(includeLoopback: Bool = false) -> [NetInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var result: [NetInterface] = []
        var cursor = head
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let addr = entry.ifa_addr, let mask = entry.ifa_netmask,
                  Int32(addr.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(bitPattern: UInt32(entry.ifa_flags))
            guard flags & Int32(IFF_UP) != 0,
                  includeLoopback || flags & Int32(IFF_BROADCAST) != 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard !result.contains(where: { $0.name == name }) else { continue }
            func ip(_ p: UnsafeMutablePointer<sockaddr>) -> IPv4 {
                p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(raw: UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
            }
            result.append(NetInterface(name: name, ip: ip(addr), mask: ip(mask)))
        }
        return result
    }
}

struct Endpoint: Hashable, CustomStringConvertible {
    var ip: IPv4
    var port: UInt16
    var description: String { "\(ip):\(port)" }
}

func withSockaddr<T>(_ endpoint: Endpoint, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var sa = sockaddr_in()
    #if canImport(Darwin)
    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    sa.sin_family = sa_family_t(AF_INET)
    sa.sin_port = endpoint.port.bigEndian
    sa.sin_addr.s_addr = endpoint.ip.raw.bigEndian
    return withUnsafePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

/// Runs a call that fills in a sockaddr and returns the peer alongside its result.
func capturingPeer(_ body: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int) -> (Int, Endpoint) {
    var sa = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, &length) }
    }
    return (result, Endpoint(ip: IPv4(raw: UInt32(bigEndian: sa.sin_addr.s_addr)), port: UInt16(bigEndian: sa.sin_port)))
}

var lastError: String { String(cString: strerror(errno)) }

/// Owns a file descriptor; closed when released.
final class Socket {
    enum Kind { case udp, tcp }
    let fd: Int32

    init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    /// macOS lets unprivileged processes bind ports below 1024 only on the wildcard
    /// address, so services bind 0.0.0.0 and are pinned to one interface instead.
    init(_ kind: Kind, bind endpoint: Endpoint, interface: String?, share: Bool = false) throws {
        #if canImport(Darwin)
        fd = socket(AF_INET, kind == .udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        #else
        fd = socket(AF_INET, Int32((kind == .udp ? SOCK_DGRAM : SOCK_STREAM).rawValue), 0)
        #endif
        guard fd >= 0 else { throw NetError("Cannot create socket: \(lastError)") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        if kind == .udp { set(SOL_SOCKET, SO_BROADCAST, 1) } else { set(SOL_SOCKET, SO_REUSEADDR, 1) }
        if share { set(SOL_SOCKET, SO_REUSEADDR, 1); set(SOL_SOCKET, SO_REUSEPORT, 1) }
        #if canImport(Darwin)
        set(SOL_SOCKET, SO_NOSIGPIPE, 1)
        #endif
        if let interface { try pin(to: interface) }
        guard withSockaddr(endpoint, { Self.sysBind(fd, $0, $1) }) == 0 else {
            let code = errno
            let proto = kind == .udp ? "UDP" : "TCP"
            switch code {
            case EADDRINUSE: throw NetError("\(proto) port \(endpoint.port) is already in use by another program.")
            case EACCES: throw NetError("Not allowed to open \(proto) port \(endpoint.port).")
            default: throw NetError("Cannot open \(proto) port \(endpoint.port): \(String(cString: strerror(code)))")
            }
        }
    }

    private static func sysBind(_ fd: Int32, _ sa: UnsafePointer<sockaddr>, _ len: socklen_t) -> Int32 { bind(fd, sa, len) }

    private func pin(to interface: String) throws {
        #if canImport(Darwin)
        let index = if_nametoindex(interface)
        guard index != 0, set(IPPROTO_IP, IP_BOUND_IF, Int32(index)) else { throw NetError("Cannot use interface \(interface): \(lastError)") }
        #else
        guard setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, interface, socklen_t(interface.utf8.count)) == 0 else {
            throw NetError("Cannot use interface \(interface): \(lastError)")
        }
        #endif
    }

    @discardableResult
    func set(_ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
        var value = value
        return setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    func setTimeouts(seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func waitReadable(milliseconds: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, milliseconds) > 0
    }

    func receive(max: Int = 2048) -> ([UInt8], Endpoint)? {
        var buffer = [UInt8](repeating: 0, count: max)
        let (count, peer) = capturingPeer { recvfrom(fd, &buffer, max, 0, $0, $1) }
        guard count >= 0 else { return nil }
        return (Array(buffer.prefix(count)), peer)
    }

    @discardableResult
    func send(_ data: [UInt8], to endpoint: Endpoint) -> Bool {
        withSockaddr(endpoint) { sendto(fd, data, data.count, 0, $0, $1) } == data.count
    }

    /// For connected sockets.
    @discardableResult
    func send(_ data: [UInt8]) -> Bool { sendto(fd, data, data.count, 0, nil, 0) == data.count }
}

/// Cooperative stop flag plus a group to wait for worker threads.
final class Lifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private let group = DispatchGroup()

    var isStopped: Bool { lock.withLock { stopped } }

    func spawn(_ name: String, _ body: @escaping () -> Void) {
        group.enter()
        let thread = Thread { [group] in
            body()
            group.leave()
        }
        thread.name = name
        thread.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        _ = group.wait(timeout: .now() + 3)
    }
}
