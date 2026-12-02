#!/usr/bin/env python3
"""Intelligent triage for FROM_GDRIVE/better_quality and merging FROM_GDRIVE/missing into ALL_PHOTOS."""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from PIL import Image, ImageChops, ImageFile, ImageOps

ImageFile.LOAD_TRUNCATED_IMAGES = True

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".tif", ".tiff", ".heic"}
VIDEO_EXTS = {".mp4", ".mov", ".mkv", ".avi", ".3gp", ".m4v", ".wmv", ".mts"}
DUP_SUFFIX_RE = re.compile(r"\(\d+\)$")
YEAR_DIR_RE = re.compile(r"^(19|20)\d{2}$")
MONTH_DIR_RE = re.compile(r"^(0[1-9]|1[0-2])$")
FNAME_DATE_RE = re.compile(r"(?:^|[^0-9])(19\d{2}|20[0-3]\d)[-_]?(0[1-9]|1[0-2])[-_]?(0[1-9]|[12]\d|3[01])(?:[^0-9]|$)")
EPOCH_MS_RE = re.compile(r"(?:^|[^0-9])(1\d{9})\d{3}(?:[^0-9]|$)")


def norm_stem(filename: str) -> str:
    return DUP_SUFFIX_RE.sub("", Path(filename).stem.lower()).strip()


def sha256_file(path: Path, chunk_size: int = 4 * 1024 * 1024) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(chunk_size)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def media_kind(path: Path) -> str:
    ext = path.suffix.lower()
    if ext in IMAGE_EXTS:
        return "image"
    if ext in VIDEO_EXTS:
        return "video"
    # Probe extensionless files via Pillow
    try:
        with Image.open(path) as im:
            im.verify()
        return "image"
    except Exception:
        return "other"


def dhash64(img: Image.Image) -> int:
    gray = img.convert("L").resize((9, 8), Image.Resampling.LANCZOS)
    px = list(gray.get_flattened_data() if hasattr(gray, "get_flattened_data") else gray.getdata())
    bits = 0
    bit = 0
    for y in range(8):
        row = y * 9
        for x in range(8):
            if px[row + x] > px[row + x + 1]:
                bits |= 1 << bit
            bit += 1
    return bits


def hamming64(a: int, b: int) -> int:
    return (a ^ b).bit_count()


def rgb_mae64(img_a: Image.Image, img_b: Image.Image) -> float:
    a = img_a.resize((64, 64), Image.Resampling.BILINEAR)
    b = img_b.resize((64, 64), Image.Resampling.BILINEAR)
    diff = ImageChops.difference(a, b)
    raw = diff.tobytes()
    return sum(raw) / len(raw)


def inspect_image_pair(drive_path: Path, local_path: Path, is_picasa: bool) -> dict:
    try:
        with Image.open(drive_path) as d_raw:
            d_img = ImageOps.exif_transpose(d_raw).convert("RGB")
            dw, dh = d_img.size
            d_md5 = hashlib.md5(d_img.tobytes()).hexdigest()
        with Image.open(local_path) as l_raw:
            l_img = ImageOps.exif_transpose(l_raw).convert("RGB")
            lw, lh = l_img.size
            l_md5 = hashlib.md5(l_img.tobytes()).hexdigest()
    except Exception as exc:
        return {"status": "ERROR_REVIEW", "reason": f"PIL decode error: {exc}"}

    if (dw, dh) == (lw, lh) and d_md5 == l_md5:
        return {
            "status": "IDENTICAL_PIXELS_HEADER_ONLY",
            "reason": "Exact identical decoded RGB pixels (size diff is metadata/EXIF header only)",
            "drive_dims": [dw, dh],
            "local_dims": [lw, lh],
        }

    ar_d = dw / max(dh, 1)
    ar_l = lw / max(lh, 1)
    ar_diff = abs(ar_d - ar_l) / max(ar_d, ar_l)
    dh_dist = hamming64(dhash64(d_img), dhash64(l_img))
    mae = rgb_mae64(d_img, l_img)

    d_px = dw * dh
    l_px = lw * lh
    d_sz = drive_path.stat().st_size
    l_sz = local_path.stat().st_size

    metrics = {
        "drive_dims": [dw, dh],
        "local_dims": [lw, lh],
        "dhash_dist": dh_dist,
        "mae64": round(mae, 2),
        "aspect_diff": round(ar_diff, 4),
    }

    if ar_diff <= 0.03 and dh_dist <= 8 and mae <= 14.0:
        if d_px > l_px or (d_px == l_px and d_sz >= l_sz * 1.08):
            return {"status": "UPGRADE_IMAGE", "reason": "Visually matching photo with higher resolution or >=8% higher quality/size", **metrics}
        return {"status": "MARGINAL_IMAGE_SKIP", "reason": "Visually matching photo with <=8% size gain and identical resolution", **metrics}

    if is_picasa:
        return {"status": "PICASA_ORIGINAL_REVIEW", "reason": "Picasa original differs visually (crop/rotation/edit) from local copy", **metrics}
    return {"status": "VISUAL_MISMATCH_REVIEW", "reason": "Images differ visually beyond threshold (possible filename collision)", **metrics}


