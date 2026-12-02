# Detailed User Guide

Complete walkthrough for deploying, running, and maintaining the Google Photos continuous local backup suite.

---

## 1. Architecture Overview

Since March 31, 2025, Google removed `photoslibrary.readonly` and full-library search APIs, meaning traditional API sync clients can no longer list your entire Google Photos library. This pipeline avoids that restriction using a two-phase design:

1. **Phase 1 — Historical Baseline (Google Takeout → GPTH Neo):**
   - Exports your full library (including original metadata `.json` sidecars, named albums, Archive, Trash, and **Locked folder**).
   - **GPTH Neo** merges `.json` dates & GPS coordinates into EXIF headers via `exiftool`, eliminates Takeout duplicate album copies, and writes:
     - `ARCHIVE_DIR/ALL_PHOTOS/YYYY/MM/` (single canonical copy per photo/video)
     - `ARCHIVE_DIR/Albums/<Album Name>/` (relative symlinks to `../../ALL_PHOTOS/YYYY/MM/...`)
2. **Phase 2 — Continuous Incremental Pull (`gphotos-cdp`):**
   - Runs headless Chromium via Docker (`davidecavestro/gphotos-cdp`) using a persistent Chrome profile.
   - Walks from a saved checkpoint (`.lastdone`) toward newer uploads and invokes `scripts/save.sh`, which inspects EXIF / filenames / mtime and deduplicates via SHA-256 into `ALL_PHOTOS/YYYY/MM/`.
3. **Ongoing Maintenance & Audits:**
   - **Album/Deletion Reconciliation:** Periodically compares a fresh Takeout (or manifest) against your local archive so new/renamed albums update symlinks while deletions require explicit human confirmation.
   - **Google Drive Media Audit (`rclone`):** Identifies legacy Drive photo folders that may contain missing files or higher-resolution originals than Google Photos compressed copies.
   - **Locked Folder Encryption (`gocryptfs`):** Converts the plaintext `Special Folders/Locked folder` directory into an encrypted vault with auto-lock on idle.

---

## 2. Prerequisites & Storage Layout

