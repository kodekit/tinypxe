import Foundation

public enum DHCPMode: String, Codable, CaseIterable, Sendable {
    /// Another DHCP server hands out addresses; we only add boot information.
    case proxy
    /// We are the only DHCP server on the network.
    case dhcp
}

/// Empty strings mean "automatic" or "do not send".
public struct ServerConfig: Codable, Equatable, Sendable {
    public var interface = ""
    public var mode = DHCPMode.proxy
    public var root = ""

    /// Send `singleFile` to every client instead of choosing by client type.
    public var useSingleFile = false
    public var singleFile = ""

    public var biosFile = "ipxe-undionly.kpxe"
    public var uefi64File = "ipxe-x86_64.efi"
    public var uefi32File = "ipxe-i386.efi"
    public var arm64File = ""
    public var ipxeFile = "@url/menu.ipxe"

    public var poolStart = ""
    public var poolEnd = ""
    public var router = ""
    public var dns = ""
    public var leaseMinutes = 60

    public var tftpEnabled = true
    public var httpEnabled = true
    public var httpPort = 80
    /// One `code=value` per line; value is text, `ip:a,b` or `hex:0102`.
    public var extraOptions = ""
    /// MAC addresses to serve; empty serves everyone.
    public var allowedMACs = ""

    public init() {}

    /// Keys absent from the file keep their defaults.
    public static func decode(_ data: Data) throws -> ServerConfig {
        guard let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var merged = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ServerConfig())) as? [String: Any]
        else { throw NetError("The configuration file is not valid.") }
        merged.merge(stored) { $1 }
        return try JSONDecoder().decode(ServerConfig.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Default pool: up to 50 addresses from the middle of the subnet.
    public static func automaticPool(for interface: NetInterface) -> ClosedRange<IPv4>? {
        let network = interface.ip.raw & interface.mask.raw
        let size = ~interface.mask.raw
        guard size >= 3 else { return nil }
        let first = network + max(1, size / 2)
        return IPv4(raw: first)...IPv4(raw: min(first + 49, network + size - 1))
    }
}

/// A `ServerConfig` checked against an interface and parsed into usable values.
public struct ServerSettings: Sendable {
    public let config: ServerConfig
    public let interface: NetInterface
    public let root: String
    let pool: ClosedRange<IPv4>
    let router: IPv4?
    let dns: [IPv4]
    let extra: [(code: UInt8, value: [UInt8])]
    let allowed: Set<MAC>

    public init(_ config: ServerConfig, interface: NetInterface) throws {
        self.config = config
        self.interface = interface

        let path = (config.root as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw NetError("The boot folder does not exist: \(path)") }
        root = path

        if config.useSingleFile, config.singleFile.isEmpty { throw NetError("Choose the file that clients should load.") }

        func address(_ text: String, _ label: String) throws -> IPv4? {
            if text.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            guard let ip = IPv4(text) else { throw NetError("\(label) is not a valid IPv4 address: \(text)") }
            return ip
        }

        if config.mode == .dhcp {
            let automatic = ServerConfig.automaticPool(for: interface)
            guard let low = try address(config.poolStart, "Pool start") ?? automatic?.lowerBound,
                  let high = try address(config.poolEnd, "Pool end") ?? automatic?.upperBound
            else { throw NetError("The subnet of \(interface.name) is too small for a DHCP pool.") }
            guard low <= high else { throw NetError("The pool start \(low) is above the pool end \(high).") }
            let mask = interface.mask.raw
            guard low.raw & mask == interface.ip.raw & mask, high.raw & mask == interface.ip.raw & mask
            else { throw NetError("The pool \(low) – \(high) is outside the subnet of \(interface.name) (\(interface.ip), mask \(interface.mask)).") }
            pool = low...high
        } else {
            pool = .zero ... .zero
        }
        router = try address(config.router, "Router")
        dns = try config.dns.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { try address(String($0), "DNS server") }

        guard (1...525_600).contains(config.leaseMinutes) else { throw NetError("The lease time must be between 1 and 525600 minutes.") }
        guard (1...65535).contains(config.httpPort) else { throw NetError("The HTTP port must be between 1 and 65535.") }
        extra = try Self.parseOptions(config.extraOptions)
        allowed = try Set(config.allowedMACs.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map {
            guard let mac = MAC(String($0)) else { throw NetError("Not a valid MAC address: \($0)") }
            return mac
        })
    }

