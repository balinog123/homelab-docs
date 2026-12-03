# Proxmox VE backup & verified restore

> 🇭🇺 [Magyar változat](backup-and-restore.hu.md)

**Status (2026-12-03):**
- Phase 1 (manual trial, restore verification): done.
- Phase 2: done. The scheduled job, the copy to a second disk, Uptime Kuma alerting, the host configuration backup and the automated weekly restore test (first run 2026-12-03) are in place.
- Still open: a daily summary through a Discord bot, and migrating guests to the NVMe pool. The off-site backup is a separate topic.

## Contents

- [Environment](#environment)
- [Goals](#goals)
- [Choosing the backup target](#choosing-the-backup-target)
- [Implementation](#implementation)
- [Verification](#verification)
- [Scheduled job, second copy and alerting](#scheduled-job-second-copy-and-alerting)
- [Problems hit and how they were solved](#problems-hit-and-how-they-were-solved)
- [Next steps](#next-steps)

## Environment

| Component | Details |
|---|---|
| Hypervisor | Proxmox VE 9.2, single node |
| Guests | ~19 LXC containers, all unprivileged (Docker workloads, game servers, CI build/deploy, networking) |
| Guest storage | LVM-thin on a SATA SSD (`local-lvm`, 130 GB) and on an NVMe SSD (`nvme-data`, 1 TB) |
| Bulk storage | 2 × 1 TB SATA HDD (ext4), pooled with mergerfs for the media stack |
| Other | 2 TB external USB drive (NTFS) holding personal data |
| Monitoring | Uptime Kuma, Discord channels for info and alerts |

## Goals

1. Backups live on a **different physical disk** than the guests they protect.
2. If the backup disk is missing, the job must **fail loudly** and never silently fill the root disk.
3. A backup only counts once a **restore has been tested** and the restored service works.
4. Backup files must not be readable from other containers that can see the same disk.

## Choosing the backup target

| Option | Verdict | Reason |
|---|---|---|
| External USB drive (NTFS) | ❌ Rejected | The kernel's `ntfs3` driver reported the volume as needing `chkdsk`. The drive holds the only copy of irreplaceable personal data, so regular multi-GB writes through `ntfs3` were too risky. |
| RAID1 slice carved from both HDDs | ❌ Rejected | The ext4 partitions fill both disks and are 73–76 % used. Shrinking them means hours of offline `resize2fs` with risk to existing data. RAID1 also mirrors accidental deletions and corruption instantly. |
| Dedicated LV on the NVMe pool | ❌ Rejected | Same physical disk as the most important guests, so it would not survive a drive failure. |
| **Directory on each HDD** | ✅ Chosen | Stable internal SATA disks with enough free space. `vzdump` writes to disk 1 and an independent copy goes to disk 2 (phase 2). One HDD failure loses no backup, and unlike RAID, a bad or deleted file does not propagate automatically. |

## Implementation

### Storage definition

```bash
mkdir -p /mnt/disk1/pve-backup/dump
chmod 700 /mnt/disk1/pve-backup

pvesm add dir backup-disk1 \
  --path /mnt/disk1/pve-backup \
  --content backup \
  --is_mountpoint /mnt/disk1 \
  --create-base-path 0 \
  --prune-backups keep-last=3
```

| Option | Why |
|---|---|
| `--is_mountpoint /mnt/disk1` | Proxmox marks the storage offline unless the disk is actually mounted, so a missing disk causes an error instead of a write to the root filesystem. The guarded path is the mount point, while backups go to a subdirectory. |
| `--create-base-path 0` | Proxmox never creates the backup directory itself, so it cannot appear on the root disk under an unmounted mount point. |
| `chmod 700` | One container bind-mounts the whole media pool. Mode 700 keeps the backups unreadable from that container. |

### Temporary directory for unprivileged containers

Line added to `/etc/vzdump.conf`:

```
tmpdir: /var/tmp
```

See [problem 1](#1-permission-denied-when-backing-up-an-unprivileged-container) for the reason.

## Verification

### 1. Mount-point guard

The protection was tested on a throw-away `tmpfs` rather than by unmounting a disk in use:

```bash
mount -t tmpfs -o size=10M tmpfs /mnt/fake-mp
mkdir -p /mnt/fake-mp/pve-backup
pvesm add dir test-mp --path /mnt/fake-mp/pve-backup --content backup \
  --is_mountpoint /mnt/fake-mp --create-base-path 0
umount /mnt/fake-mp
vzdump 115 --storage test-mp --mode snapshot; echo "exit: $?"
```

| Check | Result |
|---|---|
| Storage status while mounted | `active` |
| Storage status after unmount | `inactive` |
| `vzdump` exit code | `255` (failed as intended) |
| Files written to the root disk | none |

### 2. Backup of a live container

The first test guest was a non-critical, running game server container (Docker + database).

```bash
vzdump 115 --storage backup-disk1 --mode snapshot --compress zstd
```

| Metric | Value |
|---|---|
| Data read | 6.2 GiB |
| Archive size (zstd) | 2.5 GB (~40 %) |
| Duration | 1 min 28 s (73 MiB/s, HDD target) |
| Guest downtime | none (LVM-thin snapshot mode) |

### 3. Restore to an isolated test ID

```bash
zstd -t "$ARCHIVE"                                   # archive integrity
pct restore 9115 "$ARCHIVE" --storage nvme-data --unprivileged 1
pct set 9115 --delete net0 --hostname fivem-restoretest --onboot 0
pct start 9115
```

The restored container keeps the original static IP and MAC address, so its network interface is **removed before the first start**. This avoids a conflict with the live guest.

| Check | Result |
|---|---|
| Archive integrity (`zstd -t`) | OK |
| Restore speed | 257 MiB/s (~25 s) |
| `systemctl is-system-running` | `running` |
| Config file checksum vs. live guest | identical (md5) |
| Application files | 2.1 GB on both, file count within 1 |
| Docker containers inside | both started, database `healthy` |

The database came back healthy from a backup taken while it was running. This confirms that the snapshot-mode backup is usable for this workload.

## Scheduled job, second copy and alerting

### Job

```bash
pvesh create /cluster/backup --id daily-lxc --schedule '04:00' \
  --storage backup-disk1 --vmid 100,104,105,111,113,114,115,116,118 \
  --mode snapshot --compress zstd --script /usr/local/bin/vzdump-hook.sh \
  --notes-template '{{guestname}}' --enabled 1
```

- **What it backs up:** the 9 running containers. Their data is about 163 GB, so one run is estimated at ~65 GB of archives and ~40 minutes.
- **Retention:** `keep-daily=2,keep-weekly=1` on both backup disks.
- **Bind mounts:** the media pool bind mount of one container is skipped by `vzdump`, so films are not copied into the backups.

### Second copy

A second directory storage (`backup-disk2`) points to the other HDD. It uses the same `is_mountpoint`, `create-base-path 0` and `chmod 700` settings as the first.

### Hook script

[`../scripts/vzdump-hook.sh`](../scripts/vzdump-hook.sh) is attached to the job and runs at each `vzdump` phase:

| Phase | Action |
|---|---|
| `job-start` | Resets the run state. Pre-flight check: is disk 1 mounted, with at least 40 GB free? If not, it exits non-zero, which aborts the whole job. |
| `backup-end` / `backup-abort` | Records each archive and its size, or each failed guest. |
| `job-end` | If any guest failed, reports the failure. Otherwise it checks that disk 2 is mounted and has room, copies new archives with `rsync --ignore-existing`, then prunes disk 2 with its storage retention. |
| `job-abort` | Reports the failure, unless pre-flight already did. |

**No `--delete` in the copy on purpose:** a file that disappears from disk 1 must not disappear from disk 2 as well.

### Alerting via Uptime Kuma

All notifications go through a single Uptime Kuma **push monitor**. Kuma's Discord integration formats them.

| Situation | Signal |
|---|---|
| Success | `status=up`, message with guest count, total size, duration and free space on both disks |
| Failure | `status=down`, message with the failed step (e.g. `copy to second disk: /mnt/disk2 is not mounted`) |
| No run at all (host down, job never started, hook crashed) | no push within the 26 h heartbeat interval, so Kuma raises the alert itself |

**Why one monitor, not separate "info" and "alert" monitors:** Kuma only notifies when a monitor changes state. A monitor that receives `up` every day would announce only the first success. The daily summary is kept in the monitor's heartbeat history. A planned Discord bot will post it to the info channel.

The webhook-free design keeps the script's only secret, the push URL, in `/etc/vzdump-hook.env` (mode 600). That file is not stored in git.

### Hook test

```bash
vzdump 115 --storage backup-disk1 --mode snapshot --compress zstd \
  --script /usr/local/bin/vzdump-hook.sh
```

| Check | Result |
|---|---|
| Archive on disk 1 | ✅ 2.5 GB, retention pruned the older trial backup |
| Copy on disk 2 | ✅ archive + log, retention applied |
| Uptime Kuma | ✅ push received, recovery notification delivered to Discord |

### Automated restore test

[`../scripts/pve-restore-test.sh`](../scripts/pve-restore-test.sh) repeats the [manual restore check](#3-restore-to-an-isolated-test-id) on a schedule, every Sunday after the nightly job ([service](../scripts/systemd/pve-restore-test.service), [timer](../scripts/systemd/pve-restore-test.timer)).

| Step | What it checks | Fails when |
|---|---|---|
| Pre-flight | lock file, disk 1 mounted, target storage active, no `vzdump` running | any of these is not true |
| Archive | newest archive of each guest in `RESTORE_GUESTS`, then `zstd -t` | older than 36 h, or corrupt |
| Restore | `pct restore` to test ID `9000 + guest ID` on `nvme-data`, tagged `restoretest` | restore error |
| Isolation | every `netN` and `mpN` line is removed before the first start | one is still there |
| Boot | `systemctl is-system-running` within 60 s | not `running` (`degraded` is only a warning) |
| Checksums | `CHECK_FILES_<id>` against the live guest | different, unless the live file changed after the backup |
| File counts | `CHECK_DIRS_<id>` against the live guest | more than 5 % missing |
| Docker | container names against the live guest | different set (running count is only reported) |
| Cleanup | stop and `pct destroy --purge` | the test guest has no `restoretest` tag: it is never touched |

**Why bind mounts are removed too:** one container has the media pool as a bind mount. A restored copy with that mount would start its services against the real media files.

**Why the tag:** the script only destroys a guest that carries `restoretest`. A real guest that happens to use a 9xxx ID is never deleted.

Results go to a **separate** Uptime Kuma push monitor (heartbeat 8 days, resend on every down) and optionally to Discord. **Why weekly and not monthly:** Uptime Kuma does not accept a heartbeat interval longer than about 24 days, so a monthly run could not be watched for a missed run. One small guest restores in under a minute, so weekly costs little. Settings: [`pve-restore-test.env.example`](../scripts/pve-restore-test.env.example).

```bash
install -m 755 pve-restore-test.sh /usr/local/bin/
install -m 600 pve-restore-test.env.example /etc/pve-restore-test.env   # then fill in
cp systemd/pve-restore-test.{service,timer} /etc/systemd/system/
systemctl daemon-reload
systemctl start pve-restore-test.service && journalctl -u pve-restore-test -n 30 --no-pager
systemctl enable --now pve-restore-test.timer
```

The script was checked with `shellcheck` and run against stub `pct`/`pvesm` commands (success path, and a checksum mismatch that fails and still removes the test guest).

**First real run on the host (2026-12-03), guest 115:**

| Check | Result |
|---|---|
| Restore to 9115 | ✅ 28 s |
| Boot | ✅ `systemctl is-system-running` = `running` |
| Config checksum vs. live | ✅ identical |
| `/opt/fivem-server` file count | ✅ 34 253 restored vs. 34 252 live |
| Docker containers | ✅ same 4 names, 1 of 4 running (no network, see below) |
| Cleanup | ✅ 9115 stopped and destroyed, nothing left behind |
| Whole run | about 1.5 minutes, then the weekly timer was enabled |

**Open point:** only 1 of the 4 Docker containers was running when checked. The test guest has no network and the check waits only 10 s after boot, so the running count is reported but not judged. A later version could give the test guest an isolated bridge with no uplink and wait for container health checks.

## Problems hit and how they were solved

### 1. Permission denied when backing up an unprivileged container

```
tar: /mnt/disk1/pve-backup/dump/vzdump-lxc-115-….tmp: Cannot open: Permission denied
```

**Cause:** for unprivileged containers, `vzdump` runs `tar` inside a user namespace as the mapped UID (100000). By default the temporary directory is created inside the dump directory. With the parent at `chmod 700`, the mapped user could not reach it.

**Fix:** move the temporary files elsewhere with `tmpdir: /var/tmp` in `/etc/vzdump.conf`. The backup directory keeps mode 700, and only a few KB of config files are staged on the root disk.

### 2. An idempotent config edit that did nothing

`grep -n tmpdir /etc/vzdump.conf || echo 'tmpdir: /var/tmp' >> /etc/vzdump.conf`
matched the commented-out default `#tmpdir: DIR`, so the line was never appended.

**Fix:** anchor the pattern with `grep '^tmpdir'`. When you check whether a setting exists, match only active lines, not comments.

### 3. Stale LVM snapshot after a failed run

The failed backup left `snap_vm-115-disk-0_vzdump` behind. The next run detected it and removed it automatically (`found old vzdump snapshot (force removal)`), so no manual cleanup was needed.

### 4. False "down" right after creating the push monitor

The new Kuma monitor went down 15 minutes before the first test push and then sent a recovery notification. The monitor started with the default, short heartbeat interval. The interval must be set to 26 h (`93600` s) before the first push. Otherwise the monitor alerts every minute between nightly runs.

### 5. Notifications silently missing after a push URL change

For several nights the backups ran and were copied to disk 2, but Uptime Kuma sent nothing. The push token in `/etc/vzdump-hook.env` belonged to a monitor configuration that had never been saved, so every push got HTTP 404. The hook only logged `Uptime Kuma push failed` to the journal.

**Fix:** save the monitor in Kuma, put the saved push URL in the env file, and test it with `curl`. Then push `status=down` and `status=up` by hand to confirm the alert actually reaches Discord.

**Lesson:** after changing an alerting endpoint, test both the endpoint and the full alert path. An alert that cannot be delivered fails silently.

### 6. Over-provisioned thin pool (follow-up)

Each snapshot showed that the `local-lvm` thin pool is over-committed (294 GiB of virtual volumes on a 130 GiB pool, 70 % used). If the pool filled up, every guest on it would stop. The plan is to migrate all guests to the 1 TB NVMe pool, **after** the backups are in place.

## Next steps

- [x] Scheduled daily backup job with `keep-daily` / `keep-weekly` retention
- [x] Independent copy to the second HDD (`rsync` after each job)
- [x] Alerting through an Uptime Kuma push monitor (failure, missing run, recovery)
- [x] Size the retention from the real nightly archive sizes
- [x] Automated weekly restore test (systemd timer): pre-flight checks, lock file, restore to an isolated ID, health check, cleanup of only its own test guest
- [ ] Daily summary to the Discord info channel through the planned Discord bot
- [x] Separate backup of the host configuration (`/etc/pve`, network, `/etc/fstab`, custom scripts)
- [ ] Off-site, encrypted backup of the externally hosted application database and object storage (`pg_dump` + `rclone crypt`): separate topic, [TuData Supabase backup](tudata-supabase-backup.md) (scripts tested, deployment pending)
- [x] Schedule the daily `vzdump` job after 04:00, so it includes the TuData backup LXC after its 03:00–03:30 run
- [ ] Migrate guests from `local-lvm` to the NVMe pool

## References

- [Proxmox VE: Backup and Restore](https://pve.proxmox.com/pve-docs/chapter-vzdump.html)
- [Proxmox VE: Directory storage](https://pve.proxmox.com/pve-docs/pve-storage-dir.html)
