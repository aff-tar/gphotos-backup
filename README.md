# Google Photos Continuous Local Backup Suite

A practical, plain-folder backup pipeline for Google Photos designed around the post-March 2025 API reality (after Google deprecated `photoslibrary.readonly` and full-library search scopes).

Instead of locking media inside a database or third-party gallery app, this suite builds and maintains a standard Linux directory tree:

- `ARCHIVE_DIR/ALL_PHOTOS/YYYY/MM/` — one canonical copy of every photo and video with restored capture timestamps & GPS metadata
- `ARCHIVE_DIR/Albums/<Album Name>/` — relative symlinks pointing back to `../../ALL_PHOTOS/YYYY/MM/...`
- `ARCHIVE_DIR/Special Folders/Locked_Vault.enc/` — optional `gocryptfs` encrypted vault for your exported **Locked folder**

---

## Components & Script Inventory

| Component | Purpose |
| :--- | :--- |
| [scripts/0_start.sh](scripts/0_start.sh) | Unified bootstrap menu/CLI (`manual-takeout`, `gdrive-takeout`, or `no-takeout`) |
| [scripts/1_download_takeout.sh](scripts/1_download_takeout.sh) | Option 1 downloader: resumable Takeout fetch via `--from-curl` or Netscape `cookies.txt` |
| [scripts/1b_download_takeout_gdrive.sh](scripts/1b_download_takeout_gdrive.sh) | Option 2 downloader: automated `rclone` pull from Google Drive with optional parallel unpack |
| [scripts/1c_bootstrap_no_takeout.sh](scripts/1c_bootstrap_no_takeout.sh) | Option 3 bootstrap: optional `rclone` Drive media seed + `gphotos-cdp` full crawl from day 1 |
| [scripts/unpack_ready_zips.sh](scripts/unpack_ready_zips.sh) | Incremental `.zip` verifier & extractor (`unzip -tq` + `unzip -q -o`) tracked via `.extracted.manifest` |
| [scripts/2_ingest_takeout.sh](scripts/2_ingest_takeout.sh) | One-time historical ingest via **GPTH Neo** (`bin/gpth`) + `exiftool` into `ALL_PHOTOS/` and `Albums/` |
| [scripts/3_gphotos_auth.sh](scripts/3_gphotos_auth.sh) | Persistent Chromium login (`host Chrome` or containerized noVNC on `https://127.0.0.1:3001`) |
| [scripts/4_gphotos_incremental.sh](scripts/4_gphotos_incremental.sh) | Automated incremental sync runner (`davidecavestro/gphotos-cdp`) with `flock` and mount-point guards |
| [scripts/save.sh](scripts/save.sh) | `gphotos-cdp` per-item hook: EXIF/filename/mtime date sorting + SHA-256 deduplication |
| [scripts/5_reconcile_changes.sh](scripts/5_reconcile_changes.sh) & [scripts/reconcile_archive.py](scripts/reconcile_archive.py) | Album membership sync & read-only/approval-gated deletion quarantine (`_Removed_Pending_Purge/`) |
| [scripts/6_audit_drive_photos.py](scripts/6_audit_drive_photos.py) | Compares an `rclone lsjson` Google Drive media inventory against local `ALL_PHOTOS/` by MD5 and filename/stem |
| [scripts/triage_gdrive_media.py](scripts/triage_gdrive_media.py) & [upload_missing_to_gphotos.sh](scripts/upload_missing_to_gphotos.sh) | Visual/pixel/video triage of Drive upgrades (`--apply-better-quality`), missing merge (`--merge-missing`), and Google Photos upload staging |
| [scripts/migrate_locked_to_vault.sh](scripts/migrate_locked_to_vault.sh), [unlock_vault.sh](scripts/unlock_vault.sh), [unlock_vault_gui.sh](scripts/unlock_vault_gui.sh), [lock_vault.sh](scripts/lock_vault.sh) | Encrypts `Special Folders/Locked folder` into an idle-locking `gocryptfs` FUSE vault (CLI & Zenity GUI) |
| [desktop/gphotos-locked-vault.desktop.example](desktop/gphotos-locked-vault.desktop.example) | Desktop launcher shortcut template (`zenity` password dialog + `xdg-open` file manager) |
| [docker-compose.yml](docker-compose.yml) | Runs `davidecavestro/gphotos-cdp` (sync) and `lscr.io/linuxserver/chromium` (auth) |
| [systemd/gphotos-sync.service](systemd/gphotos-sync.service) & [systemd/gphotos-sync.timer](systemd/gphotos-sync.timer) | User `systemd` service/timer for unattended daily or weekly syncs |

---

## Quick Start

1. **Clone & configure:**
   ```bash
   git clone <YOUR_REPO_URL> ~/gphotos-backup
   cd ~/gphotos-backup
   cp .env.example .env
   chmod 755 scripts/*.sh scripts/*.py
   ```
2. **Edit `.env`** to set `ARCHIVE_DIR`, `STAGING_DIR`, `MOUNT_POINT`, `TZ`, `PUID`, and `PGID`.
3. **Install prerequisites:** `docker` (with Compose plugin), `python3`, `unzip`, `exiftool`, `rclone`, and `gocryptfs` (optional for Locked Folder vault), plus place the **GPTH Neo** Linux binary at `bin/gpth` (`chmod +x bin/gpth`) if using Option 1 or 2.
4. **Run the unified starter (`scripts/0_start.sh`)** and choose your starting option (or pass `--mode manual-takeout` / `--mode gdrive-takeout` / `--mode no-takeout`):
   ```bash
   ./scripts/0_start.sh
   ```
5. **Follow the full step-by-step instructions in [docs/USER_GUIDE.md](docs/USER_GUIDE.md).**

---

## Safety & Privacy Model

- **Zero secrets committed:** `.gitignore` excludes `.env`, `cdp-profile/` (live browser session cookies), `cdp-state/.lastdone`, `logs/`, `state/`, `staging/`, `archive/`, `cookies.txt`, `curl.txt`, and `urls.txt`.
- **Mount-point protection:** Setting `MOUNT_POINT` in `.env` prevents scripts from filling your internal OS disk if an external drive is unmounted.
- **No silent deletions:** Incremental sync only appends new/non-duplicate items, and [reconcile_archive.py](scripts/reconcile_archive.py) never deletes local photos automatically—missing-remote items require explicit `YES` confirmation and are moved to `_Removed_Pending_Purge/` first.
