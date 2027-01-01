import Foundation

/// Address bookkeeping for DHCP mode. Kept in memory: after a restart clients are
/// re-confirmed on the address they ask for.
struct LeaseTable {
    private struct Lease { var ip: IPv4; var expires: Date }
    private var leases: [MAC: Lease] = [:]
    private var declined: [IPv4: Date] = [:]
    let pool: ClosedRange<IPv4>
    let reserved: Set<IPv4>

    init(pool: ClosedRange<IPv4>, reserved: Set<IPv4>) { self.pool = pool; self.reserved = reserved }

    func current(_ mac: MAC) -> IPv4? { leases[mac]?.ip }

    private func isFree(_ ip: IPv4, for mac: MAC, _ now: Date) -> Bool {
        pool.contains(ip) && !reserved.contains(ip) && (declined[ip] ?? .distantPast) < now
            && !leases.contains { $0.key != mac && $0.value.ip == ip && $0.value.expires > now }
    }

    mutating func allocate(_ mac: MAC, requested: IPv4?, now: Date = Date()) -> IPv4? {
        let wanted = [leases[mac]?.ip, requested].compactMap { $0 }.first { isFree($0, for: mac, now) }
        if let wanted { return hold(mac, wanted, seconds: 60, now) }
        let taken = Set(leases.filter { $0.key != mac && $0.value.expires > now }.map(\.value.ip))
        var raw = pool.lowerBound.raw
        while raw <= pool.upperBound.raw {
            let ip = IPv4(raw: raw)
            if !taken.contains(ip), !reserved.contains(ip), (declined[ip] ?? .distantPast) < now {
                return hold(mac, ip, seconds: 60, now)
            }
            raw += 1
        }
        return nil
    }

    private mutating func hold(_ mac: MAC, _ ip: IPv4, seconds: TimeInterval, _ now: Date) -> IPv4 {
        leases = leases.filter { $0.key == mac || $0.value.ip != ip }
        leases[mac] = Lease(ip: ip, expires: max(now + seconds, leases[mac].map { $0.ip == ip ? $0.expires : now } ?? now))
        return ip
    }

    mutating func confirm(_ mac: MAC, _ ip: IPv4, seconds: TimeInterval, now: Date = Date()) -> Bool {
        guard isFree(ip, for: mac, now) else { return false }
        _ = hold(mac, ip, seconds: seconds, now)
        return true
    }

    mutating func release(_ mac: MAC) { leases[mac]?.expires = .distantPast }

    mutating func decline(_ mac: MAC, now: Date = Date()) {
        if let ip = leases.removeValue(forKey: mac)?.ip { declined[ip] = now + 600 }
    }
}

/// Turns requests into replies. No I/O, so it is directly testable.
final class DHCPResponder {
    struct Reply { var packet: DHCPPacket; var destination: Endpoint }

    private let settings: ServerSettings
    private let events: Events
    private var leases: LeaseTable

    init(_ settings: ServerSettings, events: Events) {
        self.settings = settings
        self.events = events
        leases = LeaseTable(pool: settings.pool, reserved: Set([settings.interface.ip] + [settings.router].compactMap { $0 } + settings.dns))
    }

    /// `boot` is true for packets that arrived on the PXE boot server port 4011.
    func handle(_ data: [UInt8], from source: Endpoint, boot: Bool) -> Reply? {
        guard let request = DHCPPacket(data), request.op == 1, request.mac != DHCPProbe.mac else { return nil }
        guard settings.allowed.isEmpty || settings.allowed.contains(request.mac) else { return nil }
        var client = ClientInfo(request)
        if boot { return handleBoot(request, &client, source) }
        return settings.config.mode == .proxy ? handleProxy(request, &client) : handleDHCP(request, &client)
    }

    // MARK: ProxyDHCP

    private func handleBoot(_ request: DHCPPacket, _ client: inout ClientInfo, _ source: Endpoint) -> Reply? {
        guard client.isPXE, request.type == .request || request.type == .inform else { return nil }
        client.ip = request.ciaddr == .zero ? source.ip : request.ciaddr
        guard let reply = proxyReply(.ack, request, client) else { return nil }
        return Reply(packet: reply, destination: source)
    }

    private func handleProxy(_ request: DHCPPacket, _ client: inout ClientInfo) -> Reply? {
        guard client.isPXE else { return nil }
        switch request.type {
        case .discover:
            guard let reply = proxyReply(.offer, request, client) else { return nil }
            return Reply(packet: reply, destination: destination(request))
        case .request:
            // Meant for the real DHCP server, but tells us which address the client got.
            if let ip = request.address(50) { events.client(client.mac, ip: ip, type: client.typeName, activity: nil) }
            return nil
        default:
            return nil
        }
    }

