#!/bin/bash
# TuData (Supabase) off-site backup, run daily by tudata-backup.timer.
#
#   1. pre-flight   : tools, rclone remotes, free space, DB reachable, pg_dump >= server major
#   2. pg_dump      : -Fc of the configured schemas, row counts of the main tables
#                     before and after, readability check (pg_restore --list)
#   3. upload dump  : encrypted local copy (lcrypt:) and Google Drive copy (gcrypt:),
#                     each verified with rclone cryptcheck; one weekly copy per ISO week
#   4. retention    : 14 daily + 8 weekly on both copies
#   5. bucket       : Supabase "notes" -> lcrypt:bucket/current -> gcrypt:bucket/current,
#                     only new/changed objects; replaced or deleted objects are moved to
#                     bucket/history/<run stamp>/ (kept BUCKET_HISTORY_DAYS days)
#   6. egress       : estimate of this run's Supabase egress, monthly ledger, warning
#   7. report       : Discord info / alerts, Uptime Kuma push (own monitor)
#
# Plaintext exists only in $WORK_ROOT/backup.* during a run and is removed on exit.
# Secrets live in /etc/tudata-backup.env (600) and rclone.conf (600).

# shellcheck disable=SC2015  # "a && b || fail": fail when either step fails, as intended
set -uo pipefail
umask 077

JOB=backup
JOB_TITLE=backup
# shellcheck source=common.sh
. "$(dirname "$(readlink -f "$0")")/common.sh"
KUMA_URL="${KUMA_PUSH_URL:-}"

if [ "${1:-}" = stop-post ]; then stop_post; exit 0; fi

KEEP_DAILY="${KEEP_DAILY:-14}"
KEEP_WEEKLY="${KEEP_WEEKLY:-8}"
BUCKET_HISTORY_DAYS="${BUCKET_HISTORY_DAYS:-180}"
MAX_BUCKET_SHRINK="${MAX_BUCKET_SHRINK:-50}"   # refuse to sync if the bucket lost more objects than this
DUMP_SCHEMAS="${DUMP_SCHEMAS:-public auth storage}"
MIN_FREE_MB="${MIN_FREE_MB:-1024}"
EGRESS_QUOTA_GB="${EGRESS_QUOTA_GB:-5}"        # Supabase Free: 5 GB uncached egress / month
EGRESS_WARN_PCT="${EGRESS_WARN_PCT:-20}"       # warn when this job alone used this much of it

stamp=$(date +%Y%m%d-%H%M%S)
week=$(date +%G-W%V)
name="tudata-$stamp"

mkdir -p "$BACKUP_ROOT/enc" "$WORK_ROOT" "$STATE_DIR"   # umask 077 -> 700
chmod 700 "$BACKUP_ROOT"
take_lock 1800
WORK=$(mktemp -d "$WORK_ROOT/backup.XXXXXX") || fail "pre-flight" "Cannot create a work directory in \`$WORK_ROOT\`."
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/out"
L="$WORK/step.log"

# ---------------------------------------------------------------- 1. pre-flight
STEP="pre-flight"
need_cmds pg_dump pg_restore psql rclone jq curl flock numfmt sha256sum
need_remotes "$SOURCE_REMOTE" "$LOCAL_REMOTE" "$DRIVE_REMOTE"
[ -n "${PG_URL:-}" ] || fail "pre-flight" "PG_URL is not set in \`$ENV_FILE\`."

free_mb=$(df --output=avail -BM "$WORK_ROOT" | tail -1 | tr -dc '0-9')
[ "${free_mb:-0}" -ge "$MIN_FREE_MB" ] \
    || fail "pre-flight" "Only ${free_mb:-0} MB free in \`$WORK_ROOT\` (minimum $MIN_FREE_MB MB)."

server_num=$(psql "$PG_URL" -X -A -t -q -c 'show server_version_num' 2>"$L") \
    || fail "pre-flight" "Cannot connect to the Supabase database (session pooler)." "$L"
