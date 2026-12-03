#!/bin/bash
# Automated restore test for the nightly vzdump backups.
#
# For each guest in RESTORE_GUESTS:
#   1. find its newest archive on disk 1 and check its age
#   2. zstd -t (archive integrity)
#   3. restore it to an isolated test ID (TEST_ID_BASE + guest ID) on TARGET_STORAGE,
#      tagged "restoretest", with every network interface and bind mount removed
#   4. start it and compare it with the live guest: systemd state, checksums of
#      chosen files, file counts of chosen directories, Docker containers
#   5. stop and destroy the test guest (only one that carries the restoretest tag)
# Then report to Uptime Kuma (own push monitor) and, if configured, Discord.
#
# Secrets (push URL, webhooks) live in $ENV_FILE, mode 600, never in git.

set -uo pipefail

ENV_FILE="${ENV_FILE:-/etc/pve-restore-test.env}"
# shellcheck disable=SC1090
[ -r "$ENV_FILE" ] && . "$ENV_FILE"

DISCORD_INFO_WEBHOOK="${DISCORD_INFO_WEBHOOK:-}"
DISCORD_ALERT_WEBHOOK="${DISCORD_ALERT_WEBHOOK:-}"
KUMA_PUSH_URL="${KUMA_RESTORE_PUSH_URL:-}"          # own monitor, heartbeat ~32 days
DUMP_DIR="${DUMP_DIR:-/mnt/disk1/pve-backup/dump}"
DUMP_MOUNT="${DUMP_MOUNT:-/mnt/disk1}"
TARGET_STORAGE="${TARGET_STORAGE:-nvme-data}"
RESTORE_GUESTS="${RESTORE_GUESTS:-115}"
TEST_ID_BASE="${TEST_ID_BASE:-9000}"                # test ID = 9000 + guest ID, e.g. 9115
TEST_TAG="restoretest"
MAX_AGE_H="${MAX_AGE_H:-36}"
START_WAIT_S="${START_WAIT_S:-60}"
LOCK_FILE="${LOCK_FILE:-/run/lock/pve-restore-test.lock}"

STARTED=$(date +%s)
CURRENT_TEST_ID=""
REPORT=""
WARNINGS=""

log() { logger -t pve-restore-test -- "$*"; echo "[restore-test] $*" >&2; }

discord() { # webhook title description color
    local url="$1"
    [ -n "$url" ] || return 0
    jq -n --arg t "$2" --arg d "${3:0:4000}" --argjson c "$4" --arg h "$(hostname)" \
        '{username: "Proxmox restore test",
          embeds: [{title: $t, description: $d, color: $c,
                    footer: {text: $h}, timestamp: (now | todate)}]}' \
    | curl -fsS -m 15 -H 'Content-Type: application/json' -d @- "$url" >/dev/null \
    || log "Discord webhook failed"
}

kuma() { # up|down message
    [ -n "$KUMA_PUSH_URL" ] || return 0
    curl -fsS -m 15 -G "$KUMA_PUSH_URL" \
        --data-urlencode "status=$1" --data-urlencode "msg=${2:0:250}" >/dev/null \
    || log "Uptime Kuma push failed"
}

# Destroys a test guest, but only if it is ours: right ID range and our tag.
destroy_test_guest() { # id
    local id="$1"
    pct status "$id" >/dev/null 2>&1 || return 0
    if ! pct config "$id" 2>/dev/null | grep -Eq "^tags:.*\b${TEST_TAG}\b"; then
        log "guest $id exists but has no '$TEST_TAG' tag, leaving it alone"
        return 1
    fi
    pct stop "$id" >/dev/null 2>&1
    pct destroy "$id" --purge >/dev/null 2>&1 || { log "could not destroy $id"; return 1; }
}

# shellcheck disable=SC2329  # called by the EXIT trap
cleanup() {
    [ -n "$CURRENT_TEST_ID" ] && destroy_test_guest "$CURRENT_TEST_ID"
}
trap cleanup EXIT

fail() { # step detail
    log "FAIL [$1] $2"
    discord "$DISCORD_ALERT_WEBHOOK" "❌ Restore test failed: $1" "$2" 15158332
    kuma down "$1: $2"
    exit 1
}

warn() { WARNINGS+="⚠️ $*"$'\n'; log "WARN $*"; }

# Runs a command inside a guest and prints its output (empty on error).
in_guest() { # id command...
    local id="$1"; shift
    pct exec "$id" -- sh -c "$*" 2>/dev/null
}

preflight() {
    local c
    for c in pct pvesm zstd jq curl flock; do
        command -v "$c" >/dev/null || fail "pre-flight" "Missing command: $c"
    done
    mountpoint -q "$DUMP_MOUNT" || fail "pre-flight" "\`$DUMP_MOUNT\` is not mounted."
    pvesm status --storage "$TARGET_STORAGE" 2>/dev/null | grep -q active \
        || fail "pre-flight" "Target storage \`$TARGET_STORAGE\` is not active."
    if pgrep -x vzdump >/dev/null; then
        fail "pre-flight" "A vzdump job is running. The test must not compete with the nightly backup."
    fi
}