    private func proxyReply(_ type: DHCPType, _ request: DHCPPacket, _ client: ClientInfo) -> DHCPPacket? {
        guard let file = bootFile(for: client, log: true) else { return nil }
        var reply = base(type, request)
        reply.ciaddr = request.ciaddr
        reply.add(60, Array("PXEClient".utf8))
        if let uuid = request[97] { reply.add(97, uuid) }
        // PXE discovery control, bit 3: boot the offered file, no server discovery.
        if !hasExtra(43) { reply.add(43, [6, 1, 8, 255]) }
        finish(&reply, request, file)
        return reply
    }

    // MARK: DHCP

    private func handleDHCP(_ request: DHCPPacket, _ client: inout ClientInfo) -> Reply? {
        let mac = client.mac
        let lease = TimeInterval(settings.config.leaseMinutes * 60)
        switch request.type {
        case .discover, nil: // no message type: plain BOOTP
            guard let ip = leases.allocate(mac, requested: request.address(50)) else {
                events.log(.error, "DHCP", "No free address left in the pool for \(mac)")
                return nil
            }
            if request.type == nil { _ = leases.confirm(mac, ip, seconds: lease) }
            return grant(request.type == nil ? nil : .offer, request, &client, ip)
        case .request:
            if let server = request.address(54), server != settings.interface.ip {
                events.log(.warning, "DHCP", "\(mac) accepted another DHCP server: \(server)")
                leases.release(mac)
                return nil
            }
            guard let ip = request.address(50) ?? (request.ciaddr == .zero ? nil : request.ciaddr) else { return nil }
            guard leases.confirm(mac, ip, seconds: lease) else {
                events.log(.warning, "DHCP", "Refused \(ip) for \(mac)")
                var nak = base(.nak, request)
                nak.siaddr = .zero
                return Reply(packet: nak, destination: request.giaddr == .zero
                    ? Endpoint(ip: .broadcast, port: 68) : Endpoint(ip: request.giaddr, port: 67))
            }
            return grant(.ack, request, &client, ip)
        case .inform:
            client.ip = request.ciaddr
            var reply = base(.ack, request)
            reply.ciaddr = request.ciaddr
            addNetworkOptions(&reply)
            finish(&reply, request, client.isPXE ? bootFile(for: client, log: false) : nil)
            return Reply(packet: reply, destination: destination(request))
        case .decline:
            events.log(.warning, "DHCP", "\(mac) reports its address is already in use; trying another")
            leases.decline(mac)
            return nil
        case .release:
            leases.release(mac)
            return nil
        default:
            return nil
        }
    }

    private func grant(_ type: DHCPType?, _ request: DHCPPacket, _ client: inout ClientInfo, _ ip: IPv4) -> Reply {
        client.ip = ip
        // Routers and boards often boot over plain DHCP without calling themselves PXE clients.
        let wantsBoot = client.isPXE || client.isIPXE || type == nil || settings.config.useSingleFile
        let file = wantsBoot ? bootFile(for: client, log: type != .offer) : nil
        if !wantsBoot, type == .ack {
            events.log(.info, "DHCP", "\(client.mac) got \(ip)")
            events.client(client.mac, ip: ip, type: client.typeName, activity: "Got address")
        }
        var reply = base(type, request)
        reply.ciaddr = type == .ack ? request.ciaddr : .zero
        reply.yiaddr = ip
        if type != nil {
            let seconds = UInt32(settings.config.leaseMinutes * 60)
            reply.add(51, IPv4(raw: seconds).bytes)
        }
        addNetworkOptions(&reply)
        // Tells iPXE not to wait for a ProxyDHCP server.
        if client.isIPXE, !hasExtra(175) { reply.add(175, [176, 1, 1]) }
        finish(&reply, request, file)
        return Reply(packet: reply, destination: destination(request))
    }

    private func addNetworkOptions(_ reply: inout DHCPPacket) {
        if !hasExtra(1) { reply.add(1, settings.interface.mask.bytes) }
        if !hasExtra(28) { reply.add(28, settings.interface.subnetBroadcast.bytes) }
        if let router = settings.router, !hasExtra(3) { reply.add(3, router.bytes) }
        if !settings.dns.isEmpty, !hasExtra(6) { reply.add(6, settings.dns.flatMap(\.bytes)) }
    }

    // MARK: Shared

    private func hasExtra(_ code: UInt8) -> Bool { settings.extra.contains { $0.code == code } }

    private func base(_ type: DHCPType?, _ request: DHCPPacket) -> DHCPPacket {
        var reply = DHCPPacket()
        reply.xid = request.xid
        reply.flags = request.flags
        reply.giaddr = request.giaddr
        reply.chaddr = request.chaddr
        reply.siaddr = settings.interface.ip
        if let type {
            reply.add(53, [type.rawValue])
            reply.add(54, settings.interface.ip.bytes)
        }
        return reply
    }

