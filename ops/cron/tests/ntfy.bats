#!/usr/bin/env bats
# lib/ntfy.sh: what a failed send logs, which alerts are queued, and how the
# queue is resent (#599).

setup() {
    T=$(mktemp -d)
    export NTFY_QUEUE_DIR="$T/queue" NTFY_TOPIC=secret-topic
    # shellcheck source=../lib/ntfy.sh
    source "$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/lib/ntfy.sh"
    # Records "<title>|<priority>|<click>|<message>"; refuses titles matching $REFUSE.
    curl() {
        local title="" prio="" click="" msg=""
        while [ $# -gt 0 ]; do
            case "$1" in
                -H) case "$2" in Title:*) title=${2#Title: } ;; Priority:*) prio=${2#Priority: } ;; Click:*) click=${2#Click: } ;; esac; shift ;;
                --data-raw) msg=$2; shift ;;
            esac
            shift
        done
        printf '%s|%s|%s|%s\n' "$title" "$prio" "$click" "$msg" >> "$T/tried"
        if [ -n "${REFUSE:-}" ] && [[ "$title" =~ $REFUSE ]]; then printf 429; return 22; fi
        printf 200
    }
}

teardown() { rm -rf "$T"; }

queued() { find "$NTFY_QUEUE_DIR" -type f ! -name '.*' 2>/dev/null | wc -l; }
age() { sed -i "1s/.*/$(( $(date +%s) - $2 ))/" "$(grep -lx "$1" "$NTFY_QUEUE_DIR"/*)"; }

@test "a failed send returns 1 and logs the status and title on stderr, never the topic" {
    REFUSE=.
    [ -z "$(ntfy_send Hello body 2>/dev/null)" ]
    run ntfy_send Hello body
    [ "$status" -eq 1 ]
    [[ "$output" == *429*Hello* ]]
    [[ "$output" != *secret-topic* ]]
}

@test "a failed alert is queued when high, urgent or -u, not when routine" {
    REFUSE=.
    ntfy_alert Routine body || true
    [ "$(queued)" -eq 0 ]
    ntfy_alert High body high || true
    ntfy_alert Urgent body urgent || true
    ntfy_alert -u Pass body || true
    [ "$(queued)" -eq 3 ]
}

@test "a delivered alert is not queued" {
    ntfy_alert High body high
    [ "$(queued)" -eq 0 ]
}

@test "the same title is queued once, with its newest message" {
    REFUSE=.
    ntfy_alert Disk "85%" high || true
    ntfy_alert Disk "90%" high || true
    [ "$(queued)" -eq 1 ]
    REFUSE=""
    ntfy_queue_flush
    [[ "$(tail -n 1 "$T/tried")" == *"90%" ]]
}

@test "flush resends the alert as it was, marked delayed, and removes it" {
    REFUSE=.
    ntfy_alert -u -c https://x.test/s "Morning pass" $'line one\nline two' default sunrise || true
    REFUSE=""; : > "$T/tried"
    ntfy_queue_flush
    grep -q '^Morning pass|default|https://x.test/s|(delayed, first sent .*) line one$' "$T/tried"
    grep -qx 'line two' "$T/tried"
    [ "$(queued)" -eq 0 ]
}

@test "flush goes oldest first, stops at the first failure and drops what is over 3 days old" {
    REFUSE=.
    for t in Newest Middle Oldest Expired; do ntfy_alert "$t" body high || true; done
    age Middle 100; age Oldest 200; age Expired 300000
    REFUSE=Middle; : > "$T/tried"
    ntfy_queue_flush
    [ "$(cut -d'|' -f1 "$T/tried" | paste -sd' ')" = "Oldest Middle" ]
    [ "$(queued)" -eq 2 ]
}

@test "under bats, the real curl is never run and nothing reaches the default queue" {
    unset -f curl
    unset NTFY_QUEUE_DIR
    export HOME="$T/home"
    # A PATH lookup that finds the system curl, without the risk of running it.
    type() { echo /usr/bin/curl; }
    run ntfy_alert High body urgent
    [ "$status" -eq 1 ]
    [[ "$output" == *"not sent"* ]]
    [ ! -e "$T/home" ]
}