    static func parseOptions(_ text: String) throws -> [(code: UInt8, value: [UInt8])] {
        try text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { return nil }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let code = UInt8(parts[0].trimmingCharacters(in: .whitespaces)), code != 0, code != 255
            else { throw NetError("DHCP option must look like 66=value: \(line)") }
            let raw = parts[1].trimmingCharacters(in: .whitespaces)
            let value: [UInt8]
            if raw.hasPrefix("hex:") {
                guard let bytes = Self.hex(String(raw.dropFirst(4))) else { throw NetError("DHCP option \(code) has invalid hex data.") }
                value = bytes
            } else if raw.hasPrefix("ip:") {
                value = try raw.dropFirst(3).split(separator: ",").flatMap { part -> [UInt8] in
                    guard let ip = IPv4(String(part)) else { throw NetError("DHCP option \(code) has an invalid IP address: \(part)") }
                    return ip.bytes
                }
            } else {
                value = Array(raw.utf8)
            }
            guard (1...255).contains(value.count) else { throw NetError("DHCP option \(code) must be 1 to 255 bytes long.") }
            return (code, value)
        }
    }

    private static func hex(_ text: String) -> [UInt8]? {
        let digits = text.filter { !$0.isWhitespace && $0 != ":" }.compactMap(\.hexDigitValue)
        guard digits.count == text.filter({ !$0.isWhitespace && $0 != ":" }).count, digits.count % 2 == 0 else { return nil }
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }

    public var baseURL: String {
        guard config.httpEnabled else { return "tftp://\(interface.ip)" }
        return "http://\(interface.ip)" + (config.httpPort == 80 ? "" : ":\(config.httpPort)")
    }

    /// Plain boot file names that are configured but not present in the boot folder.
    public var missingFiles: [String] {
        (config.useSingleFile ? [config.singleFile] : [config.biosFile, config.uefi64File, config.uefi32File, config.arm64File,
         config.ipxeFile.replacingOccurrences(of: "@url/", with: "")])
            .filter { !$0.isEmpty && !$0.contains("@") && !$0.contains("://") }
            .filter { FileResolver(root: root).resolve($0) == nil }
    }

    func bootFile(for client: ClientInfo) -> String? {
        let template: String
        if config.useSingleFile { template = config.singleFile } else if client.isIPXE { template = config.ipxeFile } else {
            switch client.arch {
            case 0: template = config.biosFile
            case 6: template = config.uefi32File
            case 7, 9: template = config.uefi64File
            case 11: template = config.arm64File
            default: template = ""
            }
        }
        guard !template.isEmpty else { return nil }
        return [("@url", baseURL), ("@server", interface.ip.description), ("@mac", client.mac.dashed),
                ("@arch", client.archCode), ("@ip", client.ip.description)]
            .reduce(template) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

public struct MAC: Hashable, CustomStringConvertible, Sendable {
    public let bytes: [UInt8]
    public init(bytes: [UInt8]) { self.bytes = bytes }
    public init?(_ text: String) {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == "-" })
        let bytes = parts.compactMap { $0.count <= 2 ? UInt8($0, radix: 16) : nil }
        guard parts.count == 6, bytes.count == 6 else { return nil }
        self.bytes = bytes
    }
    private func joined(_ separator: String) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: separator) }
    public var description: String { joined(":") }
    public var dashed: String { joined("-") }
}

/// Maps client-supplied paths to regular files or folders that really are inside the root.
struct FileResolver {
    let root: String

    func resolve(_ request: String) -> String? {
        guard !request.contains("\0"), let base = Self.canonical(root) else { return nil }
        let relative = request.replacingOccurrences(of: "\\", with: "/")
        // realpath also resolves symlinks, so links cannot lead outside the root.
        guard let full = Self.canonical(base + "/" + relative) else { return nil }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return full == base || full.hasPrefix(prefix) ? full : nil
    }

    private static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
