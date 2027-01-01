#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import XCTest
@testable import TinyPXECore

#if os(macOS)
private let loopbackName = "lo0"
#else
private let loopbackName = "lo"
#endif

final class CoreTests: XCTestCase {
    private var root = ""
    private let lan = NetInterface(name: "test0", ip: IPv4("192.168.5.10")!, mask: IPv4("255.255.255.0")!)
    private let mac: [UInt8] = [0x52, 0x54, 0, 0x12, 0x34, 0x56]
    private let peer = Endpoint(ip: .zero, port: 68)

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "tinypxe-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    private func settings(_ change: (inout ServerConfig) -> Void = { _ in }) throws -> ServerSettings {
        var config = ServerConfig()
        config.root = root
        change(&config)
        return try ServerSettings(config, interface: lan)
    }

    private func responder(_ change: (inout ServerConfig) -> Void = { _ in }) throws -> DHCPResponder {
        DHCPResponder(try settings(change), events: Events { _ in })
    }

    private func packet(_ type: DHCPType?, arch: UInt8? = 7, last: UInt8 = 0x56, ipxe: Bool = false, _ extra: [(UInt8, [UInt8])] = []) -> DHCPPacket {
        var p = DHCPPacket()
        p.op = 1
        p.xid = [1, 2, 3, 4]
        p.chaddr = Array(mac.dropLast()) + [last] + [UInt8](repeating: 0, count: 10)
        if let type { p.add(53, [type.rawValue]) }
        if let arch { p.add(60, Array("PXEClient:Arch:0000\(arch):UNDI:003016".utf8)); p.add(93, [0, arch]) }
        if ipxe { p.add(77, Array("iPXE".utf8)) }
        for (code, value) in extra { p.add(code, value) }
        return p
    }

    private func ask(_ r: DHCPResponder, _ p: DHCPPacket, boot: Bool = false, from: Endpoint? = nil) -> (DHCPPacket, Endpoint)? {
        r.handle(p.encoded(), from: from ?? peer, boot: boot).map { (DHCPPacket($0.packet.encoded())!, $0.destination) }
    }

    func testProxyOfferNeverAssignsAddresses() throws {
        let r = try responder()
        let (offer, to) = try XCTUnwrap(ask(r, packet(.discover)))
        XCTAssertEqual(offer.type, .offer)
        XCTAssertEqual(offer.yiaddr, .zero)
        XCTAssertNil(offer[51])
        XCTAssertNil(offer[1])
        XCTAssertEqual(offer.siaddr, lan.ip)
        XCTAssertEqual(offer.file, "ipxe-x86_64.efi")
        XCTAssertEqual(offer[60], Array("PXEClient".utf8))
        XCTAssertEqual(to, Endpoint(ip: .broadcast, port: 68))
        XCTAssertNil(ask(r, packet(.discover, arch: nil)), "ordinary clients must be left alone")
        XCTAssertNil(ask(r, packet(.request)))
    }

    func testBootServerPortRepliesToSource() throws {
        var p = packet(.request, arch: 0)
        p.ciaddr = IPv4("192.168.5.77")!
        let source = Endpoint(ip: p.ciaddr, port: 4011)
        let (ack, to) = try XCTUnwrap(ask(try responder(), p, boot: true, from: source))
        XCTAssertEqual(ack.type, .ack)
        XCTAssertEqual(ack.file, "ipxe-undionly.kpxe")
        XCTAssertEqual(to, source)
    }

    func testBootFileSelection() throws {
        let r = try responder()
        XCTAssertEqual(ask(r, packet(.discover, arch: 0))?.0.file, "ipxe-undionly.kpxe")
        XCTAssertEqual(ask(r, packet(.discover, arch: 6))?.0.file, "ipxe-i386.efi")
        XCTAssertEqual(ask(r, packet(.discover, arch: 9))?.0.file, "ipxe-x86_64.efi")
        XCTAssertNil(ask(r, packet(.discover, arch: 11)), "no ARM64 file configured")
        XCTAssertEqual(ask(r, packet(.discover, ipxe: true))?.0.file, "http://192.168.5.10/menu.ipxe")
        let tftp = try responder { $0.httpEnabled = false; $0.ipxeFile = "@url/@mac-@arch.ipxe" }
        XCTAssertEqual(ask(tftp, packet(.discover, ipxe: true))?.0.file, "tftp://192.168.5.10/52-54-00-12-34-56-00007.ipxe")
    }

    func testLeaseCycle() throws {
        let r = try responder {
            $0.mode = .dhcp; $0.poolStart = "192.168.5.10"; $0.poolEnd = "192.168.5.12"; $0.router = "192.168.5.11"
            $0.extraOptions = "15=lab.test\n42=ip:10.0.0.1,10.0.0.2\n43=hex:01 02:ff"
        }
        let offer = try XCTUnwrap(ask(r, packet(.discover))).0
        XCTAssertEqual(offer.yiaddr, IPv4("192.168.5.12"), "skips server and router addresses")
        XCTAssertEqual(offer[1], [255, 255, 255, 0])
        XCTAssertEqual(offer[3], [192, 168, 5, 11])
        XCTAssertEqual(offer[15], Array("lab.test".utf8))
        XCTAssertEqual(offer[42], [10, 0, 0, 1, 10, 0, 0, 2])
        XCTAssertEqual(offer[43], [1, 2, 255])
        let request = packet(.request, [(50, offer.yiaddr.bytes), (54, lan.ip.bytes)])
        XCTAssertEqual(ask(r, request)?.0.type, .ack)
        XCTAssertNil(ask(r, packet(.discover, last: 9)), "pool exhausted")
        XCTAssertEqual(ask(r, packet(.request, last: 9, [(50, offer.yiaddr.bytes)]))?.0.type, .nak)
        XCTAssertNil(ask(r, packet(.request, last: 9, [(50, offer.yiaddr.bytes), (54, [1, 1, 1, 1])])))
        XCTAssertNil(ask(r, packet(.release)))
        XCTAssertEqual(ask(r, packet(.discover, last: 9))?.0.yiaddr, offer.yiaddr)
        XCTAssertNil(ask(r, packet(.decline, last: 9)))
        XCTAssertNil(ask(r, packet(.discover, last: 9)), "declined address is not reused")
    }

    func testBootpAndRelay() throws {
        let r = try responder { $0.mode = .dhcp }
        let bootp = try XCTUnwrap(ask(r, packet(nil, arch: nil))).0
        XCTAssertNil(bootp[53])
        XCTAssertNotEqual(bootp.yiaddr, .zero)
        XCTAssertEqual(bootp.file, "ipxe-undionly.kpxe")
        var relayed = packet(.discover)
        relayed.giaddr = IPv4("192.168.5.1")!
        XCTAssertEqual(ask(r, relayed)?.1, Endpoint(ip: relayed.giaddr, port: 67))
    }

    func testSingleFileGoesToEveryClient() throws {
        XCTAssertThrowsError(try settings { $0.useSingleFile = true })
        let r = try responder { $0.mode = .dhcp; $0.useSingleFile = true; $0.singleFile = "initramfs.elf" }
        let router = packet(.discover, arch: nil, [(60, Array("Mips_boot".utf8))])
        let offer = try XCTUnwrap(ask(r, router)).0
        XCTAssertEqual(offer.file, "initramfs.elf")
        XCTAssertEqual(offer.siaddr, lan.ip)
        XCTAssertNil(offer[60])
        XCTAssertEqual(ask(r, packet(.request, arch: nil, [(50, offer.yiaddr.bytes)]))?.0.file, "initramfs.elf")
        for arch in [0, 7, 11] as [UInt8] { XCTAssertEqual(ask(r, packet(.discover, arch: arch))?.0.file, "initramfs.elf") }
        XCTAssertEqual(ask(r, packet(.discover, ipxe: true))?.0.file, "initramfs.elf")
        // RFC 951 request: no magic number, zero-filled vendor area.
        let bootp = Array(packet(nil, arch: nil).encoded().prefix(236)) + [UInt8](repeating: 0, count: 64)
        let reply = try XCTUnwrap(r.handle(bootp, from: peer, boot: false)).packet
        XCTAssertEqual(reply.file, "initramfs.elf")
        XCTAssertNotEqual(reply.yiaddr, .zero)
        let proxy = try responder { $0.useSingleFile = true; $0.singleFile = "initramfs.elf" }
        XCTAssertNil(ask(proxy, router), "proxy mode must ignore ordinary DHCP clients")
    }

    func testMACFilterAndMalformedPackets() throws {
        let r = try responder { $0.allowedMACs = "52:54:00:12:34:56" }
        XCTAssertNotNil(ask(r, packet(.discover)))
        XCTAssertNil(ask(r, packet(.discover, last: 1)))
        let good = packet(.discover).encoded()
        for length in 0..<good.count { _ = r.handle(Array(good.prefix(length)), from: peer, boot: false) }
        for _ in 0..<5000 {
            var bad = good
            for _ in 0..<8 { bad[.random(in: 0..<bad.count)] = .random(in: 0...255) }
            _ = r.handle(bad, from: peer, boot: .random())
        }
    }

    func testInvalidSettingsAreRejected() throws {
        XCTAssertThrowsError(try settings { $0.root = "/does/not/exist" })
        XCTAssertThrowsError(try settings { $0.mode = .dhcp; $0.poolStart = "10.0.0.1"; $0.poolEnd = "10.0.0.9" })
        XCTAssertThrowsError(try settings { $0.mode = .dhcp; $0.poolStart = "192.168.5.9"; $0.poolEnd = "192.168.5.2" })
        XCTAssertThrowsError(try settings { $0.extraOptions = "nonsense" })
        XCTAssertThrowsError(try settings { $0.extraOptions = "43=hex:123" })
        XCTAssertThrowsError(try settings { $0.allowedMACs = "52:54:00" })
        XCTAssertThrowsError(try settings { $0.httpPort = 70000 })
        XCTAssertEqual(ServerConfig.automaticPool(for: lan), IPv4("192.168.5.127")!...IPv4("192.168.5.176")!)
    }

    func testConfigRoundTripAndDefaults() throws {
        var config = ServerConfig()
        config.httpPort = 8080
        XCTAssertEqual(try ServerConfig.decode(config.encoded()), config)
        let partial = try ServerConfig.decode(Data(#"{"mode":"dhcp"}"#.utf8))
        XCTAssertEqual(partial.mode, .dhcp)
        XCTAssertEqual(partial.httpPort, 80)
    }

    func testPathsCannotLeaveRoot() throws {
        _ = FileManager.default.createFile(atPath: root + "/sub/a", contents: Data())
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "/etc/hosts")
        let files = FileResolver(root: root)
        XCTAssertNotNil(files.resolve("/sub/a"))
        XCTAssertNotNil(files.resolve("sub\\a"))
        for path in ["../../../../../../etc/hosts", "/sub/../../x", "..\\..\\etc\\hosts", "link", "missing", "a\0b"] {
            XCTAssertNil(files.resolve(path), path)
        }
    }

    func testHTTPRanges() {
        XCTAssertNil(HTTPService.range(nil, size: 10))
        XCTAssertEqual(HTTPService.range("bytes=0-3", size: 10), 0..<4)
        XCTAssertEqual(HTTPService.range("bytes=5-", size: 10), 5..<10)
        XCTAssertEqual(HTTPService.range("bytes=-3", size: 10), 7..<10)
        XCTAssertEqual(HTTPService.range("bytes=5-999", size: 10), 5..<10)
        XCTAssertEqual(HTTPService.range("bytes=10-", size: 10)?.isEmpty, true)
        XCTAssertNil(HTTPService.range("bytes=5-2", size: 10))
        XCTAssertEqual(HTTPService.range("bytes=0-9223372036854775807", size: 10), 0..<10)
    }

    // MARK: Real sockets on loopback

    private func loopback() throws -> ServerSettings {
        var config = ServerConfig()
        config.root = root
        config.httpPort = 18080
        return try ServerSettings(config, interface: NetInterface(name: loopbackName, ip: IPv4("127.0.0.1")!, mask: IPv4("255.0.0.0")!))
    }

    private func tftp(_ file: String, _ options: [String], window: Int = 1, block: Int = 512, dropOnce: Bool = false) throws -> (data: [UInt8], oack: Bool, error: UInt8?) {
        let socket = try Socket(.udp, bind: Endpoint(ip: IPv4("127.0.0.1")!, port: 0), interface: nil)
        socket.set(SOL_SOCKET, SO_RCVBUF, 1 << 20)
        socket.send([0, 1] + Array(([file, "octet"] + options).map { $0 + "\0" }.joined().utf8), to: Endpoint(ip: IPv4("127.0.0.1")!, port: 16969))
        var result: [UInt8] = [], oack = false, expected = 1, dropped = !dropOnce
        while socket.waitReadable(milliseconds: 4000), let (p, from) = socket.receive() {
            if p[1] == 5 { return (result, oack, p[3]) }
            if p[1] == 6 { oack = true; socket.send([0, 4, 0, 0], to: from); continue }
            let number = Int(p[2]) << 8 | Int(p[3])
            guard number == expected & 0xffff else { continue }
            if !dropped, expected == 3 { dropped = true; continue }
            result += p[4...]
            let final = p.count - 4 < block
            if final || expected % window == 0 { socket.send([0, 4, p[2], p[3]], to: from) }
            if final { return (result, oack, nil) }
            expected += 1
        }
        XCTFail("transfer stalled at block \(expected)")
        return (result, oack, nil)
    }

    func testTFTPTransfers() throws {
        let content = (0..<(512 * 8)).map { _ in UInt8.random(in: 0...255) }
        _ = FileManager.default.createFile(atPath: root + "/exact", contents: Data(content))
        let big = [UInt8](repeating: 7, count: 70_000 * 8 + 5)
        _ = FileManager.default.createFile(atPath: root + "/big", contents: Data(big))
        let lifetime = Lifetime()
        _ = try TFTPService(loopback(), events: Events { _ in }, lifetime: lifetime, port: 16969)
        defer { lifetime.stop() }
        let plain = try tftp("exact", [])
        XCTAssertEqual(plain.data, content, "size divisible by the block size")
        XCTAssertFalse(plain.oack)
        XCTAssertEqual(try tftp("/exact", ["blksize", "1024", "tsize", "0"], block: 1024).data, content)
        XCTAssertEqual(try tftp("exact", [], dropOnce: true).data, content, "recovers from packet loss")
        XCTAssertEqual(try tftp("big", ["blksize", "1400", "windowsize", "8"], window: 8, block: 1400).data, big)
        XCTAssertEqual(try tftp("big", ["blksize", "8", "windowsize", "32"], window: 32, block: 8).data, big, "block number wraps at 65536")
        XCTAssertEqual(try tftp("../../etc/hosts", []).error, 1)
        XCTAssertEqual(try tftp("sub", []).error, 1)
    }

    private func http(_ text: String) throws -> String {
        let socket = try Socket(.tcp, bind: Endpoint(ip: IPv4("127.0.0.1")!, port: 0), interface: nil)
        XCTAssertEqual(withSockaddr(Endpoint(ip: IPv4("127.0.0.1")!, port: 18080)) { connect(socket.fd, $0, $1) }, 0)
        socket.send(Array(text.utf8))
        var all: [UInt8] = []
        while socket.waitReadable(milliseconds: 4000), let (data, _) = socket.receive(max: 65536), !data.isEmpty { all += data }
        return String(decoding: all, as: UTF8.self)
    }

    func testHTTPServer() throws {
        _ = FileManager.default.createFile(atPath: root + "/a b.txt", contents: Data("0123456789".utf8))
        let lifetime = Lifetime()
        _ = try HTTPService(loopback(), events: Events { _ in }, lifetime: lifetime)
        defer { lifetime.stop() }
        let end = " HTTP/1.1\r\nConnection: close\r\n"
        let full = try http("GET /a%20b.txt\(end)\r\n")
        XCTAssertTrue(full.hasPrefix("HTTP/1.1 200") && full.hasSuffix("\r\n\r\n0123456789"), full)
        let part = try http("GET /a%20b.txt\(end)Range: bytes=2-4\r\n\r\n")
        XCTAssertTrue(part.hasPrefix("HTTP/1.1 206") && part.contains("Content-Range: bytes 2-4/10") && part.hasSuffix("\r\n\r\n234"), part)
        let head = try http("HEAD /a%20b.txt\(end)\r\n")
        XCTAssertTrue(head.contains("Content-Length: 10") && head.hasSuffix("\r\n\r\n"), head)
        let two = try http("GET /a%20b.txt HTTP/1.1\r\n\r\nGET /a%20b.txt\(end)\r\n")
        XCTAssertEqual(two.components(separatedBy: "0123456789").count, 3, "keep-alive")
        XCTAssertTrue(try http("GET /\(end)\r\n").contains("href=\"a%20b.txt\""))
        XCTAssertTrue(try http("GET /sub\(end)\r\n").hasPrefix("HTTP/1.1 301"))
        XCTAssertTrue(try http("GET /%2e%2e/%2e%2e/etc/hosts\(end)\r\n").hasPrefix("HTTP/1.1 404"))
        XCTAssertTrue(try http("PUT /x\(end)\r\n").hasPrefix("HTTP/1.1 405"))
        XCTAssertTrue(try http("garbage\r\n\r\n").hasPrefix("HTTP/1.1 400"))
    }

    func testHTTPReadsPast4GB() throws {
        let size = 5_000_000_000
        _ = FileManager.default.createFile(atPath: root + "/iso", contents: nil)
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: root + "/iso"))
        try handle.seek(toOffset: UInt64(size - 3))
        handle.write(Data("END".utf8))
        try handle.close()
        let lifetime = Lifetime()
        _ = try HTTPService(loopback(), events: Events { _ in }, lifetime: lifetime)
        defer { lifetime.stop() }
        let tail = try http("GET /iso HTTP/1.1\r\nConnection: close\r\nRange: bytes=\(size - 3)-\r\n\r\n")
        XCTAssertTrue(tail.hasSuffix("END") && tail.contains("/\(size)"), tail)
    }
}
