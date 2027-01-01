#!/usr/bin/env bats
# Unit tests for check_browser_sync in ops/cron/pipeline-health-cron.sh (#618):
# archon-as-archon browser-sync once a day, retried every tick after a failure,
# with one ntfy per episode.
#
# Run: bunx bats ops/cron/tests/pipeline-health-browser-sync.bats

setup() {
    T="$BATS_TEST_TMPDIR"
    STATE_DIR="$T" LOG_DIR="$T/logs" RUN_AS_ARCHON=0 SYNC_RC=0 NOTIFY_RC=0
    : > "$T/calls"; : > "$T/ntfy"
    log() { :; }
    runas_archon() { return "$RUN_AS_ARCHON"; }
    runas_wrapper() {
        echo "$*" >> "$T/calls"
        echo "ok npm 1.64.1"
        [ "$SYNC_RC" = 0 ] || echo "FAILED py 1.66.1"
        return "$SYNC_RC"
    }
    notify_checked() { echo "$2" >> "$T/ntfy"; return "$NOTIFY_RC"; }
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    # shellcheck disable=SC1090
    source <(awk '/^check_browser_sync\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON_DIR/pipeline-health-cron.sh")
}

lines() { wc -l < "$T/$1"; }

@test "a sync that works runs once a day" {
    check_browser_sync
    check_browser_sync
    [ "$(cat "$T/calls")" = browser-sync ]
    [ "$(lines ntfy)" -eq 0 ]
    echo 2026-01-01 > "$T/browser-sync"
    check_browser_sync
    [ "$(lines calls)" -eq 2 ]
}

@test "a failing sync is retried every tick, alerts once with what failed, and alerts again after a recovery" {
    SYNC_RC=1
    check_browser_sync
    check_browser_sync
    [ "$(lines calls)" -eq 2 ]
    [ "$(lines ntfy)" -eq 1 ]
    grep -q '^FAILED py 1.66.1' "$T/ntfy"
    SYNC_RC=0; check_browser_sync
    rm "$T/browser-sync"
    SYNC_RC=1; check_browser_sync
    [ "$(lines ntfy)" -eq 2 ]
}

@test "an undelivered alert is sent again on the next tick" {
    SYNC_RC=1 NOTIFY_RC=1
    check_browser_sync
    check_browser_sync
    [ "$(lines ntfy)" -eq 2 ]
}

@test "nothing runs while the factory does not run as archon" {
    RUN_AS_ARCHON=1
    check_browser_sync
    [ "$(lines calls)" -eq 0 ]
}
