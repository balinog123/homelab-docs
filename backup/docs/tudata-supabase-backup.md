# TuData: encrypted off-site Supabase backup to Google Drive

> 🇭🇺 [Magyar változat](tudata-supabase-backup.hu.md)

**Status:** scripts and systemd units are done and were run end to end, failure paths included, in a test environment on 2026-11-26 ([Verification](#verification)).
Deployment (LXC, Supabase keys, Google OAuth client, Uptime Kuma monitor) is still to do.
Related issue: #35 in the application's private tracker.

## Contents

- [Environment](#environment)
- [Goals](#goals)
- [Decisions](#decisions)
- [Layout](#layout)
- [Implementation](#implementation)
- [Verification](#verification)
- [Disaster recovery](#disaster-recovery)
- [Problems and fixes](#problems-and-fixes)
- [Known pitfalls](#known-pitfalls)
- [Next steps](#next-steps)

## Environment

| Item | Details |
|---|---|
| Application | TuData (private repository): NestJS + Prisma, Supabase Postgres, Supabase Auth, Supabase Storage |
| Supabase plan | Free: 500 MB database, 1 GB file storage, 5 GB uncached (origin) egress per month. The project pauses after one week of inactivity. |
| Database | Prisma tables in `public` (`Profile`, `Subject`, `Topic`, `Note`, `NotePresence`), RLS enabled on all of them. Users live in the `auth` schema. |
| Files | Private `notes` bucket, drawings stored as `drawings/<noteId>.tudata.json`. `Note.filePath` holds the object path. |
| What Supabase backs up | On Free, built-in backups cannot be downloaded, and on no plan do they include Storage objects (the drawings). |
| Runner | New dedicated unprivileged LXC (`tudata-backup`, Debian 13) on Proxmox VE 9.2. `vzdump` backs it up too. |
| Off-site target | Google Drive via `rclone crypt`, with its own Google OAuth client |
| Monitoring | Discord (info and alert channels, same webhooks as the `vzdump-hook`), a separate Uptime Kuma push monitor |

## Goals

1. Have an **own, downloadable backup** of the database **and** of the drawings.
2. The off-site copy (Drive) holds **only encrypted** content and file names: the dump contains names and e-mail addresses.
3. The backup can be restored **from the password manager alone**, without the LXC.
4. A **deleted or overwritten drawing** can be recovered, not only the latest state.
5. Both **failure** and **absence** alert: if the job does not even start, Uptime Kuma fires.
6. Spare the Free plan's **egress quota**: download only new or changed bucket objects and measure the job's own usage.
7. Restores are **tested regularly**, from the off-site (Drive) copy.

## Decisions

| Question | Option | Decision | Reason |
|---|---|---|---|
| Where to run | Proxmox host | ❌ | Supabase and Drive keys, `pg_dump` and Node.js do not belong on the hypervisor. |
| | Existing Docker LXC | ❌ | Shared with other services, larger attack surface. |
| | GitLab CI scheduled pipeline | ❌ | Secrets would live in CI, and there would be no local copy inside `vzdump`. |
| | **Dedicated unprivileged LXC** | ✅ | Small, runs only this. `vzdump` backs it up, so the encrypted local copy also lands on the HDD. |
| Encryption | `age` for the dump | ❌ | Does not fit per-file incremental sync of the bucket. |
| | `restic` | ❌ | A good tool, but its own repository format and locking. With crypt each file on Drive stays individually browsable and downloadable. |
| | **`rclone crypt`** | ✅ | Per-file encryption (XSalsa20-Poly1305), encrypted file and directory names, incremental `sync`. One tool downloads from Supabase and uploads to Drive. |
| DB user | `postgres` from `DIRECT_URL` | ❌ | Can also write, and its password is shared with the app. |
| | **`backup_reader` role** | ✅ | `pg_read_all_data` + `BYPASSRLS`: reads everything, writes nothing. Connects through the same session pooler (5432) as `DIRECT_URL`. This is also what Supabase recommends. |
| Dump scope | Whole database | ❌ | Would include Supabase internal schemas that cause permission errors on restore. |
| | `public` only | ❌ | Would miss `auth.users`, leaving `Profile` rows without users who can sign in. |
| | **`public` + `auth` + `storage`** | ✅ | App data, users and Storage metadata. Adjustable with `DUMP_SCHEMAS`. |
| Bucket path | Supabase → Drive directly | ❌ | No local copy, and `vzdump` would not get one. |
| | **Supabase → local crypt → Drive** | ✅ | Downloaded from Supabase once (egress). Drive is fed from the local mirror. |
| Local copy | Unencrypted | ❌ | Readable personal data would end up in the `vzdump` archive. |
| | **Encrypted (`lcrypt:`)** | ✅ | Same crypt passwords as on Drive. |
| Deleted/overwritten drawings | plain `rclone sync` | ❌ | Deletions and overwrites would propagate to the backup at once. |
| | **`sync --backup-dir bucket/history/<run>`** | ✅ | Replaced or deleted objects move into the run's dated folder (kept 180 days). |
| Drive permission | `scope = drive` | ❌ | Access to the whole Drive. |
| | **`scope = drive.file`** | ✅ | Sees only the files it created (see [known pitfalls](#known-pitfalls)). |
| Restore test | Monthly, by hand (issue) | ❌ | Easily skipped. |
| | **Weekly, automatic, from Drive** | ✅ | Costs no Supabase egress (Drive downloads are free) and takes about a minute. Proves the off-site copy is usable. |
| Schedule | **03:00–03:30 (randomised), `Persistent=true`** | ✅ | The daily `vzdump` job goes after 04:00, so the fresh local copy is included. If the container was down at the time, the run happens after it starts. |

## Layout

```
Supabase (Free)                         LXC tudata-backup                              Google Drive
───────────────                         ─────────────────                              ────────────
Postgres  ──pg_dump -Fc (pooler:5432)──▶ work/ (only during a run, removed afterwards)
                                          │ checks: pg_restore --list, row counts
                                          ├──▶ lcrypt: /var/backups/tudata/enc ──────▶ (vzdump → HDD)
                                          └──▶ gcrypt: ─────────────────────────────▶ tudata-backup/ (encrypted)
Storage "notes" ──rclone sync (S3)──────▶ lcrypt:bucket/current ──rclone sync────────▶ gcrypt:bucket/current
                                          lcrypt:bucket/history/<run>                  gcrypt:bucket/history/<run>
```

On Drive (decrypted view) this structure is created. In the web UI every file and folder name appears encrypted:

```
gcrypt:
├── db/daily/tudata-YYYYmmdd-HHMMSS.dump        daily dump, the last 14
├── db/daily/tudata-YYYYmmdd-HHMMSS.meta.json   SHA-256, Postgres version, row counts before and after the dump
├── db/weekly/tudata-YYYY-Www.dump (+ .meta.json)   first successful daily dump of each ISO week, the last 8
├── bucket/current/drawings/<noteId>.tudata.json    mirror of the bucket
└── bucket/history/<YYYYmmdd-HHMMSS>/drawings/…     objects overwritten or deleted in that run, 180 days
```

The weekly copy is not tied to Sunday: the first successful run of an ISO week creates it, so a missed day never loses a week.

### Files in the repository

| File | Installed to | Role |
|---|---|---|
| [`scripts/tudata/tudata-backup.sh`](../scripts/tudata/tudata-backup.sh) | `/opt/tudata-backup/` | Daily backup: dump, upload, retention, bucket, egress, report |
| [`scripts/tudata/tudata-restore-test.sh`](../scripts/tudata/tudata-restore-test.sh) | `/opt/tudata-backup/` | Weekly restore test from Drive |
| [`scripts/tudata/common.sh`](../scripts/tudata/common.sh) | `/opt/tudata-backup/` | Shared: env loading, Discord, Kuma, locking, error handling |
| [`scripts/tudata/tudata-rclone`](../scripts/tudata/tudata-rclone) | `/usr/local/sbin/` | `rclone` with the secrets loaded, for manual browsing and restores |
| [`scripts/tudata/systemd/`](../scripts/tudata/systemd/) | `/etc/systemd/system/` | `tudata-backup.{service,timer}`, `tudata-restore-test.{service,timer}` |
| [`scripts/tudata/tudata-backup.env.example`](../scripts/tudata/tudata-backup.env.example) | `/etc/tudata-backup.env` (600) | Template of all secrets and settings |
| [`scripts/tudata/rclone.conf.example`](../scripts/tudata/rclone.conf.example) | `/root/.config/rclone/rclone.conf` (600) | Remote structure, no passwords |

## Implementation

### 1. Create the LXC (Proxmox host)

```bash
pveam update
pveam available --section system | grep debian-13      # exact template name
pveam download local debian-13-standard_<version>_amd64.tar.zst

pct create <CTID> local:vztmpl/debian-13-standard_<version>_amd64.tar.zst \
  --hostname tudata-backup --unprivileged 1 --features nesting=1 \
  --cores 1 --memory 1024 --swap 512 --rootfs nvme-data:16 \
  --net0 name=eth0,bridge=vmbr0,ip=dhcp --onboot 1 --timezone Europe/Budapest
pct start <CTID>
```

| Option | Why |
|---|---|
| `--unprivileged 1` | Like every other guest in the lab. The scripts run as root inside, which is a mapped UID on the host. |
| `--features nesting=1` | Debian 13's systemd and the units' `PrivateTmp`/`ProtectSystem` use mount namespaces. |
| `--memory 1024` | The weekly test also runs a temporary Postgres. |
| `--rootfs nvme-data:16` | Fits 22 dumps, the bucket mirror and the history even at the Free plan's ceiling (500 MB DB, 1 GB files). |

The container must be part of the daily `vzdump` job (with an "all" job it is included automatically).

### 2. Packages (inside the LXC)

```bash
apt update
apt install -y postgresql postgresql-client rclone jq curl nodejs
systemctl disable --now postgresql      # only the binaries are needed for the test, not the service
psql --version; rclone version | head -1; node --version
```

The `pg_dump` major version must not be lower than Supabase's Postgres version. The script checks this at the start of every run and fails if Supabase upgrades. If the Debian package is older, install `postgresql-client-<version>` and `postgresql-<version>` from the PGDG repository.

### 3. Supabase: read-only role and S3 key

SQL Editor (password generated by the password manager):

```sql
create role backup_reader with login password '<strong password>' bypassrls;
grant pg_read_all_data to backup_reader;
```

- The connection is the same session pooler (5432) as `DIRECT_URL` in `.env.production`, only the user is `backup_reader.<project-ref>`.
- `BYPASSRLS` is required: RLS is enabled on every TuData table and on `auth.users`, and `pg_dump` aborts under RLS ([problem 3](#3-pg_dump-aborts-because-of-rls)).
- **Storage > S3 Configuration**: the S3 protocol must be enabled. Under **Access keys** create a new key pair, and note the endpoint and region. The S3 key reaches every bucket and bypasses RLS, so it is stored only server-side, in the 600 env file.

### 4. Own Google OAuth client for rclone

rclone's shared client ID has a quota shared by all its users, so we use our own:

> **As set up (2026-11-26):** a new **Desktop app** client, `Backup Client`, in the existing 2Data Google Cloud project. The `2Data Web Client` is untouched. Drive access is not granted by the project or by the filters on the API page, but by the token: only the client for which the Google account owner approved the `drive.file` scope can reach Drive. The web client does not request it. Requirement: the project must be **In production** (see item 4).

1. [Google Cloud Console](https://console.cloud.google.com/) → new project (e.g. `homelab-rclone`).
2. **APIs & Services → Library**: Google Drive API → Enable.
3. **OAuth consent screen**: External, your own address as test user and contact. Scope: `.../auth/drive.file`.
4. **Publishing status: In production** (the "Publish app" button). In Testing the refresh token expires after 7 days, and the backup would quietly stop after a week ([known pitfall](#known-pitfalls)). An unverified personal app shows a "Google hasn't verified this app" warning at sign-in. You can accept it with your own account.
5. **Credentials → Create credentials → OAuth client ID → Desktop app**. Store `client_id` and `client_secret` **in the password manager too**: with `drive.file` only this client can see the files.

### 5. rclone configuration and crypt passwords

**Passwords (once):**

```bash
openssl rand -base64 33     # -> crypt password
openssl rand -base64 33     # -> crypt password2 (salt)
```

The password manager gets a "TuData backup – rclone crypt" entry:

| Field | Value |
|---|---|
| password | the first generated value (not the obscured one!) |
| password2 | the second generated value |
| Settings | `filename_encryption = standard`, `directory_name_encryption = true` |
| Drive path | `gdrive:tudata-backup` |
| OAuth client | `client_id`, `client_secret` (step 4) |
| Supabase | `backup_reader` password, S3 access key ID and secret |

**Without these passwords the backup cannot be restored.** `rclone obscure` only hides a value, anyone can reverse it; that is why the env file is mode 600.

**`rclone.conf`:** from [`rclone.conf.example`](../scripts/tudata/rclone.conf.example), at `/root/.config/rclone/rclone.conf`, `chmod 600`.
It holds no passwords or keys: rclone reads those from `RCLONE_CONFIG_<REMOTE>_<OPTION>` environment variables (step 6).
The Drive token does live here, because rclone writes it back on refresh, so the file must stay writable.

Get the Drive token on a machine with a browser (e.g. the Windows PC with rclone installed):

```powershell
rclone authorize "drive" "<client_id>" "<client_secret>"
```

Paste the resulting JSON into the `token =` line of `[gdrive]`. Then in the LXC:

```bash
tudata-rclone mkdir gdrive:tudata-backup
tudata-rclone lsd gdrive:                    # the tudata-backup folder is listed
tudata-rclone lsd supabase:notes             # the bucket lists (S3 key, endpoint, region are right)
```

### 6. The secrets env file

Modelled on `/etc/vzdump-hook.env`:

```bash
install -m 600 -o root -g root tudata-backup.env.example /etc/tudata-backup.env
rclone obscure '<password>'      # -> RCLONE_CONFIG_GCRYPT_PASSWORD and RCLONE_CONFIG_LCRYPT_PASSWORD
rclone obscure '<password2>'     # -> ..._PASSWORD2 for both
nano /etc/tudata-backup.env
```

| Variable | Content |
|---|---|
| `PG_URL`, `PGPASSWORD` | session pooler with user `backup_reader.<ref>`, `sslmode=require`; the password is separate, so it needs no URL encoding |
| `RCLONE_CONFIG_SUPABASE_ACCESS_KEY_ID`, `..._SECRET_ACCESS_KEY` | Supabase S3 key |
| `RCLONE_CONFIG_{GCRYPT,LCRYPT}_PASSWORD{,2}` | obscured crypt passwords, the same pair for both remotes |
| `DISCORD_INFO_WEBHOOK`, `DISCORD_ALERT_WEBHOOK` | the same as in `/etc/vzdump-hook.env` |
| `KUMA_PUSH_URL` | the **separate** "TuData backup" push monitor, without `?status=…` |
| `KUMA_RESTORE_PUSH_URL` | optional second monitor for the weekly test |

The file is loaded with `set -a`, so `pg_dump`/`psql` and `rclone` get the variables. The `tudata-rclone` wrapper loads it the same way, so manual commands work too.

### 7. Scripts and timers

```bash
# from the repo's docs/backup/scripts/tudata (e.g. scp to the host, then pct push <CTID> … into the container)
install -d -m 755 /opt/tudata-backup
install -m 755 common.sh tudata-backup.sh tudata-restore-test.sh /opt/tudata-backup/
install -m 755 tudata-rclone /usr/local/sbin/
install -m 644 systemd/tudata-*.service systemd/tudata-*.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now tudata-backup.timer tudata-restore-test.timer
systemctl list-timers 'tudata-*'
```

| Setting | Why |
|---|---|
| `Type=oneshot`, `TimeoutStartSec=2h` | A stuck `rclone` or `pg_dump` does not run forever. |
| `ExecStopPost=… stop-post` | If the unit stops on timeout or kill and the script could not alert, this sends the alert. If the script already alerted in the same run (`INVOCATION_ID`), it does not duplicate. |
| `flock` on `/run/lock/tudata-backup.lock` | Backup and test never run at once. The backup waits 30 minutes, the test 1 hour, then they alert. |
| `RandomizedDelaySec`, `Persistent=true` | Starts between 03:00 and 03:30. If the container was down then, runs after it starts. |
| `Nice=10`, `IOSchedulingClass=idle`, `NoNewPrivileges`, `ProtectSystem=full`, `PrivateTmp` | Does not disturb other guests and cannot write under `/usr`, `/etc`. |
| `umask 077`, `trap … EXIT` | The plaintext dump exists only during a run in a 700 `work/` folder and is removed on exit, also on failure. |

### 8. Uptime Kuma

| Monitor | Type | Heartbeat Interval | Why |
|---|---|---|---|
| **TuData backup** | Push | 93600 s (26 hours) | Daily run + 30-minute spread + margin. If a daily run is missed, it alerts at most 26 hours after the previous one. This is **not** the Proxmox backup's monitor. |
| TuData restore test (optional) | Push | 691200 s (8 days) | Weekly test + one day of margin. |

The script sends `status=up` on success and `status=down` on failure, with a short message.

### Notifications

| Event | Channel | Content |
|---|---|---|
| Successful backup | Discord info + Kuma `up` | dump name and size, new weekly copy, row counts, bucket file count/size, files downloaded now, files moved to history, estimated egress (run and month), duration |
| Failure in any step | Discord alert + Kuma `down` | **the name of the failed step**, a short description, the last lines of the command output (passwords masked) |
| Timeout / kill | Discord alert (stop-post) | the unit result (`timeout`, `signal`, …) |
| Egress above threshold | Discord alert, once a month | monthly estimate and percentage of the quota |
| Missed run | Uptime Kuma | no heartbeat for 26 hours |
| Successful restore test | Discord info (+ optional Kuma) | source on Drive, age, SHA-256, row counts, tested drawing, referenced-file check |

### Egress monitoring

The Free plan allows 5 GB of uncached egress per month, and database and Storage traffic both count. The script estimates its own usage per run and keeps a monthly ledger (`/var/lib/tudata-backup/egress-YYYY-MM.tsv`):

- **database:** the size of the SQL the dump expands to (`pg_restore -f - | wc -c`), which is about what `pg_dump` transfers;
- **bucket:** the size of the objects downloaded during `sync`, from the source listing. The transfer statistics cannot be used, because they count encrypted bytes ([problem 2](#2-downloaded-bytes-showed-the-encrypted-size));
- when the monthly total reaches `EGRESS_WARN_PCT` percent of the quota (default 20%), it alerts once a month.

Rule of thumb: **monthly egress ≈ 30 × the daily SQL size + new or changed drawings**. Above 30 MB of SQL data the daily dump alone takes about 20% of the quota. Then thin the dump out (e.g. `OnCalendar` every other day) or narrow `DUMP_SCHEMAS`. The exact figure is on Supabase's **Usage** page, because the app's own traffic comes out of the same quota.

## Verification

### In a test environment (2026-11-26)

**Setup:** "Supabase" was a PostgreSQL 16 with the TuData Prisma tables (`Profile`, `Subject`, `Topic`, `Note`, enums, RLS on every table), an `auth` and a `storage` schema, a Supabase-style RLS policy (`TO authenticated … auth.uid()`) and the `backup_reader` role above. rclone was 1.60.1. Local folders stood in for S3 and Drive, with `lcrypt` and `gcrypt` as real crypt remotes. A local HTTP server received the Discord and Kuma calls.

| Case | Expected | Result |
|---|---|---|
| First run (5 profiles, 8 drawings) | dump + weekly copy, bucket copied | ✅ 13 KiB dump, `tudata-2026-W48` weekly copy, 8 files, 3.5 s, Discord info + Kuma `up` |
| One drawing overwritten, one deleted, one new | only the change is downloaded, old versions go to history | ✅ 2 files downloaded (34 B), 2 moved to history (3 on Drive, including an earlier run's change) |
| 20 old daily and 12 old weekly dumps seeded | 14 daily and 8 weekly remain, with their `.meta.json` | ✅ 14 / 8 on both copies |
| Restore test | row counts match backup time, drawing parses with JSON.parse | ✅ Profile 5 · Subject 2 · Topic 6 · Note 8, drawing JSON.parse OK, 0 `pg_restore` errors after the stubs ([problem 4](#4-supabase-specific-policies-on-plain-postgres)), 2 s |
| Drawing referenced but deleted from the bucket | warning if it is in history, failure if it is nowhere | ✅ "1 only in history" |
| 4 bytes of the encrypted dump on Drive overwritten | the test fails | ✅ alert: `download from Drive` (Poly1305 authentication refuses to decrypt) |
| `backup_reader` without `BYPASSRLS` | `pg_dump` failure with step name | ✅ alert: `pg_dump`, `query would be affected by row-level security policy for table "users"` |
| Wrong DB password | pre-flight failure | ✅ `pre-flight`, `password authentication failed` |
| Bucket suddenly empty (wrong project or key) | no sync, alert | ✅ `bucket: list`, "shrank from 9 to 0 objects", local and Drive copies untouched |
| Newest dump on Drive too old | the test alerts | ✅ `find newest dump` |
| Egress over threshold, two runs | a single alert that month | ✅ 1 alert, ⚠️ marker in both info messages |
| stop-post `SERVICE_RESULT=timeout`, run not yet alerted | alert | ✅ `systemd` step |
| stop-post after an already-alerted run / after success | no message | ✅ |
| Plaintext left in the backup folder after runs | none | ✅ `work/` empty, `/var/backups/tudata` is 700 |
| `shellcheck`, `systemd-analyze verify` | no findings | ✅ |

### After deployment (to do)

| # | Check | Command / place | Expected |
|---|---|---|---|
| 1 | First manual run | `systemctl start tudata-backup.service; journalctl -u tudata-backup -f` | Discord info, Kuma `up` |
| 2 | Only encrypted data on Drive | Drive web UI → `tudata-backup` | only unreadable file and folder names |
| 3 | Decrypted view | `tudata-rclone lsf -R gcrypt: \| head` | `db/daily`, `db/weekly`, `bucket/current/drawings/…` |
| 4 | File count matches Supabase | `tudata-rclone size supabase:notes` and `tudata-rclone size gcrypt:bucket/current` | same `count` |
| 5 | Manual restore test | `systemctl start tudata-restore-test.service` | Discord info, counts match the live database |
| 6 | **Restore from the password manager only**, on another machine | [case C](#c-without-the-lxc-from-the-password-manager-only) | one drawing and one dump decrypt |
| 7 | Alerting | wrong `PGPASSWORD` in the env file once, then revert | alert with the `pre-flight` step, Kuma `down` |
| 8 | Absence | Kuma: monitor `Pending`, then `Down` after 26 h without a push | (no need to wait 26 h: check the configured interval) |
| 9 | Egress | Supabase → Usage, after a week | the script's monthly estimate is in the right range |
| 10 | `vzdump` | after the next daily job | the container's archive exists and contains `/var/backups/tudata/enc` |

## Disaster recovery

Every manual `rclone` command runs through the `tudata-rclone` wrapper (inside the LXC), because it loads the crypt passwords.

### A) Bring back one drawing

```bash
tudata-rclone lsf -R gcrypt:bucket/history | grep <noteId>      # earlier versions per run
tudata-rclone copyto gcrypt:bucket/history/<run>/drawings/<noteId>.tudata.json /root/restore/<noteId>.json
node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' /root/restore/<noteId>.json
tudata-rclone copyto /root/restore/<noteId>.json supabase:notes/drawings/<noteId>.tudata.json
```

The latest state is under `gcrypt:bucket/current/…`. The S3 key can write, so the last command puts the file straight back into the bucket. The `Note` row must already exist.

### B) Database into a new Supabase project

> ⚠️ This path has **not been tried** on a real Supabase project yet. Do the first attempt on the staging project (#22) and document it here.

```bash
tudata-rclone lsf gcrypt:db/daily | tail -4
tudata-rclone copyto gcrypt:db/daily/<name>.dump /root/restore/tudata.dump
pg_restore --list /root/restore/tudata.dump | less                    # what is inside

# 1. users (the new project's auth schema exists, only the data is needed)
pg_restore -d "$NEW_DIRECT_URL" --data-only --schema=auth --table=users --table=identities /root/restore/tudata.dump
# 2. the application schema and data
pg_restore -d "$NEW_DIRECT_URL" --schema=public --no-owner --no-privileges /root/restore/tudata.dump
# 3. the drawings
tudata-rclone copy gcrypt:bucket/current newsupabase:notes --progress
```

Then put the new project's details into the app's `.env.production`, and check that `prisma migrate status` shows no pending migration.

### C) Without the LXC, from the password manager only

On any machine with rclone (e.g. Windows):

```bash
rclone config create gdrive drive client_id <client_id> client_secret <client_secret> scope drive.file
#   -> browser sign-in with the same Google account
rclone config create gcrypt crypt remote gdrive:tudata-backup \
  filename_encryption standard directory_name_encryption true \
  password '<password>' password2 '<password2>' --obscure
rclone lsf gcrypt:db/daily
rclone copy gcrypt:db/daily/<name>.dump .
```

With `drive.file` only the same OAuth client sees the files, which is why the `client_id` is in the password manager. If it is lost, a new client with `scope drive` still reaches them. Alternatively, download the `tudata-backup` folder from the Drive web UI and point a `crypt` remote at the local copy.

## Problems and fixes

### 1. `initdb: could not access directory … Permission denied` in the restore test

**Cause:** the temporary Postgres was first placed under `/var/backups/tudata/work`. `/var/backups/tudata` is 700 and owned by root, so the `postgres` user could not traverse it. This is the same pattern as `vzdump`'s problem 1 in the [Proxmox backup](backup-and-restore.md).

**Fix:** the temporary cluster goes into the `postgres` user's own directory (`/var/lib/postgresql/tudata-restoretest.*`). The dump stays in the root-only folder, because only `pg_restore`, running as root, reads it and streams it over the socket. The backup folder's permissions did not need loosening.

### 2. Downloaded bytes showed the encrypted size

In the first run the report said 944 B downloaded for a 560 B bucket of 8 files.

**Cause:** `rclone sync` statistics count bytes written on the destination side. With a crypt destination that is +48 B per file (header and authentication tag), significant for small files.

**Fix:** the list of objects actually copied comes from the JSON log (`"msg": "Copied (…)"`), and their sizes from the source listing returned by Supabase (`lsf --format ps`). The second run then reported exactly 34 B.

### 3. `pg_dump` aborts because of RLS

```
pg_dump: error: query failed: ERROR:  query would be affected by row-level security policy for table "users"
```

**Cause:** `pg_dump` turns off row security for its session. If the role cannot bypass RLS, the dump stops rather than silently exporting partial data. RLS is on for the TuData tables and for `auth.users`.

**Fix:** `backup_reader` gets `BYPASSRLS` next to `pg_read_all_data`. The verification step also checks that the dump contains `auth.users` data.

### 4. Supabase-specific policies on plain Postgres

```
pg_restore: error: could not execute query: ERROR:  role "authenticated" does not exist
Command was: CREATE POLICY "own profile" ON public."Profile" FOR SELECT TO authenticated USING ((id = auth.uid()));
```

**Cause:** RLS policies in `public` refer to Supabase roles (`anon`, `authenticated`, `service_role`) and to `auth.uid()`, which do not exist in plain Postgres.

**Fix:** before restoring, the test creates `NOLOGIN` stub roles and stub `auth.uid()`, `auth.role()`, `auth.jwt()` functions. The policies restore too, and the error count is 0. If there are still errors, the report shows how many. Success is decided by the row counts, not by `pg_restore`'s exit code.

### 5. History folders must not be pruned by file age

The first plan was `rclone delete --min-age 180d bucket/history`. That looks at the **file modification time**, and a file moved into history keeps its original one. A drawing older than six months deleted today would have been gone for good in the next run.

**Fix:** pruning goes by **folder name** (the run timestamp). It only touches folders matching `YYYYmmdd-HHMMSS` and leaves everything else alone.

### 6. The env file overrides command-line variables

In one test, `PGPASSWORD=wrong ./tudata-backup.sh` succeeded, because the env file is loaded after the command line and overrides it.

**Fix:** intended: the env file is the single source of secrets. Manual overrides (e.g. `MAX_BUCKET_SHRINK=500`) only work for variables that are not set in the env file or are commented out. That is why the tuning variables are comments in the template.

## Known pitfalls

These did not come up in the test environment, but are to be expected in production.

| Pitfall | Symptom | Action |
|---|---|---|
| OAuth consent screen left in "Testing" | `invalid_grant` after 7 days, failure at `bucket: local → Drive` / `upload dump (gcrypt)` | Publish app → In production, then a new token (`rclone authorize`) |
| `drive.file` scope | a new OAuth client does not see the old files | use the `client_id` stored in the password manager, or `scope = drive` |
| Supabase Free project paused (one week of inactivity) | `pre-flight`: cannot connect | restore the project in the Dashboard. The alert is useful exactly for this. |
| Supabase moves to a new Postgres major | `pre-flight`: "pg_dump N is older than the server" | `postgresql-client-<new>` and `postgresql-<new>` from PGDG |
| Drive trash | deleted backups stay in the trash for 30 days, using Drive space | small amount, nothing to do |
| The `vzdump` archive contains the keys | the LXC archive (env, `rclone.conf`) can decrypt the local encrypted copy | accepted: the backup folder on the host is 700. The Drive copy is not on the host. |
| `nesting=1` missing | the unit fails with `226/NAMESPACE` | `pct set <CTID> --features nesting=1`, then restart the LXC |

## Next steps

- [ ] Deployment: LXC, `backup_reader`, S3 key, OAuth client, env, timers (steps 1–8)
- [ ] Crypt passwords, OAuth client and Supabase keys in the password manager ([step 5](#5-rclone-configuration-and-crypt-passwords))
- [ ] Run the [post-deployment checks](#after-deployment-to-do) and record the real metrics in this document
- [ ] Restore into the staging project (#22), and finalise [case B](#b-database-into-a-new-supabase-project)
- [ ] Move the daily `vzdump` job after 04:00 ([Proxmox backup, phase 2](backup-and-restore.md#next-steps))
- [ ] Fix the "Supabase handles backups" sentence in the 2Data `README.md` and link to this page
- [ ] After a month, compare the egress estimate with Supabase's Usage page and tune `EGRESS_WARN_PCT` if needed

## References

- [Supabase: S3 Authentication](https://supabase.com/docs/guides/storage/s3/authentication)
- [Supabase: pg_dump fails with 'query would be affected by row-level security policy'](https://supabase.com/docs/guides/troubleshooting/pg_dump-fails-with-query-would-be-affected-by-row-level-security-policy-1d5783)
- [Supabase: Manage Egress usage](https://supabase.com/docs/guides/platform/manage-your-usage/egress)
- [rclone: Crypt](https://rclone.org/crypt/) · [Google Drive](https://rclone.org/drive/) · [S3](https://rclone.org/s3/)
- [PostgreSQL: pg_dump](https://www.postgresql.org/docs/current/app-pgdump.html) · [pg_restore](https://www.postgresql.org/docs/current/app-pgrestore.html)
- [systemd.timer](https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html)
