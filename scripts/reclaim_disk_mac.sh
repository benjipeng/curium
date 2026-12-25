#!/usr/bin/env bash
# Frees disk on a GitHub macOS runner: removes every Xcode except the one the
# build uses, plus simulator runtimes and the Android SDK. When --min-free-gb
# (or RECLAIM_MAC_MIN_FREE_GB) is > 0 and both / and RUNNER_TEMP already meet
# that headroom floor, cleanup is skipped.
# usage: reclaim_disk_mac.sh --keep /Applications/Xcode_NN.app [--min-free-gb N]
set -euo pipefail

keep=""
min_free_gb="${RECLAIM_MAC_MIN_FREE_GB:-0}"
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) keep="${2:?missing Xcode path}"; shift 2 ;;
    --min-free-gb) min_free_gb="${2:?missing minimum free GiB}"; shift 2 ;;
    *) echo "error: unknown argument: $1" >&2; exit 1 ;;
  esac
done
[ -n "$keep" ] || { echo "usage: $0 --keep <Xcode.app> [--min-free-gb N]" >&2; exit 1; }
case "$min_free_gb" in
  ''|*[!0-9]*) echo "error: invalid --min-free-gb value: $min_free_gb" >&2; exit 1 ;;
esac

existing_ancestor() {
  local p="$1"
  while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -e "$p" ]; do
    p="$(dirname "$p")"
  done
  echo "${p:-/}"
}

min_free_gb_avail() {
  local runner_tmp="${RUNNER_TEMP:-/tmp}"
  local -a check_paths=("/")
  local resolved_runner_tmp
  resolved_runner_tmp="$(existing_ancestor "$runner_tmp")"
  if [ "$resolved_runner_tmp" != "/" ]; then
    check_paths+=("$resolved_runner_tmp")
  fi

  local p avail min=""
  for p in "${check_paths[@]}"; do
    avail="$(df -Pk "$p" | awk 'NR == 2 { print int($4 / 1048576) }')"
    if [ -z "$min" ] || [ "$avail" -lt "$min" ]; then
      min="$avail"
    fi
  done
  echo "${min:-0}"
}

if [ "$min_free_gb" -gt 0 ]; then
  avail_gb="$(min_free_gb_avail)"
  if [ "$avail_gb" -ge "$min_free_gb" ]; then
    echo "==> Disk headroom OK (${avail_gb} GiB free >= ${min_free_gb} GiB target on / and ${RUNNER_TEMP:-/tmp}); skipping Xcode/simulator cleanup"
    df -h /
    exit 0
  fi
  echo "==> Low disk headroom (${avail_gb} GiB free < ${min_free_gb} GiB target); running Xcode/simulator cleanup"
fi

keep_real="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$keep")"

echo "==> Disk before cleanup:"; df -h /
for app in /Applications/Xcode*; do
  [ -e "$app" ] || [ -L "$app" ] || continue
  app_real="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$app")"
  # Keep the selected Xcode and any symlink pointing at it.
  [ "$app_real" = "$keep_real" ] && continue
  sudo rm -rf "$app" || true
done
sudo rm -rf /Library/Developer/CoreSimulator "$HOME/Library/Android" || true
echo "==> Disk after cleanup:"; df -h /
