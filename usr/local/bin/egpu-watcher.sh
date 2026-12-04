#!/bin/bash

[ "$(id -u)" -eq 0 ] || { echo "must run as root"; exit 1; }

LOG="/var/log/egpu-watcher.log"
: > "$LOG"
log() { printf '%s %s\n' "$(date +%T)" "$*" | tee -a "$LOG"; }

log "started"
USER_UID=1000 #change if needed

USER_NAME=$(getent passwd $USER_UID | cut -d: -f1)
USER_HOME=$(getent passwd $USER_UID | cut -d: -f6)

[ -z "$USER_NAME" ] && { log "no uid 1000"; exit 1; }

DOCK_SCRIPT="$USER_HOME/.docksettings/docksettings.sh"
DOCK_STATE="$(dirname "$DOCK_SCRIPT")/docksettings/global_state"

STATE_FILE="/var/lib/egpu-watcher.state"
EGPU_ID="1002:73bf" #RX6800
IGPU_ID="1002:1638" #z1 extreme igpu
EGPU_VENDOR="${EGPU_ID%%:*}"
EGPU_DEVICE="${EGPU_ID##*:}"

NODRM_TIMEOUT=8

mkdir -p "$(dirname "$STATE_FILE")"

norm() { printf '%s' "$1" | tr 'A-F' 'a-f' | sed 's/^0x//'; }

find_pci() {
    local dev
    for dev in /sys/bus/pci/devices/*; do
        [ -d "$dev" ] || continue
        [ -r "$dev/vendor" ] || continue
        if [ "$(norm "$(cat "$dev/vendor" 2>/dev/null)"):$(norm "$(cat "$dev/device" 2>/dev/null)")" = \
             "$(norm "$EGPU_VENDOR"):$(norm "$EGPU_DEVICE")" ]; then
            printf '%s\n' "$dev"
            return 0
        fi
    done
    return 1
}

# Last successfully applied profile, as recorded by docksettings
applied_state() {
    grep -oE '\b(igpu|egpu)\b' "$DOCK_STATE" 2>/dev/null | tail -1
}

NODRM_SINCE=""
BOOT_DONE=false
RETRIES=0

#await proper boot
sleep 5

while true; do
    if [ -f "$STATE_FILE" ]; then
        PREV_STATE=$(cat "$STATE_FILE")
    else
        PREV_STATE="unknown"
    fi

    PCI=""
    if ! PCI="$(find_pci)"; then
        CURR_STATE="absent"
        NODRM_SINCE=""
    elif compgen -G "$PCI/drm/card*" >/dev/null; then
        CURR_STATE="present"
        NODRM_SINCE=""
    else
        CURR_STATE="pending"
        if [ -z "$NODRM_SINCE" ]; then
            NODRM_SINCE=$(date +%s)
            log "eGPU present, no DRM - timer started"
        fi
    fi

    # Hardware state -> docksettings vocabulary
    DESIRED="igpu"
    [ "$CURR_STATE" = "present" ] && DESIRED="egpu"

    if [ "$CURR_STATE" != "pending" ]; then
        APPLIED=$(applied_state)

        # Act on a state change, or whenever what's applied doesn't match
        # the hardware — a failed switch is retried instead of being lost.
        if [ "$CURR_STATE" != "$PREV_STATE" ] || [ "$DESIRED" != "$APPLIED" ]; then
            log "state: $PREV_STATE -> $CURR_STATE (applied: ${APPLIED:-none}, desired: $DESIRED)"
            case "$CURR_STATE" in
                present)
                    "$USER_HOME/bin/switch-egpu.sh" "$EGPU_ID"
                    ;;
                absent)
                    "$USER_HOME/bin/switch-internal.sh" "$IGPU_ID"
                    ;;
            esac

            APPLIED=$(applied_state)
            if [ "$DESIRED" = "$APPLIED" ]; then
                RETRIES=0
            else
                RETRIES=$(( RETRIES + 1 ))
                BACKOFF=$(( 5 * RETRIES ))
                [ "$BACKOFF" -gt 60 ] && BACKOFF=60
                log "switch did not stick (applied: ${APPLIED:-none}, desired: $DESIRED) - retry in ${BACKOFF}s"
                sleep "$BACKOFF"
            fi
        elif [ "$CURR_STATE" = "present" ] && [ "$BOOT_DONE" = false ]; then
            # Boot-time only: re-init eGPU without applying profiles
            log "state: still present, re-initializing eGPU (no profile apply)"
            "$USER_HOME/bin/switch-egpu.sh" "$EGPU_ID" --no-apply
        fi
        BOOT_DONE=true
    fi

    [ "$CURR_STATE" != "pending" ] && echo "$CURR_STATE" > "$STATE_FILE"
    log "$CURR_STATE"

    if [ "$CURR_STATE" = "pending" ]; then
        elapsed=$(( $(date +%s) - NODRM_SINCE ))
        if [ "$elapsed" -ge "$NODRM_TIMEOUT" ]; then
            log "no DRM for ${elapsed}s - rebooting"
            [ -e "$PCI/remove" ] && echo 1 > "$PCI/remove"
            echo s | sudo tee /proc/sysrq-trigger    # sync
            echo u | sudo tee /proc/sysrq-trigger    # remount everything read-only
            echo b | sudo tee /proc/sysrq-trigger    # reboot now
        fi
    fi

    sleep 3
done
