#!/bin/bash
# Manta step-zero probe for macOS — run on the Mac:
#   bash native/mac-probe.sh
#
# Answers the questions that cannot be answered from Windows, and that decide
# the whole macOS design. Run it on BOTH Macs: the Intel one is a genuine
# control, because SMC enumeration may work there and not on Apple Silicon,
# which immediately tells you whether a problem is the code or the chip.
#
# Plug the Manta in by USB (wired, native mode) before running.

echo "=================== MACHINE ========================"
sw_vers
echo "arch    : $(uname -m)"
echo "chip    : $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo '(apple silicon)')"
echo "cores   : $(sysctl -n hw.ncpu)  perf=$(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || echo -) eff=$(sysctl -n hw.perflevel1.logicalcpu 2>/dev/null || echo -)"
echo "memory  : $(($(sysctl -n hw.memsize) / 1073741824)) GB"

echo
echo "=================== TOOLCHAIN ======================"
if xcode-select -p >/dev/null 2>&1; then
  echo "xcode CLT : $(xcode-select -p)"
  swift --version 2>&1 | head -2
else
  echo "xcode CLT : NOT INSTALLED  ->  run: xcode-select --install"
fi
command -v node >/dev/null && echo "node      : $(node --version)" || echo "node      : not installed (only needed for the Electron path)"
command -v python3 >/dev/null && echo "python3   : $(python3 --version)" || echo "python3   : not installed"

echo
echo "=================== 1. SWIFT HELPER ================"
# This code was written on Windows and has NEVER been through a compiler.
# Expect at least one error; main.swift:183 uses an Optional.map with a
# labelled-tuple default, which Swift's inference sometimes refuses.
if [ -d native/mac-sensors ]; then
  ( cd native/mac-sensors && swift build -c release 2>&1 | tail -20 )
  BIN=native/mac-sensors/.build/release/manta-sensors
  if [ -x "$BIN" ]; then
    echo "--- built. one second of output (JSON per line): ---"
    "$BIN" 2>&1 | head -3 &
    sleep 2.5; kill %1 2>/dev/null
    echo "--- stderr on launch reports how many SMC keys were found ---"
  else
    echo "BUILD FAILED — paste the errors above."
  fi
else
  echo "native/mac-sensors not found"
fi

echo
echo "=================== 2. GPU UTILISATION ============="
# src/../main.swift matches IOServiceMatching("IOAccelerator"), which is the
# Intel-era path. Apple Silicon uses AGXAccelerator under the IOGPU family, so
# GPU load is expected to be null on M-series. This settles it.
echo "--- IOAccelerator ---"
ioreg -r -c IOAccelerator -d 1 2>/dev/null | grep -iE '"(class|IOClass)"|Device Utilization|GPU Activity' | head -8 || echo "  (none)"
echo "--- AGXAccelerator (Apple Silicon) ---"
ioreg -rc AGXAccelerator -d 1 2>/dev/null | grep -i "PerformanceStatistics" | head -3 || echo "  (none)"
echo "--- any utilisation key at all ---"
ioreg -l 2>/dev/null | grep -i "Device Utilization" | head -3 || echo "  (none found)"

echo
echo "=================== 3. MANTA OVER USB =============="
# The one HID question Windows cannot answer. On Windows the pad enumerates as
# TWO interfaces - vendor usage page 0xFF00 and gamepad 0x01 - and node-hid
# filters on usagePage. macOS hidapi reports the device's PRIMARY usage page,
# so if the gamepad collection is primary the filter matches nothing and the
# link silently never connects.
system_profiler SPUSBDataType 2>/dev/null | grep -A8 -i "manta" || echo "  no Manta found in SPUSBDataType — is it plugged in, wired mode?"
echo
echo "--- HID interfaces as seen by IOKit ---"
ioreg -c IOHIDDevice -r -d 1 2>/dev/null | grep -iE "VendorID.*=|ProductID.*=|PrimaryUsagePage|Product\" =" | head -24

echo
echo "=================== 4. STORAGE / DISKS ============="
diskutil list 2>/dev/null | head -12
echo "--- data volume (must be preferred over the sealed system volume) ---"
df -h / /System/Volumes/Data 2>/dev/null

echo
echo "=================== 5. THERMALS (reference) ========"
# Not a source for the app (powermetrics needs root), but tells us what the
# SMC helper SHOULD be reporting.
echo "(skipping powermetrics: needs sudo. To compare manually:)"
echo "   sudo powermetrics -n1 -i1000 --samplers smc 2>/dev/null | grep -i temp"

echo
echo "probe done. Paste the whole output back."
