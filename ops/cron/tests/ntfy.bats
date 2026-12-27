#!/usr/bin/env bats
# lib/ntfy.sh: what a failed send logs, which alerts are queued, and how the
# queue is resent (#599).

setup() {
    T=$(mktemp -d)
    export NTFY_QUEUE_DIR="$T/queue" NTFY_TOPIC=secret-topic
    # shellcheck source=../lib/ntfy.sh
    source "$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/lib/ntfy.sh"
    # Records "<title>|<priority>|<click>|<message>"; refuses titles matching $REFUSE,
    # with curl's status for an HTTP error: 22 under --fail, 0 without it.
    curl() {
        local title="" prio="" click="" msg="" http_error_rc=0
        while [ $# -gt 0 ]; do
            case "$1" in
                -H) case "$2" in Title:*) title=${2#Title: } ;; Priority:*) prio=${2#Priority: } ;; Click:*) click=${2#Click: } ;; esac; shift ;;
                --data-raw) msg=$2; shift ;;
                --fail) http_error_rc=22 ;;
            esac
            shift
        done
        printf '%s|%s|%s|%s\n' "$title" "$prio" "$click" "$msg" >> "$T/tried"
        if [ -n "${REFUSE:-}" ] && [[ "$title" =~ $REFUSE ]]; then printf 429; return "$http_error_rc"; fi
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

@test "two alerts that share a title are both delivered; an exact repeat is queued once" {
    REFUSE=.
    ntfy_alert "Archon run parked: repo" "run AAA" high || true
    ntfy_alert "Archon run parked: repo" "run BBB" high || true
    ntfy_alert "Archon run parked: repo" "run BBB" high || true
    [ "$(queued)" -eq 2 ]
    REFUSE=""; : > "$T/tried"
    ntfy_queue_flush
    [ "$(grep -c 'run AAA$' "$T/tried")" -eq 1 ]
    [ "$(grep -c 'run BBB$' "$T/tried")" -eq 1 ]
}

# <script> <its notify's arguments...>: runs that script's own notify, refused.
refused_notify() {
    local before
    before=$(queued)
    # shellcheck disable=SC1090
    source <(awk '/^notify\(\)/{p=1} p{print} p && /}$/{exit}' "$CRON/$1")
    notify "${@:2}" || true
    [ "$(queued)" -eq $((before + 1)) ] || { echo "$1 queued nothing"; return 1; }
}

@test "a refused urgent alert from every script that sends it once is queued" {
    CRON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    secret_get() { echo secret-topic; }
    REFUSE=.
    for s in pipeline-health-cron archon-update backup-dbs restore-test story-sync sweep-audits system-maintenance tool-freshness; do
        refused_notify "$s.sh" "$s" body high
    done
    refused_notify ops-self-update.sh "ops update held" warning body
    refused_notify morning-pass.sh "Morning pass" default sunrise body https://x.test/s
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
