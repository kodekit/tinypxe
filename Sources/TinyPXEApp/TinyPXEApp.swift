import AppKit
import SwiftUI
import TinyPXECore

@main
struct TinyPXEApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("TinyPXE", id: "main") {
            ContentView(model: model)
                .onAppear { if CommandLine.arguments.contains("--start") { model.start() } }
        }
        .defaultSize(width: 1040, height: 720)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var showAdvanced = false

    var body: some View {
        HSplitView {
            settings.frame(minWidth: 380, idealWidth: 400, maxWidth: 420)
            VSplitView {
                clients.frame(minHeight: 120, idealHeight: 220)
                log.frame(minHeight: 160)
            }
            .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 880, minHeight: 540)
        .navigationSubtitle(status)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(model.state == .running || model.state == .stopping ? "Stop" : "Start") {
                    if model.state == .running { model.stop() } else { model.start() }
                }
                .keyboardShortcut("r")
                .disabled(model.state == .starting || model.state == .stopping)
                .help("Start or stop the server (⌘R)")
            }
        }
        .alert("TinyPXE", isPresented: present($model.errorMessage), presenting: model.errorMessage) { _ in } message: { Text($0) }
        .alert("Another DHCP server is active", isPresented: present($model.conflict), presenting: model.conflict) { _ in
            Button("Use ProxyDHCP") { model.config.mode = .proxy; model.start() }
            Button("Start Anyway", role: .destructive) { model.start(force: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\($0.servers) already hands out addresses on this network. Two DHCP servers can disconnect other devices. ProxyDHCP works beside it safely.")
        }
    }

    private func present<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private var status: String {
        switch model.state {
        case .stopped: return "Stopped"
        case .starting: return "Checking the network…"
        case .stopping: return "Stopping…"
        case .running: return "Running on \(model.interface.map { $0.ip.description } ?? model.config.interface)"
        }
    }

    // MARK: ServerSettings

    private var settings: some View {
        Form {
            Section("Network") {
                Picker("Interface", selection: $model.config.interface) {
                    if model.interface == nil { Text("None").tag(model.config.interface) }
                    ForEach(model.interfaces) { Text(model.label($0)).tag($0.name) }
                }
                Picker("Mode", selection: $model.config.mode) {
                    Text("ProxyDHCP").tag(DHCPMode.proxy)
                    Text("DHCP server").tag(DHCPMode.dhcp)
                }
                .pickerStyle(.segmented)
                Text(model.config.mode == .proxy
                    ? "For networks that already have a router or DHCP server."
                    : "For isolated networks or a direct cable. This Mac assigns the addresses.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if model.config.mode == .dhcp {
                let pool = model.interface.flatMap(ServerConfig.automaticPool)
                Section("Addresses") {
                    field("First address", $model.config.poolStart, pool?.lowerBound.description ?? "")
                    field("Last address", $model.config.poolEnd, pool?.upperBound.description ?? "")
                    field("Router", $model.config.router, "None")
                    field("DNS servers", $model.config.dns, "None")
                    TextField("Lease (minutes)", value: $model.config.leaseMinutes, format: .number.grouping(.never))
                }
            }
            Section("Boot files") {
                LabeledContent("Folder") {
                    VStack(alignment: .trailing) {
                        Text((model.config.root as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                        HStack {
                            Button("Choose…", action: chooseFolder)
                            Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: model.config.root)) }
                        }
                    }
                }
                Picker("Clients load", selection: $model.config.useSingleFile) {
                    Text("Boot menu").tag(false)
                    Text("One file").tag(true)
                }
                .pickerStyle(.segmented)
                if model.config.useSingleFile {
                    LabeledContent("File") {
                        Text(model.config.singleFile.isEmpty ? "None" : model.config.singleFile).lineLimit(1).truncationMode(.middle)
                        Button("Choose File…", action: chooseFile)
                    }
                    Text(model.config.mode == .proxy
                        ? "Every PXE client loads this file. Routers and boards that are not PXE clients need the DHCP server mode."
                        : "Every client that asks for an address is sent this file, such as a .bin or .elf image.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    field("BIOS", $model.config.biosFile, "None")
                    field("UEFI x64", $model.config.uefi64File, "None")
                    field("iPXE script", $model.config.ipxeFile, "None")
                }
                if !model.missingFiles.isEmpty {
                    LabeledContent {
                        if !model.config.useSingleFile { Button("Add Bundled Files", action: model.addBootFiles) }
                    } label: {
                        Text("Missing: \(model.missingFiles.joined(separator: ", "))").foregroundStyle(.orange)
                    }
                }
            }
            Section("Advanced", isExpanded: $showAdvanced) {
                if !model.config.useSingleFile {
                    field("UEFI x86", $model.config.uefi32File, "None")
                    field("UEFI ARM64", $model.config.arm64File, "None")
                }
                Toggle("TFTP server", isOn: $model.config.tftpEnabled)
                Toggle("HTTP server", isOn: $model.config.httpEnabled)
                TextField("HTTP port", value: $model.config.httpPort, format: .number.grouping(.never))
                    .disabled(!model.config.httpEnabled)
                multiline("Only serve these MAC addresses", $model.config.allowedMACs, "52:54:00:12:34:56")
                multiline("Extra DHCP options, one per line", $model.config.extraOptions, "42=ip:192.168.1.5\n43=hex:0104")
                Text("File names may use @url, @server, @mac, @ip and @arch.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .disabled(model.state != .stopped)
    }

    private func field(_ label: String, _ value: Binding<String>, _ prompt: String) -> some View {
        TextField(label, text: value, prompt: Text(prompt)).autocorrectionDisabled()
    }

    private func multiline(_ label: String, _ value: Binding<String>, _ prompt: String) -> some View {
        VStack(alignment: .leading) {
            Text(label)
            TextField(label, text: value, prompt: Text(prompt), axis: .vertical)
                .labelsHidden().lineLimit(2...6).font(.system(.callout, design: .monospaced)).multilineTextAlignment(.leading)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: model.config.root)
        if panel.runModal() == .OK, let url = panel.url { model.config.root = url.path }
    }

    /// A file outside the boot folder makes its own folder the boot folder.
    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: model.config.root)
        guard panel.runModal() == .OK, let path = panel.url?.resolvingSymlinksInPath().path else { return }
        let root = URL(fileURLWithPath: model.config.root).resolvingSymlinksInPath().path + "/"
        if path.hasPrefix(root) {
            model.config.singleFile = String(path.dropFirst(root.count))
        } else {
            model.config.root = (path as NSString).deletingLastPathComponent
            model.config.singleFile = (path as NSString).lastPathComponent
        }
    }

    // MARK: Activity

    private var clients: some View {
        Table(model.clients) {
            TableColumn("MAC address") { Text($0.mac).monospaced() }.width(min: 145, ideal: 145)
            TableColumn("IP address") { Text($0.ip).monospaced() }.width(min: 125, ideal: 125)
            TableColumn("Type", value: \.type).width(min: 90, ideal: 110)
            TableColumn("Activity", value: \.activity).width(min: 120, ideal: 220)
        }
        .overlay {
            if model.clients.isEmpty { Text("No clients yet").foregroundStyle(.secondary) }
        }
    }

    private var log: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Log").font(.headline)
                Spacer()
                Button("Copy", action: model.copyLog)
                Button("Clear", action: model.clearLog)
            }
            .disabled(model.log.isEmpty)
            .padding(8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.log) { entry in
                            Text(entry.line)
                                .foregroundStyle(entry.level == .error ? .red : entry.level == .warning ? .orange : .primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(entry.id)
                        }
                    }
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                }
                .onChange(of: model.log.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}
