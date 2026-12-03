#!/bin/bash
# TuData restore test, run weekly by tudata-restore-test.timer.
# Proves that the OFF-SITE copy (Google Drive) can be decrypted and used:
#
#   1. newest daily dump on Drive, not older than MAX_DUMP_AGE_H
#   2. download + decrypt, SHA-256 against the .meta.json written at backup time
#   3. pg_restore of the public schema into a throw-away local Postgres cluster
#      (own data dir, Unix socket only, removed afterwards)
#   4. row counts of Profile, Subject, Topic, Note within the counts recorded
#      right before and right after the dump
#   5. a random drawing referenced by the restored Note table, decrypted from
#      Drive and parsed with JSON.parse (Node.js, like the app does)
#   6. every file referenced by Note."filePath" exists on Drive (current or history)
#
# Uses no Supabase egress: everything comes from Google Drive.

# shellcheck disable=SC2015  # "a && b || fail": fail when either step fails, as intended
set -uo pipefail
umask 077

JOB=restore-test
JOB_TITLE="restore test"
# shellcheck source=common.sh
. "$(dirname "$(readlink -f "$0")")/common.sh"
KUMA_URL="${KUMA_RESTORE_PUSH_URL:-}"

if [ "${1:-}" = stop-post ]; then stop_post; exit 0; fi

MAX_DUMP_AGE_H="${MAX_DUMP_AGE_H:-36}"
TEST_PORT="${TEST_PORT:-55432}"
# The test cluster lives outside $BACKUP_ROOT: that tree is root-only (700),
# and the postgres user must own its data directory. Only pg_restore (root) reads the dump.
PG_TEST_ROOT="${PG_TEST_ROOT:-/var/lib/postgresql}"
PG_BIN="${PG_BIN:-$(find /usr/lib/postgresql -maxdepth 2 -name bin -type d 2>/dev/null | sort -V | tail -1)}"

mkdir -p "$WORK_ROOT"
chmod 700 "$BACKUP_ROOT"
take_lock 3600
WORK=$(mktemp -d "$WORK_ROOT/restore.XXXXXX") || fail "pre-flight" "Cannot create a work directory in \`$WORK_ROOT\`."
PGT=""
# shellcheck disable=SC2317  # called via trap
cleanup() {
    if [ -n "$PGT" ] && [ -f "$PGT/pgdata/postmaster.pid" ]; then
        runuser -u postgres -- "$PG_BIN/pg_ctl" -D "$PGT/pgdata" -m immediate stop >/dev/null 2>&1
    fi
    [ -n "$PGT" ] && rm -rf "$PGT"
    rm -rf "$WORK"
}
trap cleanup EXIT
L="$WORK/step.log"

# ---------------------------------------------------------------- 1. newest dump
STEP="pre-flight"
need_cmds rclone jq node runuser pg_restore psql sha256sum
[ -x "$PG_BIN/initdb" ] || fail "pre-flight" "No PostgreSQL server binaries found (PG_BIN=${PG_BIN:-unset}). Install the postgresql package."
need_remotes "$DRIVE_REMOTE"
restore_major=$("$PG_BIN/postgres" --version | grep -oE '[0-9]+' | head -1)

STEP="find newest dump"
latest=$(rclone lsf --files-only "$DRIVE_REMOTE:db/daily" 2>"$L" | grep -E '^tudata-[0-9]{8}-[0-9]{6}\.dump$' | sort | tail -1)
[ -n "$latest" ] || fail "$STEP" "No daily dump found on \`$DRIVE_REMOTE:db/daily\`." "$L"
base="${latest%.dump}"
ts="${base#tudata-}"
dump_epoch=$(date -d "${ts:0:8} ${ts:9:2}:${ts:11:2}:${ts:13:2}" +%s)
age_h=$(( ($(date +%s) - dump_epoch) / 3600 ))
[ "$age_h" -le "$MAX_DUMP_AGE_H" ] \
    || fail "$STEP" "The newest dump on Drive is ${age_h} h old (\`$latest\`, limit ${MAX_DUMP_AGE_H} h). The daily backup is not reaching Drive."

