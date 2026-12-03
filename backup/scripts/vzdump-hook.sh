#!/bin/bash
# vzdump hook script
#
# Runs inside the scheduled Proxmox backup job (vzdump --script ...).
#   job-start   : reset run state, pre-flight checks (target mounted, free space)
#   backup-end  : record each finished archive
#   backup-abort: record each failed guest
#   job-end     : copy new archives to the second disk, prune it,
#                 report to Discord (info / alerts) and Uptime Kuma (push)
#   job-abort   : alert
#
# Secrets (webhook URLs, Kuma push URL) live in $ENV_FILE, mode 600,
# never in this script or in git.

set -uo pipefail

ENV_FILE=/etc/vzdump-hook.env
# shellcheck disable=SC1090
[ -r "$ENV_FILE" ] && . "$ENV_FILE"

DISCORD_INFO_WEBHOOK="${DISCORD_INFO_WEBHOOK:-}"
DISCORD_ALERT_WEBHOOK="${DISCORD_ALERT_WEBHOOK:-}"
KUMA_PUSH_URL="${KUMA_PUSH_URL:-}"          # base URL without ?status=...
PRIMARY_MOUNT="${PRIMARY_MOUNT:-/mnt/disk1}"
PRIMARY_DIR="${PRIMARY_DIR:-/mnt/disk1/pve-backup/dump}"
SECOND_STORAGE="${SECOND_STORAGE:-backup-disk2}"
SECOND_MOUNT="${SECOND_MOUNT:-/mnt/disk2}"
SECOND_DIR="${SECOND_DIR:-/mnt/disk2/pve-backup/dump}"
MIN_FREE_GB="${MIN_FREE_GB:-40}"            # must exceed the largest single archive

STATE_DIR=/run/vzdump-hook
phase="${1:-}"
vmid="${3:-}"

log() { logger -t vzdump-hook -- "$*"; }

free_gb() { df --output=avail -BG "$1" 2>/dev/null | tail -1 | tr -dc '0-9'; }

human() { numfmt --to=iec --suffix=B "${1:-0}"; }

discord() { # webhook title description color
    local url="$1"
    [ -n "$url" ] || return 0
    jq -n --arg t "$2" --arg d "$3" --argjson c "$4" --arg h "$(hostname)" \
        '{username: "Proxmox backup",
          embeds: [{title: $t, description: $d, color: $c,
                    footer: {text: $h}, timestamp: (now | todate)}]}' \
    | curl -fsS -m 15 -H 'Content-Type: application/json' -d @- "$url" >/dev/null \
    || log "Discord webhook failed"
}

kuma() { # up|down message
    [ -n "$KUMA_PUSH_URL" ] || return 0
    curl -fsS -m 15 -G "$KUMA_PUSH_URL" \
        --data-urlencode "status=$1" --data-urlencode "msg=$2" >/dev/null \
    || log "Uptime Kuma push failed"
}

fail() { # step detail
    log "FAIL [$1] $2"
    touch "$STATE_DIR/alerted"
    discord "$DISCORD_ALERT_WEBHOOK" "❌ Backup failed: $1" "$2" 15158332
    kuma down "$1: $2"
}

preflight() {
    mountpoint -q "$PRIMARY_MOUNT" \
        || { fail "pre-flight" "\`$PRIMARY_MOUNT\` is not mounted."; return 1; }
    local free
    free=$(free_gb "$PRIMARY_MOUNT")
    [ "${free:-0}" -ge "$MIN_FREE_GB" ] \
        || { fail "pre-flight" "Only ${free:-0} GB free on \`$PRIMARY_MOUNT\` (minimum ${MIN_FREE_GB} GB)."; return 1; }
}

copy_to_second() {
    mountpoint -q "$SECOND_MOUNT" \
        || { fail "copy to second disk" "\`$SECOND_MOUNT\` is not mounted."; return 1; }

    local need free
    need=$(( $(awk '{s += $3} END {print s + 0}' "$STATE_DIR/done") / 1024 / 1024 / 1024 + 5 ))
    free=$(free_gb "$SECOND_MOUNT")
    [ "${free:-0}" -ge "$need" ] \
        || { fail "copy to second disk" "Needs ~${need} GB, only ${free:-0} GB free on \`$SECOND_MOUNT\`."; return 1; }

    # Copy only new files. No --delete: a file lost on disk 1 must not vanish from disk 2.
    rsync -a --ignore-existing --exclude='*.tmp' --exclude='*.dat' \
        "$PRIMARY_DIR"/ "$SECOND_DIR"/ \
        || { fail "copy to second disk" "rsync exited with code $?."; return 1; }

    # Retention on disk 2 comes from the storage's own prune-backups setting.
    pvesm prune-backups "$SECOND_STORAGE" >/dev/null \
        || { fail "prune second disk" "pvesm prune-backups $SECOND_STORAGE failed."; return 1; }
}

finish() {
    local failed count bytes started duration
    failed=$(sort -un "$STATE_DIR/failed" | paste -sd ' ')
    count=$(wc -l < "$STATE_DIR/done")
    bytes=$(awk '{s += $3} END {print s + 0}' "$STATE_DIR/done")
    started=$(cat "$STATE_DIR/start" 2>/dev/null || date +%s)
    duration=$(( ($(date +%s) - started) / 60 ))

    if [ -n "$failed" ]; then
        fail "guest backup" "Failed guests: **${failed}**. Succeeded: ${count}. See the task log in the Proxmox UI."
        return
    fi
    if [ "$count" -eq 0 ]; then
        fail "guest backup" "The job finished but no archive was written."
        return
    fi

    copy_to_second || return

    local lines
    lines=$(awk '{printf "`%s` %s\n", $1, $2}' "$STATE_DIR/done" | sort -n)
    discord "$DISCORD_INFO_WEBHOOK" "✅ Backup OK: ${count} guests, $(human "$bytes")" \
"${lines}

Duration: ${duration} min
Free: \`${PRIMARY_MOUNT}\` $(free_gb "$PRIMARY_MOUNT") GB · \`${SECOND_MOUNT}\` $(free_gb "$SECOND_MOUNT") GB" \
        3066993
    kuma up "${count} guests, $(human "$bytes"), ${duration} min"
    log "OK: ${count} guests, ${bytes} bytes, ${duration} min"
}

case "$phase" in
    job-start)
        rm -rf "$STATE_DIR"
        mkdir -p "$STATE_DIR"
        : > "$STATE_DIR/done"
        : > "$STATE_DIR/failed"
        date +%s > "$STATE_DIR/start"
        preflight || exit 1     # non-zero here makes vzdump abort the whole job
        ;;
    backup-end)
        target="${TARGET:-}"
        size=$(stat -c %s "$target" 2>/dev/null || echo 0)
        printf '%s %s %s\n' "$vmid" "$(human "$size")" "$size" >> "$STATE_DIR/done"
        ;;
    backup-abort)
        echo "$vmid" >> "$STATE_DIR/failed"
        ;;
    job-abort)
        [ -f "$STATE_DIR/alerted" ] || fail "vzdump job" "The backup job aborted. See the task log in the Proxmox UI."
        ;;
    job-end)
        finish
        ;;
esac

exit 0
