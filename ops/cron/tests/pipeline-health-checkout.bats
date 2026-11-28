#!/usr/bin/env bats
# Unit tests for check_checkout in ops/cron/pipeline-health-cron.sh (#340): a
# registered project with no clone at $BASE_DIR/<project>, which every cron
# skips, gets one ntfy per episode instead of only a log line.
#
# Run: bunx bats ops/cron/tests/pipeline-health-checkout.bats

setup() {
    export T="$BATS_TMPDIR/ph-checkout-$$"
    rm -rf "$T"; mkdir -p "$T/state" "$T/base/cloned/.git"
    export STATE_DIR="$T/state" BASE_DIR="$T/base"
    export NTFY_OUT="$T/ntfy"
    export NOTIFY_RC=0

    log() { echo "$*"; }
    notify_checked() { echo "$1 | $2" >> "$NTFY_OUT"; return "$NOTIFY_RC"; }

    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    # shellcheck source=../lib/archon-projects.sh
    source "$CRON_DIR/lib/archon-projects.sh"
    # shellcheck disable=SC1090
    source <(awk '/^check_checkout\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON_DIR/pipeline-health-cron.sh")
}

teardown() { rm -rf "$T"; }

ntfys() { [ -f "$NTFY_OUT" ] && wc -l < "$NTFY_OUT" || echo 0; }

@test "a project with a clone: no ntfy, no marker, no log" {
    run check_checkout cloned
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$STATE_DIR/checkout-missing-cloned" ]
}

@test "a missing clone alerts once across two runs, logged on both" {
    run check_checkout gone
    [[ "$output" == *"no clone at $BASE_DIR/gone"* ]]
    run check_checkout gone
    [[ "$output" == *"no clone at $BASE_DIR/gone"* ]]
    [ "$(ntfys)" -eq 1 ]
    grep -q "^No checkout: gone | gone is in ops/cron/archon-projects.txt but $BASE_DIR/gone is not a git clone" "$NTFY_OUT"
    [ -e "$STATE_DIR/checkout-missing-gone" ]
}

@test "a directory that is not a clone counts as missing" {
    mkdir -p "$BASE_DIR/bare"
    run check_checkout bare
    [ "$(ntfys)" -eq 1 ]
}

@test "the clone appearing: marker removed, recovered logged" {
    touch "$STATE_DIR/checkout-missing-gone"
    mkdir -p "$BASE_DIR/gone/.git"
    run check_checkout gone
    [[ "$output" == *"gone — recovered"* ]]
    [ ! -e "$STATE_DIR/checkout-missing-gone" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "an undelivered ntfy sets no marker and is sent again next tick" {
    NOTIFY_RC=1
    run check_checkout gone
    [[ "$output" == *"ntfy not delivered"* ]]
    [ ! -e "$STATE_DIR/checkout-missing-gone" ]
    NOTIFY_RC=0
    run check_checkout gone
    [ "$(ntfys)" -eq 2 ]
    [ -e "$STATE_DIR/checkout-missing-gone" ]
}