server_major=$(( server_num / 10000 ))
client_major=$(pg_dump --version | grep -oE '[0-9]+' | head -1)
[ "$client_major" -ge "$server_major" ] \
    || fail "pre-flight" "pg_dump $client_major is older than the server (Postgres $server_major). Install postgresql-client-$server_major."

# ---------------------------------------------------------------- 2. pg_dump
STEP="pg_dump"
rows_before=$(count_rows "$PG_URL" 2>"$L") || fail "row count" "Counting rows in: $COUNT_TABLES failed." "$L"

schema_args=()
for s in $DUMP_SCHEMAS; do schema_args+=("--schema=$s"); done
dump="$WORK/out/$name.dump"
pg_dump "$PG_URL" --format=custom --compress=6 --no-password "${schema_args[@]}" \
        --file="$dump" 2>"$L" \
    || fail "pg_dump" "pg_dump exited with code $?." "$L"

rows_after=$(count_rows "$PG_URL" 2>"$L") || fail "row count" "Counting rows after the dump failed." "$L"

STEP="verify dump"
pg_restore --list "$dump" >"$WORK/toc" 2>"$L" || fail "verify dump" "pg_restore cannot read the dump." "$L"
for t in $COUNT_TABLES; do
    grep -q " TABLE DATA public $t " "$WORK/toc" \
        || fail "verify dump" "The dump has no data section for public.\"$t\"."
done
if grep -qw auth <<<"$DUMP_SCHEMAS"; then
    grep -q " TABLE DATA auth users " "$WORK/toc" \
        || fail "verify dump" "The dump has no data for auth.users (check the backup role's pg_read_all_data grant)."
fi

dump_bytes=$(stat -c %s "$dump")
dump_sha=$(sha256sum "$dump" | cut -d' ' -f1)
# What pg_dump pulled over the wire is close to the uncompressed SQL it represents.
db_egress=$(pg_restore -f - "$dump" 2>/dev/null | wc -c)

jq -n --arg name "$name" --arg created "$(date -Is)" --arg sha "$dump_sha" \
      --argjson bytes "$dump_bytes" --argjson server "$server_num" \
      --arg pgdump "$(pg_dump --version)" --arg schemas "$DUMP_SCHEMAS" \
      --argjson before "$rows_before" --argjson after "$rows_after" \
      '{name: $name, created: $created, sha256: $sha, bytes: $bytes,
        server_version_num: $server, pg_dump: $pgdump, schemas: ($schemas | split(" ")),
        rows_before: $before, rows_after: $after}' >"$WORK/out/$name.meta.json"

# ---------------------------------------------------------------- 3. upload dump
weekly_new=""
for remote in "$LOCAL_REMOTE" "$DRIVE_REMOTE"; do
    STEP="upload dump ($remote)"
    rclone copy "${RCLONE_COMMON[@]}" "$WORK/out" "$remote:db/daily" 2>"$L" \
        || fail "$STEP" "rclone copy to \`$remote:db/daily\` failed." "$L"
    rclone cryptcheck "${RCLONE_COMMON[@]}" --one-way "$WORK/out" "$remote:db/daily" 2>"$L" \
        || fail "$STEP" "cryptcheck: the uploaded dump does not match the local file." "$L"

    STEP="weekly copy ($remote)"
    if ! rclone lsf --files-only "$remote:db/weekly" 2>/dev/null | grep -qx "tudata-$week.dump"; then
        rclone copyto "${RCLONE_COMMON[@]}" "$dump" "$remote:db/weekly/tudata-$week.dump" 2>"$L" \
        && rclone copyto "${RCLONE_COMMON[@]}" "$WORK/out/$name.meta.json" "$remote:db/weekly/tudata-$week.meta.json" 2>>"$L" \
        || fail "$STEP" "Writing the weekly copy tudata-$week failed." "$L"
        weekly_new="tudata-$week"
    fi
done

