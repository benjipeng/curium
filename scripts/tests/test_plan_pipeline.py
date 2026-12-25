"""Unit tests for scripts/plan_pipeline.py incremental planning, chaining, and invariants."""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch as mock_patch

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import plan_pipeline as pp  # noqa: E402

SRC_SHA = "sha256:" + "a" * 64
STUB_SHA = "sha256:" + "b" * 64
GRAPH_SHA = "1" * 64
CODEGEN_SHA = "2" * 64
OBJECTS_SHA = "3" * 64

SRC_1 = "ios/example/alpha.cc"
OBJ_1 = "obj/ios/example/alpha.o"
SRC_2 = "ios/example/beta.cc"
OBJ_2 = "obj/ios/example/beta.o"
SRC_APPLE = "ios/example/swift_user.mm"
OBJ_APPLE = "obj/ios/example/swift_user.o"
SRC_UNSAFE = "ios/example/host_shared.cc"
OBJ_UNSAFE = "obj/ios/example/host_shared.o"
SRC_HDR = "ios/example/alpha.h"


def make_patch(path: str, old_text: str, new_text: str) -> bytes:
    return (
        f"diff --git a/{path} b/{path}\n"
        f"index 1111111..2222222 100644\n"
        f"--- a/{path}\n"
        f"+++ b/{path}\n"
        f"@@ -1 +1 @@\n"
        f"-{old_text}\n"
        f"+{new_text}\n"
    ).encode()


def parse_github_output(path: pathlib.Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in path.read_text().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


class FakeRegistry:
    def __init__(self, repo: str = "owner/repo") -> None:
        self.repo = repo
        self.base = f"ghcr.io/{repo.lower()}"
        self.tags: dict[str, str] = {}
        self.indexes: dict[str, dict] = {}

    def put_tag(self, ref: str, digest_hex: str | None = None) -> str:
        sha = digest_hex or ("sha256:" + hashlib.sha256(ref.encode()).hexdigest())
        self.tags[ref] = sha
        return sha

    def put_index(self, index_ref: str, index_data: dict) -> str:
        sha = self.put_tag(index_ref)
        pinned = f"{index_ref.rsplit(':', 1)[0]}@{sha}"
        self.indexes[pinned] = index_data
        return sha

    def oci(self, action: str, ref: str) -> tuple[int, str]:
        if ref in self.tags:
            return (0, self.tags[ref] if action == "resolve" else "exists")
        return (1, "missing")

    def oci_pull(self, ref: str, dest: pathlib.Path) -> None:
        if ref not in self.indexes:
            raise AssertionError(f"Unexpected oci_pull for {ref}")
        dest.mkdir(parents=True, exist_ok=True)
        (dest / "graph_index.json").write_text(json.dumps(self.indexes[ref]), encoding="utf-8")


def build_synthetic_repo(root: pathlib.Path) -> str:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "ci@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "CI"], cwd=root, check=True)

    # Create every file expected by COMMON, STAGE_FILES, NON_OUTPUT, version.lock, ci/epochs.json.
    (root / "version.lock").write_text(
        "CHROMIUM_REV=aaaaebc70d8639eef7ec4775983a5e398e7a5ba7\n"
        "CHROMIUM_VERSION=160.0.8171.0\n"
        "XCODE_BUILD=27A9275\n"
        "BUNDLE_ID_PREFIX=com.example.curium\n",
        encoding="utf-8",
    )
    (root / "ci").mkdir(parents=True, exist_ok=True)
    (root / "ci/epochs.json").write_text(
        json.dumps({"codegen": 1, "apple": 1, "compile": 1, "link": 1, "package": 1}),
        encoding="utf-8",
    )
    (root / "args").mkdir(parents=True, exist_ok=True)
    (root / "args/device.gn").write_text('target_os = "ios"\n', encoding="utf-8")
    (root / "patches").mkdir(parents=True, exist_ok=True)
    (root / "patches/series").write_text("0001-core.patch\n", encoding="utf-8")
    (root / "patches/0001-core.patch").write_bytes(
        make_patch(SRC_1, "old1", "a1")
        + make_patch(SRC_2, "old2", "a2")
        + make_patch(SRC_APPLE, "old3", "a3")
        + make_patch(SRC_UNSAFE, "old4", "a4")
        + make_patch(SRC_HDR, "oldh", "ah")
    )

    all_files = (
        set(pp.COMMON)
        | {f for files in pp.STAGE_FILES.values() for f in files}
        | set(pp.NON_OUTPUT)
    )
    for rel in sorted(all_files):
        if rel in ("patches", "args", "ci/epochs.json"):
            continue
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if not p.exists():
            p.write_text(f"# stub {rel}\n", encoding="utf-8")

    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "A: baseline"], cwd=root, check=True)
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()


def commit_all(root: pathlib.Path, message: str) -> str:
    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", message], cwd=root, check=True)
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()


