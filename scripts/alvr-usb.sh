#!/bin/bash
# Forward the ALVR control and media sockets for one USB headset.
# Run with the bridge's Manual Headset IP set to 127.0.0.1.
set -euo pipefail

adb="${ADB:-adb}"
serial="$("$adb" -d get-serialno)"
if [[ -z "$serial" || "$serial" == unknown ]]; then
    echo "Connect one authorized USB headset." >&2
    exit 1
fi

owned=()
cleanup() {
    local port
    [[ -n "${owned[0]:-}" ]] || return 0
    for port in "${owned[@]}"; do
        if "$adb" forward --list | awk -v id="$serial" -v p="tcp:$port" \
            '$1 == id && $2 == p && $3 == p { found = 1 } END { exit !found }'; then
            "$adb" -s "$serial" forward --remove "tcp:$port" || true
        fi
    done
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

for port in 9943 9944; do
    "$adb" -s "$serial" forward --no-rebind "tcp:$port" "tcp:$port"
    owned+=("$port")
done
echo "ALVR USB forwarding active. Press Ctrl+C to stop."
"$adb" -s "$serial" wait-for-disconnect
