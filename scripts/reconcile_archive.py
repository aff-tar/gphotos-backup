#!/usr/bin/env python3
"""Album-change and approval-gated deletion reconciliation for plain-folder archives."""

from __future__ import annotations

import argparse
import datetime
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Dict, List, Set, Tuple


def scan_local_archive(archive_dir: Path) -> dict:
    """Scan local ALL_PHOTOS/ and Albums/ into a structured manifest."""
    all_photos_dir = archive_dir / "ALL_PHOTOS"
    albums_dir = archive_dir / "Albums"

    files: Dict[str, dict] = {}
    if all_photos_dir.is_dir():
        for root, _, filenames in os.walk(all_photos_dir):
            for name in filenames:
                p = Path(root) / name
                if p.is_symlink():
                    continue
                rel = str(p.relative_to(archive_dir))
                st = p.stat()
                files[rel] = {
                    "size": st.st_size,
                    "mtime": int(st.st_mtime),
                    "name_lower": name.lower(),
                }

    albums: Dict[str, List[str]] = {}
    if albums_dir.is_dir():
        for entry in sorted(albums_dir.iterdir()):
            if not entry.is_dir():
                continue
            members: List[str] = []
            for item in sorted(entry.iterdir()):
                if item.is_symlink():
                    try:
                        resolved = item.resolve()
                        rel_target = str(resolved.relative_to(archive_dir.resolve()))
                    except Exception:
                        rel_target = os.readlink(item)
                    members.append(rel_target)
                elif item.is_file():
                    members.append(str(item.relative_to(archive_dir)))
            albums[entry.name] = sorted(set(members))

    return {
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "archive_dir": str(archive_dir),
        "files": files,
        "albums": albums,
    }


def scan_remote_takeout(remote_root: Path, local_manifest: dict) -> dict:
    """Build a comparable manifest from a newer Takeout export directory."""
    # Support both <dir>/Takeout/Google Photos and <dir> directly
    gp_root = remote_root
    if (remote_root / "Takeout" / "Google Photos").is_dir():
        gp_root = remote_root / "Takeout" / "Google Photos"
    elif (remote_root / "Google Photos").is_dir():
        gp_root = remote_root / "Google Photos"

    # Also support an already-processed GPTH folder (has ALL_PHOTOS/ and Albums/)
    if (gp_root / "ALL_PHOTOS").is_dir():
        return scan_local_archive(gp_root)

    # Index local canonical files by (name_lower, size) for matching raw Takeout
    local_by_name_size: Dict[Tuple[str, int], List[str]] = {}
    local_by_name: Dict[str, List[str]] = {}
    for rel, info in local_manifest["files"].items():
        nl = info["name_lower"]
        local_by_name_size.setdefault((nl, info["size"]), []).append(rel)
        local_by_name.setdefault(nl, []).append(rel)

    remote_files: Dict[str, dict] = {}
    remote_albums: Dict[str, List[str]] = {}

    for entry in sorted(gp_root.iterdir()):
        if not entry.is_dir():
            continue
        is_year_folder = entry.name.startswith("Photos from ")
        album_members: List[str] = []

        for root, _, filenames in os.walk(entry):
            for name in filenames:
                if name.endswith(".json") or name == "metadata.json":
                    continue
                p = Path(root) / name
                if not p.is_file():
                    continue
                st = p.stat()
                nl = name.lower()
                matched = local_by_name_size.get((nl, st.st_size)) or local_by_name.get(nl)
                key = matched[0] if matched else f"REMOTE_ONLY/{entry.name}/{name}"
                remote_files[key] = {
                    "size": st.st_size,
                    "mtime": int(st.st_mtime),
                    "name_lower": nl,
                }
                if not is_year_folder:
                    album_members.append(key)

        if not is_year_folder:
            remote_albums[entry.name] = sorted(set(album_members))

    return {
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "remote_root": str(gp_root),
        "files": remote_files,
        "albums": remote_albums,
    }


