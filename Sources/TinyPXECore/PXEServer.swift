import Foundation

public struct LogEntry: Identifiable, Sendable {
    public enum Level: String, Sendable { case info, warning, error }
    public let id = UUID()
    public let date = Date()
    public let level: Level
    public let source: String
    public let message: String

    public init(_ level: Level, _ source: String, _ message: String) {
        self.level = level; self.source = source
        // Names come from the network: keep control characters out of logs and terminals.
        self.message = String(message.unicodeScalars.map { $0.properties.generalCategory == .control ? "?" : Character($0) })
    }
}

public enum ServerEvent: Sendable {
    case log(LogEntry)
    /// Fields that are nil are unchanged.
    case client(mac: MAC, ip: IPv4?, type: String, activity: String?)
    case activity(ip: IPv4, text: String)
}

struct Events: Sendable {
    let send: @Sendable (ServerEvent) -> Void
    func log(_ level: LogEntry.Level, _ source: String, _ message: String) { send(.log(LogEntry(level, source, message))) }
    func client(_ mac: MAC, ip: IPv4?, type: String, activity: String?) { send(.client(mac: mac, ip: ip, type: type, activity: activity)) }
    func activity(_ ip: IPv4, _ text: String) { send(.activity(ip: ip, text: text)) }
}

/// Runs the enabled services. Events arrive on background threads.
public final class PXEServer: @unchecked Sendable {
    private let lifetime = Lifetime()

    public init(_ settings: ServerSettings, events handler: @escaping @Sendable (ServerEvent) -> Void) throws {
        let events = Events(send: handler)
        do {
            if settings.config.tftpEnabled { _ = try TFTPService(settings, events: events, lifetime: lifetime) }
            if settings.config.httpEnabled { _ = try HTTPService(settings, events: events, lifetime: lifetime) }
            // Last, so clients are not invited before files can be served.
            _ = try DHCPService(settings, events: events, lifetime: lifetime)
        } catch {
            lifetime.stop()
            throw error
        }
        let config = settings.config
        events.log(.info, "Server", "Started on \(settings.interface.name) (\(settings.interface.ip)), serving \(settings.root)")
        events.log(.info, "Server", (config.mode == .dhcp ? "DHCP, pool \(settings.pool.lowerBound) – \(settings.pool.upperBound)" : "ProxyDHCP")
            + (config.tftpEnabled ? " · TFTP" : "") + (config.httpEnabled ? " · \(settings.baseURL)/" : ""))
        for file in settings.missingFiles { events.log(.warning, "Server", "Not in the boot folder: \(file)") }
    }

    /// Blocks up to three seconds while connections wind down.
    public func stop() { lifetime.stop() }
}