def ffprobe_video(path: Path) -> Optional[dict]:
    try:
        out = subprocess.check_output(
            [
                "ffprobe", "-v", "error", "-print_format", "json",
                "-show_format", "-show_streams", str(path),
            ],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=20,
        )
        data = json.loads(out)
        vstreams = [s for s in data.get("streams", []) if s.get("codec_type") == "video"]
        if not vstreams:
            return None
        vs = vstreams[0]
        fmt = data.get("format", {})
        dur = float(fmt.get("duration") or vs.get("duration") or 0.0)
        br = int(fmt.get("bit_rate") or vs.get("bit_rate") or 0)
        return {
            "width": int(vs.get("width") or 0),
            "height": int(vs.get("height") or 0),
            "duration": dur,
            "bit_rate": br,
            "codec": vs.get("codec_name") or "",
        }
    except Exception:
        return None


def extract_mid_frame(path: Path, duration: float) -> Optional[Image.Image]:
    seek = max(0.0, duration * 0.5) if duration > 0.5 else 0.0
    try:
        raw = subprocess.check_output(
            [
                "ffmpeg", "-v", "error", "-ss", f"{seek:.2f}",
                "-i", str(path), "-frames:v", "1",
                "-f", "image2pipe", "-vcodec", "png", "-",
            ],
            stderr=subprocess.DEVNULL,
            timeout=20,
        )
        from io import BytesIO
        with Image.open(BytesIO(raw)) as im:
            return im.convert("RGB")
    except Exception:
        return None


def inspect_video_pair(drive_path: Path, local_path: Path) -> dict:
    dv = ffprobe_video(drive_path)
    lv = ffprobe_video(local_path)
    if not dv or not lv:
        return {"status": "ERROR_REVIEW", "reason": "ffprobe failed to inspect video stream"}

    d_dur, l_dur = dv["duration"], lv["duration"]
    dur_diff = abs(d_dur - l_dur)
    if dur_diff > max(2.0, 0.03 * max(d_dur, l_dur, 1.0)):
        return {
            "status": "VIDEO_MISMATCH_REVIEW",
            "reason": f"Duration mismatch ({d_dur:.1f}s vs {l_dur:.1f}s)",
            "drive_video": dv,
            "local_video": lv,
        }

    df = extract_mid_frame(drive_path, d_dur)
    lf = extract_mid_frame(local_path, l_dur)
    if df is None or lf is None:
        return {"status": "ERROR_REVIEW", "reason": "ffmpeg failed to decode mid-frame", "drive_video": dv, "local_video": lv}

    dh_dist = hamming64(dhash64(df), dhash64(lf))
    mae = rgb_mae64(df, lf)
    d_px = dv["width"] * dv["height"]
    l_px = lv["width"] * lv["height"]
    d_sz = drive_path.stat().st_size
    l_sz = local_path.stat().st_size

    metrics = {"drive_video": dv, "local_video": lv, "dhash_dist": dh_dist, "mae64": round(mae, 2)}
    if dh_dist <= 10 and mae <= 18.0:
        if d_px > l_px or (
            d_px == l_px and (dv["bit_rate"] > lv["bit_rate"] * 1.10 or d_sz >= l_sz * 1.10)
        ):
            return {"status": "UPGRADE_VIDEO", "reason": "Matching video with higher resolution or >=10% bitrate/size", **metrics}
        return {"status": "SAME_VIDEO_HEADER_ONLY", "reason": "Matching video with <10% bitrate/size difference", **metrics}

    return {"status": "VIDEO_MISMATCH_REVIEW", "reason": "Mid-frames differ visually", **metrics}


def index_archive(archive_dir: Path) -> Tuple[Dict[str, List[Tuple[Path, int]]], Dict[str, List[Tuple[Path, int]]], set]:
    by_name: Dict[str, List[Tuple[Path, int]]] = {}
    by_stem: Dict[str, List[Tuple[Path, int]]] = {}
    locked_names = set()

    all_photos = archive_dir / "ALL_PHOTOS"
    if all_photos.is_dir():
        for root, _, filenames in os.walk(all_photos):
            for name in filenames:
                p = Path(root) / name
                if p.is_symlink():
                    continue
                try:
                    sz = p.stat().st_size
                except OSError:
                    continue
                by_name.setdefault(name.lower(), []).append((p, sz))
                by_stem.setdefault(norm_stem(name), []).append((p, sz))

    special = archive_dir / "Special Folders"
    if special.is_dir():
        for entry in special.iterdir():
            if not entry.is_dir():
                continue
            is_locked = entry.name.lower().startswith("locked")
            for root, _, filenames in os.walk(entry):
                for name in filenames:
                    p = Path(root) / name
                    if p.is_symlink():
                        continue
                    if is_locked:
                        locked_names.add(name.lower())
                        locked_names.add(norm_stem(name))

    return by_name, by_stem, locked_names


