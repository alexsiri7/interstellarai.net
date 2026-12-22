#!/usr/bin/env bats
# Tests for lib/ship-verdict.sh's ship_verdict_line: Archon v0.18's typed
# archon-ship result put back into the v0.14 verdict line (#410).
#
# The reasons are outcome.ts's `type Stop` and deliver's endings at v0.18.0:
#   .archon/workflows/sdlc/build-route/scripts/outcome.ts
#   .archon/workflows/sdlc/deliver/scripts/round.ts, scripts/outcome.ts
#   .archon/workflows/sdlc/.shared/pr.ts, .shared/scripts/report.ts
#
# Run: bunx bats ops/cron/tests/ship-verdict.bats

bats_require_minimum_version 1.5.0

setup() {
    LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/../lib" && pwd)"
    unset _SHIP_VERDICT_SH
    # shellcheck source=../lib/ship-verdict.sh
    source "$LIB/ship-verdict.sh"
}

# stop <reason> <summary> [pr_url] — a v0.18 result that delivered nothing.
stop() {
    jq -cn --arg r "$1" --arg s "$2" --arg p "${3:-}" '{delivered: false, pr_url: $p, reason: $r, summary: $s}'
}

@test "every v0.18 stop reason maps to the v0.14 verdict line settle matches" {
    local -A want=(
        [no_action]='No delivery needed: S.'
        [blocked]='Not done: blocked on #12 landing first. S.'
        [needs_contract]='Not done: the work item needs contract work before a run can start. S.'
        [split]='Not done: triage judged that the item cannot be built as one work item, so the factory files its current pieces as sub-issues. S.'
        [refuted]='No work owed in this repository: S.'
        [not_rooted]='Not done: the investigation was inconclusive. S.'
    )
    local r out
    for r in "${!want[@]}"; do
        out=$(ship_verdict_line "$(stop "$r" S.)" '{"contract":"BLOCKED","blocked_reason":"#12 landing first","blocked_by":[]}')
        [ "$out" = "${want[$r]}" ] || { echo "$r: got [$out]"; return 1; }
        [[ "$out" =~ $VERDICT_RE ]]
    done
}

@test "ask: the plan-level stop (PLAN_STOP), each open question on a line of its own" {
    run ship_verdict_line "$(stop ask 'Two engines fit.')" '' '["Postgres or SQLite?","Keep it?"]'
    [ "$status" -eq 0 ]
    [ "$output" = "$PLAN_STOP. Two engines fit."$'\n''- Postgres or SQLite?'$'\n''- Keep it?' ]
}

@test "ask with no questions says to read the plan" {
    run ship_verdict_line "$(stop ask 'Two engines fit.')"
    [ "$status" -eq 0 ]
    [ "$output" = "$PLAN_STOP. Two engines fit."$'\n''- The planner named no question; read the plan.' ]
}

@test "a report directory adds the deciding node's report, which settle's verdict_block stops at" {
    run ship_verdict_line "$(stop refuted 'Not ours.')" '' '' /a/runs/r1
    [ "$output" = 'No work owed in this repository: Not ours.'$'\n''Report: /a/runs/r1/investigation.md' ]
    run ship_verdict_line "$(stop blocked 'S.')" '{"blocked_reason":"x y"}' '' /a/runs/r1
    [[ "$output" == *$'\nReport: /a/runs/r1/triage.md' ]]
    run ship_verdict_line "$(stop ask 'S.')" '' '' /a/runs/r1
    [[ "$output" == *$'\nReport: /a/runs/r1/plan.md' ]]
}

@test "blocked with no readable decision names no reason it does not have" {
    run ship_verdict_line "$(stop blocked 'Needs a key.')" 'not json'
    [ "$status" -eq 0 ]
    [ "$output" = "Not done: blocked on $SHIP_UNSTATED_BLOCKER. Needs a key." ]
    run ship_verdict_line "$(stop blocked 'Needs a key.')" '{"contract":"BLOCKED","blocked_reason":"  ","blocked_by":[]}'
    [ "$output" = "Not done: blocked on $SHIP_UNSTATED_BLOCKER. Needs a key." ]
}

@test "a placeholder v0.18 stop is still a placeholder once mapped (#209)" {
    # run: verdict_is_placeholder's grep -c exits 1 on a zero count, which
    # bats' errexit would take for a failure.
    local line
    line=$(ship_verdict_line "$(stop blocked test)" '{"blocked_reason":"test"}')
    run verdict_is_placeholder "$line"
    [ "$status" -eq 0 ]
    line=$(ship_verdict_line "$(stop blocked test)")
    run verdict_is_placeholder "$line"
    [ "$status" -eq 0 ]
    line=$(ship_verdict_line "$(stop needs_contract TBD)")
    run verdict_is_placeholder "$line"
    [ "$status" -eq 0 ]
    line=$(ship_verdict_line "$(stop blocked 'The fix needs #12.')" '{"blocked_reason":"#12"}')
    run ! verdict_is_placeholder "$line"
}

@test "a v0.14 result, whose summary already is the verdict, passes through unchanged" {
    local json
    json=$(jq -cn '{delivered: false, reason: "no_action", pr_url: "", summary: "No delivery needed: done.\nReport: /x/triage.md"}')
    run ship_verdict_line "$json"
    [ "$status" -eq 0 ]
    [ "$output" = $'No delivery needed: done.\nReport: /x/triage.md' ]
}

