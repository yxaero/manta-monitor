#!/bin/bash
# Manta step-zero probe for Steam Deck — run over SSH:
#   ssh deck@<ip> 'bash -s' < deck/probe.sh
# With the Manta plugged in (USB, wired mode), add --send to fire one test
# frame at the pad (CPU 42% / GPU 17% / 55°C):
#   ssh deck@<ip> 'bash -s -- --send' < deck/probe.sh
# Paste the full output back for interpretation.

echo "=================== USB DEVICES ==================="
lsusb 2>/dev/null || echo "(lsusb missing)"

echo
echo "=================== HIDRAW NODES =================="
for h in /sys/class/hidraw/hidraw*; do
  [ -e "$h" ] || continue
  id=$(grep HID_ID "$h/device/uevent" 2>/dev/null)
  name=$(grep HID_NAME "$h/device/uevent" 2>/dev/null)
  desc=$(xxd -l 3 -p "$h/device/report_descriptor" 2>/dev/null)
  echo "$(basename "$h"): $id | $name | desc_head=$desc"
done
echo "(vendor page interface starts 0600ff; Manta HID_ID should contain 00000079:0000198C)"

echo
echo "=================== HWMON SENSORS ================="
for m in /sys/class/hwmon/hwmon*; do
  [ -e "$m" ] || continue
  n=$(cat "$m/name" 2>/dev/null)
  echo "--- $(basename "$m") = $n"
  for f in "$m"/temp*_input "$m"/temp*_label "$m"/power*_average "$m"/power*_input "$m"/fan*_input; do
    [ -e "$f" ] || continue
    echo "    $(basename "$f") = $(cat "$f" 2>/dev/null)"
  done
done

echo
echo "=================== GPU (drm sysfs) ==============="
for c in /sys/class/drm/card*/device; do
  [ -e "$c/gpu_busy_percent" ] || continue
  echo "$c:"
  echo "    gpu_busy_percent = $(cat "$c/gpu_busy_percent" 2>/dev/null)"
  echo "    vram_used  = $(cat "$c/mem_info_vram_used" 2>/dev/null)"
  echo "    vram_total = $(cat "$c/mem_info_vram_total" 2>/dev/null)"
done

echo
echo "=================== RAPL (CPU power) =============="
for r in /sys/class/powercap/*/; do
  [ -e "$r/name" ] || continue
  e="$r/energy_uj"
  echo "$(cat "$r/name"): energy_uj readable as user: $([ -r "$e" ] && echo yes || echo NO) · as root: $(sudo -n test -r "$e" 2>/dev/null && echo yes || echo '(needs sudo)')"
done

echo
echo "=================== MANGOHUD ======================"
command -v mangohud >/dev/null && echo "mangohud CLI: $(command -v mangohud)" || echo "mangohud CLI: not in PATH (layer may still exist)"
ls /usr/share/vulkan/implicit_layer.d/ 2>/dev/null | grep -i mango
echo "config: $(ls ~/.config/MangoHud/MangoHud.conf 2>/dev/null || echo none)"
echo "logs in /tmp/manta-fps: $(ls /tmp/manta-fps 2>/dev/null | tail -3 || echo none)"

if [ "$1" = "--send" ]; then
  echo
  echo "=================== TEST FRAME ===================="
  sudo python3 - <<'EOF'
import os, glob
sent = False
for h in glob.glob('/sys/class/hidraw/hidraw*'):
    uevent = open(h + '/device/uevent').read()
    if '00000079:0000198C' not in uevent.upper().replace('0X', ''):
        continue
    # prefer the vendor-page interface (report descriptor 06 00 FF)
    try:
        head = open(h + '/device/report_descriptor', 'rb').read(3)
    except OSError:
        head = b''
    dev = '/dev/' + os.path.basename(h)
    buf = bytes([0xF1, 0x01, 0x01, 42, 17, 50, 30, 55, 0, 0] + [0] * 54)
    try:
        fd = os.open(dev, os.O_WRONLY)
        os.write(fd, buf)
        os.close(fd)
        print(f'{dev} (desc_head={head.hex()}): WRITE OK -> pad should show CPU 42% / 55C / GPU 17%')
        sent = True
    except OSError as e:
        print(f'{dev}: {e}')
if not sent:
    print('no Manta hidraw node matched VID 0079 / PID 198C — check lsusb output above')
EOF
fi
echo
echo "probe done."
