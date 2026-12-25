"""Unit tests for reclaim_disk_linux.sh, reclaim_disk_mac.sh, and persist_ccache_bucket.sh."""

from __future__ import annotations

import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
RECLAIM_LINUX = REPO_ROOT / "scripts/reclaim_disk_linux.sh"
RECLAIM_MAC = REPO_ROOT / "scripts/reclaim_disk_mac.sh"
PERSIST_CCACHE = REPO_ROOT / "scripts/persist_ccache_bucket.sh"


def write_exec(path: pathlib.Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class DiskAndCcacheScriptTests(unittest.TestCase):
    def _make_fake_df(self, bin_dir: pathlib.Path, avail_by_path: dict[str, int], default_gb: int) -> None:
        # df -Pk returns KiB in column 4 (1 GiB = 1048576 KiB).
        cases = "\n".join(
            f'  "{p}") kb=$(( {gb} * 1048576 )) ;;' for p, gb in avail_by_path.items()
        )
        write_exec(
            bin_dir / "df",
            f"""#!/usr/bin/env bash
if [ "$1" = "-h" ]; then
  echo "Filesystem Size Used Avail Capacity Mounted on"
  echo "/dev/root  100G 15G  {default_gb}G 15% /"
  exit 0
fi
target="${{@: -1}}"
kb=$(( {default_gb} * 1048576 ))
case "$target" in
{cases}
esac
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/root 104857600 1000 $kb 10% $target"
""",
        )

    def test_reclaim_disk_linux_headroom_gate_and_force(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            runner_temp = tmp / "runner_temp"
            runner_temp.mkdir()
            sudo_log = tmp / "sudo.log"

            write_exec(
                bin_dir / "sudo",
                f'#!/usr/bin/env bash\necho "$*" >> "{sudo_log}"\nexit 0\n',
            )
            self._make_fake_df(bin_dir, {}, default_gb=85)

            env = os.environ.copy()
            fake_home = tmp / "home"
            fake_home.mkdir(exist_ok=True)
            env["HOME"] = str(fake_home)
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["RUNNER_TEMP"] = str(runner_temp)
            env.pop("RECLAIM_LINUX_MIN_FREE_GB", None)

            # 1) 85 GiB free >= default 75 GiB -> skip cleanup, sudo never called!
            res_skip = subprocess.run(
                ["bash", str(RECLAIM_LINUX)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Disk headroom OK", res_skip.stdout)
            self.assertFalse(sudo_log.exists())

            # 2) --force overrides headroom gate and runs cleanup!
            res_force = subprocess.run(
                ["bash", str(RECLAIM_LINUX), "--force"],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Forced cleanup requested", res_force.stdout)
            self.assertTrue(sudo_log.exists())
            self.assertIn("rm -rf /usr/local/julia*", sudo_log.read_text())

            # 3) Low headroom on RUNNER_TEMP (50 GiB) even if /tmp has 90 GiB -> triggers cleanup!
            sudo_log.unlink()
            self._make_fake_df(bin_dir, {"/tmp": 90, str(runner_temp): 50}, default_gb=90)
            res_low = subprocess.run(
                ["bash", str(RECLAIM_LINUX)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Low disk headroom (50 GiB free < 75 GiB", res_low.stdout)
            self.assertTrue(sudo_log.exists())

    def test_reclaim_disk_mac_headroom_gate_and_default_behavior(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            runner_temp = tmp / "runner_temp"
            runner_temp.mkdir()
            fake_xcode = tmp / "Xcode_27.1.app"
            fake_xcode.mkdir()
            sudo_log = tmp / "sudo.log"

            write_exec(
                bin_dir / "sudo",
                f'#!/usr/bin/env bash\necho "$*" >> "{sudo_log}"\nexit 0\n',
            )
            self._make_fake_df(bin_dir, {}, default_gb=40)

            env = os.environ.copy()
            fake_home = tmp / "home"
            fake_home.mkdir(exist_ok=True)
            env["HOME"] = str(fake_home)
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["RUNNER_TEMP"] = str(runner_temp)

            # 1) RECLAIM_MAC_MIN_FREE_GB=20 with 40 GiB free -> skip!
            env_gate = dict(env, RECLAIM_MAC_MIN_FREE_GB="20")
            res_skip = subprocess.run(
                ["bash", str(RECLAIM_MAC), "--keep", str(fake_xcode)],
                env=env_gate,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Disk headroom OK (40 GiB free >= 20 GiB", res_skip.stdout)
            self.assertFalse(sudo_log.exists())

            # 2) Unset RECLAIM_MAC_MIN_FREE_GB (default 0) -> runs full cleanup!
            env_default = dict(env)
            env_default.pop("RECLAIM_MAC_MIN_FREE_GB", None)
            res_run = subprocess.run(
                ["bash", str(RECLAIM_MAC), "--keep", str(fake_xcode)],
                env=env_default,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Disk before cleanup", res_run.stdout)
            self.assertTrue(sudo_log.exists())

            # 3) --min-free-gb 50 with 40 GiB free -> runs cleanup!
            sudo_log.unlink()
            res_low = subprocess.run(
                ["bash", str(RECLAIM_MAC), "--keep", str(fake_xcode), "--min-free-gb", "50"],
                env=env_default,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Low disk headroom (40 GiB free < 50 GiB", res_low.stdout)
            self.assertTrue(sudo_log.exists())

    def test_persist_ccache_bucket_skips_rm_when_headroom_ok_and_deletes_when_low(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = pathlib.Path(td)
            fake_repo = tmp / "repo"
            (fake_repo / "scripts").mkdir(parents=True)
            (fake_repo / "ci").mkdir(parents=True)
            (fake_repo / "ci/ccache.env").write_text((REPO_ROOT / "ci/ccache.env").read_text(), encoding="utf-8")
            script_copy = fake_repo / "scripts/persist_ccache_bucket.sh"
            write_exec(script_copy, PERSIST_CCACHE.read_text(encoding="utf-8"))

            calls_log = tmp / "calls.log"
            write_exec(
                fake_repo / "scripts/oci_artifacts.sh",
                f'#!/usr/bin/env bash\necho "oci $*" >> "{calls_log}"\nexit 0\n',
            )

            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            write_exec(
                bin_dir / "oras",
                f'#!/usr/bin/env bash\necho "oras $*" >> "{calls_log}"\nexit 0\n',
            )
            write_exec(
                bin_dir / "ccache",
                f'#!/usr/bin/env bash\necho "ccache $*" >> "{calls_log}"\nexit 0\n',
            )

            runner_temp = tmp / "runner_temp"
            (runner_temp / "ccache").mkdir(parents=True)
            (runner_temp / "stage").mkdir(parents=True)
            (runner_temp / "stage/ccache_seeded").write_text("", encoding="utf-8")
            work_dir = tmp / "cb_work"
            work_dir.mkdir()
            (work_dir / "marker.txt").write_text("keep", encoding="utf-8")

            env = os.environ.copy()
            fake_home = tmp / "home"
            fake_home.mkdir(exist_ok=True)
            env["HOME"] = str(fake_home)
            env["PATH"] = f"{bin_dir}:{env['PATH']}"
            env["RUNNER_TEMP"] = str(runner_temp)
            env["CCACHE_REPO"] = "ghcr.io/owner/repo/chromium-ios-ccache"
            env["GITHUB_REPOSITORY"] = "owner/repo"
            env["GH_TOKEN"] = "tok"
            env["ORAS_USER"] = "bot"

            # 1) 40 GiB free >= 15 GiB: keeps work_dir, evicts seeded ccache, logs in, pushes!
            self._make_fake_df(bin_dir, {}, default_gb=40)
            res_ok = subprocess.run(
                ["bash", str(script_copy), "--tag", "abc123-shard-0", "--work-dir", str(work_dir)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Disk headroom OK", res_ok.stdout)
            self.assertTrue(work_dir.exists(), "work_dir must NOT be deleted when headroom >= 15 GiB")
            log_lines = calls_log.read_text().splitlines()
            self.assertIn("ccache --evict-older-than 1d", log_lines)
            self.assertIn("oci setup", log_lines)
            self.assertIn(
                f"oci push ghcr.io/owner/repo/chromium-ios-ccache:abc123-shard-0 {runner_temp} ccache --repo owner/repo",
                log_lines,
            )

            # 2) 10 GiB free < 15 GiB: deletes work_dir before pushing!
            calls_log.unlink()
            self._make_fake_df(bin_dir, {}, default_gb=10)
            res_low = subprocess.run(
                ["bash", str(script_copy), "--tag", "abc123-codegen", "--work-dir", str(work_dir)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Low disk headroom", res_low.stdout)
            self.assertFalse(work_dir.exists(), "work_dir MUST be deleted when headroom < 15 GiB")

            # 3) Missing $RUNNER_TEMP/ccache exits 0 without pushing.
            calls_log.unlink()
            (runner_temp / "ccache").rmdir()
            res_empty = subprocess.run(
                ["bash", str(script_copy), "--tag", "abc123-codegen", "--work-dir", str(work_dir)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("nothing to persist", res_empty.stdout)
            self.assertFalse(calls_log.exists())


if __name__ == "__main__":
    unittest.main()
