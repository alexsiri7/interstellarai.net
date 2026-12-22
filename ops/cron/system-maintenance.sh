#!/usr/bin/env bash
# system-maintenance.sh — weekly host upkeep, run as asiri from cron:
#   0 4 * * 0 <repo>/ops/cron/system-maintenance.sh >> ~/.local/state/archon-cron/logs/system-maintenance.log 2>&1
#
# Every privileged command goes through `sudo -n` against the fixed shapes in
# /etc/sudoers.d/archon-cron (ops/host/sudoers-archon-cron, installed by
# ops/host/install.sh). `-n` means a missing or drifted sudoers entry fails
# loud ("sudo: a password is required") instead of hanging on a prompt.
#
#   1. apt-get update / full-upgrade / autoremove (upgradable count logged before
#      and after; anything still upgradable afterwards is explained: kept back
#      or deferred by phasing). full-upgrade, not upgrade: `upgrade` never
#      installs a new package or removes an old one, so an update whose deps
#      changed (nvidia-driver pulling in nvidia-firmware-*, linux-firmware
#      splitting into sub-packages, fwupd 1.9 -> 2.0 needing libfwupd3) stays
#      "kept back" forever. Ubuntu phased updates are left alone by apt's default
#      (APT::Get::Always-Include-Phased-Updates is unset), as they should be.
#   2. remove every disabled snap revision (ops/host/snap-prune-disabled)
#   3. journalctl --vacuum-size=500M
#   4. smartctl -H on every disk lsblk reports; ntfy anything not PASSED. A disk
#      behind a USB bridge plain -H does not recognise is retried with the USB
#      -d types and, if none works, logged as "health unknown" without failing
#      the run
#   5. /var/run/reboot-required → one ntfy per running kernel (marker in STATE_DIR)
#
# Writes $STATE_DIR/system-maintenance-status (same shape as db-backup-status);
# pipeline-health-cron.sh (check_system_maintenance) ntfys when it reads
# `failed` or goes stale. Any failed step: log + ntfy + exit 1.

set -uo pipefail

# cron's PATH is /usr/bin:/bin; privileged commands use full paths (below), the
# rest (apt, lsblk, curl, sudo) live in /usr/bin. Append, never prepend, so a
# test harness can put stubs first.
export PATH="$PATH:/usr/sbin:/sbin"
export DEBIAN_FRONTEND=noninteractive

LOG_TAG="[system-maintenance]"
STATE_DIR="${SYSTEM_MAINT_STATE_DIR:-$HOME/.archon/pipeline-health-state}"
# Where the crontab sends this script's output (see ops/cron/crontab); named in ntfy bodies only.
LOG_DIR="${ARCHON_CRON_LOG_DIR:-$HOME/.local/state/archon-cron/logs}"
STATUS_FILE="$STATE_DIR/system-maintenance-status"
REBOOT_MARKER="$STATE_DIR/system-maintenance-reboot-notified"
REBOOT_REQUIRED="${SYSTEM_MAINT_REBOOT_REQUIRED:-/var/run/reboot-required}"
JOURNAL_MAX="${SYSTEM_MAINT_JOURNAL_MAX:-500M}"
# The -d types tried, in order, on a disk behind a USB bridge plain
# `smartctl -H` does not recognise: SAT (most USB-SATA bridges), then the
# NVMe-over-USB bridges. Each one is in the `smartctl -H` pattern in
# ops/host/sudoers-archon-cron; keep the two lists equal.
SMART_USB_TYPES="sat sntasmedia sntjmicron sntrealtek"

# Full paths for every `sudo -n` call: they are what the sudoers entries match,
# independent of cron's PATH. Read-only calls (snap list, apt list, lsblk,
# journalctl --disk-usage) go through PATH like any other command.
APT_GET=/usr/bin/apt-get
SNAP_PRUNE=/usr/local/sbin/snap-prune-disabled
JOURNALCTL=/usr/bin/journalctl
SMARTCTL=/usr/sbin/smartctl

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/secrets.sh
source "$SCRIPT_DIR/lib/secrets.sh"
secrets_load NTFY_TOPIC SYSTEM_MAINT_SMART_SKIP SYSTEM_MAINT_SMART_DEVTYPE
: "${NTFY_TOPIC:?NTFY_TOPIC not set — add it to Doppler factory/prd}"

