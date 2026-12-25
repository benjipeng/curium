"""Unit tests for scripts/stages/link.sh per-shard key import and fail-closed guards."""

from __future__ import annotations

import json
import os
import pathlib
import stat
import struct
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
LINK_SH = REPO_ROOT / "scripts/stages/link.sh"
CODEGEN_SH = REPO_ROOT / "scripts/stages/codegen.sh"
COMPILE_SH = REPO_ROOT / "scripts/stages/compile.sh"
APPLE_SH = REPO_ROOT / "scripts/stages/apple.sh"
SHARD_ARTIFACT_PY = REPO_ROOT / "scripts/shard_artifact.py"


def build_shard_artifact(
    out_dir: pathlib.Path,
    targets: list[str],
    dest: pathlib.Path,
    key: str,
    shard: int,
    shard_count: int,
) -> None:
    targets_file = dest.parent / f"targets-{shard}.txt"
    targets_file.write_text("\n".join(targets) + "\n", encoding="utf-8")
    identity = json.dumps({"key": f"compile-{key}", "shard": shard, "shards": shard_count}, separators=(",", ":"))
    subprocess.run(
        [
            "python3",
            str(SHARD_ARTIFACT_PY),
            "pack",
            "--out-dir",
            str(out_dir),
            "--targets",
            str(targets_file),
            "--dest",
            str(dest),
            "--identity",
            identity,
        ],
        check=True,
        capture_output=True,
        text=True,
    )


