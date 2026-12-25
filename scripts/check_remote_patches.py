#!/usr/bin/env python3
"""Validate a pinned patch series, inspect pinned upstream/patched files, or check the bundled probe."""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import hashlib
import json
import os
import pathlib
import posixpath
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

HUNK_RE = re.compile(r"^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@")
CONST_ID_RE = re.compile(r'kIOSBundledExtensionId\[\]\s*=\s*"([a-p]{32})"')
PATCH_SECTION_RE = re.compile(rb"(?m)(?=^diff --git )")
DIFF_GIT_RE = re.compile(r"^diff --git a/(.+?) b/(.+)$")


def read_version_lock(root: pathlib.Path) -> dict[str, str]:
    lock: dict[str, str] = {}
    for raw in (root / "version.lock").read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if "=" in line:
            k, v = line.split("=", 1)
            lock[k.strip()] = v.strip()
    return lock


def normalize_rel_path(raw: str) -> str:
    cleaned = raw.replace("\\", "/").strip()
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    if not cleaned or cleaned.startswith("/"):
        raise ValueError(f"Path must be relative to Chromium src/: {raw!r}")
    norm = posixpath.normpath(cleaned)
    if norm in (".", "..") or norm.startswith("../"):
        raise ValueError(f"Path escapes Chromium src/: {raw!r}")
    return norm


def upstream_urls(
    relative: str,
    *,
    chromium_rev: str,
    v8_rev: str,
    angle_rev: str,
) -> tuple[str, str]:
    """Return (github_raw_url, gitiles_text_url) for a pinned Chromium/V8/ANGLE file."""
    rel = normalize_rel_path(relative)
    if rel.startswith("v8/"):
        sub = urllib.parse.quote(rel[len("v8/"):])
        return (
            f"https://raw.githubusercontent.com/v8/v8/{v8_rev}/{sub}",
            f"https://chromium.googlesource.com/v8/v8/+/{v8_rev}/{sub}?format=TEXT",
        )
    if rel.startswith("third_party/angle/"):
        sub = urllib.parse.quote(rel[len("third_party/angle/"):])
        return (
            f"https://raw.githubusercontent.com/google/angle/{angle_rev}/{sub}",
            f"https://chromium.googlesource.com/angle/angle/+/{angle_rev}/{sub}?format=TEXT",
        )
    quoted = urllib.parse.quote(rel)
    return (
        f"https://raw.githubusercontent.com/chromium/chromium/{chromium_rev}/{quoted}",
        f"https://chromium.googlesource.com/chromium/src/+/{chromium_rev}/{quoted}?format=TEXT",
    )


def fetch_upstream_bytes(
    relative: str,
    *,
    chromium_rev: str,
    v8_rev: str,
    angle_rev: str,
) -> bytes:
    gh_url, gt_url = upstream_urls(
        relative,
        chromium_rev=chromium_rev,
        v8_rev=v8_rev,
        angle_rev=angle_rev,
    )
    try:
        with urllib.request.urlopen(gh_url, timeout=25) as response:
            return response.read()
    except OSError:
        for attempt in range(3):
            try:
                with urllib.request.urlopen(gt_url, timeout=30) as response:
                    return base64.b64decode(response.read(), validate=True)
            except OSError as error:
                if attempt == 2:
                    raise RuntimeError(f"Cannot fetch pinned file {relative}: {error}") from error
                time.sleep(attempt + 1)
    raise RuntimeError(f"Cannot fetch pinned file {relative}")


def resolve_revs(
    lock: dict[str, str],
    override_chromium_rev: str,
    paths: list[str],
) -> tuple[str, str, str]:
    chromium_rev = override_chromium_rev or lock["CHROMIUM_REV"]
    v8_rev = lock["V8_REV"]
    angle_rev = lock["ANGLE_REV"]
    if override_chromium_rev and override_chromium_rev != lock["CHROMIUM_REV"]:
        need_v8 = any(p.startswith("v8/") for p in paths)
        need_angle = any(p.startswith("third_party/angle/") for p in paths)
        if need_v8 or need_angle:
            deps_txt = fetch_upstream_bytes(
                "DEPS",
                chromium_rev=chromium_rev,
                v8_rev=v8_rev,
                angle_rev=angle_rev,
            ).decode("utf-8", errors="replace")
            if need_v8:
                v8_m = re.search(r"'v8_revision':\s*'([0-9a-f]{40})'", deps_txt)
                if not v8_m:
                    raise RuntimeError(f"Could not resolve v8_revision from DEPS at {chromium_rev}")
                v8_rev = v8_m.group(1)
            if need_angle:
                angle_m = re.search(r"'angle_revision':\s*'([0-9a-f]{40})'", deps_txt)
                if not angle_m:
                    raise RuntimeError(f"Could not resolve angle_revision from DEPS at {chromium_rev}")
                angle_rev = angle_m.group(1)
    return chromium_rev, v8_rev, angle_rev


