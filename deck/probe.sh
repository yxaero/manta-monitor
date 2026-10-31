#!/bin/bash
# Manta step-zero probe for Steam Deck — run over SSH:
#   ssh deck@<ip> 'bash -s' < deck/probe.sh
#
# With the Manta plugged in (USB, wired mode), add --send to run the decisive
# transport test. WATCH THE PAD'S SCREEN while it runs — the screen is ground
# truth, not the syscall return code:
#   ssh deck@<ip> 'bash -s -- --send' < deck/probe.sh
#
# Paste the full output back, along with what the pad displayed.
#
# Run it three times: (1) pad wired in native mode, (2) 2.4G dongle instead of
# the pad, (3) pad in an emulation-cartridge mode (GameCube/DS4/...). Those
# three runs answer every open Deck question in the plan.

VID=1a34          # Genki Manta (factory firmware)
MATCH=00001A34    # HID_ID vendor field, as it appears in uevent

echo "=================== HOST ==========================="
echo "kernel : $(uname -r)"
echo "os     : $(grep -h PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '\"')"
echo "session: ${XDG_SESSION_TYPE:-?} / ${DESKTOP_SESSION:-gamescope?}"

echo
echo "=================== USB DEVICES ===================="
lsusb 2>/dev/null || echo "(lsusb missing)"
echo
echo "--- topology ---"
lsusb -t 2>/dev/null || echo "(lsusb -t unavailable)"

echo
echo "=================== USB ENDPOINTS (decisive) ======="
# An interrupt OUT endpoint on the vendor interface means plain write() to
# hidraw will work. Only IN endpoints means write() returns -ENOSYS and we
# need SET_REPORT via ioctl. This single section predicts the --send result.
found_if=0
for i in /sys/bus/usb/devices/*:*; do
  [ -d "$i" ] || continue
  d=${i%:*}
  v=$(cat "$d/idVendor" 2>/dev/null)
  [ "$v" = "$VID" ] || continue
  found_if=1
  p=$(cat "$d/idProduct" 2>/dev/null)
  printf '%-14s %s:%s  class=%-3s sub=%-3s proto=%-3s intf#%-2s  ' \
    "$(basename "$i")" "$v" "$p" \
    "$(cat "$i/bInterfaceClass" 2>/dev/null)" \
    "$(cat "$i/bInterfaceSubClass" 2>/dev/null)" \
    "$(cat "$i/bInterfaceProtocol" 2>/dev/null)" \
    "$(cat "$i/bInterfaceNumber" 2>/dev/null)"
  eps=0
  for e in "$i"/ep_*; do
    [ -d "$e" ] || continue
    eps=1
    printf '[%s %s %s %sB ival=%s] ' \
      "$(basename "$e")" "$(cat "$e/direction" 2>/dev/null)" \
      "$(cat "$e/type" 2>/dev/null)" "$(cat "$e/wMaxPacketSize" 2>/dev/null)" \
      "$(cat "$e/bInterval" 2>/dev/null)"
  done
  [ "$eps" = 0 ] && printf '(control endpoint only)'
  echo
done
if [ "$found_if" = 0 ]; then
  echo "NO INTERFACE with idVendor=$VID found."
  echo "  -> pad not connected, in wireless mode, or enumerating under a different VID."
  echo "  -> record what lsusb DOES show above; emulation modes change the VID/PID."
else
  echo
  # "Any interrupt OUT endpoint on the device" is NOT the test. write() on
  # /dev/hidrawN goes to the interface that owns that node, so an OUT endpoint
  # on a sibling interface — the xpad one, say — does nothing for us. Resolve
  # the hidraw node back to its own interface and inspect only its endpoints.
  verdict=""
  for h in /sys/class/hidraw/hidraw*; do
    [ -e "$h/device/uevent" ] || continue
    grep -qi "HID_ID=.*$MATCH" "$h/device/uevent" 2>/dev/null || continue
    intf=$(dirname "$(readlink -f "$h/device")")
    n=$(cat "$intf/bInterfaceNumber" 2>/dev/null)
    out=0
    for e in "$intf"/ep_*; do
      [ -d "$e" ] || continue
      dir=$(cat "$e/direction" 2>/dev/null)
      typ=$(cat "$e/type" 2>/dev/null)
      [ "$dir" = "out" ] && [ "$typ" = "Interrupt" ] && out=1
    done
    if [ "$out" = 1 ]; then
      echo "VERDICT: $(basename "$h") is on intf#$n and HAS an interrupt OUT endpoint."
      echo "  -> write() goes out the interrupt endpoint. Expect 41."
      verdict=write
    else
      echo "VERDICT: $(basename "$h") is on intf#$n and has NO interrupt OUT endpoint."
      echo "  -> write() STILL WORKS: hidraw_send_report() calls hid_hw_output_report()"
      echo "     and, on -ENOSYS, falls back to SET_REPORT on the control endpoint."
      echo "     Measured on a Manta (intf#04, IN only): the pad showed 41."
      echo "     So a missing OUT endpoint is not a blocker; it only changes which"
      echo "     transfer the kernel uses underneath. Expect 41, then 42."
      verdict=write-via-fallback
    fi
  done
  [ -z "$verdict" ] && echo "No hidraw node matched $MATCH — is the vendor interface bound to usbhid?"
fi

echo
echo "=================== HIDRAW NODES ==================="
for h in /sys/class/hidraw/hidraw*; do
  [ -e "$h" ] || continue
  id=$(grep HID_ID "$h/device/uevent" 2>/dev/null)
  name=$(grep HID_NAME "$h/device/uevent" 2>/dev/null)
  desc=$(xxd -l 8 -p "$h/device/report_descriptor" 2>/dev/null)
  perms=$(stat -c '%A %U:%G' "/dev/$(basename "$h")" 2>/dev/null)
  echo "$(basename "$h"): $id | $name"
  echo "    desc_head=$desc  node=$perms"
done
echo "(vendor page interface starts 0600ff; Manta HID_ID should contain $MATCH:00000833..00000836)"
echo "(node perms matter: 0600 root:root means we need root or a uaccess udev rule)"

echo
echo "=================== HWMON SENSORS =================="
for m in /sys/class/hwmon/hwmon*; do
  [ -e "$m" ] || continue
  n=$(cat "$m/name" 2>/dev/null)
  echo "--- $(basename "$m") = $n"
  for f in "$m"/temp*_input "$m"/temp*_label "$m"/power*_average "$m"/power*_input \
           "$m"/fan*_input "$m"/fan*_max "$m"/pwm*; do
    [ -e "$f" ] || continue
    echo "    $(basename "$f") = $(cat "$f" 2>/dev/null)"
  done
done
echo "(need: k10temp for CPU, amdgpu for GPU, and a fan node - fan is currently"
echo " not collected at all and is one of two sensors a handheld obviously wants)"

echo
echo "=================== BATTERY ========================"
# The other handheld-obvious sensor, also not collected today.
for b in /sys/class/power_supply/*; do
  [ -e "$b/type" ] || continue
  echo "--- $(basename "$b") = $(cat "$b/type" 2>/dev/null)"
  for f in status capacity current_now voltage_now power_now energy_now charge_now; do
    [ -e "$b/$f" ] && echo "    $f = $(cat "$b/$f" 2>/dev/null)"
  done
done
echo "(confirms BAT0 vs BAT1, and whether drain comes from power_now or"
echo " current_now x voltage_now)"

echo
echo "=================== GPU (drm sysfs) ================"
for c in /sys/class/drm/card*/device; do
  [ -e "$c/gpu_busy_percent" ] || continue
  echo "$c:"
  echo "    gpu_busy_percent = $(cat "$c/gpu_busy_percent" 2>/dev/null)"
  echo "    vram_used  = $(cat "$c/mem_info_vram_used" 2>/dev/null)"
  echo "    vram_total = $(cat "$c/mem_info_vram_total" 2>/dev/null)"
  echo "    gtt_used   = $(cat "$c/mem_info_gtt_used" 2>/dev/null)"
