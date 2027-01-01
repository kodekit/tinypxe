# TinyPXE for macOS

A native network boot server for the Mac: ProxyDHCP or DHCP, TFTP and HTTP in one window.
It is modelled on [Tiny PXE Server](https://github.com/erwan2212/tinypxeserver) for Windows, written from scratch in Swift with no dependencies.

Requires macOS 14 or later, Intel or Apple silicon. No administrator password is needed.

## Install

1. Get `TinyPXE-<version>.zip` from the latest *build* run (GitHub → Actions → Artifacts), or build it with `scripts/build-app.sh` (needs Xcode).
2. Move `TinyPXE.app` to Applications and open it. The app is not notarized, so macOS blocks the first launch: choose System Settings → Privacy & Security → **Open Anyway**.
3. Allow **local network** access when asked. If the macOS firewall is on, also allow incoming connections.

## Use

1. Choose the network interface.
2. Choose the mode:
   - **ProxyDHCP** (default): the network already has a router or DHCP server. TinyPXE only adds boot information.
   - **DHCP server**: an isolated network or a direct cable. TinyPXE assigns the addresses. Give the interface a manual IP address first.
3. Click **Start**, then network-boot the other computer with Secure Boot off.

TinyPXE checks for other DHCP servers before it starts, and asks before running a second one. In DHCP server mode it keeps checking and stops if one appears.

The boot folder is `~/TinyPXE`. On first launch it is filled with iPXE, wimboot and `menu.ipxe`, a starter menu you can edit. Everything in this folder is readable by the local network while the server runs; symbolic links that lead out of it are refused.

- **Debian 13** and **netboot.xyz** are ready in the menu and load from the internet.
- **Windows Setup**: copy the contents of a Windows ISO to `~/TinyPXE/windows`.

### One file for every client

To boot a router, dev board or other device straight into an image, set **Clients load** to **One file** and choose the `.bin`, `.elf` or other file. The choice is remembered; while the server runs, every device that network-boots gets that file with no menu. Use this on a direct cable in DHCP server mode, because devices that do not identify as PXE clients are ignored in ProxyDHCP mode.

- If the file is outside the boot folder, its folder becomes the boot folder and is readable by the network while the server runs.
- The device's bootloader must support the format; the file is sent unchanged.
- Some bootloaders ignore the offered name and request a fixed one, such as `recovery.bin`. The log shows the requested name; give your file that name.

### File names

The iPXE script (and any boot file) may contain:

| Variable | Value |
|---|---|
| `@url` | base URL of the boot folder: HTTP if on, otherwise TFTP |
| `@server` | this Mac's IP address |
| `@mac`, `@ip` | the client's MAC (`52-54-00-12-34-56`) and IP address; the IP is usually unknown in ProxyDHCP mode |
| `@arch` | client type: `00000` BIOS, `00006` UEFI x86, `00007` UEFI x64, `00011` UEFI ARM64 |

Extra DHCP options are written `code=value`, where value is text, `ip:10.0.0.1,10.0.0.2` or `hex:0104ff`.

## Troubleshooting

- **Port 67 is already in use**: turn off Internet Sharing, or quit other DHCP or VM software.
- **Port 80 is already in use**: change the HTTP port under Advanced.
- **Client sees no server**: use a wired connection on the same network segment, and check the local network and firewall permissions above.

## Command line

`swift build -c release --product tinypxe` builds a headless version for macOS and Linux. On Linux it needs root.

    tinypxe --list
    tinypxe --interface en0 --root BootFiles

## Not included

BINL/RIS, DNS, SMB sharing and server-side scripts from the Windows version; Secure Boot (the bundled iPXE is unsigned); an ARM64 boot file (add your own).

Bundled boot files are GPL software; see `BootFiles/NOTICE.txt`.
