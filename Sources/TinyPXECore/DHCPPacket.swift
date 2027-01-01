import Foundation

enum DHCPType: UInt8 {
    case discover = 1, offer, request, decline, ack, nak, release, inform
}

struct DHCPPacket {
    var op: UInt8 = 2
    var htype: UInt8 = 1
    var hlen: UInt8 = 6
    var xid: [UInt8] = [0, 0, 0, 0]
    var secs: [UInt8] = [0, 0]
    var flags: [UInt8] = [0, 0]
    var ciaddr = IPv4.zero
    var yiaddr = IPv4.zero
    var siaddr = IPv4.zero
    var giaddr = IPv4.zero
    var chaddr = [UInt8](repeating: 0, count: 16)
    var file = ""
    var options: [(code: UInt8, value: [UInt8])] = []

    private static let magic: [UInt8] = [99, 130, 83, 99]

    init() {}

    init?(_ data: [UInt8]) {
        guard data.count >= 236 else { return nil }
        func ip(_ at: Int) -> IPv4 { IPv4(raw: data[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) }) }
        (op, htype, hlen) = (data[0], data[1], data[2])
        guard htype == 1, hlen == 6 else { return nil }
        xid = Array(data[4..<8]); secs = Array(data[8..<10]); flags = Array(data[10..<12])
        ciaddr = ip(12); yiaddr = ip(16); siaddr = ip(20); giaddr = ip(24)
        chaddr = Array(data[28..<44])
        file = String(decoding: data[108..<236].prefix { $0 != 0 }, as: UTF8.self)
        // Original BOOTP (RFC 951) clients send no magic number and so no options.
        guard data.count >= 240, Array(data[236..<240]) == Self.magic else { return }
        var at = 240
        while at < data.count, data[at] != 255 {
            if data[at] == 0 { at += 1; continue }
            guard at + 1 < data.count, at + 2 + Int(data[at + 1]) <= data.count else { break }
            options.append((data[at], Array(data[at + 2..<at + 2 + Int(data[at + 1])])))
            at += 2 + Int(data[at + 1])
        }
    }

    subscript(code: UInt8) -> [UInt8]? { options.first { $0.code == code }?.value }
    func address(_ code: UInt8) -> IPv4? {
        guard let value = self[code], value.count == 4 else { return nil }
        return IPv4(raw: value.reduce(0) { $0 << 8 | UInt32($1) })
    }
    var type: DHCPType? { self[53]?.first.flatMap(DHCPType.init) }
    var mac: MAC { MAC(bytes: Array(chaddr.prefix(6))) }

    mutating func add(_ code: UInt8, _ value: [UInt8]) { options.append((code, value)) }

    /// Padded to 300 bytes, the minimum some BOOTP relays and ROMs accept.
    func encoded() -> [UInt8] {
        var out: [UInt8] = [op, htype, hlen, 0] + xid + secs + flags
        out += ciaddr.bytes + yiaddr.bytes + siaddr.bytes + giaddr.bytes + chaddr
        out += [UInt8](repeating: 0, count: 64)
        let name = Array(file.utf8.prefix(127))
        out += name + [UInt8](repeating: 0, count: 128 - name.count) + Self.magic
        for option in options { out += [option.code, UInt8(option.value.count)] + option.value }
        out.append(255)
        if out.count < 300 { out += [UInt8](repeating: 0, count: 300 - out.count) }
        return out
    }
}

/// What we know about the machine behind a request.
struct ClientInfo {
    var mac: MAC
    var ip = IPv4.zero
    var arch: UInt16 = 0
    var isPXE = false
    var isIPXE = false

    init(_ packet: DHCPPacket) {
        mac = packet.mac
        let vendor = String(decoding: packet[60] ?? [], as: UTF8.self)
        isPXE = vendor.hasPrefix("PXEClient")
        if let value = packet[93], value.count >= 2 {
            arch = UInt16(value[0]) << 8 | UInt16(value[1])
        } else if let range = vendor.range(of: "Arch:"), let value = UInt16(vendor[range.upperBound...].prefix(5)) {
            arch = value
        }
        let userClass = String(decoding: packet[77] ?? [], as: UTF8.self)
        isIPXE = userClass.contains("iPXE") || userClass.contains("gPXE")
    }

    var archCode: String { String(format: "%05d", Int(arch)) }
    var archName: String {
        switch arch {
        case 0: return "BIOS"
        case 6: return "UEFI x86"
        case 7, 9: return "UEFI x64"
        case 11: return "UEFI ARM64"
        default: return "Arch \(arch)"
        }
    }
    var typeName: String { isPXE || isIPXE ? archName + (isIPXE ? " · iPXE" : "") : "DHCP client" }
}
