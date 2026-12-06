#!/bin/bash
# mem-monitor.sh — sample system + Splash memory while a session runs.
#
# Usage:
#   ./mem-monitor.sh [log-file] [interval-seconds]
#   ./mem-monitor.sh /tmp/challenge-mem.log 5
#
# Output columns (one line per sample):
#   timestamp  free%  splashGB  swapMB
#
# While it runs, watch for:
#   - free% dropping below ~10%      -> the oMLX guard gets twitchy
#   - splashGB creeping past budget  -> the splash_max_memory_gb cap not holding
#   - swapMB growing                 -> new memory debt (compare against baseline)
#
# Stop with Ctrl-C (foreground) or kill the pid (background). The log survives.
set -u

LOG="${1:-/tmp/mem-monitor.log}"
INTERVAL="${2:-5}"

splash_pid() {
  ps aux | awk '/splash serve-native/ && !/awk/ {print $2}' | head -1
}

# ps RSS excludes Metal GPU-wired memory on macOS — footprint's phys_footprint
# (includes IOAccelerator) is the honest number. See docs/memory-war.md #5.
splash_gb() {
  local pid
  pid=$(splash_pid)
  [ -z "$pid" ] && { echo 0; return; }
  footprint "$pid" 2>/dev/null | grep "phys_footprint:" | head -1 | awk '{print $2}'
}

echo "timestamp free% splashGB swapMB" > "$LOG"
echo "monitoring every ${INTERVAL}s -> $LOG (Ctrl-C to stop)"

while true; do
  FREE=$(memory_pressure | tail -1 | grep -oE '[0-9]+')
  FP=$(splash_gb)
  [ -z "$FP" ] && FP=0
  SWAP=$(sysctl -n vm.swapusage | grep -oE 'used = [0-9]+' | grep -oE '[0-9]+' | head -1)
  echo "$(date +%H:%M:%S) ${FREE:-?} $FP ${SWAP:-?}" >> "$LOG"
  sleep "$INTERVAL"
done
