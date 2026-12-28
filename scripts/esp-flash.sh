#!/usr/bin/env bash
# Flash the wifi-tools firmware (Board 0) over a flaky CP2102 USB link.
#
# The link drops mid-transfer at any baud ("No more data to read from the serial
# port", "Packet content transfer stopped"), dying at a different % each time.
# The working recipe: --no-stub, 115200, write each image on its own, retry up
# to 5x, and settle 2s after any board reset. Never plain `idf.py flash`.
# Source: LIFEOS/MEMORY/KNOWLEDGE/Research/esp-idf.md + wifi-tools/CLAUDE.md.
#
# Usage:  ./esp-flash.sh [PORT] [BUILD_DIR]
#   PORT       serial device        (default: /dev/esp-board0 — the udev symlink)
#   BUILD_DIR  dir with the 3 bins  (default: ./build; copy it from the build machine)
set -euo pipefail

PORT="${1:-/dev/esp-board0}"
BUILD="${2:-./build}"
BAUD=115200
MAX=5

# esptool v4+ installs as 'esptool'; older installs as 'esptool.py'.
if command -v esptool >/dev/null 2>&1; then ESPTOOL=esptool
elif command -v esptool.py >/dev/null 2>&1; then ESPTOOL=esptool.py
else echo "esptool not found — install with: pipx install esptool" >&2; exit 1; fi

# wifi-tools 2 MB layout: bootloader / partition table / app.
images=(
  "0x1000:${BUILD}/bootloader/bootloader.bin"
  "0x8000:${BUILD}/partition_table/partition-table.bin"
  "0x10000:${BUILD}/wifi-tools.bin"
)

flash_one() {
  local offset="$1" file="$2" try=1
  [[ -f "$file" ]] || { echo "missing image: $file" >&2; exit 1; }
  while (( try <= MAX )); do
    echo ">> ${offset}  ${file}  (attempt ${try}/${MAX})"
    if "$ESPTOOL" --port "$PORT" --baud "$BAUD" --no-stub write-flash -z "$offset" "$file"; then
      echo "   ok"
      sleep 2            # let the board settle after its post-write reset
      return 0
    fi
    echo "   attempt ${try} failed; one or two fails is normal, retrying after 2s"
    sleep 2
    (( try++ ))
  done
  echo "!! gave up on ${file} after ${MAX} attempts" >&2
  exit 1
}

echo "Flashing wifi-tools to ${PORT} from ${BUILD} (${ESPTOOL})"
for img in "${images[@]}"; do
  flash_one "${img%%:*}" "${img#*:}"
done
echo "All images written. Monitor with:  tio ${PORT} -b 115200"
