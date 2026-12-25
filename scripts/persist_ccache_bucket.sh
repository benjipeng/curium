#!/usr/bin/env bash
# Persists a stage's ccache directory to GHCR without wasting teardown time on
# `rm -rf /tmp/cb_work` unless free disk headroom is below --min-free-gb.
# usage: persist_ccache_bucket.sh --tag <ccache_tag> [--work-dir /tmp/cb_work] [--min-free-gb 15]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$REPO_ROOT/scripts"

tag=""
work_dir="/tmp/cb_work"
min_free_gb=15
ccache_repo="${CCACHE_REPO:-}"
gh_repo="${GITHUB_REPOSITORY:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --tag)
      tag="${2:?missing ccache tag}"
      shift 2
      ;;
    --work-dir)
      work_dir="${2:?missing work directory}"
      shift 2
      ;;
    --min-free-gb)
      min_free_gb="${2:?missing minimum free GiB}"
      shift 2
      ;;
    --ccache-repo)
      ccache_repo="${2:?missing ccache repo}"
      shift 2
      ;;
    --repo)
      gh_repo="${2:?missing GitHub repository}"
      shift 2
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

[ -n "$tag" ] || { echo "usage: $0 --tag <ccache_tag> [--work-dir /tmp/cb_work] [--min-free-gb 15]" >&2; exit 1; }
[ -n "$ccache_repo" ] || { echo "error: CCACHE_REPO (or --ccache-repo) is required" >&2; exit 1; }
[ -n "$gh_repo" ] || { echo "error: GITHUB_REPOSITORY (or --repo) is required" >&2; exit 1; }
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"

case "$min_free_gb" in
  ''|*[!0-9]*) echo "error: invalid --min-free-gb value: $min_free_gb" >&2; exit 1 ;;
esac

if [ ! -d "$RUNNER_TEMP/ccache" ]; then
  echo "==> No ccache directory at $RUNNER_TEMP/ccache; nothing to persist"
  exit 0
fi

set -a
# shellcheck source=../ci/ccache.env
source "$REPO_ROOT/ci/ccache.env"
set +a
export CCACHE_DIR="$RUNNER_TEMP/ccache"

if [ -f "$RUNNER_TEMP/stage/ccache_seeded" ]; then
  echo "==> Evicting untouched seeded ccache entries older than 1d"
  ccache --evict-older-than 1d
fi

existing_ancestor() {
  local p="$1"
  while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -e "$p" ]; do
    p="$(dirname "$p")"
  done
  echo "${p:-/}"
}

min_free_gb_avail() {
  local -a check_paths=("/tmp")
  local candidate resolved
  for candidate in "${TMPDIR:-/tmp}" "$RUNNER_TEMP"; do
    resolved="$(existing_ancestor "$candidate")"
    if [ "$resolved" != "/tmp" ]; then
      check_paths+=("$resolved")
    fi
  done

  local p avail min=""
  for p in "${check_paths[@]}"; do
    avail="$(df -Pk "$p" | awk 'NR == 2 { print int($4 / 1048576) }')"
    if [ -z "$min" ] || [ "$avail" -lt "$min" ]; then
      min="$avail"
    fi
  done
  echo "${min:-0}"
}

avail_gb="$(min_free_gb_avail)"
if [ "$avail_gb" -lt "$min_free_gb" ]; then
  if [ -n "$work_dir" ] && [ -e "$work_dir" ]; then
    echo "==> Low disk headroom (${avail_gb} GiB free < ${min_free_gb} GiB); removing $work_dir before pushing ccache"
    rm -rf "$work_dir" || echo "::warning::Work tree not fully removed; continuing"
  fi
else
  echo "==> Disk headroom OK (${avail_gb} GiB free >= ${min_free_gb} GiB); skipping rm -rf $work_dir"
fi

"$SCRIPTS/oci_artifacts.sh" setup
command -v oras >/dev/null 2>&1 || export PATH="$HOME/.local/bin:$PATH"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${ORAS_USER:-}" ]; then
  echo "$GH_TOKEN" | oras login ghcr.io -u "$ORAS_USER" --password-stdin >/dev/null
fi

"$SCRIPTS/oci_artifacts.sh" push "${ccache_repo}:${tag}" "$RUNNER_TEMP" ccache --repo "$gh_repo"
