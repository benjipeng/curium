# shellcheck shell=bash
# Stage 'apple': Swift / assets / storyboards / intents on the codegen tree (Mac).
# Sourced by scripts/stage.sh, which provides the shared helpers.

apple_check() { check_done "${APPLE_REF:?}"; }
apple_init() { init_mac; }

_existing_ancestor() {
  local p="$1"
  while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -e "$p" ]; do
    p="$(dirname "$p")"
  done
  echo "${p:-/}"
}

_min_free_gb_mac() {
  local -a check_paths=("/")
  local candidate resolved existing seen
  for candidate in "${TMPDIR:-/}" "${RUNNER_TEMP:-/}"; do
    resolved="$(_existing_ancestor "$candidate")"
    seen=0
    for existing in "${check_paths[@]}"; do
      [ "$existing" = "$resolved" ] && { seen=1; break; }
    done
    [ "$seen" -eq 0 ] && check_paths+=("$resolved")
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

_prune_work_if_low_disk() {
  local min_free_gb=15
  local avail_gb
  avail_gb="$(_min_free_gb_mac)"
  if [ "$avail_gb" -lt "$min_free_gb" ]; then
    local -a targets=()
    local t
    for t in "$@"; do
      [ -n "$t" ] && [ -e "$t" ] && targets+=("$t")
    done
    if [ "${#targets[@]}" -gt 0 ]; then
      echo "==> Low disk headroom (${avail_gb} GiB free < ${min_free_gb} GiB); removing ${targets[*]}"
      rm -rf "${targets[@]}" || echo "::warning::Work tree not fully removed; continuing"
    fi
  else
    echo "==> Disk headroom OK (${avail_gb} GiB free >= ${min_free_gb} GiB); skipping rm -rf $*"
  fi
}

# Streams the Linux-synced source snapshot onto macOS APFS while skipping
# Linux-only host toolchains and sysroots that Mac either never reads or
# immediately deletes in bootstrap_macos_host_tools.sh.
_pull_source_snapshot_mac() {
  local ref dest_dir stage attempt=1 rc=0
  ref="$(echo "$1" | tr '[:upper:]' '[:lower:]')"
  dest_dir="$2"
  shift 2
  mkdir -p "$dest_dir"
  oci setup
  command -v oras >/dev/null 2>&1 || export PATH="$HOME/.local/bin:$PATH"
  stage="$(mktemp -d)"

  echo "==> Pulling OCI layers from $ref"
  until oras pull "$ref" -o "$stage"; do
    if [ "$attempt" -ge 4 ]; then
      rm -rf "$stage"
      fail "'oras pull' failed for $ref after $attempt attempts"
    fi
    echo "::warning::'oras pull' failed (attempt $attempt of 4); retrying in $((attempt * 20))s" >&2
    sleep $((attempt * 20))
    attempt=$((attempt + 1))
  done

  echo "==> Streaming and deleting chunks into $dest_dir (excluding Linux-only toolchains)"
  (
    LC_ALL=C
    for p in "$stage"/part_*; do
      cat "$p"
      rm -f "$p"
    done
  ) | zstd -d | tar -C "$dest_dir" "$@" -xf - || rc=$?
  rm -rf "$stage"
  return "$rc"
}

apple_prepare() {
  mkdir -p "$MWORK"
  log "Pulling source snapshot and codegen tree"
  _pull_source_snapshot_mac "${SRC_REF:?}" "$MWORK" \
    --exclude 'src/third_party/llvm-build/Release+Asserts' \
    --exclude 'src/third_party/llvm-libclang' \
    --exclude 'src/third_party/rust-toolchain' \
    --exclude 'src/third_party/swift-toolchain/linux-amd64' \
    --exclude 'src/third_party/node/linux/node-linux-x64' \
    --exclude 'src/third_party/cpython3/host' \
    --exclude 'src/third_party/ninja' \
    --exclude 'src/build/linux/debian_*sysroot*'
  pull_pinned "${CODEGEN_REF:?}" "$STATE/codegen"
  "$SCRIPTS/bootstrap_macos_host_tools.sh" --work-dir "$MWORK"
  "$SCRIPTS/apply_patches.sh" --src-dir "$MWORK/src"
  install_wrapper "$MWORK/src"
  write_args mac "$MOUT"
  # Linux codegen's tree minus Linux host toolchains and Linux ninja state,
  # extracted before gn gen. The Rust sysroot keeps its iOS target libraries
  # (Apple edges' declared inputs) and drops the Linux host ones. GNU tar
  # stores Chromium's hard-linked copies as links (e.g. icudtl.dat ->
  # clang_x64/icudtl.dat); links into the excluded host trees cannot resolve
  # here and are skipped. The input check below still fails if
  # an Apple edge needed one of them.
  local err="$STATE/codegen_tar.err"
  if ! zstd -dc "$STATE/codegen/codegen_gen.tar.zst" | tar -C "$MOUT" \
      --exclude 'clang_x64*' --exclude 'local_rustc_sysroot/lib/rustlib/x86_64-unknown-linux-gnu' \
      --exclude '.ninja_log' --exclude '.ninja_deps' --exclude '*.ninja' -xf - 2> "$err"; then
    if grep -vE "Hard-link target 'clang_x64|Error exit delayed" "$err"; then
      fail "Unexpected errors while extracting the codegen tree"
    fi
  fi
  log "Skipped $(grep -c 'Hard-link target' "$err" || true) hard links into excluded host trees"
  rm -rf "$STATE/codegen"
  provision_pgo_profile "$MWORK/src"
  export PATH="$MWORK/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0
  generate_graph "$MWORK/src" "$MWORK/src/buildtools/mac/gn"
  # Plan on the full graph, then reduce it to the Apple edges (which also
  # verifies every generated input they read came from codegen).
  "$SCRIPTS/plan_shards.py" --ninja "$MWORK/src/third_party/ninja/ninja" --out-dir "$MOUT" \
    --mode apple-prebuild > "$STATE/apple_targets.txt"
  log "Planned $(wc -l < "$STATE/apple_targets.txt") Apple targets"
  "$SCRIPTS/rewrite_ninja_graph.py" --out-dir "$MOUT" --mode apple-only
  "$SCRIPTS/check_inputs.py" --ninja "$MWORK/src/third_party/ninja/ninja" --out-dir "$MOUT" \
    --targets-file "$STATE/apple_targets.txt"
}

apple_build() {
  export PATH="$MWORK/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0
  export APPLE_TOOL_MODE=record APPLE_TOOL_CACHE_DIR="$RUNNER_TEMP/apple_tool_cache"
  mkdir -p "$APPLE_TOOL_CACHE_DIR"
  [ -s "$STATE/apple_targets.txt" ] || fail "No Apple targets planned"
  "$SCRIPTS/run_with_budget.py" --deadline-epoch "$(build_deadline)" --log "$STATE/ninja.log" -- \
    bash -c 'tr "\n" "\0" < "$0" | xargs -0 "$1" -C "$2" -k 0' \
    "$STATE/apple_targets.txt" "$MWORK/src/third_party/ninja/ninja" "$MOUT"
}

apple_persist() {
  mkdir -p "$STATE/apple_out"
  tar -C "$RUNNER_TEMP" -cf - apple_tool_cache | zstd -T0 -5 -o "$STATE/apple_out/apple_tool_cache.tar.zst"
  _prune_work_if_low_disk "$MWORK"
  oci push "${APPLE_REF:?}" "$STATE/apple_out" apple_tool_cache.tar.zst --repo "$GITHUB_REPOSITORY" --once
}