def analyze_single_bq(item: Tuple[Path, Path], by_name, by_stem, locked_names, archive_dir: Path) -> dict:
    bq_dir, drive_path = item
    rel = str(drive_path.relative_to(bq_dir))
    name = drive_path.name
    nl = name.lower()
    st = norm_stem(name)
    d_sz = drive_path.stat().st_size
    is_picasa = ".picasaoriginals" in drive_path.parts

    cands = by_name.get(nl) or by_stem.get(st) or []
    if not cands:
        if nl in locked_names or st in locked_names:
            return {"drive_rel": rel, "drive_path": str(drive_path), "drive_size": d_sz, "is_picasa": is_picasa, "status": "LOCKED_FOLDER_SKIP", "reason": "Exists only in Locked folder"}
        return {"drive_rel": rel, "drive_path": str(drive_path), "drive_size": d_sz, "is_picasa": is_picasa, "status": "UNMATCHED_REVIEW", "reason": "No local match in ALL_PHOTOS (check Locked_Unlocked if unmounted)"}

    local_path, l_sz = max(cands, key=lambda x: x[1])
    local_rel = str(local_path.relative_to(archive_dir))
    d_kind = media_kind(drive_path)
    l_kind = media_kind(local_path)

    base = {
        "drive_rel": rel,
        "drive_path": str(drive_path),
        "drive_size": d_sz,
        "local_path": str(local_path),
        "local_rel": local_rel,
        "local_size": l_sz,
        "is_picasa": is_picasa,
        "drive_kind": d_kind,
        "local_kind": l_kind,
    }

    if d_kind != l_kind:
        return {**base, "status": "MISSING_MEDIA_COLLISION", "reason": f"Different media types ({d_kind} vs {l_kind}); merge as missing instead of replacing"}

    if d_kind == "image":
        res = inspect_image_pair(drive_path, local_path, is_picasa)
        return {**base, **res}
    if d_kind == "video":
        res = inspect_video_pair(drive_path, local_path)
        return {**base, **res}
    return {**base, "status": "ERROR_REVIEW", "reason": f"Unsupported media kind: {d_kind}"}


def cmd_analyze_bq(archive_dir: Path, log_dir: Path) -> int:
    bq_dir = archive_dir / "FROM_GDRIVE" / "better_quality"
    if not bq_dir.is_dir():
        raise SystemExit(f"ERROR: Not found: {bq_dir}")

    print(f"Indexing {archive_dir} ...")
    by_name, by_stem, locked_names = index_archive(archive_dir)
    drive_files = sorted(p for p in bq_dir.rglob("*") if p.is_file())
    print(f"Analyzing {len(drive_files)} better_quality candidate files...")

    img_items: List[Tuple[Path, Path]] = []
    vid_items: List[Tuple[Path, Path]] = []
    other_items: List[Tuple[Path, Path]] = []
    for p in drive_files:
        if p.suffix.lower() in VIDEO_EXTS:
            vid_items.append((bq_dir, p))
        elif p.suffix.lower() in IMAGE_EXTS:
            img_items.append((bq_dir, p))
        else:
            other_items.append((bq_dir, p))

    results: List[dict] = []
    with ThreadPoolExecutor(max_workers=6) as pool:
        futs = [pool.submit(analyze_single_bq, it, by_name, by_stem, locked_names, archive_dir) for it in (img_items + other_items)]
        for idx, fut in enumerate(as_completed(futs), 1):
            results.append(fut.result())
            if idx % 1000 == 0:
                print(f"  Images processed: {idx}/{len(img_items) + len(other_items)}")

    with ThreadPoolExecutor(max_workers=4) as pool:
        futs = [pool.submit(analyze_single_bq, it, by_name, by_stem, locked_names, archive_dir) for it in vid_items]
        for idx, fut in enumerate(as_completed(futs), 1):
            results.append(fut.result())
            if idx % 100 == 0:
                print(f"  Videos processed: {idx}/{len(vid_items)}")

    results.sort(key=lambda r: r["drive_rel"])
    write_analysis_outputs(results, log_dir)
    return 0


