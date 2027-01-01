#!/bin/bash
# PXE-boots BIOS and UEFI virtual machines against the real server, in both DHCP modes.
# Linux, root. Debian: apt install qemu-system-x86 ovmf ipxe-qemu iproute2 dnsmasq-base
# Usage: scripts/e2e-linux.sh [output folder] [case...]   (all cases run in parallel, each on its own network)
set -uo pipefail
self=$(realpath "$0"); cd "$(dirname "$self")/.."
out=${1:-dist/e2e}; mkdir -p "$out"; shift
cases=("$@"); [ $# -gt 0 ] || cases=(bios-dhcp uefi-dhcp bios-proxy uefi-proxy file-dhcp)
if [ ${#cases[@]} -gt 1 ]; then
  jobs=(); failed=0
  for c in "${cases[@]}"; do "$self" "$(realpath "$out")" "$c" >"$out/$c.out" 2>&1 & jobs+=($!); done
  for j in "${jobs[@]}"; do wait "$j" || failed=1; done
  for c in "${cases[@]}"; do cat "$out/$c.out"; done
  exit $failed
fi
case=${cases[0]}
work=$(mktemp -d)
bin=$(swift build -c release --product tinypxe --show-bin-path)/tinypxe
[ -x "$bin" ] || { echo "build first: swift build -c release --product tinypxe"; exit 1; }
ns=pxelan-$case; router=pxerouter-$case; pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; wait 2>/dev/null
  ip netns del $ns 2>/dev/null; ip netns del $router 2>/dev/null; rm -rf "$work"
}
trap cleanup EXIT

ip netns add $ns; ip netns add $router
inns() { ip netns exec $ns "$@"; }
inns ip link add br0 type bridge; inns ip addr add 192.168.77.1/24 dev br0
inns ip tuntap add tap0 mode tap; inns ip link set tap0 master br0
inns ip link add veth0 type veth peer name eth0 netns $router; inns ip link set veth0 master br0
for l in lo br0 tap0 veth0; do inns ip link set $l up; done
ip netns exec $router ip addr add 192.168.77.254/24 dev eth0
ip netns exec $router ip link set eth0 up

root=$work/root; cp -r BootFiles "$root"; mv "$root/menu.ipxe" "$root/real.ipxe"
# QEMU's BIOS network ROM is itself iPXE, with a native e1000 driver. Send it through the
# bundled undionly file first, so that file is tested as well.
printf '#!ipxe\nisset ${net0/chip} || set net0/chip none\niseq ${net0/chip} 82540em && chain tftp://192.168.77.1/ipxe-undionly.kpxe || chain real.ipxe\n' > "$root/menu.ipxe"

# One-file mode: a single image for every client, here a boot script under another name.
wanted='loading /real.ipxe'; tool=()
if [ "$case" = file-dhcp ]; then cp "$root/real.ipxe" "$root/image.bin"; wanted='loaded image.bin'; tool=(--file image.bin); fi

failed=0
run() { # name mode firmware
  local log=$out/$1.log args=() dns=
  echo "== $1"
  if [ "$2" = proxy ]; then
    ip netns exec $router dnsmasq -k -p 0 --pid-file= -i eth0 --dhcp-range=192.168.77.100,192.168.77.150,1h --dhcp-leasefile="$work/leases" --log-facility=- >"$out/$1-router.log" 2>&1 &
    dns=$!; pids+=($dns); sleep 1
  fi
  ip netns exec $ns "$bin" --interface br0 --root "$root" --mode "$2" "${tool[@]}" >"$log" 2>&1 & local srv=$!; pids+=($srv)
  for _ in $(seq 30); do grep -q 'Started on' "$log" && break; sleep .3; done
  if [ "$3" = uefi ]; then
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/vars.fd"
    args=(-drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd -drive if=pflash,format=raw,file="$work/vars.fd"
          -device virtio-net-pci,netdev=n,mac=52:54:00:12:34:56,romfile= -object rng-random,id=r,filename=/dev/urandom -device virtio-rng-pci,rng=r)
  else
    args=(-device e1000,netdev=n,mac=52:54:00:12:34:56)
  fi
  rm -f "$work/mon"
  ip netns exec $ns qemu-system-x86_64 -M q35 -cpu max -m 512 -display none -boot n -netdev tap,id=n,ifname=tap0,script=no,downscript=no \
    -monitor unix:"$work/mon",server,nowait "${args[@]}" & local vm=$!; pids+=($vm)
  local ok=FAIL
  for _ in $(seq 50); do
    grep -q "$wanted" "$log" && { ok=PASS; break; }
    sleep 1
  done
  grep -q 'no DHCP server answered' "$log" && { echo "probe missed the router"; ok=FAIL; }
  sleep 3
  python3 - "$work/mon" "$work/screen.png" <<'P'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(.3)
s.sendall(f"screendump {sys.argv[2]} -f png\n".encode()); time.sleep(1.5)
P
  cp "$work/screen.png" "$out/$1.png" 2>/dev/null
  kill $vm; kill $srv; [ -n "$dns" ] && kill $dns; wait $vm $srv $dns 2>/dev/null
  cat "$log"; echo "$ok $1"; [ $ok = PASS ] || failed=1
}

run "$case" "${case#*-}" "${case%-*}"
exit $failed