class RealRepoInvarianceTests(unittest.TestCase):
    def test_classification_and_key_invariance(self):
        pp.check_classification()
        self.assertEqual(pp.SHARD_COUNT, 16)

        lock = pp.read_lock()
        epochs = json.loads((pp.ROOT / "ci/epochs.json").read_text())
        self.assertEqual(epochs["compile"], 2)
        src = "sha256:" + "0" * 64
        stub = "sha256:" + "1" * 64

        # Unconditionally verify working-tree `digest()` vs `digest_at_commit("HEAD")`
        # parity across COMMON, patches, and all five stages on a clean git repo.
        with tempfile.TemporaryDirectory() as td:
            syn = pathlib.Path(td)
            build_synthetic_repo(syn)
            with mock_patch.object(pp, "ROOT", syn):
                syn_lock = pp.read_lock()
                syn_epochs = json.loads((syn / "ci/epochs.json").read_text())
                self.assertEqual(pp.digest(*pp.COMMON), pp.digest_at_commit("HEAD", *pp.COMMON))
                self.assertEqual(pp.digest("patches"), pp.digest_at_commit("HEAD", "patches"))

                def syn_wt(stage: str, *extra: str) -> str:
                    return pp.digest(f"={stage}", f"=epoch:{syn_epochs[stage]}", *extra, *pp.STAGE_FILES[stage])

                def syn_head(stage: str, *extra: str) -> str:
                    return pp.digest_at_commit("HEAD", f"={stage}", f"=epoch:{syn_epochs[stage]}", *extra, *pp.STAGE_FILES[stage])

                cg_w = syn_wt("codegen", f"=src:{src}", f"=stub:{stub}", f"=prefix:{syn_lock['BUNDLE_ID_PREFIX']}", *pp.COMMON)
                ap_w = syn_wt("apple", f"=codegen:{cg_w}", f"=xcode:{syn_lock['XCODE_BUILD']}")
                cp_w = syn_wt("compile", f"=codegen:{cg_w}", f"=apple:{ap_w}", f"=shards:{pp.SHARD_COUNT}")
                lk_w = syn_wt("link", f"=compile:{cp_w}")
                pk_w = syn_wt("package", f"=link:{lk_w}", "=app_groups:false", f"=xcode:{syn_lock['XCODE_BUILD']}", f"=prefix:{syn_lock['BUNDLE_ID_PREFIX']}")

                cg_h = syn_head("codegen", f"=src:{src}", f"=stub:{stub}", f"=prefix:{syn_lock['BUNDLE_ID_PREFIX']}", *pp.COMMON)
                ap_h = syn_head("apple", f"=codegen:{cg_h}", f"=xcode:{syn_lock['XCODE_BUILD']}")
                cp_h = syn_head("compile", f"=codegen:{cg_h}", f"=apple:{ap_h}", f"=shards:{pp.SHARD_COUNT}")
                lk_h = syn_head("link", f"=compile:{cp_h}")
                pk_h = syn_head("package", f"=link:{lk_h}", "=app_groups:false", f"=xcode:{syn_lock['XCODE_BUILD']}", f"=prefix:{syn_lock['BUNDLE_ID_PREFIX']}")
                self.assertEqual((cg_w, ap_w, cp_w, lk_w, pk_w), (cg_h, ap_h, cp_h, lk_h, pk_h))

        # On the real repo, verify working-tree vs HEAD parity for every unmodified keyed path
        # (and full 5-stage parity when the checkout is clean, e.g. in CI).
        keyed_paths = list(dict.fromkeys(list(pp.COMMON) + [f for files in pp.STAGE_FILES.values() for f in files]))
        dirty_out = subprocess.check_output(
            ["git", "status", "--porcelain", "--", *keyed_paths, "version.lock", "ci/epochs.json"],
            cwd=REPO_ROOT,
            text=True,
        )
        dirty_files = {line[3:].split(" -> ")[-1].strip() for line in dirty_out.splitlines() if line.strip()}
        for rel in keyed_paths:
            if not any(d == rel or d.startswith(rel + "/") for d in dirty_files):
                self.assertEqual(pp.digest(rel), pp.digest_at_commit("HEAD", rel), f"Parity mismatch for clean path {rel}")

        if not dirty_files:
            def stage_key_wt(stage: str, *extra: str) -> str:
                return pp.digest(f"={stage}", f"=epoch:{epochs[stage]}", *extra, *pp.STAGE_FILES[stage])

            def stage_key_head(stage: str, *extra: str) -> str:
                return pp.digest_at_commit("HEAD", f"={stage}", f"=epoch:{epochs[stage]}", *extra, *pp.STAGE_FILES[stage])

            k_codegen_wt = stage_key_wt("codegen", f"=src:{src}", f"=stub:{stub}", f"=prefix:{lock['BUNDLE_ID_PREFIX']}", *pp.COMMON)
            k_apple_wt = stage_key_wt("apple", f"=codegen:{k_codegen_wt}", f"=xcode:{lock['XCODE_BUILD']}")
            k_compile_wt = stage_key_wt("compile", f"=codegen:{k_codegen_wt}", f"=apple:{k_apple_wt}", f"=shards:{pp.SHARD_COUNT}")
            k_link_wt = stage_key_wt("link", f"=compile:{k_compile_wt}")
            k_package_wt = stage_key_wt(
                "package",
                f"=link:{k_link_wt}",
                "=app_groups:false",
                f"=xcode:{lock['XCODE_BUILD']}",
                f"=prefix:{lock['BUNDLE_ID_PREFIX']}",
            )

            k_codegen_h = stage_key_head("codegen", f"=src:{src}", f"=stub:{stub}", f"=prefix:{lock['BUNDLE_ID_PREFIX']}", *pp.COMMON)
            k_apple_h = stage_key_head("apple", f"=codegen:{k_codegen_h}", f"=xcode:{lock['XCODE_BUILD']}")
            k_compile_h = stage_key_head("compile", f"=codegen:{k_codegen_h}", f"=apple:{k_apple_h}", f"=shards:{pp.SHARD_COUNT}")
            k_link_h = stage_key_head("link", f"=compile:{k_compile_h}")
            k_package_h = stage_key_head(
                "package",
                f"=link:{k_link_h}",
                "=app_groups:false",
                f"=xcode:{lock['XCODE_BUILD']}",
                f"=prefix:{lock['BUNDLE_ID_PREFIX']}",
            )

            self.assertEqual(
                (k_codegen_wt, k_apple_wt, k_compile_wt, k_link_wt, k_package_wt),
                (k_codegen_h, k_apple_h, k_compile_h, k_link_h, k_package_h),
            )

        # Verify historical Build 44 digest algorithm stability when 8b5f6ef is reachable.
        has_b44 = subprocess.run(
            ["git", "cat-file", "-e", "8b5f6ef^{commit}"],
            cwd=REPO_ROOT,
            capture_output=True,
        ).returncode == 0
        if has_b44:
            lock_44 = pp.parse_lock_text(
                subprocess.check_output(["git", "show", "8b5f6ef:version.lock"], cwd=REPO_ROOT, text=True)
            )
            epochs_44 = json.loads(
                subprocess.check_output(["git", "show", "8b5f6ef:ci/epochs.json"], cwd=REPO_ROOT, text=True)
            )

            def stage_key_44(stage: str, *extra: str) -> str:
                return pp.digest_at_commit(
                    "8b5f6ef", f"={stage}", f"=epoch:{epochs_44[stage]}", *extra, *pp.STAGE_FILES[stage]
                )

            k_cg_44 = stage_key_44("codegen", f"=src:{src}", f"=stub:{stub}", f"=prefix:{lock_44['BUNDLE_ID_PREFIX']}", *pp.COMMON)
            k_ap_44 = stage_key_44("apple", f"=codegen:{k_cg_44}", f"=xcode:{lock_44['XCODE_BUILD']}")
            # Build 44 used 18 shards before Tier 2 switched SHARD_COUNT to 16.
            k_cp_44 = stage_key_44("compile", f"=codegen:{k_cg_44}", f"=apple:{k_ap_44}", "=shards:18")
            self.assertEqual(k_cg_44, "1f85817035c3d9c7bbbe")
            self.assertEqual(k_ap_44, "2bd7377749b6fa7d82e7")
            self.assertEqual(k_cp_44, "22eaeed27ee22740a8f1")

    def test_workflow_exports_all_plan_outputs_and_tier1_wiring(self):
        wf_text = (REPO_ROOT / ".github/workflows/build-kernel.yml").read_text(encoding="utf-8")
        referenced = set(re.findall(r"needs\.plan\.outputs\.([a-z0-9_]+)", wf_text))
        # Extract plan job outputs block.
        m = re.search(r"(?ms)^  plan:\n.*?^    outputs:\n(.*?)^    steps:", wf_text)
        self.assertIsNotNone(m)
        exported = set(re.findall(r"^      ([a-z0-9_]+):", m.group(1), re.M))
        self.assertTrue(referenced.issubset(exported), f"Missing plan outputs: {referenced - exported}")

        # Stage 2.5 (verify_apple_objects) is decoupled from compile.needs and safely gated in link.
        compile_m = re.search(r"(?ms)^  compile:\n.*?^    needs:\s*\[([^\]]+)\](.*?)^  link:", wf_text)
        self.assertIsNotNone(compile_m)
        self.assertNotIn("verify_apple_objects", compile_m.group(1))
        self.assertRegex(compile_m.group(2), r"(?m)^\s+max-parallel:\s*16\s*$")

        link_m = re.search(r"(?ms)^  link:\n.*?^    needs:\s*\[([^\]]+)\]\n\s+if:\s*(.+)", wf_text)
        self.assertIsNotNone(link_m)
        self.assertIn("verify_apple_objects", link_m.group(1))
        self.assertIn("needs.plan.outputs.run_verify_apple_objects != 'true'", link_m.group(2))

        # Package job sets RECLAIM_MAC_MIN_FREE_GB: "20" and ccache persist uses persist_ccache_bucket.sh.
        pkg_m = re.search(r"(?ms)^  package:\n(.*)\Z", wf_text)
        self.assertIsNotNone(pkg_m)
        self.assertIn('RECLAIM_MAC_MIN_FREE_GB: "20"', pkg_m.group(1))
        self.assertIn('./scripts/persist_ccache_bucket.sh --tag "${CHROMIUM_REV}-codegen"', wf_text)
        self.assertIn('./scripts/persist_ccache_bucket.sh --tag "${CHROMIUM_REV}-shard-${SHARD_INDEX}"', wf_text)

        sync_text = (REPO_ROOT / ".github/workflows/sync-source.yml").read_text(encoding="utf-8")
        self.assertIn("./scripts/reclaim_disk_linux.sh --force", sync_text)