@test "deliveries are no verdict (1): delivered, not-ready reasons, or any reason with a PR" {
    run ship_verdict_line '{"delivered":true,"reason":"delivered","pr_url":"https://x/pull/1","summary":"Ready."}'
    [ "$status" -eq 1 ] && [ -z "$output" ]
    local r
    for r in implement_blocked review_open threads_open simplify_open replan ci_pr_caused ci_other round_cap failed pr_create_unresolved; do
        run ship_verdict_line "$(stop "$r" 'Ended not ready.')"
        [ "$status" -eq 1 ] || { echo "$r: $status"; return 1; }
    done
    run ship_verdict_line "$(stop ask 'Review asks.' https://x/pull/9)"
    [ "$status" -eq 1 ]
    run ship_verdict_line "$(stop not_ready 'v0.12.' https://x/pull/9)"
    [ "$status" -eq 1 ]
    run ship_verdict_line '{"delivered":false,"summary":"v0.11 shape, no verdict"}'
    [ "$status" -eq 1 ]
}

@test "a node failure report is a verdict on both engines, as before" {
    run ship_verdict_line "$(stop failed 'Not done: a node failed before this run reported its result.')"
    [ "$status" -eq 0 ]
    [ "$output" = 'Not done: a node failed before this run reported its result.' ]
}

@test "an unrecognised ending is 2, with a SHIP_UNREAD_RESULT line to park on" {
    run ship_verdict_line "$(stop frobnicated 'New.')"
    [ "$status" -eq 2 ]
    [[ "$output" == "$SHIP_UNREAD_RESULT: "*'reason "frobnicated"'*'Its summary: New.' ]]
    [[ "$output" =~ $VERDICT_RE ]]
    run ! verdict_is_placeholder "$output"
    run ship_verdict_line 'not json'
    [ "$status" -eq 2 ]
    [[ "$output" == "$SHIP_UNREAD_RESULT: "* ]]
    run ship_verdict_line '{"delivered":"false"}'
    [ "$status" -eq 2 ]
}

@test "ship_run_id and ship_run_report_dir read the transcript line" {
    local T="$BATS_TEST_TMPDIR" id=0c3f9a52-18aa-4e7c-9d0e-000000000418
    printf '[workflow] Transcript: %s/ws/logs/%s.jsonl\n' "$T" "$id" > "$T/log"
    [ "$(ship_run_id "$T/log")" = "$id" ]
    run ship_run_report_dir "$T/log"
    [ "$status" -eq 1 ]
    mkdir -p "$T/ws/artifacts/runs/$id"
    [ "$(ship_run_report_dir "$T/log")" = "$T/ws/artifacts/runs/$id" ]
    echo 'no transcript' > "$T/log2"
    run ship_run_id "$T/log2"
    [ "$status" -eq 1 ]
}

@test "ship_run_node_output refuses an id or step it would not interpolate safely" {
    export ARCHON_DB="$BATS_TEST_TMPDIR/db"
    sqlite3 "$ARCHON_DB" "CREATE TABLE remote_agent_workflow_events (id INTEGER PRIMARY KEY,
      workflow_run_id TEXT, event_type TEXT, step_name TEXT, data TEXT);
      INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, step_name, data)
      VALUES ('r1', 'node_completed', 'triage__triage', '{\"node_output\":\"{\\\"decision\\\":{\\\"contract\\\":\\\"BLOCKED\\\"}}\"}');"
    [ "$(ship_run_node_output r1 triage__triage | jq -r .decision.contract)" = BLOCKED ]
    run ship_run_node_output "r1' OR '1'='1" triage__triage
    [ "$status" -eq 1 ]
    run ship_run_node_output r1 "x'"
    [ "$status" -eq 1 ]
    run ship_run_node_output r2 triage__triage
    [ "$status" -eq 1 ]
}

@test "ship-verdict passes shellcheck" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    cd "$LIB/.."
    run shellcheck -x lib/ship-verdict.sh lib/ship-breaker.sh
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a production-setting reason that owes more after its own period does not read as the whole reason (#455)" {
    source "$BATS_TEST_DIRNAME/../lib/ship-verdict.sh"
    source "$BATS_TEST_DIRNAME/../lib/factory-close.sh"
    form='a confirmed production setting: `HOPS` = `1`; merged: #510'
    result='{"delivered":false,"reason":"blocked","summary":"Nothing else is owed."}'
    for more in '. Also blocked on X' $'.\nAlso blocked on X' '.Also blocked on X'; do
        line=$(ship_verdict_line "$result" "$(jq -nc --arg r "$form$more" '{blocked_reason:$r}')")
        [[ ! "$line" =~ $FC_SETTING_RE ]] || { echo "$line"; return 1; }
        [[ "$line" == *"Also blocked on X"* ]]
    done
    for whole in '' '.'; do
        line=$(ship_verdict_line "$result" "$(jq -nc --arg r "$form$whole" '{blocked_reason:$r}')")
        [[ "$line" =~ $FC_SETTING_RE ]] || { echo "$line"; return 1; }
    done
}

@test "a split verdict with no reason of its own is a placeholder; one with a reason is not (#421)" {
    source "$BATS_TEST_DIRNAME/../lib/ship-verdict.sh"
    line=$(ship_verdict_line '{"delivered":false,"reason":"split","summary":"test"}')
    verdict_is_placeholder "$line" || { echo "$line"; return 1; }
    line=$(ship_verdict_line '{"delivered":false,"reason":"split","summary":"Export and import are separate features."}')
    run ! verdict_is_placeholder "$line"
}