### Required Packages (Ubuntu / Debian)
```bash
sudo apt update
sudo apt install -y \
  docker.io docker-compose-v2 \
  python3 unzip libimage-exiftool-perl \
  curl rsync gocryptfs
```
Optionally install [rclone](https://rclone.org/install/) if pulling Takeout from Google Drive or auditing Drive folders.

Ensure your user can run Docker without `sudo`:
```bash
sudo usermod -aG docker "$USER"
# Log out and back in, then test:
docker ps
```

### GPTH Neo Binary
Download the Linux x86_64 release of **Google Photos Takeout Helper (GPTH Neo)** (`v6.x`) and place the executable at:
```bash
mkdir -p ~/gphotos-backup/bin
# Download `gpth` release binary into ~/gphotos-backup/bin/gpth
chmod +x ~/gphotos-backup/bin/gpth
```

### Filesystem Requirements
- **Use a native Linux filesystem** (`ext4`, `Btrfs`, or `ZFS`) for `ARCHIVE_DIR`.
- **Avoid `NTFS` or `exFAT`**: they break POSIX permissions (`chmod 700` on Locked Folder) and fail or degrade relative symlinks used by `Albums/`.
- **Peak Phase 1 disk space:** Plan for roughly **2×** your library size while unpacking Takeout (`.zip` parts + unpacked staging + final `ALL_PHOTOS/`), then reclaim staging space once verified.
- **External disk `/etc/fstab` mount (recommended):**
  ```fstab
  UUID=<YOUR_FS_UUID> /mnt/photos-backup ext4 defaults,noatime,nofail,x-systemd.device-timeout=15s 0 2
  ```

---

## 3. Configuration (`.env`)

Copy `.env.example` to `.env`:
```bash
cd ~/gphotos-backup
cp .env.example .env
```

Edit `.env`:
- `ARCHIVE_DIR`: Final archive destination (e.g. `/mnt/photos-backup/archive`).
- `STAGING_DIR`: Temporary zip/extraction folder (e.g. `/mnt/photos-backup/staging`).
- `MOUNT_POINT`: Mount point checked by scripts before running (`mountpoint -q "$MOUNT_POINT"`). Set empty (`MOUNT_POINT=`) only if storing on your root filesystem.
- `TZ`: Container timezone (e.g. `America/New_York` or `UTC`).
- `PUID` / `PGID`: Usually `id -u` and `id -g` (typically `1000`).
- `GPHOTOS_CDP_ARGS`: Keep empty in normal operation; temporarily set `-start <URL>` only during cutover (Section 5).
- `IGNORE_REGEX`: Optional bash extended regex of filenames to skip (e.g. `^\.trashed`).

---

## 4. Initial Bootstrap: 3 Starting Options (`scripts/0_start.sh`)

Run `./scripts/0_start.sh` with no flags for an interactive menu, or pass `--mode`:

### Option 1 — Manual Takeout Download (`--mode manual-takeout`)
Best when exporting via **Send download link via email** (uses **0 GB** Drive quota) on [Google Takeout](https://takeout.google.com/) (`.zip`, **50 GB** chunks, **Google Photos → All photo albums included**).
- Either download the `.zip` files in Chrome into `$STAGING_DIR/zips` and run:
  ```bash
  ./scripts/0_start.sh --mode manual-takeout --already-downloaded
  ```
- Or paste a Chrome DevTools **Copy as cURL (bash)** request to `/mnt/photos-backup/staging/curl.txt` (`chmod 600`):
  ```bash
  ./scripts/0_start.sh --mode manual-takeout \
    --from-curl /mnt/photos-backup/staging/curl.txt \
    --parts 28
  rm -f /mnt/photos-backup/staging/curl.txt
  ```
- Or provide a Takeout URL list (`urls.txt`) + exported Netscape browser `cookies.txt` (`chmod 600`):
  ```bash
  ./scripts/0_start.sh --mode manual-takeout \
    --urls /mnt/photos-backup/staging/urls.txt \
    --cookies /mnt/photos-backup/staging/cookies.txt
  rm -f /mnt/photos-backup/staging/cookies.txt
  ```

### Option 2 — Automated Takeout Download from Google Drive (`--mode gdrive-takeout`)
Best when exporting via **Add to Drive** on [Google Takeout](https://takeout.google.com/) and `rclone` (`gdrive:`) is configured:
```bash
./scripts/0_start.sh --mode gdrive-takeout \
  --remote "gdrive:Takeout" \
  --transfers 2 \
  --parallel-unpack
```
This calls [scripts/1b_download_takeout_gdrive.sh](scripts/1b_download_takeout_gdrive.sh), optionally verifies and unpacks completed `.zip` parts in the background via [scripts/unpack_ready_zips.sh](scripts/unpack_ready_zips.sh), and runs [scripts/2_ingest_takeout.sh](scripts/2_ingest_takeout.sh) `--skip-extract`.

### Option 3 — No Takeout at All (`--mode no-takeout`)
> **Why `gphotos-cdp` instead of `rclone googlephotos`:** Google removed `photoslibrary.readonly` on March 31, 2025, so `rclone` can no longer list full personal Google Photos libraries. Named album symlinks (`Albums/`) and Trash/Locked Folder exports still require Takeout (Options 1 or 2), whereas Option 3 builds `ALL_PHOTOS/YYYY/MM/` without Takeout.

```bash
# Optionally import a Google Drive media folder first, then crawl Google Photos from day 1:
./scripts/0_start.sh --mode no-takeout --gdrive-media "gdrive:Photos"

# Or crawl Google Photos only from the very oldest photo:
./scripts/0_start.sh --mode no-takeout
```
This calls [scripts/1c_bootstrap_no_takeout.sh](scripts/1c_bootstrap_no_takeout.sh), routes any imported Drive media through [scripts/save.sh](scripts/save.sh) (EXIF/date sorting + SHA-256 deduplication), runs browser login if needed, and starts `gphotos-cdp` with no `-start` anchor (`cdp-state/.lastdone` checkpoints progress across runs).

### Verify Phase 1 Output & Reclaim Staging Space (Options 1 & 2)
```bash
du -sh /mnt/photos-backup/archive/ALL_PHOTOS
find /mnt/photos-backup/archive/ALL_PHOTOS -type f | wc -l
find /mnt/photos-backup/archive/Albums -mindepth 1 -maxdepth 1 -type d | wc -l
```

Only after verifying everything is intact:
```bash
rm -rf /mnt/photos-backup/staging/extracted/*
# Delete Takeout zips once you are ready (note: zips contain an unencrypted copy of Locked folder)
```

---

## 5. Phase 2: Continuous Incremental Sync (`gphotos-cdp`)

### Step 5.1 — One-Time Login
```bash
./scripts/3_gphotos_auth.sh
```
- If Google Chrome/Chromium is installed locally on desktop Linux, it launches directly using `./cdp-profile`. Sign in to Google Photos and close the browser.
- On headless/SSH machines without host Chrome, it starts the `gphotos-auth` container; open **`https://127.0.0.1:3001`** (accept the self-signed local cert), sign in until Google Photos loads, then press **`Enter`** in the terminal.

> **Security Note:** `./cdp-profile` contains active Google session cookies. Never commit or share this directory.

### Step 5.2 — Anchor Cutover (Avoid Re-Downloading Your Whole Library)
If `cdp-state/.lastdone` is empty, `gphotos-cdp` starts from your oldest photo. To start right after your Takeout cutoff:
1. Open `https://photos.google.com/`, open a photo just before or around your Takeout cutoff date, and copy its URL (`https://photos.google.com/photo/<PHOTO_ID>`).
2. Temporarily set in `.env`:
   ```dotenv
   GPHOTOS_CDP_ARGS="-start https://photos.google.com/photo/<PHOTO_ID>"
   ```
3. Run once:
   ```bash
   ./scripts/4_gphotos_incremental.sh
   ```
4. Immediately clear `GPHOTOS_CDP_ARGS=""` in `.env` so future runs resume automatically from `cdp-state/.lastdone`.

### How `save.sh` Deduplicates & Sorts
For each downloaded item, [scripts/save.sh](scripts/save.sh):
1. Resolves year/month via `exiftool` (`DateTimeOriginal` → `CreateDate` → `MediaCreateDate` → `TrackCreateDate`), falling back to bounded `YYYYMMDD` patterns or 13-digit epoch millisecond filenames, then file `mtime`.
2. Computes SHA-256 against `$ARCHIVE_DIR/ALL_PHOTOS/YYYY/MM/<filename>`:
   - Identical SHA-256 → skips and deletes temporary file.
   - Different SHA-256 with same filename → saves as `<stem>_<8-hex-hash>.<ext>` instead of overwriting.

---

## 6. Automating with `systemd` User Timer

Enable lingering once so user timers run after reboot even without a logged-in desktop session:
```bash
sudo loginctl enable-linger "$USER"
```

Review [systemd/gphotos-sync.service](systemd/gphotos-sync.service) and [systemd/gphotos-sync.timer](systemd/gphotos-sync.timer):
- If storing on an external mounted disk, uncomment `# RequiresMountsFor=...` in `gphotos-sync.service` and set it to your `MOUNT_POINT`.
- Adjust `OnCalendar=` in `gphotos-sync.timer` (default: daily at `03:00`).

Install and start:
```bash
mkdir -p ~/.config/systemd/user
cp systemd/gphotos-sync.service systemd/gphotos-sync.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now gphotos-sync.timer
```

Monitor status and logs:
```bash
systemctl --user list-timers gphotos-sync.timer
journalctl --user -u gphotos-sync.service -n 50 --no-pager
ls -lt logs/
```

If headless authentication expires later (`Authentication not possible in -headless mode`), re-run `./scripts/3_gphotos_auth.sh` once and then `./scripts/4_gphotos_incremental.sh`.

---

## 7. Detecting Album Changes & Remote Deletions

Because `gphotos-cdp` only pulls new uploads into `ALL_PHOTOS/` and does not update `Albums/` or mirror deletions, use `5_reconcile_changes.sh` periodically against a fresh Takeout export (or JSON manifest):

1. **Save a baseline snapshot after Takeout ingest or changes:**
   ```bash
   ./scripts/5_reconcile_changes.sh --snapshot-save
   ```
2. **Inspect changes read-only against a newer extracted Takeout folder:**
   ```bash
   ./scripts/5_reconcile_changes.sh --check --remote-takeout /path/to/new_takeout
   ```
   This prints added/removed/modified albums and writes any files missing remotely into `logs/pending-removals-<timestamp>.txt` without deleting anything.
3. **Sync album symlinks safely (never touches `ALL_PHOTOS/`):**
   ```bash
   ./scripts/5_reconcile_changes.sh --apply-albums --remote-takeout /path/to/new_takeout
   ```
4. **Optionally quarantine approved deletions (moves files to `_Removed_Pending_Purge/`):**
   ```bash
   # Review logs/pending-removals-*.txt and edit out anything you want to keep locally first!
   ./scripts/5_reconcile_changes.sh --approve-removals logs/pending-removals-YYYYMMDD-HHMMSS.txt
   ```
   Files are moved into `ARCHIVE_DIR/_Removed_Pending_Purge/<timestamp>/` and dangling album symlinks are cleaned up; permanent deletion (`rm -rf`) stays entirely under your control.

---

## 8. Auditing & Backfilling Legacy Google Drive Photo Folders

If you also have older uploaded camera folders sitting in Google Drive outside Google Photos:

1. **Dump the remote inventory with MD5 checksums:**
   ```bash
   rclone lsjson -R --files-only --hash "gdrive:<Remote Folder>" > logs/drive-photos-inventory.json
   ```
2. **Audit against your local `ALL_PHOTOS/` and `Special Folders/`:**
   ```bash
   python3 scripts/6_audit_drive_photos.py \
     --inventory logs/drive-photos-inventory.json \
     --archive-dir /mnt/photos-backup/archive \
     --out-dir logs \
     --remote-label "Google Drive Archive"
   ```
3. **Inspect `logs/drive-audit-report.md`** before downloading:
   - `drive-missing.txt` — not matched by MD5, filename, or stem anywhere locally.
   - `drive-better-quality.txt` — strictly larger Drive file matched by filename/stem (**review carefully**: generic camera stems such as `FHD0022` or `FILE0002` can collide across unrelated years, so pull into a separate `FROM_GDRIVE/` folder rather than overwriting `ALL_PHOTOS/` blindly).
   - `drive-variants.txt` — smaller/equal different-MD5 variants left untouched for manual inspection.
4. **Pull safely into a separate directory, then run intelligent visual triage & merge:**
   ```bash
   mkdir -p /mnt/photos-backup/archive/FROM_GDRIVE/{missing,better_quality}
   rclone copy "gdrive:<Remote Folder>" /mnt/photos-backup/archive/FROM_GDRIVE/missing \
     --files-from logs/drive-missing.txt --transfers 2 --tpslimit 10
   rclone copy "gdrive:<Remote Folder>" /mnt/photos-backup/archive/FROM_GDRIVE/better_quality \
     --files-from logs/drive-better-quality.txt --transfers 2 --tpslimit 10

   # Pixel MD5 + dHash/MAE + ffprobe/ffmpeg triage:
   python3 scripts/triage_gdrive_media.py --archive-dir /mnt/photos-backup/archive --analyze-better-quality
   python3 scripts/triage_gdrive_media.py --archive-dir /mnt/photos-backup/archive --refine-mismatches
   python3 scripts/triage_gdrive_media.py --archive-dir /mnt/photos-backup/archive --apply-better-quality
   python3 scripts/triage_gdrive_media.py --archive-dir /mnt/photos-backup/archive --merge-missing

   # Upload staged missing media & albums back to Google Photos (via rclone gphotos: or Chrome):
   ./scripts/upload_missing_to_gphotos.sh
   ```

---

## 9. Protecting `"Locked folder"` with `gocryptfs`

Takeout exports Google Photos' Locked Folder in plaintext under `ARCHIVE_DIR/Special Folders/Locked folder`. To encrypt it at rest:

1. **Migrate plaintext into an encrypted vault:**
   ```bash
   ./scripts/migrate_locked_to_vault.sh
   ```
   This initializes `ARCHIVE_DIR/Special Folders/Locked_Vault.enc`, mounts it temporarily, copies all files via `rsync`, verifies file count and bit-for-bit `sha256sum` parity, and asks you to type `YES` before removing the plaintext directory.
   > **Save the printed `gocryptfs` Master Key in your password manager!**
2. **Day-to-day access (CLI or GNOME GUI shortcut):**
   ```bash
   ./scripts/unlock_vault.sh     # CLI unlock (auto-locks after 15m idle)
   ./scripts/unlock_vault_gui.sh # Native Zenity password dialog + opens file manager via xdg-open
   ./scripts/lock_vault.sh       # Immediately unmounts and locks
   ```
   To add **Unlock Locked Photos Vault** (with a right-click **Lock Vault Now** action) to your GNOME application launcher (`zenity` + `xdg-open` required):
   ```bash
   mkdir -p ~/.local/share/applications
   sed "s|/path/to/gphotos-backup|$PWD|g" desktop/gphotos-locked-vault.desktop.example \
     > ~/.local/share/applications/gphotos-locked-vault.desktop
   chmod 644 ~/.local/share/applications/gphotos-locked-vault.desktop
   update-desktop-database ~/.local/share/applications
   ```
3. **Also delete old Takeout `.zip` / staging files** once verified, as raw zips contain unencrypted copies of `"Locked folder"`.

> **Ubuntu / AppArmor & `/dev/fuse` notes:**
> - **Use a non-snap terminal:** Ubuntu's `fusermount3` AppArmor profile blocks FUSE mounts started inside snap-packaged terminals. Run the vault scripts from a standard terminal (GNOME Terminal, TTY, or SSH).
> - **`fuse` group permissions:** If `/dev/fuse` is `0660` (`root:fuse`), ensure your user belongs to `fuse` (`sudo usermod -aG fuse "$USER"` and re-login). The vault scripts also auto-activate `sg fuse` (with `-allow_other` on `0700` dirs) if your current desktop session hasn't picked up the `fuse` group yet.