def _read_or_fetch_cached(
    relative: str,
    *,
    chromium_rev: str,
    v8_rev: str,
    angle_rev: str,
    cache_root: pathlib.Path | None,
) -> tuple[bytes, bool]:
    """Return (bytes, from_cache). Never writes to disk when cache_root is None."""
    rel = normalize_rel_path(relative)
    if cache_root is not None:
        cached = cache_root / rel
        if cached.is_file():
            return cached.read_bytes(), True

    data = fetch_upstream_bytes(
        rel,
        chromium_rev=chromium_rev,
        v8_rev=v8_rev,
        angle_rev=angle_rev,
    )
    if cache_root is not None:
        cached = cache_root / rel
        cached.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".excerpt-", suffix=".tmp", dir=cached.parent)
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(data)
            os.replace(tmp_name, cached)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    return data, False


def _parse_section_paths(section: bytes) -> tuple[str | None, str | None, bool, bool]:
    """Return (old_path, new_path, is_create, is_delete) for one `diff --git` section."""
    lines = section.decode("utf-8", errors="replace").splitlines()
    old_path: str | None = None
    new_path: str | None = None
    is_create = False
    is_delete = False
    fallback_old: str | None = None
    fallback_new: str | None = None

    i = 0
    old_rem = 0
    new_rem = 0
    while i < len(lines):
        line = lines[i]
        if i == 0 and line.startswith("diff --git "):
            m = DIFF_GIT_RE.match(line)
            if m:
                fallback_old, fallback_new = m.group(1), m.group(2)
            i += 1
            continue
        if old_rem > 0 or new_rem > 0:
            if line.startswith(" "):
                old_rem = max(0, old_rem - 1)
                new_rem = max(0, new_rem - 1)
            elif line.startswith("-"):
                old_rem = max(0, old_rem - 1)
            elif line.startswith("+"):
                new_rem = max(0, new_rem - 1)
            i += 1
            continue
        hunk = HUNK_RE.match(line)
        if hunk:
            old_rem = int(hunk.group(1)) if hunk.group(1) is not None else 1
            new_rem = int(hunk.group(2)) if hunk.group(2) is not None else 1
            i += 1
            continue
        if line.startswith("rename from ") and i + 1 < len(lines) and lines[i + 1].startswith("rename to "):
            old_path = line[len("rename from "):].strip()
            new_path = lines[i + 1][len("rename to "):].strip()
            i += 2
            continue
        if line.startswith("copy from ") and i + 1 < len(lines) and lines[i + 1].startswith("copy to "):
            old_path = line[len("copy from "):].strip()
            new_path = lines[i + 1][len("copy to "):].strip()
            i += 2
            continue
        if line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ "):
            old_raw = line[4:].split("\t", 1)[0].strip()
            new_raw = lines[i + 1][4:].split("\t", 1)[0].strip()
            if old_raw == "/dev/null" and new_raw.startswith("b/"):
                old_path = None
                new_path = new_raw[2:]
                is_create = True
            elif old_raw.startswith("a/") and new_raw == "/dev/null":
                old_path = old_raw[2:]
                new_path = None
                is_delete = True
            elif old_raw.startswith("a/") and new_raw.startswith("b/"):
                old_path = old_raw[2:]
                new_path = new_raw[2:]
            i += 2
            continue
        i += 1

    if old_path is None and new_path is None and not is_create and not is_delete:
        old_path, new_path = fallback_old, fallback_new
    return old_path, new_path, is_create, is_delete


