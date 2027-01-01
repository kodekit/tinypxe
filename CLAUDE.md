# TinyPXE

Native macOS PXE server (SwiftUI, no dependencies), inspired by the closed-source Windows Tiny PXE Server. User guide: README.md. History: CHANGELOG.md. Version: VERSION.

## Layout
- `Sources/TinyPXECore`: the server. Portable (macOS + Linux), so it can be tested anywhere.
  `Config` (stored config → validated `ServerSettings`, path safety), `DHCPPacket`, `DHCPServer` (`DHCPResponder` is pure logic, `DHCPService` is sockets, `DHCPProbe`), `TFTPServer`, `HTTPServer`, `PXEServer` (starts everything, emits events), `Net` (sockets, interfaces).
- `Sources/TinyPXEApp`: the app. macOS only; not compiled on Linux, so CI is the check for it.
- `Sources/tinypxe`: headless tool, used by the end-to-end tests.
- `BootFiles`: unmodified GPL binaries plus our `menu.ipxe`; copied into the app.

## Commands
- `swift test`: unit and loopback tests
- `scripts/e2e-linux.sh`: boots BIOS/UEFI VMs × DHCP/Proxy, in parallel (root, QEMU; build the release tool first)
- `scripts/build-app.sh`: universal app and zip in `dist/`
- `scripts/e2e-macos.sh`: CI only, it stops Apple's bootpd. Screenshots are in the run's artifacts.

## Design rules
- No root on macOS: ports below 1024 may be bound by normal users only on 0.0.0.0, so sockets bind the wildcard and are pinned with `IP_BOUND_IF`. Binding 67/69/80 to a specific IP fails.
- Replies to clients without an address are broadcast; unicast would need raw sockets.
- ProxyDHCP is the default, and DHCP mode probes for other servers first: a second DHCP server can take down a network. The app repeats the probe while serving, because macOS silently drops LAN traffic until the local network prompt is answered. Keep all of this. The probe waits 5 s because dnsmasq pings for 3 s before it offers.
- Files are served only from inside the boot folder, checked with realpath.
- Top-level `DispatchSource`s in the tool must be globals, or release builds free them.
- No migration code unless asked. No pull requests; push to a version branch.
