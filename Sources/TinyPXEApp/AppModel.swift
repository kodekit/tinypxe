import AppKit
import SwiftUI
import SystemConfiguration
import TinyPXECore

struct ClientRow: Identifiable {
    let id: String
    var mac: String
    var ip: String
    var type: String
    var activity: String
    var seen: Date
}

@MainActor
final class AppModel: ObservableObject {
    enum State { case stopped, starting, running, stopping }
    struct Conflict { let servers: String }

    @Published var config: ServerConfig { didSet { if config != oldValue { save() } } }
    @Published private(set) var interfaces: [NetInterface] = []
    @Published private(set) var state = State.stopped
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var clients: [ClientRow] = []
    @Published var errorMessage: String?
    @Published var conflict: Conflict?

    private var server: PXEServer?
    private var runningOn: NetInterface?
    private var activity: NSObjectProtocol?
    private var names: [String: String] = [:]
    private var timer: Timer?

    static let defaultRoot = NSHomeDirectory() + "/TinyPXE"
    private static let configURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TinyPXE/config.json")

    init() {
        config = (try? ServerConfig.decode(Data(contentsOf: Self.configURL))) ?? ServerConfig()
        if config.root.isEmpty { config.root = Self.defaultRoot }
        if config.root == Self.defaultRoot, !FileManager.default.fileExists(atPath: config.root) { addBootFiles() }
        refreshInterfaces()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshInterfaces() }
        }
    }

    var interface: NetInterface? { interfaces.first { $0.name == config.interface } }

    func label(_ interface: NetInterface) -> String {
        "\(names[interface.name].map { "\($0) (\(interface.name))" } ?? interface.name) — \(interface.ip)"
    }

    private func refreshInterfaces() {
        let found = NetInterface.all()
        if found != interfaces {
            for item in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
                if let bsd = SCNetworkInterfaceGetBSDName(item) as String? {
                    names[bsd] = SCNetworkInterfaceGetLocalizedDisplayName(item) as String?
                }
            }
            interfaces = found
        }
        if state == .running, let runningOn, !found.contains(runningOn) {
            append(LogEntry(.error, "Server", "\(runningOn.name) lost its address \(runningOn.ip); server stopped"))
            stop()
        } else if state == .stopped, interface == nil, let first = found.first {
            config.interface = first.name
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: Self.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try config.encoded().write(to: Self.configURL, options: .atomic)
        } catch { append(LogEntry(.error, "App", "Cannot save settings: \(error.localizedDescription)")) }
    }

    // MARK: Boot folder

    /// Copies the bundled loaders and menu into the boot folder without replacing anything.
    func addBootFiles() {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("BootFiles") else { return }
        let target = URL(fileURLWithPath: config.root)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let copy = target.appendingPathComponent(file.lastPathComponent)
                if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: file, to: copy) }
            }
            objectWillChange.send()
        } catch { errorMessage = "Cannot add the boot files: \(error.localizedDescription)" }
    }

    var missingFiles: [String] {
        guard let interface, let settings = try? ServerSettings(config, interface: interface) else { return [] }
        return settings.missingFiles
    }

    // MARK: Server

    /// Looks for other DHCP servers first: a second one can break a whole network.
    func start(force: Bool = false) {
        if state == .stopping { // answered the conflict alert before the old server was gone
            Task { try? await Task.sleep(for: .milliseconds(200)); start(force: force) }
            return
        }
        guard state == .stopped else { return }
        guard let interface else { errorMessage = "Choose a network interface that has an IPv4 address."; return }
        let settings: ServerSettings
        do { settings = try ServerSettings(config, interface: interface) } catch { errorMessage = error.localizedDescription; return }
        state = .starting
        Task {
            if !force {
                let result = await Task.detached { Result { try DHCPProbe.findServers(on: interface) } }.value
                switch result {
                case .success(let servers):
                    let list = servers.map(\.description).joined(separator: ", ")
                    if settings.config.mode == .dhcp, !servers.isEmpty {
                        state = .stopped
                        conflict = Conflict(servers: list)
                        return
                    }
                    if settings.config.mode == .proxy {
                        append(servers.isEmpty
                            ? LogEntry(.warning, "Server", "No DHCP server answered. ProxyDHCP needs one; on an isolated network use “DHCP server”.")
                            : LogEntry(.info, "Server", "Working beside DHCP server \(list)"))
                    }
                case .failure(let error):
                    append(LogEntry(.warning, "Server", "Could not check for other DHCP servers: \(error.localizedDescription)"))
                }
            }
            do {
                server = try PXEServer(settings) { [weak self] event in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(event) } }
                }
                runningOn = interface
                // Keeps the Mac awake and the app responsive while it is serving.
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Serving network boot")
                state = .running
                if settings.config.mode == .dhcp, !force { watchForConflicts(server, on: interface) }
            } catch {
                state = .stopped
                append(LogEntry(.error, "Server", error.localizedDescription))
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Repeats the check while serving: macOS silently blocks the first one until the user
    /// allows local network access, and a router may be plugged in later.
    private func watchForConflicts(_ watched: PXEServer?, on interface: NetInterface) {
        Task {
            while true {
                try? await Task.sleep(for: .seconds(15))
                guard state == .running, server === watched else { return }
                let found = await Task.detached { (try? DHCPProbe.findServers(on: interface)) ?? [] }.value
                guard state == .running, server === watched else { return }
                if found.isEmpty { continue }
                let list = found.map(\.description).joined(separator: ", ")
                append(LogEntry(.error, "Server", "Stopping: DHCP server \(list) is active on this network"))
                stop()
                conflict = Conflict(servers: list)
                return
            }
        }
    }

    func stop() {
        guard state == .running, let server else { return }
        state = .stopping
        Task {
            await Task.detached { server.stop() }.value
            self.server = nil
            runningOn = nil
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            append(LogEntry(.info, "Server", "Stopped"))
            state = .stopped
        }
    }

    // MARK: Events

    private func receive(_ event: ServerEvent) {
        switch event {
        case .log(let entry): append(entry)
        case .client(let mac, let ip, let type, let activity):
            let id = mac.description
            if let ip { clients.removeAll { $0.ip == ip.description && $0.id != id } }
            let index = clients.firstIndex { $0.id == id } ?? {
                clients.append(ClientRow(id: id, mac: id, ip: "", type: type, activity: "", seen: Date()))
                return clients.count - 1
            }()
            if let ip { clients[index].ip = ip.description }
            clients[index].type = type
            if let activity { clients[index].activity = activity }
            clients[index].seen = Date()
        case .activity(let ip, let text):
            let address = ip.description
            if let index = clients.firstIndex(where: { $0.ip == address }) {
                clients[index].activity = text
                clients[index].seen = Date()
            } else {
                clients.append(ClientRow(id: address, mac: "", ip: address, type: "", activity: text, seen: Date()))
            }
        }
    }

    private func append(_ entry: LogEntry) {
        log.append(entry)
        if log.count > 2000 { log.removeFirst(500) }
    }

    func clearLog() { log.removeAll(); clients.removeAll() }

    func copyLog() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(log.map(\.line).joined(separator: "\n"), forType: .string)
    }
}

extension LogEntry {
    var line: String { "\(date.formatted(date: .omitted, time: .standard))  [\(source)] \(message)" }
}
