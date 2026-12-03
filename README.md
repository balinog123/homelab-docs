# Homelab documentation

> 🇭🇺 [Magyar változat](README.hu.md)

Notes and runbooks from running a single-node Proxmox VE homelab. Each topic records:

- the problem and the goals,
- the options considered and why one was chosen,
- the exact commands used,
- how the result was verified,
- what went wrong along the way.

## Lab at a glance

| | |
|---|---|
| Hypervisor | Proxmox VE 9.2 (single node) |
| Guests | ~19 unprivileged LXC containers: Docker stacks, game servers, CI runners, reverse proxy, VPN, DNS |
| Storage | LVM-thin on SATA SSD and NVMe SSD; 2 × 1 TB HDD pooled with mergerfs |
| Monitoring | Uptime Kuma, Discord channels for info and alerts |

## Topics

| Topic | Status | Summary |
|---|---|---|
| [Backup & verified restore](backup/docs/backup-and-restore.md) | 🟡 Phase 2 in progress | Nightly `vzdump` of 9 containers to a guarded HDD target, a second copy on another disk, Uptime Kuma alerting, and a restore tested on an isolated ID with checksum and service-health checks |
| [TuData (Supabase) off-site backup](backup/docs/tudata-supabase-backup.md) | 🟡 Scripts tested, deployment pending | Daily `pg_dump` + incremental `notes` bucket sync, `rclone crypt` to Google Drive and an encrypted local copy, 14 daily + 8 weekly, deleted drawings kept in dated history, weekly automatic restore test from Drive, egress tracking for the Free plan |

## Highlights

- **Fail-safe backup target:** `is_mountpoint` + `create-base-path 0`, proven on a throw-away tmpfs, so a missing disk never fills the root filesystem.
- **Restores are tested, not assumed:** each backup is restored to a separate ID with networking removed. Config checksums, file counts and Docker/database health are compared with the live guest.
- **Decisions are written down:** RAID, external USB disk and same-disk LV options were all evaluated and rejected for stated reasons.
- **Alerting that also catches silence:** one Uptime Kuma push monitor reports success, the failed step on error, and a run that never happened (heartbeat timeout).
- **Troubleshooting is documented:** unprivileged-container UID mapping vs. directory permissions, a non-idempotent config edit, stale LVM snapshots, thin-pool over-provisioning.
