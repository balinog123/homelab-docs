# shellcheck shell=bash
# shellcheck disable=SC2034  # variables used by the sourcing scripts
# Shared helpers for tudata-backup.sh and tudata-restore-test.sh.
# The caller sets JOB (short id), JOB_TITLE (human name) and KUMA_URL before sourcing.
#
# Secrets (DB password, Supabase S3 keys, crypt passwords, webhook and push URLs)
# live in $ENV_FILE, mode 600, never in these scripts or in git.

ENV_FILE="${ENV_FILE:-/etc/tudata-backup.env}"
if [ -r "$ENV_FILE" ]; then
    set -a                       # rclone and libpq read RCLONE_CONFIG_* / PGPASSWORD from the environment
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
fi

DISCORD_INFO_WEBHOOK="${DISCORD_INFO_WEBHOOK:-}"
DISCORD_ALERT_WEBHOOK="${DISCORD_ALERT_WEBHOOK:-}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/tudata}"   # lcrypt: lives in $BACKUP_ROOT/enc
WORK_ROOT="${WORK_ROOT:-$BACKUP_ROOT/work}"         # short-lived plaintext, removed on exit
STATE_DIR="${STATE_DIR:-/var/lib/tudata-backup}"    # egress ledger
RUN_DIR="${RUN_DIR:-/run/tudata-backup}"
LOCK_FILE="${LOCK_FILE:-/run/lock/tudata-backup.lock}"   # shared by backup and restore test
SOURCE_REMOTE="${SOURCE_REMOTE:-supabase}"          # rclone S3 remote -> Supabase Storage
BUCKET="${BUCKET:-notes}"
LOCAL_REMOTE="${LOCAL_REMOTE:-lcrypt}"              # rclone crypt over $BACKUP_ROOT/enc
DRIVE_REMOTE="${DRIVE_REMOTE:-gcrypt}"              # rclone crypt over Google Drive
COUNT_TABLES="${COUNT_TABLES:-Profile Subject Topic Note}"
RCLONE_COMMON=(--retries 3 --low-level-retries 10 --log-level NOTICE)

STEP="init"
JOB_STARTED=$(date +%s)

log() { echo "[$JOB] $*" >&2; }         # stderr goes to the journal

human() { numfmt --to=iec-i --suffix=B "${1:-0}"; }

elapsed() {
    local s=$(( $(date +%s) - JOB_STARTED ))
    if [ "$s" -ge 60 ]; then echo "$((s / 60)) min $((s % 60)) s"; else echo "${s} s"; fi
}

discord() { # webhook title description color
    local url="$1"
    [ -n "$url" ] || return 0
    jq -n --arg t "$2" --arg d "${3:0:4000}" --argjson c "$4" --arg h "$(hostname)" \
        '{username: "TuData backup",
          embeds: [{title: $t, description: $d, color: $c,
                    footer: {text: $h}, timestamp: (now | todate)}]}' \
    | curl -fsS -m 15 -H 'Content-Type: application/json' -d @- "$url" >/dev/null \
    || log "Discord webhook failed"
}

kuma() { # up|down message
    [ -n "${KUMA_URL:-}" ] || return 0
    curl -fsS -m 15 -G "$KUMA_URL" \
        --data-urlencode "status=$1" --data-urlencode "msg=${2:0:250}" >/dev/null \
    || log "Uptime Kuma push failed"
}

# Last lines of a command log for the alert, with any password in a URL masked.
log_tail() {
    [ -s "${1:-}" ] || return 0
    tail -n 8 "$1" \
    | sed -E 's#(postgres(ql)?://[^:/@]+):[^@]*@#\1:***@#g; s#(webhooks/[0-9]+/)[A-Za-z0-9_-]+#\1***#g' \
    | cut -c1-300 | tail -c 1500
}

fail() { # step detail [logfile]  -> alert, then exit 1
    local detail="$2" t
    if [ -n "${3:-}" ]; then
        t=$(log_tail "$3")
        [ -n "$t" ] && detail="$detail"$'\n```\n'"$t"$'\n```'
    fi
    log "FAIL [$1] $2"
    mkdir -p "$RUN_DIR"
    echo "${INVOCATION_ID:-manual}" > "$RUN_DIR/alerted-$JOB"
    discord "$DISCORD_ALERT_WEBHOOK" "❌ TuData $JOB_TITLE failed: $1" \
        "$detail"$'\n\n'"Step: **$1** · after $(elapsed) · \`journalctl -u tudata-$JOB\`" 15158332
    kuma down "$1: $2"
    exit 1
}

# ExecStopPost: catches what the script itself could not report
# (TimeoutStartSec hit, OOM kill, a crash before fail() ran).
stop_post() {
    [ "${SERVICE_RESULT:-success}" = success ] && return 0
    [ "$(cat "$RUN_DIR/alerted-$JOB" 2>/dev/null)" = "${INVOCATION_ID:-x}" ] && return 0
    fail "systemd" "The unit ended with result \`${SERVICE_RESULT}\` (${EXIT_CODE:-?} ${EXIT_STATUS:-?}) without reporting a step. Typical causes: timeout or killed process."
}

take_lock() { # wait-seconds
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 9>"$LOCK_FILE"
    flock -w "$1" 9 \
        || fail "lock" "Another run (backup or restore test) still held \`$LOCK_FILE\` after $1 s."
}

need_cmds() {
    local c missing=()
    for c in "$@"; do command -v "$c" >/dev/null || missing+=("$c"); done
    [ ${#missing[@]} -eq 0 ] || fail "pre-flight" "Missing commands: ${missing[*]}"
}

need_remotes() {
    local r have
    have=$(rclone listremotes 2>/dev/null)
    for r in "$@"; do
        grep -qx "$r:" <<<"$have" || fail "pre-flight" "rclone remote \`$r:\` is not configured (RCLONE_CONFIG=${RCLONE_CONFIG:-default})."
    done
}

# Row counts of the main tables as one JSON object, e.g. {"Profile":3,"Note":12}.
count_rows() { # conninfo
    local t sql="" sep=""
    for t in $COUNT_TABLES; do
        sql+="$sep select '$t' as t, count(*) as n from public.\"$t\""
        sep=" union all"
    done
    psql "$1" -X -A -t -q -v ON_ERROR_STOP=1 \
        -c "select json_object_agg(t, n) from ($sql) s"
}