# ---------------------------------------------------------------- 2. download
STEP="download from Drive"
mkdir -p "$WORK/dl"
rclone copy "${RCLONE_COMMON[@]}" "$DRIVE_REMOTE:db/daily" "$WORK/dl" \
        --include "$base.dump" --include "$base.meta.json" 2>"$L" \
    || fail "$STEP" "Downloading/decrypting \`$base\` failed." "$L"
dump="$WORK/dl/$base.dump"
meta="$WORK/dl/$base.meta.json"
[ -s "$dump" ] && [ -s "$meta" ] || fail "$STEP" "\`$base.dump\` or its .meta.json is missing on Drive."
[ "$(sha256sum "$dump" | cut -d' ' -f1)" = "$(jq -r .sha256 "$meta")" ] \
    || fail "$STEP" "SHA-256 of the decrypted dump differs from the value recorded at backup time."
dump_major=$(( $(jq -r .server_version_num "$meta") / 10000 ))
[ "$restore_major" -ge "$dump_major" ] \
    || fail "pre-flight" "Local PostgreSQL $restore_major is older than the dumped server ($dump_major)."

pg_restore --list "$dump" >"$WORK/toc" 2>"$L" || fail "$STEP" "pg_restore cannot read the dump." "$L"
if jq -e '.schemas | index("auth")' "$meta" >/dev/null; then
    grep -q " TABLE DATA auth users " "$WORK/toc" || fail "$STEP" "The dump has no data for auth.users."
fi

# ---------------------------------------------------------------- 3. throw-away cluster
STEP="start test Postgres"
PGT=$(mktemp -d "$PG_TEST_ROOT/tudata-restoretest.XXXXXX") \
    || fail "$STEP" "Cannot create a directory in \`$PG_TEST_ROOT\`."
mkdir -p "$PGT/sock"
chown -R postgres: "$PGT"
runuser -u postgres -- "$PG_BIN/initdb" -D "$PGT/pgdata" -U postgres -A trust -E UTF8 \
        --no-instructions >"$L" 2>&1 \
    || fail "$STEP" "initdb failed." "$L"
runuser -u postgres -- "$PG_BIN/pg_ctl" -D "$PGT/pgdata" -l "$PGT/postgres.log" -w \
        -o "-p $TEST_PORT -c listen_addresses='' -c unix_socket_directories=$PGT/sock -c fsync=off" \
        start >"$L" 2>&1 \
    || fail "$STEP" "The test cluster did not start." "$PGT/postgres.log"

admin="host=$PGT/sock port=$TEST_PORT user=postgres dbname=postgres"
testdb="host=$PGT/sock port=$TEST_PORT user=postgres dbname=restoretest"
psql "$admin" -X -q -v ON_ERROR_STOP=1 >"$L" 2>&1 <<'SQL' || fail "$STEP" "Preparing the test database failed." "$L"
create database restoretest;
-- Supabase roles referenced by policies/grants in the public schema
create role anon nologin;
create role authenticated nologin;
create role service_role nologin;
\c restoretest
-- Stubs for the auth helpers that RLS policies call, so the policies restore too.
create schema auth;
create function auth.uid()  returns uuid  language sql stable as 'select null::uuid';
create function auth.role() returns text  language sql stable as 'select null::text';
create function auth.jwt()  returns jsonb language sql stable as 'select null::jsonb';
SQL

STEP="pg_restore"
restore_t0=$(date +%s)
pg_restore --dbname="$testdb" --schema=public --no-owner --no-privileges "$dump" >"$WORK/restore.log" 2>&1
restore_rc=$?
restore_s=$(( $(date +%s) - restore_t0 ))
restore_errors=$(grep -c '^pg_restore: error' "$WORK/restore.log")

# ---------------------------------------------------------------- 4. row counts
STEP="row counts"
rows=$(count_rows "$testdb" 2>"$L") \
    || fail "$STEP" "The main tables are missing from the restored database (pg_restore exit $restore_rc, $restore_errors errors)." "$WORK/restore.log"
