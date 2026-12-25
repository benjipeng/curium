#!/usr/bin/env bash
# Reclaims preinstalled toolchain bloat on GitHub-hosted Ubuntu runners when
# free disk headroom falls below the target floor (or unconditionally under
# --force), and manages SSD swapfiles around memory-heavy ld64.lld links.
set -euo pipefail

swap_gb=0
swap_only=0
drop_swap=0
force=0
min_free_gb="${RECLAIM_LINUX_MIN_FREE_GB:-75}"

while [ $# -gt 0 ]; do
  case "$1" in
    --force)
      force=1
      shift
      ;;
    --min-free-gb)
      min_free_gb="${2:?missing minimum free GiB}"
      shift 2
      ;;
    --with-swap)
      swap_gb="${2:?missing swap size in GB}"
      shift 2
      ;;
    --swap-only)
      swap_gb="${2:?missing swap size in GB}"
      swap_only=1
      shift 2
      ;;
    --drop-swap)
      drop_swap=1
      shift
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

case "$min_free_gb" in
  ''|*[!0-9]*) echo "error: invalid --min-free-gb value: $min_free_gb" >&2; exit 1 ;;
esac
case "$swap_gb" in
  ''|*[!0-9]*) echo "error: invalid swap size in GB: $swap_gb" >&2; exit 1 ;;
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
  local -a check_paths=("/tmp")
  local resolved_runner_tmp
  resolved_runner_tmp="$(existing_ancestor "$runner_tmp")"
  if [ "$resolved_runner_tmp" != "/tmp" ]; then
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

purge_existing() {
  local -a existing=()
  local p
  for p in "$@"; do
    [ -e "$p" ] && existing+=("$p")
  done
  if [ "${#existing[@]}" -gt 0 ]; then
    printf '%s\0' "${existing[@]}" | xargs -0 -P 4 sudo rm -rf
    return 0
  fi
  return 1
}

if [ "$drop_swap" -eq 1 ]; then
  echo "==> Releasing swapfiles to reclaim disk headroom"
  sudo swapoff -a || true
  sudo rm -f /mnt/swapfile /swapfile
  df -h / /mnt 2>/dev/null || df -h /
  exit 0
fi

if [ "$swap_only" -eq 0 ]; then
  echo "==> Disk usage before cleanup:"
  df -h / /mnt 2>/dev/null || df -h /

  avail_gb="$(min_free_gb_avail)"
  if [ "$force" -eq 0 ] && [ "$avail_gb" -ge "$min_free_gb" ]; then
    echo "==> Disk headroom OK (${avail_gb} GiB free >= ${min_free_gb} GiB target across /tmp and ${RUNNER_TEMP:-/tmp}); skipping runner cleanup"
  elif [ "$force" -eq 1 ]; then
    echo "==> Forced cleanup requested (${avail_gb} GiB free across /tmp and ${RUNNER_TEMP:-/tmp}); purging preinstalled toolchains"
    purge_existing \
      /usr/local/lib/android \
      /usr/share/dotnet \
      /opt/ghc \
      /opt/hostedtoolcache/CodeQL \
      /usr/lib/jvm \
      /usr/share/swift \
      /usr/share/miniconda \
      /usr/local/.ghcup \
      /usr/local/share/powershell \
      /usr/local/share/chromium \
      /usr/local/share/boost || true
    sudo rm -rf /usr/local/julia* /usr/local/llvm-* 2>/dev/null || true
    if command -v docker >/dev/null 2>&1; then
      sudo docker system prune -af --volumes >/dev/null 2>&1 || true
    fi
    sudo apt-get clean >/dev/null 2>&1 || true
  else
    echo "==> Low disk headroom (${avail_gb} GiB free < ${min_free_gb} GiB target across /tmp and ${RUNNER_TEMP:-/tmp}); purging preinstalled toolchains"
    # Descending-size purge batches; stop early as soon as target headroom is met.
    batch_specs=(
      "/usr/local/lib/android"
      "/usr/share/dotnet /opt/ghc"
      "/opt/hostedtoolcache/CodeQL /usr/lib/jvm"
      "/usr/share/swift /usr/share/miniconda /usr/local/.ghcup"
      "/usr/local/share/powershell /usr/local/share/chromium /usr/local/share/boost"
    )
    for spec in "${batch_specs[@]}"; do
      # shellcheck disable=SC2206
      batch_paths=($spec)
      if purge_existing "${batch_paths[@]}"; then
        avail_gb="$(min_free_gb_avail)"
        if [ "$avail_gb" -ge "$min_free_gb" ]; then
          echo "==> Reached target disk headroom (${avail_gb} GiB free >= ${min_free_gb} GiB); stopping cleanup early"
          break
        fi
      fi
    done

    if [ "$avail_gb" -lt "$min_free_gb" ]; then
      sudo rm -rf /usr/local/julia* /usr/local/llvm-* 2>/dev/null || true
      avail_gb="$(min_free_gb_avail)"
    fi
    if [ "$avail_gb" -lt "$min_free_gb" ]; then
      if command -v docker >/dev/null 2>&1; then
        sudo docker system prune -af --volumes >/dev/null 2>&1 || true
      fi
      sudo apt-get clean >/dev/null 2>&1 || true
    fi
  fi
fi

if [ "$swap_gb" -gt 0 ]; then
  sudo swapoff -a || true
  sudo rm -f /mnt/swapfile /swapfile

  swap_target="/swapfile"
  target_mount="/"
  if mountpoint -q /mnt; then
    swap_target="/mnt/swapfile"
    target_mount="/mnt"
  fi

  avail_gb="$(df -BG --output=avail "$target_mount" | tail -n 1 | tr -dc '0-9')"
  # Keep at least 14 GB free on the filesystem after provisioning swap.
  max_safe_gb=$(( avail_gb > 14 ? avail_gb - 14 : 0 ))
  if [ "$swap_gb" -gt "$max_safe_gb" ]; then
    echo "::warning::Clamping requested ${swap_gb}G swapfile to ${max_safe_gb}G (${avail_gb}G available on ${target_mount})"
    swap_gb="$max_safe_gb"
  fi

  if [ "$swap_gb" -ge 2 ]; then
    echo "==> Provisioning ${swap_gb}G SSD swapfile at ${swap_target}"
    sudo fallocate -l "${swap_gb}G" "$swap_target"
    sudo chmod 600 "$swap_target"
    sudo mkswap "$swap_target" >/dev/null
    sudo swapon "$swap_target"
    free -h
  else
    echo "::warning::Skipping swapfile creation (${avail_gb}G available on ${target_mount})"
  fi
fi

echo "==> Current disk usage:"
df -h / /mnt 2>/dev/null || df -h /