def _collect_sections_for_paths(
    patches_dir: pathlib.Path,
    series_path: pathlib.Path,
    target_paths: list[str],
) -> tuple[list[tuple[str, bytes]], set[str]]:
    """Extract only the `diff --git` sections needed to materialize `target_paths`."""
    all_sections: list[tuple[str, bytes, str | None, str | None, bool, bool]] = []
    for raw in series_path.read_text(encoding="utf-8").splitlines():
        name = raw.split("#", 1)[0].strip()
        if not name:
            continue
        patch_bytes = (patches_dir / name).read_bytes()
        for sec in PATCH_SECTION_RE.split(patch_bytes)[1:]:
            old_p, new_p, is_create, is_delete = _parse_section_paths(sec)
            all_sections.append((name, sec, old_p, new_p, is_create, is_delete))

    relevant: set[str] = set(target_paths)
    for _, _, old_p, new_p, _, _ in reversed(all_sections):
        if new_p in relevant and old_p:
            relevant.add(old_p)

    matched: list[tuple[str, bytes]] = []
    upstream_needed: set[str] = set()
    created: set[str] = set()
    for name, sec, old_p, new_p, is_create, is_delete in all_sections:
        if old_p not in relevant and new_p not in relevant:
            continue
        matched.append((name, sec))
        if is_create and new_p:
            created.add(new_p)
        else:
            if old_p and old_p not in created:
                upstream_needed.add(old_p)
            if is_delete and old_p:
                created.discard(old_p)
            elif new_p and old_p != new_p:
                created.add(new_p)

    for target in target_paths:
        if target not in created:
            upstream_needed.add(target)

    return matched, upstream_needed


def cat_files(
    root: pathlib.Path,
    paths: list[str],
    *,
    patched: bool = False,
    rev_override: str = "",
    cache_dir: pathlib.Path | None = None,
) -> dict[str, bytes]:
    """Fetch pinned upstream file(s) (and optionally apply matching active patches)."""
    norm_paths = [normalize_rel_path(p) for p in paths]
    lock = read_version_lock(root)
    chromium_rev, v8_rev, angle_rev = resolve_revs(lock, rev_override, norm_paths)
    cache_root = (
        cache_dir / f"{chromium_rev}_{v8_rev}_{angle_rev}"
        if cache_dir is not None
        else None
    )

    if not patched:
        out: dict[str, bytes] = {}
        for rel in norm_paths:
            data, _ = _read_or_fetch_cached(
                rel,
                chromium_rev=chromium_rev,
                v8_rev=v8_rev,
                angle_rev=angle_rev,
                cache_root=cache_root,
            )
            out[rel] = data
        return out

    matched_sections, upstream_needed = _collect_sections_for_paths(
        root / "patches",
        root / "patches/series",
        norm_paths,
    )
    if not matched_sections:
        out = {}
        for rel in norm_paths:
            data, _ = _read_or_fetch_cached(
                rel,
                chromium_rev=chromium_rev,
                v8_rev=v8_rev,
                angle_rev=angle_rev,
                cache_root=cache_root,
            )
            out[rel] = data
        return out

    chromium_rev, v8_rev, angle_rev = resolve_revs(
        lock, rev_override, sorted(set(norm_paths) | upstream_needed)
    )
    cache_root = (
        cache_dir / f"{chromium_rev}_{v8_rev}_{angle_rev}"
        if cache_dir is not None
        else None
    )

    with tempfile.TemporaryDirectory(prefix="curium-cat-patched-") as tmp_dir:
        work = pathlib.Path(tmp_dir).resolve()

        def _fetch_into_work(rel: str) -> None:
            data, _ = _read_or_fetch_cached(
                rel,
                chromium_rev=chromium_rev,
                v8_rev=v8_rev,
                angle_rev=angle_rev,
                cache_root=cache_root,
            )
            dest = work / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)

        if len(upstream_needed) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                list(pool.map(_fetch_into_work, sorted(upstream_needed)))
        else:
            for rel in sorted(upstream_needed):
                _fetch_into_work(rel)

        for patch_name, sec in matched_sections:
            proc = subprocess.run(
                ["git", "apply", "-p1"],
                input=sec,
                cwd=work,
                capture_output=True,
            )
            if proc.returncode != 0:
                detail = proc.stderr.decode("utf-8", errors="replace").strip()
                raise RuntimeError(f"Failed to apply matching section from {patch_name}: {detail}")

        results: dict[str, bytes] = {}
        for rel in norm_paths:
            target = work / rel
            if not target.is_file():
                raise RuntimeError(f"Patched file {rel} does not exist after applying patches (deleted by series?)")
            results[rel] = target.read_bytes()
        return results