def write_analysis_outputs(results: List[dict], log_dir: Path) -> None:
    counts = Counter(r["status"] for r in results)
    sizes = Counter()
    for r in results:
        sizes[r["status"]] += r["drive_size"]

    log_dir.mkdir(parents=True, exist_ok=True)
    json_path = log_dir / "better-quality-analysis.json"
    json_path.write_text(
        json.dumps(
            {
                "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "counts": dict(counts),
                "items": results,
            },
            indent=2,
        ),
        encoding="utf-8",
    )

    lines = [
        "# `FROM_GDRIVE/better_quality` Intelligent Triage Report",
        "",
        f"- **Total analyzed:** {len(results)}",
    ]
    for status, cnt in counts.most_common():
        gib = sizes[status] / (1024 ** 3)
        lines.append(f"- **{status}:** {cnt} files ({gib:.2f} GiB)")

    sections = (
        "UPGRADE_IMAGE",
        "UPGRADE_VIDEO",
        "MISSING_MEDIA_COLLISION",
        "COLOR_OR_EDIT_REVIEW",
        "PICASA_ORIGINAL_REVIEW",
        "LOCKED_FOLDER_SKIP",
        "UNMATCHED_REVIEW",
        "VISUAL_MISMATCH_REVIEW",
        "VIDEO_MISMATCH_REVIEW",
        "ERROR_REVIEW",
    )
    for section in sections:
        subset = [r for r in results if r["status"] == section]
        if not subset:
            continue
        lines.append("")
        lines.append(f"## {section} ({len(subset)} total, showing up to 25)")
        for r in sorted(subset, key=lambda x: x["drive_size"] - x.get("local_size", 0), reverse=True)[:25]:
            l_info = f" -> `{r.get('local_rel')}` ({r.get('local_size', 0):,} B)" if "local_rel" in r else ""
            lines.append(f"- `{r['drive_rel']}` ({r['drive_size']:,} B){l_info} | {r['reason']}")

    report_path = log_dir / "better-quality-report.md"
    report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Analysis complete: {report_path}")
    for status, cnt in counts.most_common():
        print(f"  {status}: {cnt}")


def cmd_refine_mismatches(archive_dir: Path, log_dir: Path) -> int:
    analysis_path = log_dir / "better-quality-analysis.json"
    if not analysis_path.is_file():
        raise SystemExit(f"ERROR: {analysis_path} not found. Run --analyze-better-quality first.")

    data = json.loads(analysis_path.read_text(encoding="utf-8"))
    results = data["items"]

    print(f"Indexing {archive_dir} for mismatch refinement...")
    _, by_stem, _ = index_archive(archive_dir)

    refined_img = 0
    refined_vid = 0

    for r in results:
        if r["status"] == "VISUAL_MISMATCH_REVIEW":
            dp = Path(r["drive_path"])
            if not dp.is_file():
                continue
            with Image.open(dp) as im:
                d_img = ImageOps.exif_transpose(im).convert("RGB")
                dw, dh = d_img.size
                d_md5 = hashlib.md5(d_img.tobytes()).hexdigest()
                d_dh = dhash64(d_img)
            d_sz = r["drive_size"]
            d_px = dw * dh
            ar_d = dw / max(dh, 1)

            cands = by_stem.get(norm_stem(dp.name), [])
            best = None
            identical = None
            for lp, lsz in cands:
                if lp.suffix.lower() not in IMAGE_EXTS and media_kind(lp) != "image":
                    continue
                try:
                    with Image.open(lp) as lim:
                        l_img = ImageOps.exif_transpose(lim).convert("RGB")
                        lw, lh = l_img.size
                        l_md5 = hashlib.md5(l_img.tobytes()).hexdigest()
                        if (dw, dh) == (lw, lh) and d_md5 == l_md5:
                            identical = (lp, lsz, lw, lh)
                            break
                        dist = hamming64(d_dh, dhash64(l_img))
                        mae = rgb_mae64(d_img, l_img)
                        ar_l = lw / max(lh, 1)
                        ar_diff = abs(ar_d - ar_l) / max(ar_d, ar_l)
                        if best is None or (dist, mae) < (best[2], best[3]):
                            best = (lp, lsz, dist, mae, ar_diff, lw, lh)
                except Exception:
                    continue

            if identical is not None:
                lp, lsz, lw, lh = identical
                r.update(
                    {
                        "status": "IDENTICAL_PIXELS_HEADER_ONLY",
                        "local_path": str(lp),
                        "local_rel": str(lp.relative_to(archive_dir)),
                        "local_size": lsz,
                        "drive_dims": [dw, dh],
                        "local_dims": [lw, lh],
                        "reason": "Exact decoded RGB match found among same-stem archive files",
                    }
                )
            elif best is not None and best[2] <= 8 and best[3] <= 14.0 and best[4] <= 0.03:
                lp, lsz, dist, mae, ar_diff, lw, lh = best
                l_px = lw * lh
                status = "UPGRADE_IMAGE" if (d_px > l_px or (d_px == l_px and d_sz >= lsz * 1.08)) else "MARGINAL_IMAGE_SKIP"
                r.update(
                    {
                        "status": status,
                        "local_path": str(lp),
                        "local_rel": str(lp.relative_to(archive_dir)),
                        "local_size": lsz,
                        "drive_dims": [dw, dh],
                        "local_dims": [lw, lh],
                        "dhash_dist": dist,
                        "mae64": round(mae, 2),
                        "aspect_diff": round(ar_diff, 4),
                        "reason": "Visual match found across same-stem candidates",
                    }
                )
            elif best is not None and best[2] <= 8 and best[4] <= 0.05:
                lp, lsz, dist, mae, ar_diff, lw, lh = best
                r.update(
                    {
                        "status": "COLOR_OR_EDIT_REVIEW",
                        "local_path": str(lp),
                        "local_rel": str(lp.relative_to(archive_dir)),
                        "local_size": lsz,
                        "drive_dims": [dw, dh],
                        "local_dims": [lw, lh],
                        "dhash_dist": dist,
                        "mae64": round(mae, 2),
                        "aspect_diff": round(ar_diff, 4),
                        "reason": "Same composition (dHash<=8) with color/exposure edit at same resolution",
                    }
                )
            else:
                r["status"] = "MISSING_MEDIA_COLLISION"
                r["reason"] = "Distinct photo collided on camera/numeric filename; merge as missing"
            refined_img += 1

        elif r["status"] == "VIDEO_MISMATCH_REVIEW":
            dv = r.get("drive_video") or {}
            lv = r.get("local_video") or {}
            dp = Path(r["drive_path"])
            lp = Path(r.get("local_path", ""))
            if (
                dp.name.lower() == lp.name.lower()
                and dv.get("width") == lv.get("width")
                and dv.get("height") == lv.get("height")
                and abs(float(dv.get("duration", 0)) - float(lv.get("duration", 0))) <= 0.5
                and int(dv.get("bit_rate", 0)) >= int(lv.get("bit_rate", 1)) * 2.0
            ):
                r["status"] = "UPGRADE_VIDEO"
                r["reason"] = "Exact filename video with matching dims/duration and >=2x bitrate"
                refined_vid += 1

    print(f"Refined {refined_img} image mismatch(es) and {refined_vid} video mismatch(es).")
    write_analysis_outputs(results, log_dir)
    return 0


