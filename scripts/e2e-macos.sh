#!/bin/bash
# CI only: PXE-boots a VM on macOS from the command line tool and from the real app,
# both running as a normal user. Needs qemu and passwordless sudo (for QEMU's virtual network).
set -uo pipefail
cd "$(dirname "$0")/.."
out=dist/e2e; mkdir -p "$out"
share=$(brew --prefix qemu)/share/qemu
root=$HOME/TinyPXE-e2e; rm -rf "$root"; cp -R BootFiles "$root"
failed=0

# macOS silently drops LAN traffic until someone answers the local network prompt.
( while sleep 1; do osascript -e 'tell application "System Events" to tell process "UserNotificationCenter" to click button "Allow" of window 1'; done >/tmp/allow.log 2>&1 ) & clicker=$!
trap 'kill $clicker' EXIT

vm() { # name firmware
  local args=(-device e1000,netdev=n,mac=52:54:00:12:34:56)
  if [ "$2" = uefi ]; then
    cp "$share/edk2-i386-vars.fd" "$out/vars.fd"; chmod u+w "$out/vars.fd"
    args=(-drive if=pflash,format=raw,readonly=on,file="$share/edk2-x86_64-code.fd" -drive if=pflash,format=raw,file="$out/vars.fd"
          -device virtio-net-pci,netdev=n,mac=52:54:00:12:34:56,romfile= -device virtio-rng-pci)
  fi
  rm -f /tmp/mon
  # -S: wait until the server is ready.
  sudo qemu-system-x86_64 -S -M q35 -cpu max -m 512 -display none -boot n -monitor unix:/tmp/mon,server,nowait \
    -netdev vmnet-host,id=n,start-address=192.168.77.1,end-address=192.168.77.99,subnet-mask=255.255.255.0 "${args[@]}" >"$out/$1-qemu.log" 2>&1 &
  for _ in $(seq 40); do bridge=$(ifconfig | awk '/^[a-z]/{i=$1} /inet 192.168.77.1 /{sub(":","",i); print i}'); [ -n "$bridge" ] && break; sleep .5; done
  echo "virtual network: ${bridge:-none}"; cat "$out/$1-qemu.log"
  # vmnet brings Apple's own DHCP server along; get it out of the way.
  sudo launchctl bootout system/com.apple.bootpd 2>/dev/null; sudo pkill bootpd; sleep 1
}
mon() { echo "$1" | sudo nc -w 1 -U /tmp/mon >/dev/null; }
wait_for() { # seconds file
  for _ in $(seq "$1"); do grep -q 'loading /menu.ipxe' "$2" 2>/dev/null && return 0; sleep 1; done; return 1
}
finish() { # name ok
  mon "screendump $PWD/$out/$1-vm.ppm"; sleep 1
  sudo chmod 644 "$out/$1-vm.ppm"; sips -s format png "$out/$1-vm.ppm" --out "$out/$1-vm.png" >/dev/null; rm -f "$out/$1-vm.ppm"
  mon quit; sleep 2
  echo "$2 $1"; [ "$2" = PASS ] || failed=1
}

echo "== tool, UEFI"; id -u
vm tool-uefi uefi
bin=$(swift build -c release --product tinypxe --show-bin-path)/tinypxe
"$bin" --interface "$bridge" --root "$root" --mode dhcp --pool 192.168.77.100-192.168.77.120 >"$out/tool.log" 2>&1 & tool=$!
sleep 10; mon cont
wait_for 90 "$out/tool.log" && ok=PASS || ok=FAIL
sleep 2; finish tool-uefi $ok; kill $tool; wait $tool; cat "$out/tool.log"

echo "== app, BIOS, one-file mode"; cp "$root/menu.ipxe" "$root/image.bin"
support="$HOME/Library/Application Support/TinyPXE"; mkdir -p "$support"
vm app-bios bios
cat > "$support/config.json" <<J
{"interface":"$bridge","mode":"dhcp","root":"$root","poolStart":"192.168.77.100","poolEnd":"192.168.77.120","useSingleFile":true,"singleFile":"image.bin"}
J
open dist/TinyPXE.app --args --start
sleep 9; mon cont; sleep 25
screencapture -x "$out/app-running.png"
# The app's log is on screen only; an ARP entry for the VM proves it got our address and loaded files.
arp -an | grep "52:54:0:12:34:56" && ok=PASS || ok=FAIL
finish app-bios $ok
sort /tmp/allow.log | uniq -c
osascript -e 'quit app "TinyPXE"'; sleep 2; pgrep -x TinyPXE && { echo "app did not quit"; failed=1; }
exit $failed