def collect_upstream_files(patches_dir: pathlib.Path, series_path: pathlib.Path) -> set[str]:
    """Return upstream paths required before applying patches/series in order."""
    upstream_files: set[str] = set()
    created_in_series: set[str] = set()
    for raw in series_path.read_text(encoding="utf-8").splitlines():
        name = raw.split("#", 1)[0].strip()
        if not name:
            continue
        lines = (patches_dir / name).read_text(encoding="utf-8", errors="replace").splitlines()
        i = 0
        old_rem = 0
        new_rem = 0
        while i < len(lines):
            line = lines[i]
            if line.startswith("diff --git "):
                old_rem = 0
                new_rem = 0
                i += 1
                continue
            if old_rem > 0 or new_rem > 0:
                if line.startswith(" "):
                    old_rem = max(0, old_rem - 1)
                    new_rem = max(0, new_rem - 1)
                elif line.startswith("-"):
                    old_rem = max(0, old_rem - 1)
                elif line.startswith("+"):
                    new_rem = max(0, new_rem - 1)
                i += 1
                continue
            hunk = HUNK_RE.match(line)
            if hunk:
                old_rem = int(hunk.group(1)) if hunk.group(1) is not None else 1
                new_rem = int(hunk.group(2)) if hunk.group(2) is not None else 1
                i += 1
                continue
            if line.startswith("rename from ") and i + 1 < len(lines) and lines[i + 1].startswith("rename to "):
                src = line[len("rename from "):].strip()
                dst = lines[i + 1][len("rename to "):].strip()
                if src not in created_in_series:
                    upstream_files.add(src)
                else:
                    created_in_series.discard(src)
                created_in_series.add(dst)
                i += 2
                continue
            if line.startswith("copy from ") and i + 1 < len(lines) and lines[i + 1].startswith("copy to "):
                src = line[len("copy from "):].strip()
                dst = lines[i + 1][len("copy to "):].strip()
                if src not in created_in_series:
                    upstream_files.add(src)
                created_in_series.add(dst)
                i += 2
                continue
            if line.startswith("--- ") and i + 1 < len(lines) and lines[i + 1].startswith("+++ "):
                old_raw = line[4:].split("\t", 1)[0].strip()
                new_raw = lines[i + 1][4:].split("\t", 1)[0].strip()
                if old_raw == "/dev/null" and new_raw.startswith("b/"):
                    created_in_series.add(new_raw[2:])
                elif old_raw.startswith("a/"):
                    old_path = old_raw[2:]
                    if old_path not in created_in_series:
                        upstream_files.add(old_path)
                    if new_raw == "/dev/null":
                        created_in_series.discard(old_path)
                i += 2
                continue
            i += 1
    return upstream_files


def derive_extension_id_from_b64_key(key_b64: str) -> str:
    der = base64.b64decode(key_b64, validate=True)
    digest = hashlib.sha256(der).digest()[:16]
    return "".join(chr(ord("a") + (b >> 4)) + chr(ord("a") + (b & 0xF)) for b in digest)


