#!/usr/bin/env python3
"""Audit an rclone lsjson inventory of a Google Drive media folder against the local archive."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
from pathlib import Path
from typing import Dict, List, Set, Tuple

SKIP_EXTS = {".json", ".ini", ".db", ".tmp"}
SKIP_NAMES = {"thumbs.db", ".ds_store", "desktop.ini"}
DUP_SUFFIX_RE = re.compile(r"\(\d+\)$")


def md5_file(path: Path, chunk_size: int = 4 * 1024 * 1024) -> str:
    h = hashlib.md5()
    with path.open("rb") as f:
        while True:
            chunk = f.read(chunk_size)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def norm_stem(filename: str) -> str:
    stem = Path(filename).stem.lower()
    return DUP_SUFFIX_RE.sub("", stem).strip()


def index_local(roots: List[Path]) -> Tuple[Dict[int, List[Path]], Dict[str, List[Tuple[Path, int]]], Dict[str, List[Tuple[Path, int]]]]:
    by_size: Dict[int, List[Path]] = {}
    by_name: Dict[str, List[Tuple[Path, int]]] = {}
    by_stem: Dict[str, List[Tuple[Path, int]]] = {}

    for root in roots:
        if not root.is_dir():
            continue
        for dirpath, _, filenames in os.walk(root):
            for name in filenames:
                p = Path(dirpath) / name
                if p.is_symlink():
                    continue
                try:
                    sz = p.stat().st_size
                except OSError:
                    continue
                by_size.setdefault(sz, []).append(p)
                nl = name.lower()
                by_name.setdefault(nl, []).append((p, sz))
                by_stem.setdefault(norm_stem(name), []).append((p, sz))
    return by_size, by_name, by_stem


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--inventory", required=True, help="Path to rclone lsjson -R --hash output")
    parser.add_argument("--archive-dir", required=True, help="Local archive root (e.g. /mnt/photos-backup/archive)")
    parser.add_argument("--out-dir", required=True, help="Directory for audit report and rclone files-from lists")
    parser.add_argument("--remote-label", default="Google Drive Media", help="Display label for the audited Drive folder")
    args = parser.parse_args()

    inv = json.loads(Path(args.inventory).read_text(encoding="utf-8"))
    archive_dir = Path(args.archive_dir)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    print(f"Indexing local archive under {archive_dir} ...")
    by_size, by_name, by_stem = index_local(
        [archive_dir / "ALL_PHOTOS", archive_dir / "Special Folders"]
    )
    print(f"Indexed {sum(len(v) for v in by_size.values())} local files.")

    # Cache local MD5s lazily only for sizes present in remote inventory
    remote_sizes: Set[int] = {item.get("Size", -1) for item in inv}
    md5_by_size: Dict[int, Dict[str, Path]] = {}
    sizes_to_hash = [sz for sz in remote_sizes if sz >= 0 and sz in by_size]
    print(f"Hashing local candidates for {len(sizes_to_hash)} size-matching buckets...")
    for sz in sizes_to_hash:
        bucket: Dict[str, Path] = {}
        for lp in by_size[sz]:
            try:
                bucket[md5_file(lp)] = lp
            except OSError:
                continue
        md5_by_size[sz] = bucket

    exact_dups = []
    better_quality = []
    missing_locally = []
    variants = []
    skipped_junk = []

    for item in inv:
        rel = item["Path"]
        name = item["Name"]
        sz = int(item.get("Size", 0))
        hashes = item.get("Hashes") or {}
        rmd5 = (hashes.get("md5") or "").lower()
        nl = name.lower()
        ext = Path(name).suffix.lower()

        if nl in SKIP_NAMES or ext in SKIP_EXTS:
            skipped_junk.append((rel, sz))
            continue

        if rmd5 and sz in md5_by_size and rmd5 in md5_by_size[sz]:
            exact_dups.append((rel, sz, str(md5_by_size[sz][rmd5])))
            continue

        # No exact MD5 match: check exact filename first, then normalized stem
        candidates = by_name.get(nl) or by_stem.get(norm_stem(name)) or []
        if candidates:
            max_local_sz = max(c_sz for _, c_sz in candidates)
            best_local_path = max(candidates, key=lambda x: x[1])[0]
            if sz > max_local_sz:
                better_quality.append((rel, sz, max_local_sz, str(best_local_path)))
            else:
                variants.append((rel, sz, max_local_sz, str(best_local_path)))
        else:
            missing_locally.append((rel, sz))

    (out_dir / "drive-missing.txt").write_text(
        "\n".join(rel for rel, _ in missing_locally) + ("\n" if missing_locally else ""),
        encoding="utf-8",
    )
    (out_dir / "drive-better-quality.txt").write_text(
        "\n".join(rel for rel, _, _, _ in better_quality) + ("\n" if better_quality else ""),
        encoding="utf-8",
    )
    (out_dir / "drive-variants.txt").write_text(
        "\n".join(f"{rel}\tdrive={sz}\tlocal={lsz}\t{lp}" for rel, sz, lsz, lp in variants)
        + ("\n" if variants else ""),
        encoding="utf-8",
    )

    def fmt_gb(b: int) -> str:
        return f"{b / (1024**3):.2f} GiB"

    missing_bytes = sum(sz for _, sz in missing_locally)
    better_bytes = sum(sz for _, sz, _, _ in better_quality)
    dup_bytes = sum(sz for _, sz, _ in exact_dups)
    var_bytes = sum(sz for _, sz, _, _ in variants)

    report = [
        f"# {args.remote_label} Audit Report",
        "",
        f"- **Total Drive items scanned:** {len(inv)}",
        f"- **Exact MD5 duplicates (already in local archive):** {len(exact_dups)} ({fmt_gb(dup_bytes)})",
        f"- **Missing locally:** {len(missing_locally)} ({fmt_gb(missing_bytes)}) -> `drive-missing.txt`",
        f"- **Better quality on Drive (strictly larger than local match):** {len(better_quality)} ({fmt_gb(better_bytes)}) -> `drive-better-quality.txt`",
        f"- **Smaller/equal different-MD5 variants (manual review):** {len(variants)} ({fmt_gb(var_bytes)}) -> `drive-variants.txt`",
        f"- **Skipped non-media metadata/junk:** {len(skipped_junk)}",
        "",
        "## Sample Better-Quality Candidates (Top 20 by size gain)",
    ]
    for rel, sz, lsz, lp in sorted(better_quality, key=lambda x: x[1] - x[2], reverse=True)[:20]:
        report.append(f"- `{rel}`: Drive **{sz:,} B** vs Local **{lsz:,} B** (`{lp}`)")

    report.append("")
    report.append("## Sample Missing Items (First 20)")
    for rel, sz in missing_locally[:20]:
        report.append(f"- `{rel}` ({sz:,} B)")

    report_path = out_dir / "drive-audit-report.md"
    report_path.write_text("\n".join(report) + "\n", encoding="utf-8")
    print(f"Audit complete! Report written to: {report_path}")
    print(
        f"Summary: exact_dups={len(exact_dups)}, missing={len(missing_locally)} ({fmt_gb(missing_bytes)}), "
        f"better_quality={len(better_quality)} ({fmt_gb(better_bytes)}), variants={len(variants)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