# ---------------------------------------------------------------- 4. retention
prune() { # remote dir keep
    local f files n
    mapfile -t files < <(rclone lsf --files-only "$1:$2" 2>"$L" | grep -E '^tudata-.*\.dump$' | sort)
    n=${#files[@]}
    [ "$n" -gt "$3" ] || return 0
    for f in "${files[@]:0:n-$3}"; do
        rclone deletefile "$1:$2/$f" 2>>"$L" || return 1
        rclone deletefile "$1:$2/${f%.dump}.meta.json" 2>/dev/null || true
        log "pruned $1:$2/$f"
    done
}
for remote in "$LOCAL_REMOTE" "$DRIVE_REMOTE"; do
    STEP="retention ($remote)"
    prune "$remote" db/daily "$KEEP_DAILY"   || fail "$STEP" "Pruning daily dumps failed." "$L"
    prune "$remote" db/weekly "$KEEP_WEEKLY" || fail "$STEP" "Pruning weekly dumps failed." "$L"
done

# ---------------------------------------------------------------- 5. bucket
# Objects rclone copied (JSON log "Copied (new|replaced ...)") -> list of paths.
# Sizes come from the source listing: the transfer stats would count encrypted bytes.
copied_objects() { jq -Rr 'fromjson? | select((.msg // "") | startswith("Copied")) | .object' "$1"; }

bucket_sync() { # src dst-remote statsfile
    rclone sync "$1" "$2:bucket/current" --backup-dir "$2:bucket/history/$stamp" \
        --fast-list --checkers 4 --transfers 4 --retries 3 --low-level-retries 10 \
        --use-json-log --log-level INFO --stats 24h --stats-log-level NOTICE 2>"$3"
}

STEP="bucket: list"
rclone mkdir "$LOCAL_REMOTE:bucket/current" 2>"$L" && rclone mkdir "$DRIVE_REMOTE:bucket/current" 2>>"$L" \
    || fail "$STEP" "Cannot create bucket/current on the targets." "$L"
rclone lsf -R --files-only --fast-list --format ps --separator $'\t' "$SOURCE_REMOTE:$BUCKET" >"$WORK/src.lst" 2>"$L" \
    || fail "$STEP" "Cannot list the Supabase bucket \`$BUCKET\` (S3 keys, endpoint, region?)." "$L"
src_n=$(wc -l <"$WORK/src.lst")
dst_n=$(rclone lsf -R --files-only "$LOCAL_REMOTE:bucket/current" 2>/dev/null | wc -l)
if [ $(( dst_n - src_n )) -gt "$MAX_BUCKET_SHRINK" ]; then
    fail "$STEP" "The bucket shrank from $dst_n to $src_n objects (limit: $MAX_BUCKET_SHRINK). Refusing to sync. If this is intended, run once with MAX_BUCKET_SHRINK raised."
fi

STEP="bucket: Supabase → local"
bucket_sync "$SOURCE_REMOTE:$BUCKET" "$LOCAL_REMOTE" "$WORK/sync1.log" \
    || fail "$STEP" "rclone sync from Supabase Storage failed." "$WORK/sync1.log"
copied_objects "$WORK/sync1.log" >"$WORK/copied.lst"
pull_files=$(wc -l <"$WORK/copied.lst")
bucket_egress=$(awk -F'\t' 'NR == FNR {c[$0] = 1; next} ($1 in c) {s += $2} END {print s + 0}' "$WORK/copied.lst" "$WORK/src.lst")

STEP="bucket: local → Drive"
bucket_sync "$LOCAL_REMOTE:bucket/current" "$DRIVE_REMOTE" "$WORK/sync2.log" \
    || fail "$STEP" "rclone sync to Google Drive failed." "$WORK/sync2.log"

STEP="bucket: verify"
rclone check --size-only "$LOCAL_REMOTE:bucket/current" "$DRIVE_REMOTE:bucket/current" 2>"$L" \
    || fail "$STEP" "The Drive copy differs from the local copy." "$L"

bucket=$(rclone size --json "$LOCAL_REMOTE:bucket/current" 2>"$L") \
    || fail "$STEP" "rclone size failed." "$L"
moved=$(rclone lsf -R --files-only "$LOCAL_REMOTE:bucket/history/$stamp" 2>/dev/null | wc -l)

STEP="bucket: history retention"
cutoff=$(date -d "-$BUCKET_HISTORY_DAYS days" +%Y%m%d)
for remote in "$LOCAL_REMOTE" "$DRIVE_REMOTE"; do
    while read -r d; do
        d="${d%/}"
        [[ "$d" =~ ^[0-9]{8}-[0-9]{6}$ ]] || continue
        if [ "${d:0:8}" -lt "$cutoff" ]; then
            rclone purge "$remote:bucket/history/$d" 2>"$L" || fail "$STEP" "Purging $remote:bucket/history/$d failed." "$L"
            log "purged $remote:bucket/history/$d"
        fi
    done < <(rclone lsf --dirs-only "$remote:bucket/history" 2>/dev/null)
done

# ---------------------------------------------------------------- 6. egress
STEP="egress"
ledger="$STATE_DIR/egress-$(date +%Y-%m).tsv"
printf '%s\t%s\t%s\n' "$stamp" "$db_egress" "$bucket_egress" >>"$ledger"
month_bytes=$(awk -F'\t' '{s += $2 + $3} END {print s + 0}' "$ledger")
month_pct=$(awk -v b="$month_bytes" -v q="$EGRESS_QUOTA_GB" 'BEGIN {printf "%.1f", b * 100 / (q * 1024^3)}')
egress_note=""
if awk -v p="$month_pct" -v w="$EGRESS_WARN_PCT" 'BEGIN {exit !(p >= w)}'; then
    egress_note=" ⚠️"
    marker="$STATE_DIR/egress-warned-$(date +%Y-%m)"
    if [ ! -e "$marker" ]; then
        touch "$marker"
        discord "$DISCORD_ALERT_WEBHOOK" "⚠️ TuData backup: Supabase egress ${month_pct}% of the quota" \
"This month the backup alone has pulled about **$(human "$month_bytes")** from Supabase, ${month_pct}% of the ${EGRESS_QUOTA_GB} GB Free plan egress quota (warning at ${EGRESS_WARN_PCT}%). The app's own traffic comes on top. Check Usage in the Supabase dashboard; consider a smaller \`DUMP_SCHEMAS\` or a less frequent dump." 15105570
    fi
fi

# ---------------------------------------------------------------- 7. report
STEP="report"
rows_txt=$(jq -r 'to_entries | map("\(.key) \(.value)") | join(" · ")' <<<"$rows_after")
b_count=$(jq -r '.count' <<<"$bucket"); b_bytes=$(jq -r '.bytes' <<<"$bucket")

discord "$DISCORD_INFO_WEBHOOK" "✅ TuData backup OK: dump $(human "$dump_bytes"), bucket ${b_count} files" \
"**Database** \`$name.dump\` $(human "$dump_bytes")${weekly_new:+ · new weekly copy \`$weekly_new\`}
Rows: $rows_txt
**Bucket** \`$BUCKET\`: ${b_count} files, $(human "$b_bytes") · downloaded now: ${pull_files} ($(human "$bucket_egress")) · moved to history: ${moved}
**Supabase egress (estimate)**: this run $(human $(( db_egress + bucket_egress ))) · this month $(human "$month_bytes") (${month_pct}% of ${EGRESS_QUOTA_GB} GB)${egress_note}
Copies: local \`$LOCAL_REMOTE:\` + Google Drive \`$DRIVE_REMOTE:\` · keep ${KEEP_DAILY} daily / ${KEEP_WEEKLY} weekly
Duration: $(elapsed)" 3066993

kuma up "dump $(human "$dump_bytes"), bucket ${b_count} files, $(elapsed)"
log "OK: $name $dump_bytes bytes, bucket $b_count files, egress $(( db_egress + bucket_egress )) bytes, $(elapsed)"
exit 0