class LinkShTests(unittest.TestCase):
    def _run_link_prepare(
        self,
        tmp: pathlib.Path,
        *,
        shard_count: int = 3,
        extra_env: dict[str, str],
        verify_rc: int = 0,
        artifacts: dict[str, pathlib.Path],
    ) -> subprocess.CompletedProcess:
        scripts_dir = tmp / "scripts"
        scripts_dir.mkdir(parents=True, exist_ok=True)
        # Symlink real shard_artifact.py so manifest + sha256 verification is exercised for real!
        (scripts_dir / "shard_artifact.py").symlink_to(SHARD_ARTIFACT_PY)

        verify_log = tmp / "verify_calls.log"
        pulls_log = tmp / "pulls.log"

        fake_graph_index = scripts_dir / "graph_index.py"
        fake_graph_index.write_text(
            f"""#!/usr/bin/env python3
import sys
with open({json.dumps(str(verify_log))}, "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\\n")
sys.exit({verify_rc})
""",
            encoding="utf-8",
        )
        fake_graph_index.chmod(fake_graph_index.stat().st_mode | stat.S_IXUSR)

        fake_rewrite = scripts_dir / "rewrite_ninja_graph.py"
        fake_rewrite.write_text("#!/usr/bin/env python3\nimport sys; sys.exit(0)\n", encoding="utf-8")
        fake_rewrite.chmod(fake_rewrite.stat().st_mode | stat.S_IXUSR)

        fake_reclaim = scripts_dir / "reclaim_disk_linux.sh"
        fake_reclaim.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        fake_reclaim.chmod(fake_reclaim.stat().st_mode | stat.S_IXUSR)

        lout = tmp / "lout"
        lout.mkdir(parents=True, exist_ok=True)
        state = tmp / "state"
        state.mkdir(parents=True, exist_ok=True)

        # Build bash harness sourcing real link.sh with stubbed stage.sh helpers.
        art_map_lines = [f"  {json.dumps(ref)}) src={json.dumps(str(p))} ;;" for ref, p in artifacts.items()]
        harness = f"""#!/usr/bin/env bash
set -euo pipefail
SCRIPTS={json.dumps(str(scripts_dir))}
LOUT={json.dumps(str(lout))}
NINJA="/bin/true"
STATE={json.dumps(str(state))}
SHARD_COUNT={shard_count}

fail() {{ echo "::error::$*"; exit 1; }}
prepare_linux() {{ :; }}
shard_identity() {{ printf '{{"key":"%s","shard":%s,"shards":%s}}' "${{COMPILE_PREFIX##*:}}" "$1" "$SHARD_COUNT"; }}
plan_shard() {{
  mkdir -p "$STATE/plan"
  : > "$STATE/plan/all.txt"
  local i
  for (( i = 0; i < SHARD_COUNT; i++ )); do
    echo "obj/s${{i}}.o" > "$STATE/plan/shard-$i.txt"
    echo "obj/s${{i}}.o" >> "$STATE/plan/all.txt"
  done
}}
pull_pinned() {{
  local ref="$1" dest="$2" src=""
  echo "$ref" >> {json.dumps(str(pulls_log))}
  case "$ref" in
{chr(10).join(art_map_lines)}
    *) fail "Unexpected pull_pinned ref: $ref" ;;
  esac
  mkdir -p "$dest"
  cp -R "$src/." "$dest/"
}}
dry_run_summary() {{ echo "  1  LINK target"; }}
restored_work() {{ :; }}
explain_dirty() {{ :; }}
inject() {{ :; }}

source {json.dumps(str(LINK_SH))}
link_prepare
"""
        env = os.environ.copy()
        env.update(extra_env)
        return subprocess.run(
            ["bash", "-c", harness],
            capture_output=True,
            text=True,
            env=env,
        )

    def _prepare_mixed_artifacts(self, tmp: pathlib.Path, keys: list[str], stage_cache: str) -> dict[str, pathlib.Path]:
        build_out = tmp / "pack_src"
        (build_out / "obj").mkdir(parents=True, exist_ok=True)
        artifacts: dict[str, pathlib.Path] = {}
        for i, k in enumerate(keys):
            (build_out / f"obj/s{i}.o").write_bytes(f"object-{i}-{k}".encode())
            dest = tmp / f"art_{i}"
            build_shard_artifact(build_out, [f"obj/s{i}.o"], dest, k, i, len(keys))
            artifacts[f"{stage_cache}:compile-{k}-{i}"] = dest
        return artifacts

    def test_incremental_mixed_shard_keys_and_verify(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            cache = "ghcr.io/owner/repo/stage-cache"
            k_a = "a" * 20
            k_b = "b" * 20
            keys = [k_a, k_b, k_a]
            artifacts = self._prepare_mixed_artifacts(tmp, keys, cache)

            res = self._run_link_prepare(
                tmp,
                shard_count=3,
                artifacts=artifacts,
                extra_env={
                    "INCREMENTAL_MODE": "true",
                    "STAGE_CACHE": cache,
                    "SHARD_KEYS_JSON": json.dumps(keys, separators=(",", ":")),
                    "EXPECTED_GRAPH_SHA": "1" * 64,
                    "EXPECTED_CODEGEN_SHA": "2" * 64,
                    "EXPECTED_OBJECTS_SHA": "3" * 64,
                },
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            pulls = (tmp / "pulls.log").read_text().splitlines()
            self.assertEqual(
                pulls,
                [
                    f"{cache}:compile-{k_a}-0",
                    f"{cache}:compile-{k_b}-1",
                    f"{cache}:compile-{k_a}-2",
                ],
            )
            verify_calls = (tmp / "verify_calls.log").read_text()
            self.assertIn("verify", verify_calls)
            self.assertIn("--expected-graph-sha " + "1" * 64, verify_calls)

    def test_incremental_missing_required_env_fails_closed(self):
        cache = "ghcr.io/owner/repo/stage-cache"
        base_env = {
            "INCREMENTAL_MODE": "true",
            "STAGE_CACHE": cache,
            "SHARD_KEYS_JSON": json.dumps(["a" * 20] * 3),
            "EXPECTED_GRAPH_SHA": "1" * 64,
            "EXPECTED_CODEGEN_SHA": "2" * 64,
            "EXPECTED_OBJECTS_SHA": "3" * 64,
            "COMPILE_PREFIX": f"{cache}:compile-{'a' * 20}",
        }
        for omit in ("SHARD_KEYS_JSON", "STAGE_CACHE", "EXPECTED_GRAPH_SHA", "EXPECTED_CODEGEN_SHA", "EXPECTED_OBJECTS_SHA"):
            with self.subTest(omit=omit), tempfile.TemporaryDirectory() as td:
                tmp = pathlib.Path(td)
                env = dict(base_env)
                env[omit] = ""
                res = self._run_link_prepare(tmp, shard_count=3, artifacts={}, extra_env=env)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(omit, res.stdout + res.stderr)

    def test_graph_verify_failure_aborts_before_pulling_shards(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            cache = "ghcr.io/owner/repo/stage-cache"
            keys = ["a" * 20] * 3
            artifacts = self._prepare_mixed_artifacts(tmp, keys, cache)
            res = self._run_link_prepare(
                tmp,
                shard_count=3,
                artifacts=artifacts,
                verify_rc=1,
                extra_env={
                    "INCREMENTAL_MODE": "true",
                    "STAGE_CACHE": cache,
                    "SHARD_KEYS_JSON": json.dumps(keys),
                    "EXPECTED_GRAPH_SHA": "1" * 64,
                    "EXPECTED_CODEGEN_SHA": "2" * 64,
                    "EXPECTED_OBJECTS_SHA": "3" * 64,
                },
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse((tmp / "pulls.log").exists())

    def test_malformed_shard_keys_json_fails_closed(self):
        cache = "ghcr.io/owner/repo/stage-cache"
        for bad in (
            "not-json",
            json.dumps(["a" * 20, "b" * 20]),  # wrong length
            json.dumps(["a" * 20, "Z" * 20, "a" * 20]),  # non-hex
            json.dumps(["a" * 20, "a" * 19, "a" * 20]),  # short hex
        ):
            with self.subTest(bad=bad), tempfile.TemporaryDirectory() as td:
                tmp = pathlib.Path(td)
                res = self._run_link_prepare(
                    tmp,
                    shard_count=3,
                    artifacts={},
                    extra_env={
                        "INCREMENTAL_MODE": "false",
                        "STAGE_CACHE": cache,
                        "SHARD_KEYS_JSON": bad,
                    },
                )
                self.assertNotEqual(res.returncode, 0)

    def test_legacy_compile_prefix_fallback_when_standard_mode(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            cache = "ghcr.io/owner/repo/stage-cache"
            k_a = "c" * 20
            artifacts = self._prepare_mixed_artifacts(tmp, [k_a] * 3, cache)
            res = self._run_link_prepare(
                tmp,
                shard_count=3,
                artifacts=artifacts,
                extra_env={
                    "INCREMENTAL_MODE": "false",
                    "COMPILE_PREFIX": f"{cache}:compile-{k_a}",
                    "SHARD_KEYS_JSON": "",
                    "STAGE_CACHE": "",
                    "EXPECTED_GRAPH_SHA": "",
                },
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            pulls = (tmp / "pulls.log").read_text().splitlines()
            self.assertEqual(pulls, [f"{cache}:compile-{k_a}-{i}" for i in range(3)])


def _write_exec(path: pathlib.Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_fake_df(bin_dir: pathlib.Path, avail_by_path: dict[str, int], default_gb: int) -> None:
    cases = "\n".join(
        f'  "{p}") kb=$(( {gb} * 1048576 )) ;;' for p, gb in avail_by_path.items()
    )
    _write_exec(
        bin_dir / "df",
        f"""#!/usr/bin/env bash
target="${{@: -1}}"
kb=$(( {default_gb} * 1048576 ))
case "$target" in
{cases}
esac
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/root 104857600 1000 $kb 10% $target"
""",
    )


def _make_v5_pak(resource_id: int) -> bytes:
    # Version 5 pak header (12 bytes) + 1 resource entry (6 bytes) + sentinel entry (6 bytes) = 24 bytes.
    return (
        struct.pack("<IBxxxHH", 5, 1, 1, 0)
        + struct.pack("<HI", resource_id, 24)
        + struct.pack("<HI", 0, 24)
    )


class StagePersistHeadroomAndApplePullTests(unittest.TestCase):
    def test_codegen_compile_link_apple_persist_headroom_guards(self):
        # Verify each stage's persist function keeps work dir when headroom >= 15 GiB
        # and removes it when headroom < 15 GiB.
        for free_gb, expect_exists in ((40, True), (10, False)):
            with self.subTest(free_gb=free_gb), tempfile.TemporaryDirectory() as td:
                tmp = pathlib.Path(td)
                bin_dir = tmp / "bin"
                bin_dir.mkdir()
                _make_fake_df(bin_dir, {}, default_gb=free_gb)
                _write_exec(bin_dir / "ccache", "#!/usr/bin/env bash\nexit 0\n")

                scripts_dir = tmp / "scripts"
                scripts_dir.mkdir()
                _write_exec(scripts_dir / "reclaim_disk_linux.sh", "#!/usr/bin/env bash\nexit 0\n")

                env = os.environ.copy()
                env["PATH"] = f"{bin_dir}:{env['PATH']}"
                env["TMPDIR"] = str(tmp)

                # 1) codegen_persist & codegen_persist_cache
                cg_work = tmp / "cg_work"
                cg_out = cg_work / "src/out/Release"
                (cg_out / "gen").mkdir(parents=True)
                (cg_out / "gen/ok.h").write_text("// ok\n", encoding="utf-8")
                (cg_out / ".ninja_deps").write_bytes(b"deps")
                (cg_out / ".ninja_log").write_text("# ninja log v5\n", encoding="utf-8")
                cg_state = tmp / "cg_state"
                cg_state.mkdir()
                (cg_state / "targets.txt").write_text("gen/ok.h\n", encoding="utf-8")

                res_cg = subprocess.run(
                    [
                        "bash",
                        "-euo",
                        "pipefail",
                        "-c",
                        f"""
LWORK={json.dumps(str(cg_work))}
LOUT={json.dumps(str(cg_out))}
STATE={json.dumps(str(cg_state))}
RUNNER_TEMP={json.dumps(str(tmp))}
CODEGEN_REF="ghcr.io/o/r/stage-cache:codegen-abc"
CCACHE_REPO="ghcr.io/o/r/ccache"
CHROMIUM_REV="deadbeef"
GITHUB_REPOSITORY="o/r"
oci() {{ :; }}
push_bucket() {{ :; }}
source {json.dumps(str(CODEGEN_SH))}
codegen_persist
codegen_persist_cache
""",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res_cg.returncode, 0, res_cg.stdout + res_cg.stderr)
                self.assertEqual(cg_work.exists(), expect_exists)

                # 2) compile_persist_cache
                cp_work = tmp / "cp_work"
                cp_work.mkdir()
                cp_state = tmp / "cp_state"
                cp_state.mkdir()
                (cp_state / "ccache_seeded").write_text("", encoding="utf-8")
                res_cp = subprocess.run(
                    [
                        "bash",
                        "-euo",
                        "pipefail",
                        "-c",
                        f"""
LWORK={json.dumps(str(cp_work))}
STATE={json.dumps(str(cp_state))}
RUNNER_TEMP={json.dumps(str(tmp))}
CCACHE_REPO="ghcr.io/o/r/ccache"
CHROMIUM_REV="deadbeef"
SHARD_INDEX=0
ccache_env() {{ :; }}
push_bucket() {{ :; }}
source {json.dumps(str(COMPILE_SH))}
compile_persist_cache
""",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res_cp.returncode, 0, res_cp.stdout + res_cp.stderr)
                self.assertEqual(cp_work.exists(), expect_exists)

                # 3) link_persist
                lk_work = tmp / "lk_work"
                lk_out = lk_work / "src/out/Release"
                app_dir = lk_out / "Chromium.app"
                (app_dir / "en.lproj").mkdir(parents=True)
                (app_dir / "resources.pak").write_bytes(_make_v5_pak(47053))
                (app_dir / "en.lproj/locale.pak").write_bytes(_make_v5_pak(1))
                lk_state = tmp / "lk_state"
                lk_state.mkdir()
                res_lk = subprocess.run(
                    [
                        "bash",
                        "-euo",
                        "pipefail",
                        "-c",
                        f"""
SCRIPTS={json.dumps(str(scripts_dir))}
LWORK={json.dumps(str(lk_work))}
LOUT={json.dumps(str(lk_out))}
STATE={json.dumps(str(lk_state))}
RUNNER_TEMP={json.dumps(str(tmp))}
LINK_REF="ghcr.io/o/r/stage-cache:link-abc"
GITHUB_REPOSITORY="o/r"
oci() {{ :; }}
source {json.dumps(str(LINK_SH))}
link_persist
""",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res_lk.returncode, 0, res_lk.stdout + res_lk.stderr)
                self.assertEqual(lk_work.exists(), expect_exists)
                self.assertEqual((lk_state / "app").exists(), expect_exists)

                # 4) apple_persist
                ap_work = tmp / "ap_work"
                ap_work.mkdir()
                ap_runner = tmp / "ap_runner"
                (ap_runner / "apple_tool_cache").mkdir(parents=True)
                (ap_runner / "apple_tool_cache/entry.txt").write_text("cached", encoding="utf-8")
                ap_state = tmp / "ap_state"
                ap_state.mkdir()
                res_ap = subprocess.run(
                    [
                        "bash",
                        "-euo",
                        "pipefail",
                        "-c",
                        f"""
MWORK={json.dumps(str(ap_work))}
STATE={json.dumps(str(ap_state))}
RUNNER_TEMP={json.dumps(str(ap_runner))}
APPLE_REF="ghcr.io/o/r/stage-cache:apple-abc"
GITHUB_REPOSITORY="o/r"
oci() {{ :; }}
source {json.dumps(str(APPLE_SH))}
apple_persist
""",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res_ap.returncode, 0, res_ap.stdout + res_ap.stderr)
                self.assertEqual(ap_work.exists(), expect_exists)

    def test_apple_pull_source_snapshot_excludes_linux_only_dirs(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            src_root = tmp / "snapshot_src"
            for rel in (
                "src/DEPS",
                "src/third_party/llvm-build/BUILD.gn",
                "src/third_party/llvm-build/Release+Asserts/bin/clang",
                "src/third_party/llvm-libclang/lib/libclang.so",
                "src/third_party/rust-toolchain/bin/rustc",
                "src/third_party/swift-toolchain/linux-amd64/usr/bin/swiftc",
                "src/third_party/node/linux/node-linux-x64/bin/node",
                "src/third_party/node/linux/node-linux-x64.tar.gz.sha1",
                "src/third_party/cpython3/host/bin/python3",
                "src/third_party/ninja/ninja",
                "src/build/linux/debian_bullseye_amd64-sysroot/usr/include/stdio.h",
                "src/build/linux/sysroot_scripts/install-sysroot.py",
                "depot_tools/gclient_eval.py",
            ):
                p = src_root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(f"content:{rel}\n", encoding="utf-8")

            parts_dir = tmp / "parts"
            parts_dir.mkdir()
            subprocess.run(
                f'tar -C "{src_root}" -cf - src depot_tools | zstd -q -T0 -3 | split -b 1k -a 3 - "{parts_dir}/part_"',
                shell=True,
                check=True,
            )

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            _write_exec(
                bin_dir / "oras",
                f"""#!/usr/bin/env bash
set -euo pipefail
# Mock: oras pull <ref> -o <stage>
stage=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) stage="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cp "{parts_dir}"/part_* "$stage/"
""",
            )

            dest = tmp / "mwork"
            env = os.environ.copy()
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            res = subprocess.run(
                [
                    "bash",
                    "-euo",
                    "pipefail",
                    "-c",
                    f"""
oci() {{ :; }}
fail() {{ echo "::error::$*"; exit 1; }}
source {json.dumps(str(APPLE_SH))}
_pull_source_snapshot_mac "ghcr.io/Owner/Repo/chromium-ios-src@sha256:abc" {json.dumps(str(dest))} \\
  --exclude 'src/third_party/llvm-build/Release+Asserts' \\
  --exclude 'src/third_party/llvm-libclang' \\
  --exclude 'src/third_party/rust-toolchain' \\
  --exclude 'src/third_party/swift-toolchain/linux-amd64' \\
  --exclude 'src/third_party/node/linux/node-linux-x64' \\
  --exclude 'src/third_party/cpython3/host' \\
  --exclude 'src/third_party/ninja' \\
  --exclude 'src/build/linux/debian_*sysroot*'
""",
                ],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            extracted = sorted(p.relative_to(dest).as_posix() for p in dest.rglob("*") if p.is_file())
            self.assertEqual(
                extracted,
                [
                    "depot_tools/gclient_eval.py",
                    "src/DEPS",
                    "src/build/linux/sysroot_scripts/install-sysroot.py",
                    "src/third_party/llvm-build/BUILD.gn",
                    "src/third_party/node/linux/node-linux-x64.tar.gz.sha1",
                ],
            )


if __name__ == "__main__":
    unittest.main()