class IncrementalPipelineTests(unittest.TestCase):
    def _run_plan(
        self,
        root: pathlib.Path,
        reg: FakeRegistry,
        *,
        env_extra: dict[str, str] | None = None,
        with_app_groups: str = "false",
    ) -> tuple[dict[str, str], str]:
        out_file = root / ".github_output"
        summary_file = root / ".github_summary"
        if out_file.exists():
            out_file.unlink()
        if summary_file.exists():
            summary_file.unlink()

        env = {
            "GITHUB_OUTPUT": str(out_file),
            "GITHUB_STEP_SUMMARY": str(summary_file),
            "ONLY_SHARDS": "",
            "VERIFY_ONLY": "false",
            "INCREMENTAL": "true",
            "BASELINE_COMMIT": "",
            "BACKFILL_INDEX_ONLY": "false",
        }
        if env_extra:
            env.update(env_extra)

        with (
            mock_patch.object(pp, "ROOT", root),
            mock_patch.object(pp, "oci", side_effect=reg.oci),
            mock_patch.object(pp, "oci_pull", side_effect=reg.oci_pull),
            mock_patch.dict(os.environ, env, clear=False),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            pp.plan(reg.repo, with_app_groups)
        return parse_github_output(out_file), summary_file.read_text(encoding="utf-8")

    def _seed_anchor_a(self, root: pathlib.Path, reg: FakeRegistry, *, with_index: bool = True, with_shards: bool = True):
        with mock_patch.object(pp, "ROOT", root):
            lock = pp.read_lock()
            refs = pp.Refs(reg.repo, lock)
            reg.put_tag(refs.src_tag, SRC_SHA)
            reg.put_tag(refs.stub_tag, STUB_SHA)
            out_a, _ = self._run_plan(root, reg, env_extra={"INCREMENTAL": "false"})
            cache = out_a["stage_cache"]
            k_codegen_a = out_a["k_codegen"]
            k_apple_a = out_a["apple_ref"].rsplit("apple-", 1)[1]
            k_compile_a = out_a["compile_prefix"].rsplit("compile-", 1)[1]

            reg.put_tag(f"{cache}:codegen-{k_codegen_a}")
            reg.put_tag(f"{cache}:apple-{k_apple_a}")
            if with_shards:
                for i in range(pp.SHARD_COUNT):
                    reg.put_tag(f"{cache}:compile-{k_compile_a}-{i}")
            if with_index:
                idx = {
                    "schema_version": 1,
                    "k_codegen": k_codegen_a,
                    "src_ref": refs.pinned(refs.src_tag, SRC_SHA),
                    "stub_ref": refs.pinned(refs.stub_tag, STUB_SHA),
                    "shard_count": pp.SHARD_COUNT,
                    "graph_pruned_sha256": GRAPH_SHA,
                    "codegen_targets_sha256": CODEGEN_SHA,
                    "all_objects_sha256": OBJECTS_SHA,
                    "has_ninja_validations": False,
                    "source_to_objects": {
                        SRC_1: [OBJ_1],
                        SRC_2: [OBJ_2],
                        SRC_APPLE: [OBJ_APPLE],
                        SRC_UNSAFE: [OBJ_UNSAFE],
                    },
                    "unsafe_sources": {
                        SRC_UNSAFE: ["included_by_source"],
                    },
                    "apple_object_sources": [SRC_APPLE],
                }
                reg.put_index(f"{cache}:index-{k_codegen_a}", idx)
            return cache, k_codegen_a, k_apple_a, k_compile_a

    def test_chaining_a_to_b_to_c_and_revert_d_link_hit(self):
        s1 = pp.shard_of_object(OBJ_1)
        s2 = pp.shard_of_object(OBJ_2)
        self.assertNotEqual(s1, s2, "Test fixture objects must hash to distinct shards")

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            commit_a = build_synthetic_repo(root)
            reg = FakeRegistry()
            cache, k_codegen_a, k_apple_a, k_compile_a = self._seed_anchor_a(root, reg)

            # Commit B: edit SRC_1 (Shard s1) inside 0001-core.patch.
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "B: edit alpha.cc")

            out_b, _ = self._run_plan(root, reg)
            self.assertEqual(out_b["incremental_mode"], "true")
            self.assertEqual(out_b["anchor_commit"], commit_a)
            self.assertEqual(out_b["run_codegen"], "false")
            self.assertEqual(out_b["run_apple"], "false")
            self.assertEqual(out_b["run_verify_apple_objects"], "false")
            self.assertEqual(out_b["run_compile"], "true")
            self.assertEqual(out_b["run_link"], "true")
            self.assertEqual(out_b["run_package"], "true")
            self.assertEqual(json.loads(out_b["shards_json"]), [s1])
            keys_b = json.loads(out_b["shard_keys_json"])
            self.assertEqual(len(keys_b), pp.SHARD_COUNT)
            for i in range(pp.SHARD_COUNT):
                if i == s1:
                    self.assertNotEqual(keys_b[i], k_compile_a)
                else:
                    self.assertEqual(keys_b[i], k_compile_a)
            matrix_b = json.loads(out_b["compile_matrix_json"])
            self.assertEqual(matrix_b, [{"shard": s1, "key": keys_b[s1]}])

            # Check GITHUB_OUTPUT size budget (< 2.5 KB).
            total_bytes = sum(len(k) + len(v) + 2 for k, v in out_b.items())
            self.assertLess(total_bytes, 2500)

            # Publish B's rebuilt shard s1 and link checkpoint.
            reg.put_tag(f"{cache}:compile-{keys_b[s1]}-{s1}")
            link_b_sha = reg.put_tag(out_b["link_ref"])

            # Commit C: edit SRC_2 (Shard s2) on top of B inside the SAME patch file!
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "c2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "C: edit beta.cc")

            out_c, _ = self._run_plan(root, reg)
            self.assertEqual(out_c["incremental_mode"], "true")
            self.assertEqual(out_c["anchor_commit"], commit_a)
            keys_c = json.loads(out_c["shard_keys_json"])
            # C reuses BOTH A's untouched shards AND B's rebuilt shard s1!
            self.assertEqual(keys_c[s1], keys_b[s1])
            self.assertNotEqual(keys_c[s2], k_compile_a)
            self.assertEqual(json.loads(out_c["shards_json"]), [s2])
            self.assertEqual(json.loads(out_c["compile_matrix_json"]), [{"shard": s2, "key": keys_c[s2]}])
            self.assertNotEqual(out_c["link_ref"], out_b["link_ref"])

            # Commit D: revert beta.cc back to B's exact content -> incremental k_link HIT!
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "D: revert beta.cc")

            out_d, _ = self._run_plan(root, reg, with_app_groups="true")
            self.assertEqual(out_d["incremental_mode"], "true")
            self.assertEqual(out_d["run_compile"], "false")
            self.assertEqual(out_d["run_link"], "false")
            self.assertEqual(out_d["run_package"], "true")
            self.assertEqual(out_d["link_ref"], f"{cache}@{link_b_sha}")
            self.assertNotEqual(out_d["k_package"], out_b["k_package"])  # with_app_groups changed

    def test_verify_apple_objects_strictly_verify_only_incremental_and_standard(self):
        s_apple = pp.shard_of_object(OBJ_APPLE)
        s1 = pp.shard_of_object(OBJ_1)

        # Case 1: Editing an apple_object_sources file with verify_only=false skips verify_apple_objects.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            self._seed_anchor_a(root, reg, with_shards=True)

            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "a1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "b3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "edit swift_user.mm")
            out, summary = self._run_plan(root, reg)
            self.assertEqual(out["incremental_mode"], "true")
            self.assertEqual(out["run_verify_apple_objects"], "false")
            self.assertEqual(json.loads(out["shards_json"]), [s_apple])
            self.assertIn("skip (verify_only only)", summary)

        # Case 2: Shardless anchor with verify_only=false also skips verify_apple_objects.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            self._seed_anchor_a(root, reg, with_shards=False)

            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "edit alpha.cc on shardless anchor")
            out, _ = self._run_plan(root, reg)
            self.assertEqual(out["incremental_mode"], "true")
            self.assertEqual(out["run_verify_apple_objects"], "false")
            self.assertEqual(len(json.loads(out["shards_json"])), pp.SHARD_COUNT)

        # Case 3: ONLY_SHARDS and VERIFY_ONLY in incremental mode.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            self._seed_anchor_a(root, reg, with_shards=True)

            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "b2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "edit alpha and beta")
            out_only, _ = self._run_plan(root, reg, env_extra={"ONLY_SHARDS": str(s1)})
            self.assertEqual(out_only["incremental_mode"], "true")
            self.assertEqual(json.loads(out_only["shards_json"]), [s1])
            self.assertEqual(out_only["run_compile"], "true")
            self.assertEqual(out_only["run_link"], "false")
            self.assertEqual(out_only["run_package"], "false")
            self.assertEqual(out_only["run_verify_apple_objects"], "false")

            out_vo, summary_vo = self._run_plan(root, reg, env_extra={"VERIFY_ONLY": "true"})
            self.assertEqual(out_vo["incremental_mode"], "true")
            self.assertEqual(out_vo["run_verify_apple_objects"], "true")
            self.assertEqual(out_vo["run_compile"], "false")
            self.assertEqual(out_vo["run_link"], "false")
            self.assertEqual(out_vo["run_package"], "false")
            self.assertEqual(out_vo["expected_graph_sha"], GRAPH_SHA)
            self.assertIn("run (verify_only)", summary_vo)

        # Case 4: Standard full plan skips verify_apple_objects unless verify_only=true.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            with mock_patch.object(pp, "ROOT", root):
                refs = pp.Refs(reg.repo, pp.read_lock())
            reg.put_tag(refs.src_tag, SRC_SHA)
            reg.put_tag(refs.stub_tag, STUB_SHA)

            out_std, summary_std = self._run_plan(root, reg, env_extra={"INCREMENTAL": "false"})
            self.assertEqual(out_std["incremental_mode"], "false")
            self.assertEqual(out_std["run_verify_apple_objects"], "false")
            self.assertEqual(out_std["run_compile"], "true")
            self.assertIn("skip (verify_only only)", summary_std)

            out_std_vo, summary_std_vo = self._run_plan(
                root, reg, env_extra={"INCREMENTAL": "false", "VERIFY_ONLY": "true"}
            )
            self.assertEqual(out_std_vo["incremental_mode"], "false")
            self.assertEqual(out_std_vo["run_verify_apple_objects"], "true")
            self.assertEqual(out_std_vo["run_compile"], "false")
            self.assertEqual(out_std_vo["run_link"], "false")
            self.assertEqual(out_std_vo["run_package"], "false")
            self.assertIn("run (verify_only)", summary_std_vo)

    def test_backfill_index_only_and_auto_backfill_direct_probes(self):
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            cache, k_codegen_a, k_apple_a, _ = self._seed_anchor_a(root, reg, with_index=False, with_shards=True)

            # Standard run on HEAD with live codegen+apple and missing index triggers automatic backfill!
            out_std, _ = self._run_plan(root, reg)
            self.assertEqual(out_std["incremental_mode"], "false")
            self.assertEqual(out_std["run_codegen"], "false")
            self.assertEqual(out_std["run_apple"], "false")
            self.assertEqual(out_std["run_compile"], "false")
            self.assertEqual(out_std["run_index_backfill"], "true")

            # backfill_index_only=true runs ONLY backfill (skips link & package).
            out_bf, _ = self._run_plan(root, reg, env_extra={"BACKFILL_INDEX_ONLY": "true"})
            self.assertEqual(out_bf["run_index_backfill"], "true")
            self.assertEqual(out_bf["run_link"], "false")
            self.assertEqual(out_bf["run_package"], "false")
            self.assertEqual(out_bf["run_verify_apple_objects"], "false")

            # Mutual exclusion with ONLY_SHARDS / VERIFY_ONLY fails fast.
            for bad_env in (
                {"BACKFILL_INDEX_ONLY": "true", "ONLY_SHARDS": "0"},
                {"BACKFILL_INDEX_ONLY": "true", "VERIFY_ONLY": "true"},
            ):
                with self.assertRaises(SystemExit):
                    self._run_plan(root, reg, env_extra=bad_env)

            # If has_link is true but codegen checkpoint was deleted, auto-backfill MUST NOT run!
            reg.put_tag(out_std["link_ref"])
            del reg.tags[f"{cache}:codegen-{k_codegen_a}"]
            out_no_cg, _ = self._run_plan(root, reg)
            self.assertEqual(out_no_cg["run_index_backfill"], "false")
            with self.assertRaises(SystemExit):
                self._run_plan(root, reg, env_extra={"BACKFILL_INDEX_ONLY": "true"})

    def test_fail_closed_cases_and_backfill_hint(self):
        # 1) Missing index on anchor fails closed with backfill hint.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            build_synthetic_repo(root)
            reg = FakeRegistry()
            self._seed_anchor_a(root, reg, with_index=False, with_shards=True)
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            commit_all(root, "edit alpha without anchor index")
            out, summary = self._run_plan(root, reg)
            self.assertEqual(out["incremental_mode"], "false")
            self.assertIn("backfill_index_only=true", summary)

        # 2) Header edit, unsafe source, incremental=false, and non-patch change all fail closed.
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            commit_a = build_synthetic_repo(root)
            reg = FakeRegistry()
            self._seed_anchor_a(root, reg, with_index=True, with_shards=True)

            # Header edit (committed on top of A) -> fail closed with clear reason
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "a1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "bh")
            )
            commit_all(root, "edit header")
            out_h, summary_h = self._run_plan(root, reg)
            self.assertEqual(out_h["incremental_mode"], "false")
            self.assertIn("implementation-only", summary_h)

            # Unsafe source (using explicit BASELINE_COMMIT=A) -> fail closed with unsafe reason
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "a1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "b4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            out_u, summary_u = self._run_plan(root, reg, env_extra={"BASELINE_COMMIT": commit_a})
            self.assertEqual(out_u["incremental_mode"], "false")
            self.assertIn("marked unsafe", summary_u)

            # Valid edit + INCREMENTAL=false escape hatch -> standard plan
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "b1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            out_off, _ = self._run_plan(root, reg, env_extra={"INCREMENTAL": "false"})
            self.assertEqual(out_off["incremental_mode"], "false")

            # Non-patch COMMON change (args/device.gn) -> fail closed
            (root / "args/device.gn").write_text('target_os = "ios"\nis_debug = true\n', encoding="utf-8")
            out_gn, summary_gn = self._run_plan(root, reg, env_extra={"BASELINE_COMMIT": commit_a})
            self.assertEqual(out_gn["incremental_mode"], "false")
            self.assertIn("Non-patch input changed", summary_gn)

    def test_baseline_ref_injection_rejected(self):
        for bad in ("--upload-pack=evil", "-n", "/abs/ref", "a..b", "foo/", "a b", "ref;rm"):
            with self.subTest(bad=bad):
                with self.assertRaises(SystemExit):
                    pp.validate_baseline_ref(bad)
        self.assertEqual(pp.validate_baseline_ref("feat/build-44-engine-wave"), "feat/build-44-engine-wave")
        self.assertEqual(pp.validate_baseline_ref("4776553"), "4776553")