    private func finish(_ reply: inout DHCPPacket, _ request: DHCPPacket, _ file: String?) {
        if let file {
            reply.file = file.utf8.count <= 127 ? file : ""
            let asked = request[55] ?? []
            if asked.contains(66), !hasExtra(66) { reply.add(66, Array(settings.interface.ip.description.utf8)) }
            if asked.contains(67) || reply.file.isEmpty, !hasExtra(67) { reply.add(67, Array(file.utf8.prefix(255))) }
        }
        for option in settings.extra { reply.add(option.code, option.value) }
    }

    private func destination(_ request: DHCPPacket) -> Endpoint {
        if request.giaddr != .zero { return Endpoint(ip: request.giaddr, port: 67) }
        if request.ciaddr != .zero { return Endpoint(ip: request.ciaddr, port: 68) }
        // The client has no address yet, and unicasting to it would need raw sockets.
        return Endpoint(ip: .broadcast, port: 68)
    }

    private func bootFile(for client: ClientInfo, log: Bool) -> String? {
        let file = settings.bootFile(for: client)
        if log {
            let ip = client.ip == .zero ? nil : client.ip
            if let file {
                events.log(.info, "DHCP", "\(client.mac) (\(client.typeName)) → \(file)")
                events.client(client.mac, ip: ip, type: client.typeName, activity: "Sent to \(file)")
            } else {
                events.log(.warning, "DHCP", "\(client.mac) (\(client.typeName)): no boot file is set for this type")
                events.client(client.mac, ip: ip, type: client.typeName, activity: "No boot file set")
            }
        }
        return file
    }
}

final class DHCPService {
    private let responder: DHCPResponder
    private let lock = NSLock()

    init(_ settings: ServerSettings, events: Events, lifetime: Lifetime) throws {
        responder = DHCPResponder(settings, events: events)
        let name = settings.interface.name
        // 4011 answers ProxyDHCP clients that ask the boot server directly.
        let sockets = try (settings.config.mode == .proxy ? [67, 4011] : [67] as [UInt16]).map {
            (port: $0, socket: try Socket(.udp, bind: Endpoint(ip: .zero, port: $0), interface: name))
        }
        for (port, socket) in sockets {
            lifetime.spawn("dhcp-\(port)") { [self] in
                while !lifetime.isStopped {
                    guard socket.waitReadable(milliseconds: 250), let (data, peer) = socket.receive() else { continue }
                    guard let reply = lock.withLock({ responder.handle(data, from: peer, boot: port == 4011) }) else { continue }
                    let packet = reply.packet.encoded()
                    if socket.send(packet, to: reply.destination) { continue }
                    let reason = lastError
                    var fallback = reply.destination
                    fallback.ip = settings.interface.subnetBroadcast
                    if reply.destination.ip == .broadcast, socket.send(packet, to: fallback) { continue }
                    events.log(.error, "DHCP", "Cannot send to \(reply.destination): \(reason)")
                }
            }
        }
    }
}

public enum DHCPProbe {
    /// Random per process; our own server ignores it, so a probe also works while serving.
    static let mac = MAC(bytes: [0x02] + (0..<5).map { _ in .random(in: 0...255) })

    /// Broadcasts a DISCOVER and returns the other servers that answer.
    /// Waits long enough for servers that ping an address for about 3 s before offering it,
    /// but returns soon after the first answer.
    public static func findServers(on interface: NetInterface, seconds: TimeInterval = 5) throws -> [IPv4] {
        let socket = try Socket(.udp, bind: Endpoint(ip: .zero, port: 68), interface: interface.name, share: true)
        var discover = DHCPPacket()
        discover.op = 1
        discover.xid = (0..<4).map { _ in .random(in: 0...255) }
        discover.flags = [0x80, 0]
        discover.chaddr = mac.bytes + [UInt8](repeating: 0, count: 10)
        discover.add(53, [DHCPType.discover.rawValue])
        discover.add(55, [1, 3, 6])
        let packet = discover.encoded()
        guard socket.send(packet, to: Endpoint(ip: .broadcast, port: 67))
            || socket.send(packet, to: Endpoint(ip: interface.subnetBroadcast, port: 67))
        else { throw NetError(lastError) }
        var found: [IPv4] = []
        var deadline = Date() + seconds
        while Date() < deadline {
            guard socket.waitReadable(milliseconds: 200), let (data, peer) = socket.receive(),
                  let reply = DHCPPacket(data), reply.op == 2, reply.xid == discover.xid else { continue }
            let server = reply.address(54) ?? peer.ip
            if !found.contains(server) { found.append(server) }
            deadline = min(deadline, Date() + 0.5)
        }
        return found
    }
}