# Per-disk SMART settings, keyed by the name lsblk prints; read after
# secrets.env so they can live there.
# Space-separated disk names to leave out of the SMART check.
SMART_SKIP="${SYSTEM_MAINT_SMART_SKIP:-}"
# Space-separated <disk>=<type> pins (e.g. "sdd=sntrealtek"): that disk is
# queried only with that type (one of SMART_USB_TYPES), skipping the plain probe.
SMART_DEVTYPE="${SYSTEM_MAINT_SMART_DEVTYPE:-}"

log() { echo "$LOG_TAG $(date '+%Y-%m-%d %H:%M:%S') $*"; }

notify() {
    local title="$1" msg="$2" priority="${3:-default}" tags="${4:-robot}"
    if ! curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s --fail -o /dev/null --max-time 20 \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" \
        -d "$msg" 2>/dev/null; then
        log "WARNING: ntfy undelivered: $title"
    fi
}

FAILED=()
fail() {  # <step> <reason> — every error is logged; a step is listed once in the status file
    log "ERROR: $1 — $2"
    case " ${FAILED[*]-} " in *" $1 "*) return ;; esac
    FAILED+=("$1")
}

# root <step> <cmd...>: run one privileged command through `sudo -n`, streaming
# its output into the log. A sudo refusal is reported as such so the fix is
# obvious (re-run `sudo ops/host/install.sh`).
root() {
    local step="$1"; shift
    local out rc
    log "+ sudo -n $*"
    out=$(sudo -n "$@" 2>&1); rc=$?
    [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/    /'
    if [ "$rc" -ne 0 ]; then
        if printf '%s\n' "$out" | grep -q '^sudo: '; then
            fail "$step" "sudo -n refused '$*' (exit $rc) — sudoers entry missing? re-run: sudo ops/host/install.sh"
        else
            fail "$step" "'$*' exited $rc"
        fi
    fi
    return "$rc"
}

upgradable_count() { apt list --upgradable 2>/dev/null | grep -c '\[upgradable from:' || true; }

disabled_snaps() { snap list --all 2>/dev/null | awk 'NR > 1 && $6 ~ /disabled/ {n++} END {print n + 0}'; }

# apt_sim_section <heading regex>: the package names listed under that heading
# in a `apt-get -s full-upgrade` simulation (needs no root; `-s` is not one of
# the sudoers shapes and never runs through sudo), space-separated, or empty.
APT_SIM=""
apt_sim_section() {
    printf '%s\n' "$APT_SIM" | awk -v h="$1" '$0 ~ h {on=1; next} on && !/^ / {exit} on {print}' | xargs
}

# smart_query <dev> [type]: one `smartctl [-d type] -H /dev/<dev>` through
# sudo -n, output in $smart_out, exit status in $smart_rc. Returns 0 when
# smartctl reached a health verdict (good or bad), 1 when it could not query
# the disk at all (an unknown USB bridge, the wrong -d type, a refused sudo).
# Exit bit 3 is smartctl's "DISK FAILING".
smart_out=""; smart_rc=0; smart_cmd=""; smart_type=""
smart_query() {
    local args=(-H "/dev/$1")
    [ -n "${2:-}" ] && args=(-d "$2" "${args[@]}")
    smart_type="${2:-}"
    smart_cmd="smartctl ${args[*]}"
    log "+ sudo -n $SMARTCTL ${args[*]}"
    smart_out=$(sudo -n "$SMARTCTL" "${args[@]}" 2>&1); smart_rc=$?
    printf '%s\n' "$smart_out" | grep -qiE 'overall-health|SMART Health Status' || [ $((smart_rc & 8)) -ne 0 ]
}

# smart_judge <dev>: PASSED, or fail + urgent ntfy, on smart_query's last output.
# A bridge that rejects the SMART status opcode makes smartctl judge health from
# the attributes instead and set exit bit 2 alone ("command failed"); that
# PASSED stands. Any other bit set (failing, prefail attributes, error logs) fails.
smart_judge() {
    local how=""
    if [ "$smart_rc" -eq 4 ] && printf '%s\n' "$smart_out" | grep -q 'based on an Attribute check'; then
        how=" (attribute check)"
    fi
    if { [ "$smart_rc" -eq 0 ] || [ -n "$how" ]; } && printf '%s\n' "$smart_out" | grep -q 'PASSED'; then
        log "smart: /dev/$1 PASSED$how${smart_type:+ (-d $smart_type)}"
        passed=$((passed + 1))
        return
    fi
    local verdict
    verdict=$(printf '%s\n' "$smart_out" | grep -iE 'overall-health|result:|unable|failed' | head -n3 | tr '\n' ' ')
    [ -n "$verdict" ] || verdict="(no health line in output; exit $smart_rc)"
    printf '%s\n' "$smart_out" | sed 's/^/    /'
    fail "smart:/dev/$1" "not PASSED — $verdict"
    notify "SMART: /dev/$1 not PASSED on $(hostname)" \
        "$smart_cmd (exit $smart_rc): $verdict — see $LOG_DIR/system-maintenance.log" \
        urgent rotating_light,floppy_disk
}

# smart_check <dev>: plain -H first. A disk whose plain -H names a USB bridge
# smartctl does not recognise is retried with each USB -d type; one no type can
# query is "health unknown" — logged, not a failure: the probe failed, not the
# disk. A SYSTEM_MAINT_SMART_DEVTYPE pin queries the disk with that type alone.
# Anything else that reaches no verdict (a disk that cannot be opened, a pinned
# type that no longer reads it) fails, as does a sudo refusal.
smart_check() {
    local dev="$1" pin="" p t
    for p in $SMART_DEVTYPE; do
        [ "${p%%=*}" = "$dev" ] && pin="${p#*=}"
    done
    if [ -n "$pin" ]; then
        if [[ " $SMART_USB_TYPES " != *" $pin "* ]]; then
            fail "smart:/dev/$dev" "SYSTEM_MAINT_SMART_DEVTYPE type '$pin' is not one of the sudoers shapes ($SMART_USB_TYPES)"
            return
        fi
        smart_query "$dev" "$pin" || { smart_refused "$dev" && return; }
        smart_judge "$dev"
        return
    fi
    smart_query "$dev" && { smart_judge "$dev"; return; }
    smart_refused "$dev" && return
    if ! printf '%s\n' "$smart_out" | grep -qE 'Unknown USB bridge|specify device type with the -d option'; then
        smart_judge "$dev"
        return
    fi
    for t in $SMART_USB_TYPES; do
        smart_query "$dev" "$t" && { smart_judge "$dev"; return; }
        smart_refused "$dev" && return
    done
    printf '%s\n' "$smart_out" | sed 's/^/    /'
    log "smart: /dev/$dev health unknown (unsupported USB bridge: no -d type in '$SMART_USB_TYPES' could query it)"
    unknown+=("$dev")
}

# smart_refused <dev>: a sudo refusal is a sudoers problem, never "unknown".
smart_refused() {
    printf '%s\n' "$smart_out" | grep -q '^sudo: ' || return 1
    printf '%s\n' "$smart_out" | sed 's/^/    /'
    fail "smart:/dev/$1" "sudo -n refused '$smart_cmd' (exit $smart_rc) — sudoers entry missing? re-run: sudo ops/host/install.sh"
}

mkdir -p "$STATE_DIR"
log "=== system maintenance start ==="

# --- 1. apt ---------------------------------------------------------------
before=$(upgradable_count)
log "apt: $before package(s) upgradable before"
if root apt "$APT_GET" update; then
    root apt "$APT_GET" -y -o Dpkg::Options::=--force-confold full-upgrade
    root apt "$APT_GET" -y autoremove
fi
after=$(upgradable_count)
log "apt: $after package(s) upgradable after (was $before)"
# Anything still upgradable is either kept back (unsatisfiable deps, a hold —
# stuck until a human looks) or deferred by phasing (fine). Name them so the
# log says which, and record the kept-back set in the status file.
kept_back=""; phased=""
if [ "$after" -gt 0 ]; then
    APT_SIM=$(apt-get -s -o Dpkg::Options::=--force-confold full-upgrade 2>&1)
    kept_back=$(apt_sim_section '^The following packages have been kept back:')
    phased=$(apt_sim_section '^The following upgrades have been deferred due to phasing:')
    [ -n "$phased" ] && log "apt: deferred by phasing (left alone): $phased"
    if [ -n "$kept_back" ]; then
        log "apt: KEPT BACK after full-upgrade (needs a look — hold, or unsatisfiable deps): $kept_back"
    elif [ -z "$phased" ]; then
        log "apt: $after still upgradable but the simulation lists nothing kept back or phased:"
        printf '%s\n' "$APT_SIM" | grep -vE '^(NOTE:|      |Inst |Conf |Remv )' | sed 's/^/    /'
    fi
fi

# --- 2. snap ----------------------------------------------------------------
removed=0
disabled=$(disabled_snaps)
if [ "$disabled" -gt 0 ]; then
    root snap "$SNAP_PRUNE"
    removed=$((disabled - $(disabled_snaps)))
fi
log "snap: removed $removed disabled revision(s)"

# --- 3. journal ---------------------------------------------------------------
log "journal: $(journalctl --disk-usage 2>/dev/null || echo 'usage unknown')"
root journal "$JOURNALCTL" --vacuum-size="$JOURNAL_MAX"

# --- 4. SMART -----------------------------------------------------------------
checked=0; passed=0; unknown=()
for dev in $(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1}'); do
    case " $SMART_SKIP " in *" $dev "*) log "smart: /dev/$dev skipped (SYSTEM_MAINT_SMART_SKIP)"; continue ;; esac
    checked=$((checked + 1))
    smart_check "$dev"