test_guest() { # guest id
    local id="$1" tid=$(( TEST_ID_BASE + $1 )) archive age_h t0 secs state
    local line="**$id**"

    # shellcheck disable=SC2012  # vzdump archive names are fixed and safe
    archive=$(ls -t "$DUMP_DIR"/vzdump-lxc-"$id"-*.tar.zst 2>/dev/null | head -1)
    [ -n "$archive" ] || fail "find archive" "No archive for guest $id in \`$DUMP_DIR\`."
    age_h=$(( ($(date +%s) - $(stat -c %Y "$archive")) / 3600 ))
    [ "$age_h" -le "$MAX_AGE_H" ] \
        || fail "archive age" "Newest archive of $id is ${age_h} h old (limit ${MAX_AGE_H} h): $(basename "$archive")"

    zstd -tq "$archive" || fail "archive integrity" "zstd -t failed for $(basename "$archive")."

    if pct status "$tid" >/dev/null 2>&1; then
        destroy_test_guest "$tid" \
            || fail "pre-flight" "Test ID $tid is taken by a guest that is not a restore test."
    fi

    CURRENT_TEST_ID="$tid"
    t0=$(date +%s)
    pct restore "$tid" "$archive" --storage "$TARGET_STORAGE" --unprivileged 1 >/dev/null 2>&1 \
        || fail "restore" "pct restore of $(basename "$archive") to $tid failed."
    secs=$(( $(date +%s) - t0 ))

    # Isolate before the first start: no network (same IP/MAC as the live guest)
    # and no bind mounts (the media pool must never be written by a test guest).
    local opts=() keys
    keys=$(pct config "$tid" | grep -Eo '^(net|mp)[0-9]+' | paste -sd ,)
    [ -n "$keys" ] && opts=(--delete "$keys")
    pct set "$tid" "${opts[@]}" --hostname "restoretest-$id" --onboot 0 --tags "$TEST_TAG" >/dev/null \
        || fail "isolate" "Could not remove network and bind mounts from $tid."
    pct config "$tid" | grep -Eq '^(net|mp)[0-9]+' \
        && fail "isolate" "$tid still has a network interface or bind mount, not starting it."

    pct start "$tid" >/dev/null 2>&1 || fail "start" "Test guest $tid did not start."
    local waited=0
    while :; do
        state=$(in_guest "$tid" "systemctl is-system-running")
        case "$state" in running|degraded) break ;; esac
        [ "$waited" -ge "$START_WAIT_S" ] && break
        sleep 5; waited=$(( waited + 5 ))
    done
    case "$state" in
        running) ;;
        degraded) warn "$id: systemd is degraded in the restored guest (often a unit that needs the network)." ;;
        *) fail "boot" "Restored guest $tid reached systemd state '${state:-none}' after ${START_WAIT_S} s." ;;
    esac
    line+=" · restore ${secs} s · systemd ${state}"

    # Checksums: a mismatch is a failure unless the live file changed after the backup.
    local var f live restored mtime
    var="CHECK_FILES_$id"
    for f in ${!var:-}; do
        live=$(in_guest "$id" "md5sum '$f'" | cut -d' ' -f1)
        restored=$(in_guest "$tid" "md5sum '$f'" | cut -d' ' -f1)
        [ -n "$restored" ] || fail "checksum" "$id: \`$f\` is missing from the restored guest."
        if [ "$live" != "$restored" ]; then
            mtime=$(in_guest "$id" "stat -c %Y '$f'")
            if [ "${mtime:-0}" -gt "$(stat -c %Y "$archive")" ]; then
                warn "$id: \`$f\` differs, but the live file changed after the backup."
            else
                fail "checksum" "$id: \`$f\` differs from the live guest and was not changed since the backup."
            fi
        fi
    done
    [ -n "${!var:-}" ] && line+=" · checksums OK"

    # File counts: reported, and a large shortfall fails (logs and caches change a little).
    local d n_live n_rest
    var="CHECK_DIRS_$id"
    for d in ${!var:-}; do
        n_live=$(in_guest "$id" "find '$d' -xdev -type f | wc -l")
        n_rest=$(in_guest "$tid" "find '$d' -xdev -type f | wc -l")
        [ "${n_rest:-0}" -gt 0 ] || fail "file count" "$id: \`$d\` is empty in the restored guest."
        if [ "$(( ${n_rest:-0} * 100 ))" -lt "$(( ${n_live:-0} * 95 ))" ]; then
            fail "file count" "$id: \`$d\` has $n_rest files restored vs. $n_live live (more than 5 % missing)."
        fi
        line+=" · \`$d\` $n_rest/$n_live files"
    done

    # Docker: the same containers must exist. Without a network some may not run, so status is only reported.
    if in_guest "$id" "command -v docker" >/dev/null; then
        local names_live names_rest running
        names_live=$(in_guest "$id" "docker ps -a --format '{{.Names}}' | sort")
        sleep 10
        names_rest=$(in_guest "$tid" "docker ps -a --format '{{.Names}}' | sort")
        [ "$names_live" = "$names_rest" ] \
            || fail "docker" "$id: containers differ. Live: $(echo "$names_live" | paste -sd ' '). Restored: $(echo "$names_rest" | paste -sd ' ')."
        running=$(in_guest "$tid" "docker ps --format '{{.Names}}' | wc -l")
        line+=" · docker ${running}/$(echo "$names_rest" | grep -c .) running"
    fi

    destroy_test_guest "$tid" || fail "cleanup" "Could not destroy test guest $tid."
    CURRENT_TEST_ID=""
    REPORT+="$line"$'\n'
}

case "${1:-}" in
    "") ;;
    *) echo "usage: $0" >&2; exit 2 ;;
esac

mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || fail "lock" "Another restore test is still running."

preflight
for g in $RESTORE_GUESTS; do
    log "testing guest $g"
    test_guest "$g"
done

minutes=$(( ($(date +%s) - STARTED) / 60 ))
discord "$DISCORD_INFO_WEBHOOK" "✅ Restore test OK: $(echo "$RESTORE_GUESTS" | wc -w) guest(s), ${minutes} min" \
    "${REPORT}${WARNINGS}" 3066993
kuma up "$(echo "$RESTORE_GUESTS" | wc -w) guest(s) restored and verified, ${minutes} min"
log "OK: $(echo "$REPORT" | paste -sd ' ')"
exit 0
