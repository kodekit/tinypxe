import Foundation
import TinyPXECore

let usage = """
usage: tinypxe --interface NAME --root FOLDER [options]
  --list               list network interfaces and exit
  --config FILE        load settings from a JSON file; later flags override it
  --mode proxy|dhcp    proxy (default) works beside an existing DHCP server
  --file NAME          send this one file to every client (.bin, .elf, .efi ...)
  --pool FIRST-LAST    address range for dhcp mode
  --router IP / --dns IP[,IP]
  --http-port PORT     default 80; 0 turns HTTP off
  --force              start in dhcp mode even if another DHCP server answers
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

setvbuf(stdout, nil, _IOLBF, 0)
var config = ServerConfig()
var force = false
var signalSources: [DispatchSourceSignal] = [] // must outlive dispatchMain()
var arguments = Array(CommandLine.arguments.dropFirst())
func next(_ flag: String) -> String {
    guard !arguments.isEmpty else { fail("\(flag) needs a value\n\(usage)") }
    return arguments.removeFirst()
}

while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    switch flag {
    case "--list":
        for i in NetInterface.all() { print("\(i.name)\t\(i.ip)\t\(i.mask)") }
        exit(0)
    case "--config":
        do { config = try ServerConfig.decode(Data(contentsOf: URL(fileURLWithPath: next(flag)))) } catch { fail(error.localizedDescription) }
    case "--interface": config.interface = next(flag)
    case "--root": config.root = next(flag)
    case "--file": (config.useSingleFile, config.singleFile) = (true, next(flag))
    case "--mode":
        guard let mode = DHCPMode(rawValue: next(flag)) else { fail(usage) }
        config.mode = mode
    case "--pool":
        let ends = next(flag).split(separator: "-").map(String.init)
        guard ends.count == 2 else { fail(usage) }
        (config.poolStart, config.poolEnd) = (ends[0], ends[1])
    case "--router": config.router = next(flag)
    case "--dns": config.dns = next(flag)
    case "--http-port":
        guard let port = Int(next(flag)) else { fail(usage) }
        config.httpEnabled = port != 0
        if port != 0 { config.httpPort = port }
    case "--force": force = true
    case "-h", "--help": print(usage); exit(0)
    default: fail("Unknown option \(flag)\n\(usage)")
    }
}

guard let interface = NetInterface.all().first(where: { $0.name == config.interface }) else {
    fail("Interface \"\(config.interface)\" not found or has no IPv4 address; see tinypxe --list")
}

do {
    let settings = try ServerSettings(config, interface: interface)
    do {
        let others = try DHCPProbe.findServers(on: interface)
        let names = others.map(\.description).joined(separator: ", ")
        if config.mode == .dhcp, !others.isEmpty, !force {
            fail("Another DHCP server is active on \(interface.name): \(names). Use --mode proxy, or --force to start anyway.")
        }
        if config.mode == .proxy, others.isEmpty { print("warning: no DHCP server answered; clients need one in proxy mode") }
    } catch { print("warning: could not check for other DHCP servers: \(error.localizedDescription)") }

    let server = try PXEServer(settings) { event in
        guard case .log(let entry) = event else { return }
        let time = DateFormatter.localizedString(from: entry.date, dateStyle: .none, timeStyle: .medium)
        print("\(time) \(entry.level == .info ? "" : entry.level.rawValue.uppercased() + " ")[\(entry.source)] \(entry.message)")
    }
    for number in [SIGINT, SIGTERM] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { server.stop(); exit(0) }
        source.resume()
        signalSources.append(source)
    }
    dispatchMain()
} catch { fail(error.localizedDescription) }