def copy_missing_exif_tags(backup_path: Path, target_path: Path) -> None:
    if target_path.suffix.lower() not in {".jpg", ".jpeg", ".tif", ".tiff"}:
        return
    try:
        out = subprocess.check_output(
            ["exiftool", "-j", "-DateTimeOriginal", "-CreateDate", "-GPSLatitude", str(target_path), str(backup_path)],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        arr = json.loads(out)
        if len(arr) != 2:
            return
        t_meta, b_meta = arr
        tag_args = []
        for tag in ("DateTimeOriginal", "CreateDate"):
            tv = str(t_meta.get(tag) or "")
            if (not tv or tv.startswith("0000")) and b_meta.get(tag):
                tag_args.append(f"-{tag}<{tag}")
        if not t_meta.get("GPSLatitude") and b_meta.get("GPSLatitude"):
            tag_args.append("-GPS*<GPS*")
        if tag_args:
            subprocess.run(
                ["exiftool", "-q", "-overwrite_original", "-TagsFromFile", str(backup_path), *tag_args, str(target_path)],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
    except Exception:
        pass


def cmd_apply_bq(archive_dir: Path, log_dir: Path) -> int:
    analysis_path = log_dir / "better-quality-analysis.json"
    if not analysis_path.is_file():
        raise SystemExit(f"ERROR: Run --analyze-better-quality first ({analysis_path} missing).")

    data = json.loads(analysis_path.read_text(encoding="utf-8"))
    candidates = [r for r in data["items"] if r["status"] in ("UPGRADE_IMAGE", "UPGRADE_VIDEO")]

    best_by_local: Dict[str, dict] = {}
    for r in candidates:
        lp = r["local_path"]
        prev = best_by_local.get(lp)
        if prev is None:
            best_by_local[lp] = r
            continue
        # Prefer non-.picasaoriginals, then higher pixel area, then larger file
        r_dims = r.get("drive_dims") or [r.get("drive_video", {}).get("width", 0), r.get("drive_video", {}).get("height", 0)]
        p_dims = prev.get("drive_dims") or [prev.get("drive_video", {}).get("width", 0), prev.get("drive_video", {}).get("height", 0)]
        r_key = (not r["is_picasa"], r_dims[0] * r_dims[1], r["drive_size"])
        p_key = (not prev["is_picasa"], p_dims[0] * p_dims[1], prev["drive_size"])
        if r_key > p_key:
            best_by_local[lp] = r

    replaced_root = archive_dir / "_Replaced_Lower_Quality"
    log_lines = []
    applied = 0

    for lp_str, r in sorted(best_by_local.items()):
        local_path = Path(lp_str)
        drive_path = Path(r["drive_path"])
        if not local_path.is_file() or not drive_path.is_file():
            continue

        orig_stat = local_path.stat()
        backup_path = replaced_root / r["local_rel"]
        backup_path.parent.mkdir(parents=True, exist_ok=True)
        if backup_path.exists():
            backup_path = backup_path.with_name(f"{backup_path.stem}_{int(datetime.datetime.now().timestamp())}{backup_path.suffix}")

        shutil.move(str(local_path), str(backup_path))
        shutil.copy2(str(drive_path), str(local_path))
        copy_missing_exif_tags(backup_path, local_path)
        os.utime(local_path, (orig_stat.st_atime, orig_stat.st_mtime))

        applied += 1
        log_lines.append(f"{r['status']}\t{r['local_rel']}\told={r['local_size']}\tnew={r['drive_size']}\tsrc={r['drive_rel']}\tbackup={backup_path}")

    log_path = log_dir / "better-quality-applied.log"
    log_path.write_text("\n".join(log_lines) + ("\n" if log_lines else ""), encoding="utf-8")
    print(f"Applied {applied} quality upgrades into {archive_dir / 'ALL_PHOTOS'}.")
    print(f"Replaced lower-quality copies archived under: {replaced_root}")
    print(f"Log written to: {log_path}")
    return 0


def batch_exif_dates(paths: List[Path]) -> Dict[str, dict]:
    result: Dict[str, dict] = {}
    batch_size = 150
    for i in range(0, len(paths), batch_size):
        chunk = paths[i : i + batch_size]
        try:
            out = subprocess.check_output(
                ["exiftool", "-j", "-DateTimeOriginal", "-CreateDate", "-MediaCreateDate", "-TrackCreateDate", *(str(p) for p in chunk)],
                text=True,
                stderr=subprocess.DEVNULL,
            )
            for item in json.loads(out):
                result[item["SourceFile"]] = item
        except Exception:
            continue
    return result


def parse_exif_ym_ts(meta: dict) -> Optional[Tuple[str, str, str]]:
    for key in ("DateTimeOriginal", "CreateDate", "MediaCreateDate", "TrackCreateDate"):
        val = str(meta.get(key) or "").strip()
        m = re.match(r"^(\d{4}):(\d{2}):(\d{2})[ T](\d{2}:\d{2}:\d{2})", val)
        if m and m.group(1) != "0000" and m.group(2) != "00":
            return m.group(1), m.group(2), f"{m.group(1)}:{m.group(2)}:{m.group(3)} {m.group(4)}"
    return None


def resolve_missing_date_and_album(
    rel_parts: Tuple[str, ...],
    file_path: Path,
    meta: dict,
    overrides: Dict[str, dict],
    override_idx: int,
) -> Tuple[str, str, str, bool, Optional[str], Optional[str]]:
    """Return (year, month, exif_ts, needs_exif_write, album_name, description)."""
    name = file_path.name
    album: Optional[str] = None
    for part in rel_parts[:-1]:
        if YEAR_DIR_RE.match(part) or MONTH_DIR_RE.match(part) or part in ("19..", ".picasaoriginals"):
            continue
        album = part

    rel_key = "/".join(rel_parts)
    rule = overrides.get(rel_key) or overrides.get(name)
    if rule is None:
        for part in rel_parts[:-1]:
            if part in overrides:
                rule = overrides[part]
                break
    if rule:
        oy = str(rule["year"]).zfill(4)
        om = str(rule["month"]).zfill(2)
        sec = override_idx % 60
        minute = (override_idx // 60) % 60
        o_album = rule.get("album", album)
        o_desc = rule.get("description")
        return oy, om, f"{oy}:{om}:01 12:{minute:02d}:{sec:02d}", True, o_album, o_desc

    parsed = parse_exif_ym_ts(meta)
    if parsed:
        y, m, ts = parsed
        return y, m, ts, False, album, None

    # Filename date pattern
    fm = FNAME_DATE_RE.search(name)
    if fm:
        y, m, d = fm.group(1), fm.group(2), fm.group(3)
        st = file_path.stat()
        dt = datetime.datetime.fromtimestamp(st.st_mtime)
        return y, m, f"{y}:{m}:{d} {dt:%H:%M:%S}", True, album, None

    em = EPOCH_MS_RE.search(name)
    if em:
        dt = datetime.datetime.fromtimestamp(int(em.group(1)))
        return f"{dt:%Y}", f"{dt:%m}", dt.strftime("%Y:%m:%d %H:%M:%S"), True, album, None

    # Drive folder path
    path_y: Optional[str] = None
    path_m: Optional[str] = None
    for part in rel_parts[:-1]:
        if YEAR_DIR_RE.match(part):
            path_y = part
        elif path_y and MONTH_DIR_RE.match(part) and not path_m:
            path_m = part
    if path_y:
        pm = path_m or "01"
        return path_y, pm, f"{path_y}:{pm}:01 12:00:00", True, album, None

    dt = datetime.datetime.fromtimestamp(file_path.stat().st_mtime)
    return f"{dt:%Y}", f"{dt:%m}", dt.strftime("%Y:%m:%d %H:%M:%S"), False, album, None


def cmd_merge_missing(archive_dir: Path, log_dir: Path, upload_stage_dir: Path, date_overrides_path: Optional[Path] = None) -> int:
    overrides: Dict[str, dict] = {}
    if date_overrides_path and date_overrides_path.is_file():
        overrides = json.loads(date_overrides_path.read_text(encoding="utf-8"))

    missing_dir = archive_dir / "FROM_GDRIVE" / "missing"
    all_photos = archive_dir / "ALL_PHOTOS"
    albums_dir = archive_dir / "Albums"
    albums_dir.mkdir(parents=True, exist_ok=True)

    sources: List[Tuple[Path, Path]] = []
    if missing_dir.is_dir():
        for p in sorted(missing_dir.rglob("*")):
            if p.is_file():
                sources.append((p, p.relative_to(missing_dir)))

    analysis_path = log_dir / "better-quality-analysis.json"
    if analysis_path.is_file():
        data = json.loads(analysis_path.read_text(encoding="utf-8"))
        for r in data["items"]:
            if r["status"] == "MISSING_MEDIA_COLLISION":
                p = Path(r["drive_path"])
                if p.is_file():
                    sources.append((p, Path(r["drive_rel"])))

    if not sources:
        print("No missing files found to merge.")
        return 0

    # Skip .picasaoriginals only if a matching non-picasa file exists in the same source batch
    non_picasa_names = {p.name.lower() for p, rel in sources if ".picasaoriginals" not in rel.parts}
    filtered_sources: List[Tuple[Path, Path]] = []
    skipped_picasa = []
    for p, rel in sources:
        if ".picasaoriginals" in rel.parts and p.name.lower() in non_picasa_names:
            skipped_picasa.append(str(rel))
            continue
        filtered_sources.append((p, rel))

    exif_map = batch_exif_dates([p for p, _ in filtered_sources])

    if upload_stage_dir.exists():
        shutil.rmtree(upload_stage_dir)
    upload_stage_dir.mkdir(parents=True, exist_ok=True)

    override_idx = 0
    merged = 0
    dedup_skipped = 0
    symlinks_created = 0
    stage_links = 0
    report_rows: List[str] = []

    for src, rel in filtered_sources:
        override_idx += 1
        y, m, exif_ts, needs_exif, album, desc = resolve_missing_date_and_album(
            rel.parts, src, exif_map.get(str(src), {}), overrides, override_idx
        )

        # Ensure extension for any extensionless JPEG
        dst_name = src.name
        if not src.suffix and media_kind(src) == "image":
            dst_name = f"{src.name}.jpg"

        target_dir = all_photos / y / m
        target_dir.mkdir(parents=True, exist_ok=True)
        dst = target_dir / dst_name

        src_hash = sha256_file(src)
        already_canonical: Optional[Path] = None
        if dst.exists():
            if sha256_file(dst) == src_hash:
                dedup_skipped += 1
                already_canonical = dst
            else:
                dst = target_dir / f"{dst.stem}_{src_hash[:8]}{dst.suffix}"

        if already_canonical is None:
            dt_obj = datetime.datetime.strptime(exif_ts, "%Y:%m:%d %H:%M:%S")
            epoch_ts = dt_obj.timestamp()

            if src.suffix.lower() in {".mkv", ".avi"} and needs_exif:
                iso_ts = dt_obj.strftime("%Y-%m-%dT%H:%M:%SZ")
                rc = subprocess.run(
                    ["ffmpeg", "-y", "-v", "error", "-i", str(src), "-c", "copy", "-map", "0", "-metadata", f"creation_time={iso_ts}", str(dst)],
                    check=False,
                ).returncode
                if rc != 0 or not dst.is_file():
                    shutil.copy2(str(src), str(dst))
            else:
                shutil.copy2(str(src), str(dst))
                if needs_exif and dst.suffix.lower() in {".jpg", ".jpeg", ".mp4", ".mov", ".m4v", ".png", ".tif", ".tiff"}:
                    et_args = [f"-DateTimeOriginal={exif_ts}", f"-CreateDate={exif_ts}"]
                    if dst.suffix.lower() in {".mp4", ".mov", ".m4v"}:
                        et_args += [f"-MediaCreateDate={exif_ts}", f"-TrackCreateDate={exif_ts}"]
                    if desc:
                        et_args.append(f"-ImageDescription={desc}")
                    subprocess.run(
                        ["exiftool", "-q", "-overwrite_original", *et_args, str(dst)],
                        check=False,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )

            os.utime(dst, (epoch_ts, epoch_ts))
            merged += 1
            canonical = dst
        else:
            canonical = already_canonical

        if album:
            alb_dir = albums_dir / album
            alb_dir.mkdir(parents=True, exist_ok=True)
            link_path = alb_dir / canonical.name
            if link_path.is_symlink() or link_path.exists():
                if not (link_path.is_symlink() and link_path.resolve() == canonical.resolve()):
                    link_path = alb_dir / f"{canonical.stem}_{src_hash[:6]}{canonical.suffix}"
            if not link_path.exists() and not link_path.is_symlink():
                link_path.symlink_to(os.path.relpath(canonical, start=alb_dir))
                symlinks_created += 1

        # Stage hardlink for Google Photos upload
        stage_dir = (upload_stage_dir / album) if album else (upload_stage_dir / "_NO_ALBUM" / f"{y}-{m}")
        stage_dir.mkdir(parents=True, exist_ok=True)
        stage_dst = stage_dir / canonical.name
        if stage_dst.exists():
            stage_dst = stage_dir / f"{canonical.stem}_{src_hash[:6]}{canonical.suffix}"
        os.link(canonical, stage_dst)
        stage_links += 1

        report_rows.append(f"- `{rel}` -> `ALL_PHOTOS/{y}/{m}/{canonical.name}`" + (f" (Album: `{album}`)" if album else ""))

    report_lines = [
        "# Google Drive Missing Media Merge Report",
        "",
        f"- **Source items processed:** {len(filtered_sources)}",
        f"- **Newly copied into `ALL_PHOTOS/`:** {merged}",
        f"- **Exact SHA-256 duplicates skipped:** {dedup_skipped}",
        f"- **Album symlinks created in `Albums/`:** {symlinks_created}",
        f"- **Hardlinks staged in `{upload_stage_dir}`:** {stage_links}",
        f"- **Skipped `.picasaoriginals` duplicates:** {len(skipped_picasa)}",
        "",
        "## Staged Upload Folders",
    ]
    for sub in sorted(upload_stage_dir.iterdir()):
        cnt = sum(1 for f in sub.rglob("*") if f.is_file())
        report_lines.append(f"- `{sub.name}`: {cnt} files")
    report_lines.append("")
    report_lines.append("## Sample Merged Items (First 40)")
    report_lines.extend(report_rows[:40])

    rep_path = log_dir / "missing-merge-report.md"
    rep_path.write_text("\n".join(report_lines) + "\n", encoding="utf-8")
    print(f"Missing merge complete: merged={merged}, dedup_skipped={dedup_skipped}, symlinks={symlinks_created}, staged={stage_links}")
    print(f"Report written to: {rep_path}")
    return 0


def main() -> int:
    repo_dir = Path(__file__).resolve().parent.parent
    default_archive = os.environ.get("ARCHIVE_DIR") or "/mnt/photos-backup/archive"
    default_staging = os.environ.get("STAGING_DIR") or str(Path(default_archive).parent / "staging")

    parser = argparse.ArgumentParser(description="Analyze & apply Drive better_quality upgrades and merge missing media.")
    parser.add_argument("--archive-dir", default=default_archive, help="Local archive root (default: $ARCHIVE_DIR)")
    parser.add_argument("--log-dir", default=str(repo_dir / "logs"), help="Directory for reports and logs")
    parser.add_argument("--upload-stage-dir", default=str(Path(default_staging) / "upload_to_gphotos"), help="Hardlink staging dir for Google Photos upload")
    parser.add_argument("--date-overrides", help="Optional JSON mapping filename/folder/relpath to {year, month, album, description}")
    parser.add_argument("--analyze-better-quality", action="store_true")
    parser.add_argument("--refine-mismatches", action="store_true")
    parser.add_argument("--apply-better-quality", action="store_true")
    parser.add_argument("--merge-missing", action="store_true")
    args = parser.parse_args()

    archive_dir = Path(args.archive_dir)
    log_dir = Path(args.log_dir)
    upload_stage_dir = Path(args.upload_stage_dir)
    overrides_path = Path(args.date_overrides) if args.date_overrides else None

    if args.analyze_better_quality:
        return cmd_analyze_bq(archive_dir, log_dir)
    if args.refine_mismatches:
        return cmd_refine_mismatches(archive_dir, log_dir)
    if args.apply_better_quality:
        return cmd_apply_bq(archive_dir, log_dir)
    if args.merge_missing:
        return cmd_merge_missing(archive_dir, log_dir, upload_stage_dir, overrides_path)
    parser.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