done
log "smart: checked $checked disk(s), $passed PASSED${unknown[*]:+, health unknown: ${unknown[*]}}"

# --- 5. reboot pending ----------------------------------------------------
if [ -f "$REBOOT_REQUIRED" ]; then
    kernel=$(uname -r)
    if [ -f "$REBOOT_MARKER" ] && [ "$(cat "$REBOOT_MARKER")" = "$kernel" ]; then
        log "reboot: pending, already notified for running kernel $kernel"
    else
        pkgs=$( [ -r "$REBOOT_REQUIRED.pkgs" ] && sort -u "$REBOOT_REQUIRED.pkgs" | tr '\n' ' ' )
        log "reboot: pending (running kernel $kernel${pkgs:+; packages: $pkgs}) — notifying"
        notify "Reboot pending on $(hostname)" \
            "reboot pending; safe-reboot reboots in the next idle 02:30-06:30 window (safe-reboot status says what blocks it). Running kernel $kernel.${pkgs:+ Triggered by: $pkgs}" \
            default arrows_counterclockwise
        printf '%s\n' "$kernel" > "$REBOOT_MARKER"
    fi
else
    [ -f "$REBOOT_MARKER" ] && { rm -f "$REBOOT_MARKER"; log "reboot: no longer pending — marker cleared"; }