def validate_patched_probe_identity(patched_src: pathlib.Path) -> str:
    probe_dir = patched_src / "ios/chrome/app/resources/extensions/ios_probe"
    for rel in ("manifest.json", "content.js", "rules_1.json"):
        path = probe_dir / rel
        if not path.is_file() or path.stat().st_size == 0:
            raise AssertionError(f"missing or empty bundled probe file: {path}")

    manifest = json.loads((probe_dir / "manifest.json").read_text(encoding="utf-8"))
    key_b64 = manifest.get("key")
    if not isinstance(key_b64, str) or not key_b64:
        raise AssertionError("ios_probe/manifest.json missing non-empty public key")
    derived_id = derive_extension_id_from_b64_key(key_b64)

    permissions = manifest.get("permissions")
    if not isinstance(permissions, list) or "declarativeNetRequest" not in permissions:
        raise AssertionError("ios_probe/manifest.json must declare declarativeNetRequest permission")

    if "background" in manifest:
        raise AssertionError("bundled ios_probe/manifest.json must remain content-script/DNR-only (no background SW)")

    header_path = patched_src / "ios/chrome/browser/extensions/model/ios_extensions_browser_client.h"
    header_text = header_path.read_text(encoding="utf-8")
    match = CONST_ID_RE.search(header_text)
    if not match:
        raise AssertionError("kIOSBundledExtensionId constant not found in ios_extensions_browser_client.h")
    source_id = match.group(1)
    if derived_id != source_id:
        raise AssertionError(f"manifest key ID {derived_id} != source constant {source_id}")

    rules = json.loads((probe_dir / "rules_1.json").read_text(encoding="utf-8"))
    if not isinstance(rules, list) or not rules:
        raise AssertionError("ios_probe/rules_1.json must be a non-empty rule list")
    return derived_id


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--patched-source", type=pathlib.Path,
                        help="check the bundled probe after applying patches to a pinned snapshot")
    parser.add_argument("--local-excerpts", action="store_true",
                        help="verify patches against disposable remote single-file excerpts locally")
    parser.add_argument("--cache-dir", type=pathlib.Path, default=None,
                        help="optional directory to cache read-only upstream base excerpts keyed by (CHROMIUM_REV, V8_REV, ANGLE_REV)")
    parser.add_argument("--cat", action="append", dest="cat_paths", metavar="PATH",
                        help="fetch pinned upstream Chromium/V8/ANGLE file to stdout with zero local disk writes (repeatable)")
    parser.add_argument("--rev", default="",
                        help="optional Chromium revision override for --cat")
    parser.add_argument("--patched", action="store_true",
                        help="with --cat, apply matching active patches from patches/series before printing")
    args = parser.parse_args(argv)

    root = pathlib.Path(__file__).resolve().parent.parent

    if args.patched and not args.cat_paths:
        parser.error("--patched requires --cat")
    if args.rev and not args.cat_paths:
        parser.error("--rev is only supported with --cat")

    if args.cat_paths:
        if args.patched_source is not None or args.local_excerpts:
            parser.error("--cat cannot be combined with --patched-source or --local-excerpts")
        try:
            files_data = cat_files(
                root,
                args.cat_paths,
                patched=args.patched,
                rev_override=args.rev,
                cache_dir=args.cache_dir,
            )
        except (ValueError, RuntimeError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
        multiple = len(args.cat_paths) > 1
        out = sys.stdout.buffer
        for idx, raw_path in enumerate(args.cat_paths):
            norm = normalize_rel_path(raw_path)
            if multiple:
                if idx > 0:
                    out.write(b"\n")
                out.write(f"==> {norm} <==\n".encode("utf-8"))
            out.write(files_data[norm])
        out.flush()
        return 0

    if os.environ.get("GITHUB_ACTIONS") != "true" and not args.local_excerpts:
        sys.exit("Run this source-file preflight on GitHub Actions or pass --local-excerpts.")
    if args.patched_source is not None:
        probe_id = validate_patched_probe_identity(args.patched_source)
        print(f"Verified bundled probe files and manifest key ID: {probe_id}", flush=True)
        return 0

    lock = read_version_lock(root)
    files = collect_upstream_files(root / "patches", root / "patches/series")
    rev = lock["CHROMIUM_REV"]
    v8_rev = lock["V8_REV"]
    angle_rev = lock["ANGLE_REV"]
    cache_root = (
        args.cache_dir / f"{rev}_{v8_rev}_{angle_rev}"
        if args.cache_dir is not None
        else None
    )

    with tempfile.TemporaryDirectory(prefix="patch-preflight-") as directory:
        source = pathlib.Path(directory).resolve()

        def fetch(relative: str) -> tuple[int, bool]:
            data, from_cache = _read_or_fetch_cached(
                relative,
                chromium_rev=rev,
                v8_rev=v8_rev,
                angle_rev=angle_rev,
                cache_root=cache_root,
            )
            destination = source / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
            return len(data), from_cache

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            stats = list(pool.map(fetch, sorted(files)))
        size = sum(n for n, _ in stats)
        cached_count = sum(1 for _, c in stats if c)
        fetched_count = len(stats) - cached_count
        if cache_root is not None:
            print(
                f"Checking the full series against {len(files)} pinned files "
                f"({size:,} bytes; {cached_count} cached, {fetched_count} fetched)",
                flush=True,
            )
        else:
            print(f"Checking the full series against {len(files)} pinned files ({size:,} bytes)", flush=True)
        subprocess.run([str(root / "scripts/apply_patches.sh"), "--src-dir", str(source)], check=True)
        probe_id = validate_patched_probe_identity(source)
        print(f"Verified bundled probe files and manifest key ID: {probe_id}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