done
echo "(vram_total on the Deck is the ~1 GB UMA carveout - a percentage of it is"
echo " semantically meaningless, which is why the plan sends 0 = no data)"

echo
echo "=================== RAPL (CPU power) ==============="
any_rapl=0
for r in /sys/class/powercap/*/; do
  [ -e "$r/name" ] || continue
  any_rapl=1
  e="$r/energy_uj"
  echo "$(cat "$r/name"): energy_uj exists=$([ -e "$e" ] && echo yes || echo NO) \
readable-as-user=$([ -r "$e" ] && echo yes || echo NO) perms=$(stat -c '%A' "$e" 2>/dev/null)"
done
[ "$any_rapl" = 0 ] && echo "no powercap zones at all -> CPU power is permanently unavailable on this kernel"
echo "(if readable-as-user=NO, the plan's approach is to open the fd while root at"
echo " startup and retain it across the privilege drop)"

echo
echo "=================== MANGOHUD ======================="
command -v mangohud >/dev/null && echo "mangohud CLI: $(command -v mangohud)" || echo "mangohud CLI: not in PATH (layer may still exist)"
ls /usr/share/vulkan/implicit_layer.d/ 2>/dev/null | grep -i mango
pgrep -a mangoapp 2>/dev/null || echo "mangoapp: not running"
echo "config: $(ls ~/.config/MangoHud/MangoHud.conf 2>/dev/null || echo none)"
if [ -e ~/.config/MangoHud/MangoHud.conf ]; then
  echo "    owner = $(stat -c '%U:%G' ~/.config/MangoHud/MangoHud.conf)  <-- must NOT be root:root"
  echo "    --- contents ---"
  sed 's/^/    /' ~/.config/MangoHud/MangoHud.conf
fi
echo "legacy log dir /tmp/manta-fps: $(ls /tmp/manta-fps 2>/dev/null | tail -3 || echo none)"
echo "new log dir ~/.local/share/manta-link/fps: $(ls ~/.local/share/manta-link/fps 2>/dev/null | tail -3 || echo none)"

if [ "$1" = "--send" ]; then
  echo
  echo "=================== TRANSPORT TEST ================="
  echo ">>> WATCH THE PAD'S SCREEN. The CPU field should step 41 -> 42 -> 43."
  echo ">>> Whichever value it STOPS on is the transport that works."
  echo ">>> A syscall can succeed while the firmware ignores the report, so the"
  echo ">>> screen is ground truth, not the return code."
  echo
  sudo python3 - <<'EOF'
import os, glob, time, array, fcntl, errno, struct

def frame(cpu):
    # F1 01 01 cpu gpu ram vram cpuTemp fps gpuTemp, zero-padded to 64
    return bytes([0xF1, 0x01, 0x01, cpu, 17, 50, 30, 55, 0, 0] + [0] * 54)

# _IOC(dir=READ|WRITE=3, type='H', nr, size)
def _ioc(nr, size):
    return (3 << 30) | (size << 16) | (ord('H') << 8) | nr

HIDIOCSOUTPUT  = _ioc(0x0B, 64)   # 0xC040480B SET_REPORT, type Output  <- what the spec wants
HIDIOCSFEATURE = _ioc(0x06, 64)   # 0xC0404806 SET_REPORT, type Feature <- fallback

def set_report(fd, req, payload):
    # Both request codes exceed 2**31; some CPython builds reject that with
    # OverflowError, so retry with the two's-complement signed form.
    b = array.array('B', payload)
    try:
        return fcntl.ioctl(fd, req, b, True)
    except OverflowError:
        signed = struct.unpack('i', struct.pack('I', req))[0]
        return fcntl.ioctl(fd, signed, b, True)

found = False
for h in sorted(glob.glob('/sys/class/hidraw/hidraw*')):
    try:
        ue = open(h + '/device/uevent').read().upper()
    except OSError:
        continue
    if '00001A34' not in ue.replace('0X', ''):
        continue
    found = True
    try:
        desc = open(h + '/device/report_descriptor', 'rb').read(8).hex()
    except OSError:
        desc = '(unreadable)'
    dev = '/dev/' + os.path.basename(h)
    hid_id = next((l for l in ue.split() if l.startswith('HID_ID')), '?')
    print(f'=== {dev}  {hid_id}  desc_head={desc}')
    vendor_page = desc.startswith('0600ff')
    print(f'    vendor page (0600ff): {"YES" if vendor_page else "no - this is probably the gamepad interface"}')

    # O_RDWR, not O_WRONLY: the ioctls below are read/write and fail on a
    # write-only fd. main.py currently opens O_WRONLY, which is a latent bug
    # even if plain write() turns out to work.
    try:
        fd = os.open(dev, os.O_RDWR)
    except OSError as e:
        print(f'    open O_RDWR failed: {e}  (trying O_WRONLY for write-only test)')
        try:
            fd = os.open(dev, os.O_WRONLY)
        except OSError as e2:
            print(f'    open failed entirely: {e2}')
            continue

    print('    >>> pad should now read CPU 41 ...')
    time.sleep(1)
    try:
        n = os.write(fd, frame(41))
        print(f'    [1] write()        -> OK, {n} bytes')
    except OSError as e:
        print(f'    [1] write()        -> FAIL {errno.errorcode.get(e.errno, e.errno)}: {e}')
    time.sleep(4)

    print('    >>> pad should now read CPU 42 ...')
    try:
        rc = set_report(fd, HIDIOCSOUTPUT, frame(42))
        print(f'    [2] HIDIOCSOUTPUT  -> OK, rc={rc}')
    except OSError as e:
        print(f'    [2] HIDIOCSOUTPUT  -> FAIL {errno.errorcode.get(e.errno, e.errno)}: {e}')
    time.sleep(4)

    print('    >>> pad should now read CPU 43 ...')
    try:
        rc = set_report(fd, HIDIOCSFEATURE, frame(43))
        print(f'    [3] HIDIOCSFEATURE -> OK, rc={rc}')
    except OSError as e:
        print(f'    [3] HIDIOCSFEATURE -> FAIL {errno.errorcode.get(e.errno, e.errno)}: {e}')
    time.sleep(2)
    os.close(fd)
    print()

if not found:
    print('No hidraw node with vendor 1A34 matched.')
    print('  - pad in wireless/BLE mode? SYSMON is documented as wired-only.')
    print('  - emulation cartridge inserted? that firmware takes over the USB interface.')
    print('  - check the lsusb output above and record the actual VID/PID.')
EOF
  echo
  echo ">>> Record: which CPU value the pad ENDED ON, and the [1]/[2]/[3] results."
  echo ">>> ended on 41 = write() works        -> keep the current code path"
  echo ">>> ended on 42 = SET_REPORT(Output)   -> ship the ioctl, matches the spec"
  echo ">>> ended on 43 = SET_REPORT(Feature)  -> works, but flag it to the factory"
  echo ">>> no change   = nothing reaches the pad -> firmware ask (interrupt OUT endpoint)"
fi

echo
echo "probe done."