fi

# --- status + exit -----------------------------------------------------------
now=$(date +%s)
last_ok=$(grep -s '^last_ok=' "$STATUS_FILE" | cut -d= -f2 || true)
failed_csv=$(IFS=,; echo "${FAILED[*]-}")
if [ ${#FAILED[@]} -eq 0 ]; then
    last_ok="$now"; run_status=ok
else
    run_status=failed
fi
{
    echo "last_run=$now"
    echo "last_run_status=$run_status"
    echo "last_run_failed=$failed_csv"
    echo "last_run_kept_back=$(printf '%s' "$kept_back" | tr ' ' ',')"
    echo "last_ok=${last_ok:-0}"
} > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

if [ ${#FAILED[@]} -gt 0 ]; then
    log "=== system maintenance FAILED: $failed_csv ==="
    notify "System maintenance FAILED: $failed_csv" \
        "system-maintenance.sh on $(hostname) failed step(s): $failed_csv. See $LOG_DIR/system-maintenance.log." \
        high warning
    exit 1
fi
log "=== system maintenance done (apt $before -> $after upgradable${kept_back:+, KEPT BACK: $kept_back}, $removed snap rev(s) removed, $passed of $checked disk(s) PASSED${unknown[*]:+, health unknown: ${unknown[*]}}) ==="