bad=$(jq -r --argjson got "$rows" '
        [ (.rows_before | keys[]) as $t
          | (.rows_before[$t]) as $a | (.rows_after[$t]) as $b
          | ([$a, $b] | min) as $lo | ([$a, $b] | max) as $hi
          | ($got[$t] // -1) as $n
          | select($n < $lo or $n > $hi)
          | "\($t): restored \($n), expected \(if $lo == $hi then $lo else "\($lo)–\($hi)" end)" ]
        | join("\n")' "$meta")
[ -z "$bad" ] || fail "$STEP" "Row counts differ from the backup-time counts:"$'\n'"$bad" "$WORK/restore.log"

# ---------------------------------------------------------------- 5. random drawing
STEP="random drawing"
rclone lsf -R --files-only "$DRIVE_REMOTE:bucket/current" 2>"$L" | sort >"$WORK/current.lst" \
    || fail "$STEP" "Listing \`$DRIVE_REMOTE:bucket/current\` failed." "$L"
pick=$(psql "$testdb" -X -A -t -q -c \
    "select \"filePath\" from public.\"Note\" where \"contentType\" = 'DRAWING' and \"filePath\" is not null order by random() limit 1" 2>"$L") \
    || fail "$STEP" "Selecting a drawing note failed." "$L"
pick_src="Note table"
if [ -z "$pick" ]; then
    pick=$(grep -E '\.json$' "$WORK/current.lst" | shuf -n 1)
    pick_src="bucket listing (no drawing note in the DB)"
fi
if [ -n "$pick" ]; then
    rclone copyto "${RCLONE_COMMON[@]}" "$DRIVE_REMOTE:bucket/current/$pick" "$WORK/drawing.json" 2>"$L" \
        || fail "$STEP" "\`$pick\` could not be downloaded/decrypted from Drive." "$L"
    node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$WORK/drawing.json" 2>"$L" \
        || fail "$STEP" "JSON.parse failed for \`$pick\`." "$L"
    drawing_txt="\`$pick\` $(human "$(stat -c %s "$WORK/drawing.json")"), JSON.parse OK (from $pick_src)"
else
    drawing_txt="skipped: no drawing in the DB or the bucket yet"
fi

# ---------------------------------------------------------------- 6. referenced files
STEP="referenced files"
psql "$testdb" -X -A -t -q -c 'select "filePath" from public."Note" where "filePath" is not null' 2>"$L" \
    | sort -u >"$WORK/referenced.lst" || fail "$STEP" "Listing Note.filePath failed." "$L"
ref_n=$(wc -l <"$WORK/referenced.lst")
comm -23 "$WORK/referenced.lst" "$WORK/current.lst" >"$WORK/missing.lst"
ref_note="all ${ref_n} present"
if [ -s "$WORK/missing.lst" ]; then
    # Deleted after the dump? Then the object sits in bucket/history/<stamp>/.
    rclone lsf -R --files-only "$DRIVE_REMOTE:bucket/history" 2>/dev/null | cut -d/ -f2- | sort -u >"$WORK/history.lst"
    comm -23 "$WORK/missing.lst" "$WORK/history.lst" >"$WORK/lost.lst"
    if [ -s "$WORK/lost.lst" ]; then
        fail "$STEP" "$(wc -l <"$WORK/lost.lst") file(s) referenced by Note.filePath exist neither in bucket/current nor in bucket/history:"$'\n'"$(head -5 "$WORK/lost.lst")"
    fi
    ref_note="${ref_n} referenced, $(wc -l <"$WORK/missing.lst") only in history (deleted after the dump)"
fi

# ---------------------------------------------------------------- report
STEP="report"
rows_txt=$(jq -r 'to_entries | map("\(.key) \(.value)") | join(" · ")' <<<"$rows")
warn=""
[ "$restore_errors" -gt 0 ] && warn=$'\n'"pg_restore reported ${restore_errors} error(s) on Supabase-specific objects (expected on plain Postgres); the tables and counts above are correct."

discord "$DISCORD_INFO_WEBHOOK" "✅ TuData restore test OK: $base" \
"**Source** Google Drive \`$DRIVE_REMOTE:db/daily/$latest\` · $(human "$(stat -c %s "$dump")") · ${age_h} h old · SHA-256 OK
**Restored** into throw-away PostgreSQL ${restore_major} in ${restore_s} s
Rows: $rows_txt (match backup time)
**Drawing**: $drawing_txt
**Note files**: $ref_note${warn}
Duration: $(elapsed)" 3066993

kuma up "$base restored, ${age_h} h old, $(elapsed)"
log "OK: $base restored ($rows), drawing: $pick"
exit 0