def cmd_snapshot_save(args: argparse.Namespace) -> int:
    archive_dir = Path(args.archive_dir)
    out_path = Path(args.manifest)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    manifest = scan_local_archive(archive_dir)
    out_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    print(
        f"Saved manifest to {out_path}: "
        f"{len(manifest['files'])} canonical files, {len(manifest['albums'])} albums."
    )
    return 0


def load_remote_manifest(args: argparse.Namespace, local_manifest: dict) -> dict:
    if args.remote_manifest:
        return json.loads(Path(args.remote_manifest).read_text(encoding="utf-8"))
    if args.remote_takeout:
        return scan_remote_takeout(Path(args.remote_takeout), local_manifest)
    raise SystemExit("ERROR: Provide --remote-takeout DIR or --remote-manifest JSON.")


def cmd_check(args: argparse.Namespace) -> int:
    archive_dir = Path(args.archive_dir)
    local_manifest = scan_local_archive(archive_dir)
    remote_manifest = load_remote_manifest(args, local_manifest)

    local_albums = local_manifest["albums"]
    remote_albums = remote_manifest["albums"]

    added_albums = sorted(set(remote_albums) - set(local_albums))
    removed_albums = sorted(set(local_albums) - set(remote_albums))
    modified_albums: List[Tuple[str, int, int]] = []
    for name in sorted(set(local_albums) & set(remote_albums)):
        lset = set(local_albums[name])
        rset = set(remote_albums[name])
        if lset != rset:
            modified_albums.append((name, len(rset - lset), len(lset - rset)))

    # Map canonical file -> albums for reporting
    file_to_albums: Dict[str, List[str]] = {}
    for alb, members in local_albums.items():
        for m in members:
            file_to_albums.setdefault(m, []).append(alb)

    local_keys = set(local_manifest["files"].keys())
    remote_keys = set(remote_manifest["files"].keys())

    # Match also by (name_lower, size) in case remote paths differ
    remote_name_sizes = {
        (info["name_lower"], info["size"]) for info in remote_manifest["files"].values()
    }
    missing_remotely: List[str] = []
    for rel in sorted(local_keys - remote_keys):
        info = local_manifest["files"][rel]
        if (info["name_lower"], info["size"]) not in remote_name_sizes:
            missing_remotely.append(rel)

    print("=== Album Diff ===")
    print(f"  Added albums ({len(added_albums)}):    {added_albums[:10]}")
    print(f"  Removed albums ({len(removed_albums)}):  {removed_albums[:10]}")
    print(f"  Modified albums ({len(modified_albums)}): {modified_albums[:10]}")

    print("=== Media Diff (Read-Only Check) ===")
    print(f"  Local canonical files:  {len(local_keys)}")
    print(f"  Remote files matched:   {len(remote_keys)}")
    print(f"  Missing remotely (older photos removed): {len(missing_remotely)}")

    if missing_remotely:
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        pending_path = Path(args.log_dir) / f"pending-removals-{ts}.txt"
        pending_path.parent.mkdir(parents=True, exist_ok=True)
        total_bytes = 0
        lines = ["# path\tsize_bytes\tmtime_iso\talbums"]
        for rel in missing_remotely:
            info = local_manifest["files"][rel]
            total_bytes += info["size"]
            mtime_iso = datetime.datetime.fromtimestamp(info["mtime"]).isoformat(timespec="seconds")
            albs = ",".join(file_to_albums.get(rel, [])) or "-"
            lines.append(f"{rel}\t{info['size']}\t{mtime_iso}\t{albs}")
        pending_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
        gb = total_bytes / (1024**3)
        print(f"  Pending removal list written ({gb:.2f} GiB): {pending_path}")
        print("  NO local files were modified or deleted.")
        print(f"  To quarantine approved removals later, run:")
        print(f"    5_reconcile_changes.sh --approve-removals {pending_path}")
    return 0