class FakeLocalOrasClient:
    def __init__(self, reg: FakeRegistry) -> None:
        self.reg = reg
        self.available = True
        self.pull_count = 0

    def resolve(self, ref: str) -> tuple[int, str, str]:
        rc, out = self.reg.oci("resolve", ref)
        if rc == 0:
            return 0, out, ""
        return 1, "", "not found"

    def pull_graph_index(self, pinned_ref: str) -> dict:
        self.pull_count += 1
        return self.reg.indexes[pinned_ref]


class CheckIncrementalTests(unittest.TestCase):
    def _setup_repo_and_anchor(self, root: pathlib.Path, reg: FakeRegistry):
        commit_a = build_synthetic_repo(root)
        with mock_patch.object(pp, "ROOT", root):
            lock = pp.read_lock()
            epochs = json.loads((root / "ci/epochs.json").read_text())
            refs = pp.Refs(reg.repo, lock)
            reg.put_tag(refs.src_tag, SRC_SHA)
            reg.put_tag(refs.stub_tag, STUB_SHA)
            k_codegen_a = pp.digest(
                "=codegen",
                f"=epoch:{epochs['codegen']}",
                f"=src:{SRC_SHA}",
                f"=stub:{STUB_SHA}",
                f"=prefix:{lock['BUNDLE_ID_PREFIX']}",
                *pp.COMMON,
                *pp.STAGE_FILES["codegen"],
            )
            k_apple_a = pp.digest(
                "=apple",
                f"=epoch:{epochs['apple']}",
                f"=codegen:{k_codegen_a}",
                f"=xcode:{lock['XCODE_BUILD']}",
                *pp.STAGE_FILES["apple"],
            )
            cache = f"{refs.base}/stage-cache"
            reg.put_tag(f"{cache}:codegen-{k_codegen_a}")
            reg.put_tag(f"{cache}:apple-{k_apple_a}")
            idx = {
                "schema_version": 1,
                "k_codegen": k_codegen_a,
                "src_ref": refs.pinned(refs.src_tag, SRC_SHA),
                "stub_ref": refs.pinned(refs.stub_tag, STUB_SHA),
                "shard_count": pp.SHARD_COUNT,
                "graph_pruned_sha256": GRAPH_SHA,
                "codegen_targets_sha256": CODEGEN_SHA,
                "all_objects_sha256": OBJECTS_SHA,
                "has_ninja_validations": False,
                "source_to_objects": {
                    SRC_1: [OBJ_1],
                    SRC_2: [OBJ_2],
                    SRC_APPLE: [OBJ_APPLE],
                    SRC_UNSAFE: [OBJ_UNSAFE],
                },
                "unsafe_sources": {
                    SRC_UNSAFE: ["included_by_source"],
                },
                "apple_object_sources": [SRC_APPLE],
            }
            reg.put_index(f"{cache}:index-{k_codegen_a}", idx)
        return commit_a, k_codegen_a, idx

    def test_online_caches_index_and_offline_reuses_cache_and_static_fallback(self):
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td) / "repo"
            root.mkdir()
            cache_dir = pathlib.Path(td) / "cache"
            empty_cache = pathlib.Path(td) / "empty_cache"
            reg = FakeRegistry()
            commit_a, k_codegen_a, _ = self._setup_repo_and_anchor(root, reg)

            # Uncommitted pure-impl edit in working tree (on top of anchor HEAD).
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "edit1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "edit_apple")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "ah")
            )

            client = FakeLocalOrasClient(reg)
            with mock_patch.object(pp, "ROOT", root):
                # 1) Online run pulls index once and writes cache file keyed by k_codegen.
                r1 = pp.check_incremental(
                    repo=reg.repo, cache_dir=cache_dir, offline=False, oras_client=client
                )
                self.assertEqual(r1["verdict"], "INCREMENTAL")
                self.assertTrue(r1["index_verified"])
                self.assertEqual(r1["index_source"], "ghcr")
                self.assertEqual(r1["anchor_commit"], commit_a)
                self.assertEqual(r1["k_codegen"], k_codegen_a)
                self.assertEqual(r1["apple_object_hits"], [SRC_APPLE])
                self.assertEqual(
                    r1["affected_shards"],
                    sorted({pp.shard_of_object(OBJ_1), pp.shard_of_object(OBJ_APPLE)}),
                )
                self.assertEqual(client.pull_count, 1)
                self.assertTrue((cache_dir / f"index-{k_codegen_a}.json").is_file())

                # 2) Second online run hits local cache without pulling again.
                r2 = pp.check_incremental(
                    repo=reg.repo, cache_dir=cache_dir, offline=False, oras_client=client
                )
                self.assertEqual(r2["verdict"], "INCREMENTAL")
                self.assertEqual(r2["index_source"], "cache")
                self.assertEqual(client.pull_count, 1)

                # 3) Offline run matches cached index cryptographically by k_codegen!
                r3 = pp.check_incremental(
                    repo=reg.repo, cache_dir=cache_dir, offline=True
                )
                self.assertEqual(r3["verdict"], "INCREMENTAL")
                self.assertTrue(r3["index_verified"])
                self.assertEqual(r3["index_source"], "cache")
                self.assertEqual(r3["affected_shards"], r1["affected_shards"])

                # 4) Offline run with empty cache reports static-only verdict with clear note.
                r4 = pp.check_incremental(
                    repo=reg.repo, cache_dir=empty_cache, offline=True
                )
                self.assertEqual(r4["verdict"], "INCREMENTAL")
                self.assertFalse(r4["index_verified"])
                self.assertEqual(r4["changed_sources"], sorted([SRC_1, SRC_APPLE]))
                self.assertTrue(any("unsafe_sources" in n for n in r4["notes"]))
                formatted = pp.format_check_incremental(r4)
                self.assertIn("static only", formatted)

    def test_unsafe_source_and_header_edit_return_full_and_cli_json(self):
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td) / "repo"
            root.mkdir()
            cache_dir = pathlib.Path(td) / "cache"
            reg = FakeRegistry()
            commit_a, k_codegen_a, idx = self._setup_repo_and_anchor(root, reg)
            pp._save_cached_index(cache_dir, k_codegen_a, idx)

            # Edit unsafe source -> FULL with unsafe_hits populated.
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "a1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "unsafe_edit")
                + make_patch(SRC_HDR, "oldh", "ah")
            )
            buf = io.StringIO()
            with mock_patch.object(pp, "ROOT", root), contextlib.redirect_stdout(buf):
                rc = pp.main([
                    "check-incremental",
                    "--baseline", commit_a,
                    "--cache-dir", str(cache_dir),
                    "--offline",
                    "--json",
                ])
            self.assertEqual(rc, 2)
            payload = json.loads(buf.getvalue())
            self.assertEqual(payload["verdict"], "FULL")
            self.assertEqual(payload["unsafe_hits"], {SRC_UNSAFE: ["included_by_source"]})

            # Edit header -> FULL with implementation-only fallback reason.
            (root / "patches/0001-core.patch").write_bytes(
                make_patch(SRC_1, "old1", "a1")
                + make_patch(SRC_2, "old2", "a2")
                + make_patch(SRC_APPLE, "old3", "a3")
                + make_patch(SRC_UNSAFE, "old4", "a4")
                + make_patch(SRC_HDR, "oldh", "hdr_edit")
            )
            buf2 = io.StringIO()
            with mock_patch.object(pp, "ROOT", root), contextlib.redirect_stdout(buf2):
                rc2 = pp.main([
                    "check-incremental",
                    "--baseline", commit_a,
                    "--cache-dir", str(cache_dir),
                    "--offline",
                    "--json",
                ])
            self.assertEqual(rc2, 2)
            payload2 = json.loads(buf2.getvalue())
            self.assertEqual(payload2["verdict"], "FULL")
            self.assertTrue(any("implementation-only" in r for r in payload2["fallback_reasons"]))


if __name__ == "__main__":
    unittest.main()