def cmd_apply_albums(args: argparse.Namespace) -> int:
    archive_dir = Path(args.archive_dir)
    albums_dir = archive_dir / "Albums"
    albums_dir.mkdir(parents=True, exist_ok=True)

    local_manifest = scan_local_archive(archive_dir)
    remote_manifest = load_remote_manifest(args, local_manifest)

    local_albums = local_manifest["albums"]
    remote_albums = remote_manifest["albums"]

    removed = sorted(set(local_albums) - set(remote_albums))
    for name in removed:
        target = albums_dir / name
        if target.is_dir():
            shutil.rmtree(target)
            print(f"Removed album folder (symlinks only): Albums/{name}")

    updated = 0
    for name, members in sorted(remote_albums.items()):
        if set(members) == set(local_albums.get(name, [])):
            continue
        alb_dir = albums_dir / name
        if alb_dir.exists():
            shutil.rmtree(alb_dir)
        alb_dir.mkdir(parents=True, exist_ok=True)
        for rel in members:
            src = archive_dir / rel
            if not src.exists():
                continue
            link_path = alb_dir / src.name
            if link_path.exists() or link_path.is_symlink():
                link_path = alb_dir / f"{src.stem}_{abs(hash(rel)) % 10000}{src.suffix}"
            rel_link = os.path.relpath(src, start=alb_dir)
            link_path.symlink_to(rel_link)
        updated += 1
        print(f"Updated album symlinks: Albums/{name} ({len(members)} items)")

    print(f"Album sync complete: removed {len(removed)}, updated/added {updated}. Canonical ALL_PHOTOS untouched.")
    return 0


def cmd_approve_removals(args: argparse.Namespace) -> int:
    archive_dir = Path(args.archive_dir)
    pending_file = Path(args.approve_removals)
    if not pending_file.is_file():
        raise SystemExit(f"ERROR: Pending removal file not found: {pending_file}")

    rels: List[str] = []
    total_bytes = 0
    for raw in pending_file.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        rel = line.split("\t", 1)[0]
        p = archive_dir / rel
        if p.is_file() and not p.is_symlink():
            rels.append(rel)
            total_bytes += p.stat().st_size

    if not rels:
        print("No existing local files left to quarantine from this approval list.")
        return 0

    gb = total_bytes / (1024**3)
    print(f"Ready to quarantine {len(rels)} file(s) ({gb:.3f} GiB / {total_bytes} bytes) from {archive_dir}.")
    if not args.yes:
        ans = input(f"Type YES to move {len(rels)} file(s) into _Removed_Pending_Purge: ").strip()
        if ans != "YES":
            print("Aborted. No files were moved or deleted.")
            return 1

    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    quarantine_root = archive_dir / "_Removed_Pending_Purge" / ts
    moved_targets: Set[Path] = set()

    for rel in rels:
        src = archive_dir / rel
        dst = quarantine_root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(src), str(dst))
        moved_targets.add(src.resolve())

    # Remove dangling symlinks inside Albums/ that pointed to quarantined files
    cleaned_links = 0
    albums_dir = archive_dir / "Albums"
    if albums_dir.is_dir():
        for root, _, filenames in os.walk(albums_dir):
            for name in filenames:
                lp = Path(root) / name
                if lp.is_symlink() and not lp.exists():
                    lp.unlink()
                    cleaned_links += 1

    print(f"Quarantined {len(rels)} file(s) to {quarantine_root} (cleaned {cleaned_links} dangling album symlinks).")
    print("Files are NOT permanently deleted yet; inspect and run 'rm -rf' on that folder when ready.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Reconcile Google Photos album changes & deletions safely.")
    parser.add_argument("--archive-dir", required=True)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--log-dir", required=True)
    parser.add_argument("--snapshot-save", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--apply-albums", action="store_true")
    parser.add_argument("--approve-removals", metavar="PENDING_FILE")
    parser.add_argument("--remote-takeout", metavar="DIR")
    parser.add_argument("--remote-manifest", metavar="JSON")
    parser.add_argument("--yes", action="store_true", help="Non-interactive approval (testing only)")
    args = parser.parse_args()

    if args.snapshot_save:
        return cmd_snapshot_save(args)
    if args.check:
        return cmd_check(args)
    if args.apply_albums:
        return cmd_apply_albums(args)
    if args.approve_removals:
        return cmd_approve_removals(args)
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
