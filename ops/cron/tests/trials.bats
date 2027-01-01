#!/usr/bin/env bats
# Tests for ops/cron/lib/trials.sh: a coding run by an Antigravity model is
# kept on record until it merges, or is discarded and redone by a trusted one.
#
# Run: bunx bats ops/cron/tests/trials.bats

bats_require_minimum_version 1.5.0

BRANCH=archon/task-archon-ship-1
STEP=build__deliver__rounds.implement__implement

setup() {
    T="$(mktemp -d)"; export T
    LIB="$(cd "$BATS_TEST_DIRNAME/../lib" && pwd)"
    export TRIAL_DIR="$T/trials" ARCHON_DB="$T/archon.db" CALLS="$T/calls" LACHESIS_FLAG_TEST=1
    export LACHESIS_PICKUP_FLAG="$T/pickup" LACHESIS_CALL_CMD="$T/bin/lachesis"
    echo LACHESIS_PICKUP=on > "$LACHESIS_PICKUP_FLAG"
    mkdir -p "$T/bin"; : > "$CALLS"
    # gh: the PR of the branch from $T/pr ("<number> <STATE>"); records every write.
    cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "api "*/jobs*) printf '{"jobs":[{"id":1,"name":"tests","status":"completed","conclusion":"failure","steps":[],"runner_id":0}]}'; exit 0 ;;
  "api "*/annotations) [ -e "$T/refusal" ] || exit 1; cat "$T/refusal"; exit 0 ;;
  "api "*/git/matching-refs/*) [ -e "$T/gh-down" ] || [ -e "$T/refs-down" ] && exit 1; cat "$T/refs" 2>/dev/null || echo '[]'; exit 0 ;;
  "pr list") [ -e "$T/gh-down" ] && exit 1; cat "$T/pr" 2>/dev/null; exit 0 ;;
  "pr view") printf '{"mergeStateStatus":"%s","statusCheckRollup":[%s]}' "$(cat "$T/merge-state")" "$(cat "$T/checks" 2>/dev/null)"; exit 0 ;;
  "issue view") cat "$T/issue-state" 2>/dev/null || echo OPEN; exit 0 ;;
esac
printf 'gh %s\n' "${*//$'\n'/ }" >> "$CALLS"
[ "$1 $2" = "pr close" ] && [ -e "$T/close-fails" ] && exit 1
[ "$1 $2" = "issue edit" ] && [ -e "$T/edit-fails" ] && exit 1
exit 0
STUB
    cat > "$T/bin/lachesis" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "$CALLS"
[ ! -e "$T/lachesis-refuses" ]
STUB
    chmod +x "$T/bin/"*
    export PATH="$T/bin:$PATH"
    sqlite3 "$ARCHON_DB" "
      CREATE TABLE remote_agent_workflow_runs (id TEXT, workflow_name TEXT, status TEXT, working_path TEXT, started_at TEXT, completed_at TEXT);
      CREATE TABLE remote_agent_workflow_events (workflow_run_id TEXT, event_type TEXT, step_name TEXT, data TEXT);"
    unset ARCHON_RUN_AS
    source "$LIB/run-as.sh"
    source "$LIB/trials.sh"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
}

teardown() { rm -rf "$T"; }

# run_row <status> [result-json] [finished-ago] — the trial's run, which
# reached its implement step.
run_row() {
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_runs VALUES ('r1', 'archon-ship', '$1', '/wt/$BRANCH', datetime('now', '-1 hour'), datetime('now', '-${3:-60} seconds'));
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_started', '$STEP', '{}');"
    [ -z "${2:-}" ] || sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_events
      VALUES ('r1', 'node_completed', 'build__report', json_object('node_output', '$2'));"
}
# node_output <run> <step> <json> — a step of the run that completed.
node_output() {
    sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_events
      VALUES ('$1', 'node_completed', '$2', json_object('node_output', '$3'));"
}
ready='{"delivered":true,"reason":"delivered","pr_url":"u"}'
asks='{"delivered":false,"reason":"ask","pr_url":"u"}'
open='{"delivered":false,"reason":"round_cap","pr_url":"u"}'

discarded() { # <outcome> — on record against the model, released, closed
    grep -qx "report_run_outcome {\"repo\":\"alexsiri7/proj\",\"issue\":7,\"kind\":\"implementation\",\"outcome\":\"$1\",\"model\":\"antigravity/gemini-4-neon-high\"}" "$CALLS"
    grep -q '^gh issue edit 7 --repo alexsiri7/proj --remove-label archon:in-progress$' "$CALLS"
    [ ! -e "$TRIAL_DIR/proj--7" ]
    trial_failed_before proj 7
}

@test "an issue with no trial is not settled here" {
    run trial_settle proj 8
    [ "$status" -eq 1 ]
}

@test "a run still going, and a ready PR waiting to merge, are left alone" {
    run_row running
    trial_settle proj 7
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs"
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    trial_settle proj 7
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
}

@test "a merged trial is done: nothing is reported, the record goes" {
    run_row completed "$ready"; echo "9 MERGED" > "$T/pr"
    trial_settle proj 7
    [ ! -s "$CALLS" ]
    run ! trial_branch proj "$BRANCH"
    run ! trial_failed_before proj 7
}

@test "a PR its review did not call ready is closed, counted and redone" {
    run_row completed "$open"; last_round review_open; echo "9 OPEN" > "$T/pr"
    trials_settle_project proj
    discarded rework
    grep -q '^gh pr close 9 --repo alexsiri7/proj --comment .*its review did not call it ready (round_cap)' "$CALLS"
    run ! grep -q delete-branch "$CALLS"
}

@test "a failed run, and one that ended with no PR, are counted as a retry" {
    run_row failed
    trial_settle proj 7
    discarded retry
    run ! grep -q 'pr close' "$CALLS"
    rm "$TRIAL_DIR/failed"; : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    run_row completed '{"delivered":false,"reason":"implement_blocked"}'
    trial_settle proj 7
    discarded retry
}

@test "a run that ended before any code was written was no trial" {
    run_row completed '{"delivered":false,"reason":"no_action"}'
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_events WHERE step_name = '$STEP'"
    run trial_settle proj 7
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
    run ! trial_branch proj "$BRANCH"
    run ! trial_failed_before proj 7
}

# fix_row <status> [result-json] — the run trial_fix_run asked for, on the same branch.
fix_row() {
    trial_fix_started proj "$BRANCH"
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_runs VALUES ('f1', 'archon-deliver', '$1', '/wt/$BRANCH', datetime('now', '-1 minute'), datetime('now'));
      INSERT INTO remote_agent_workflow_events VALUES ('f1', 'node_started', 'rounds.implement__implement', '{}');"
    [ -z "${2:-}" ] || sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_events
      VALUES ('f1', 'node_completed', 'report', json_object('node_output', '$2'));"
}

@test "a delivered PR that needs its code changed is fixed by the model that wrote it" {
    run_row completed "$ready"
    trial_fix_run proj "$BRANCH" 9 "its checks fail: tests"
    [ "${TRIAL_FIX_RUN[*]:0:5}" = "archon-deliver --adopt r1 --input pull_request=9" ]
    [[ "${TRIAL_FIX_RUN[6]}" == "work=Finish PR #9 of alexsiri7/proj,"*"its checks fail: tests"* ]]
    run ! grep -q -- --model <<<"${TRIAL_FIX_RUN[*]}"
    run trial_fix_run proj archon/task-other 9 x
    [ "$status" -eq 1 ]
}

@test "one fix run at a time, and the trial is settled by the newest" {
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    trial_fix_started proj "$BRANCH"
    run trial_fix_run proj "$BRANCH" 9 x
    [ "$status" -eq 2 ]
    fix_row running
    run trial_fix_run proj "$BRANCH" 9 x
    [ "$status" -eq 2 ]
    trial_settle proj 7
    [ ! -s "$CALLS" ]
}

@test "a fix run its review passes keeps the trial, one that uses up its rounds ends it" {
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    fix_row completed '{"ready":true,"reason":"delivered"}'
    trial_settle proj 7
    [ ! -s "$CALLS" ]
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs WHERE id = 'f1'; DELETE FROM remote_agent_workflow_events WHERE workflow_run_id = 'f1'"
    fix_row completed '{"ready":false,"reason":"round_cap"}'
    node_output f1 rounds.round '{"reason":"review_open"}'
    trial_settle proj 7
    discarded rework
}

@test "a PR that still needs work after its last fix run is discarded" {
    export TRIAL_FIX_START_SECONDS=0
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_runs VALUES
        ('f1', 'archon-deliver', 'completed', '/wt/$BRANCH', datetime('now', '-2 minutes'), datetime('now', '-1 minute')),
        ('f2', 'archon-deliver', 'completed', '/wt/$BRANCH', datetime('now', '-1 minute'), datetime('now'));
      INSERT INTO remote_agent_workflow_events VALUES
        ('f1', 'node_started', 'rounds.implement__implement', '{}'),
        ('f2', 'node_started', 'rounds.implement__implement', '{}'),
        ('f2', 'node_completed', 'report', json_object('node_output', '{\"ready\":true,\"reason\":\"delivered\"}'));"
    run trial_fix_run proj "$BRANCH" 9 "its checks fail: tests"
    [ "$status" -eq 2 ]
    trial_settle proj 7
    discarded rework
    grep -q 'pr close 9 .*after 2 fix runs it still needs work: its checks fail: tests' "$CALLS"
}

@test "a refused launch uses up no fix run, leaves no discard, and trial_fix_lost sees it" {
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    trial_fix_started proj "$BRANCH"; trial_fix_started proj "$BRANCH"
    echo 'fixes=2' >> "$TRIAL_DIR/proj--7"
    run ! trial_fix_lost proj "$BRANCH" "$(( $(date +%s) - 60 ))"
    local old_since=$(( $(date +%s) - TRIAL_FIX_START_SECONDS - 60 ))
    printf 'fix_at=%s\n' "$old_since" >> "$TRIAL_DIR/proj--7"
    trial_fix_lost proj "$BRANCH" "$old_since"
    trial_fix_run proj "$BRANCH" 9 "its checks fail: tests"
    [ "${TRIAL_FIX_RUN[0]}" = archon-deliver ]
    run ! grep -q '^discard=' "$TRIAL_DIR/proj--7"
    fix_row completed '{"ready":true,"reason":"delivered"}'
    run ! trial_fix_lost proj "$BRANCH" "$old_since"
}

@test "another branch's fix runs do not count towards this trial's limit" {
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_runs VALUES
        ('o1', 'archon-deliver', 'completed', '/wt/archon/task-archon-ship-other', datetime('now', '-2 minutes'), datetime('now', '-1 minute')),
        ('o2', 'archon-deliver', 'completed', '/wt/archon/task-archon-ship-other', datetime('now', '-1 minute'), datetime('now'));"
    trial_fix_run proj "$BRANCH" 9 "its checks fail: tests"
    [ "${TRIAL_FIX_RUN[0]}" = archon-deliver ]
    run ! grep -q '^discard=' "$TRIAL_DIR/proj--7"
}

@test "a failing runas_restore_branch stops the launch with status 2, logs the reason, and writes no fix_at" {
    run_row completed "$ready"
    runas_restore_branch() { echo "worktree has uncommitted changes"; return 1; }
    run trial_fix_run proj "$BRANCH" 9 "its checks fail: tests"
    [ "$status" -eq 2 ]
    [[ "$output" == *"worktree has uncommitted changes"* ]]
    run ! grep -q '^fix_at=' "$TRIAL_DIR/proj--7"
}

# last_round <reason> [<ci validation json>] — why the run's last round wanted another.
last_round() {
    node_output r1 build__deliver__rounds.round '{"reason":"review_open"}'
    node_output r1 build__deliver__rounds.ci "{\"state\":\"pr_caused\",\"validation\":${2:-null}}"
    node_output r1 build__deliver__rounds.round "{\"reason\":\"$1\"}"
}

kept() { # the trial goes on, and its PR waits as any does
    run trial_settle proj 7
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
    trial_left_draft proj "$BRANCH"
}

@test "rounds used up on a conflict with main, after the review passed, are no failure, even once it is resolved" {
    run_row completed "$open"; last_round ci_pr_caused
    echo "9 OPEN" > "$T/pr"; echo UNKNOWN > "$T/merge-state"
    trial_settle proj 7
    run ! trial_left_draft proj "$BRANCH"
    echo DIRTY > "$T/merge-state"
    kept
    echo UNSTABLE > "$T/merge-state"
    kept
}

@test "rounds used up on a smaller shape or an open thread, after the review passed, are no failure" {
    echo "9 OPEN" > "$T/pr"
    for reason in simplify_open threads_open; do
        sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
        trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
        run_row completed "$open"; last_round "$reason"
        kept
    done
}

@test "rounds used up on an open review are a failure" {
    run_row completed "$open"; last_round review_open; echo "9 OPEN" > "$T/pr"
    trial_settle proj 7
    discarded rework
}

@test "rounds used up on red checks are a failure" {
    run_row completed "$open"; last_round ci_pr_caused
    echo "9 OPEN" > "$T/pr"; echo UNSTABLE > "$T/merge-state"
    trial_settle proj 7
    discarded rework
}

@test "red checks are a failure although main conflicts by then too" {
    run_row completed "$open"; last_round ci_pr_caused
    echo "9 OPEN" > "$T/pr"; echo DIRTY > "$T/merge-state"
    echo '{"name":"tests","conclusion":"FAILURE"}' > "$T/checks"
    trial_settle proj 7
    discarded rework
}

@test "a run GitHub refused to start over billing is no red check, and one it cannot explain waits" {
    run_row completed "$open"; last_round ci_pr_caused
    echo "9 OPEN" > "$T/pr"; echo DIRTY > "$T/merge-state"
    echo '{"name":"tests","conclusion":"FAILURE","detailsUrl":"https://github.com/alexsiri7/proj/actions/runs/5/job/1"}' > "$T/checks"
    trial_settle proj 7
    [ ! -s "$CALLS" ]
    run ! trial_left_draft proj "$BRANCH"
    unset '_CI_REFUSED[alexsiri7/proj/5]'
    echo '[{"message":"The job was not started because recent account payments have failed"}]' > "$T/refusal"
    kept
}

@test "a failed validation is a failure although main conflicts, where GitHub has no checks" {
    run_row completed "$open"; last_round ci_pr_caused '{"head":"a","passed":false}'
    echo "9 OPEN" > "$T/pr"; echo DIRTY > "$T/merge-state"
    trial_settle proj 7
    discarded rework
}

@test "a last round that cannot be read changes nothing" {
    run_row completed "$open"; echo "9 OPEN" > "$T/pr"
    run trial_settle proj 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not read how its last round ended"* ]]
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
}

@test "a fix run is judged by its own last round, not by an earlier run's pass" {
    run_row completed "$open"; last_round simplify_open; echo "9 OPEN" > "$T/pr"
    kept
    fix_row completed '{"ready":false,"reason":"round_cap"}'
    run ! trial_left_draft proj "$BRANCH"
    node_output f1 rounds.round '{"reason":"threads_open"}'
    kept
    node_output f1 rounds.round '{"reason":"review_open"}'
    sed -i '/^passed=f1$/d' "$TRIAL_DIR/proj--7"
    trial_settle proj 7
    discarded rework
}

@test "a review that ends on a question is no failure: the PR waits and can be fixed later" {
    run_row completed "$asks"; echo "9 OPEN" > "$T/pr"
    run trial_settle proj 7
    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
    trial_fix_run proj "$BRANCH" 9 "unmerged for a day"
    [ "${TRIAL_FIX_RUN[0]}" = archon-deliver ]
}

@test "the issue is not released before the failure is on record, for two hours" {
    run_row completed "$open"; last_round review_open; echo "9 OPEN" > "$T/pr"; touch "$T/lachesis-refuses"
    trial_settle proj 7
    [ "$(cat "$CALLS" | grep -c '^gh')" -eq 0 ]
    trial_branch proj "$BRANCH"
    sqlite3 "$ARCHON_DB" "UPDATE remote_agent_workflow_runs SET completed_at = datetime('now', '-3 hours')"
    run trial_settle proj 7
    [[ "$output" == *"WARNING: Lachesis never took"* ]]
    discarded rework
}

@test "a PR that cannot be closed keeps the issue, and the failure is reported once" {
    run_row completed "$open"; last_round review_open; echo "9 OPEN" > "$T/pr"; touch "$T/close-fails"
    trial_settle proj 7
    run ! grep -q 'issue edit' "$CALLS"
    rm "$T/close-fails"
    trial_settle proj 7
    [ "$(grep -c '^report_run_outcome' "$CALLS")" -eq 1 ]
    discarded rework
}

@test "an unreadable DB or GitHub changes nothing" {
    run_row completed "$open"; touch "$T/gh-down"
    trial_settle proj 7
    ARCHON_DB="$T/none" trial_settle proj 7
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
}

@test "a completed run whose result is not in the DB is not judged" {
    run_row completed; echo "9 OPEN" > "$T/pr"
    trial_settle proj 7
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
}

@test "an issue closed meanwhile is not released" {
    run_row failed; echo CLOSED > "$T/issue-state"
    trial_settle proj 7
    run ! grep -q 'issue edit' "$CALLS"
    [ ! -e "$TRIAL_DIR/proj--7" ]
}

@test "settle-ship-outcome leaves a trial's run to this library" {
    run_row completed "$open"
    printf '{"delivered":false,"reason":"implement_blocked","pr_url":"","summary":"No."}\n' > "$T/log"
    run "$LIB/settle-ship-outcome.sh" proj 7 "$T/log"
    [ "$status" -eq 0 ]
    discarded retry
    run ! grep -q 'ask_question\|archon:skipped' "$CALLS"
}

# failed_nodes <leaf-step> <error> [run-id] — the three node_failed events a
# failing publish step leaves in the run DB (leaf, round, rounds).
failed_nodes() {
    local step run="${3:-r1}"
    for step in "build__deliver__rounds.$1" build__deliver__rounds.round build__deliver__rounds; do
        sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_events
          VALUES ('$run', 'node_failed', '$step', json_object('error', '$(printf '%s' "$2" | sed "s/'/''/g")'));"
    done
}

PUSH_REJECTED=$'git push origin HEAD:refs/heads/archon/task-archon-security-audit-1 refused: To https://github.com/alexsiri7/proj.git\n ! [rejected]        HEAD -> archon/task-archon-security-audit-1 (non-fast-forward)\nerror: failed to push some refs to '\''https://github.com/alexsiri7/proj.git'\'''
PUSH_FETCH_FIRST=$'git push origin HEAD:refs/heads/archon/task-archon-security-audit-1 refused: To https://github.com/alexsiri7/proj.git\n ! [rejected]        HEAD -> archon/task-archon-security-audit-1 (fetch first)\nerror: failed to push some refs to '\''https://github.com/alexsiri7/proj.git'\'''
PUSH_REJECTED_OWN=$'git push origin HEAD:refs/heads/archon/task-archon-ship-1 refused: To https://github.com/alexsiri7/proj.git\n ! [rejected]        HEAD -> archon/task-archon-ship-1 (non-fast-forward)\nerror: failed to push some refs to '\''https://github.com/alexsiri7/proj.git'\'''
REVIEW_STALE='this round reviewed aaa1111 but origin/archon/task-archon-security-audit-1 is at bbb2222: push the commits under review'

uncounted_release() {
    grep -q '^gh issue edit 7 --repo alexsiri7/proj --remove-label archon:in-progress$' "$CALLS"
    grep -q '^gh issue comment 7 --repo alexsiri7/proj --body .*not held against the model.*<!-- lachesis:automated -->' "$CALLS"
    run ! grep -q '^report_run_outcome ' "$CALLS"
    [ ! -e "$TRIAL_DIR/proj--7" ]
    run ! trial_failed_before proj 7
}

@test "a failed run whose push was refused on a moved branch is not counted against the model" {
    run_row failed
    failed_nodes pr__publish "$PUSH_REJECTED"
    trial_settle proj 7
    uncounted_release
    run ! grep -q 'pr close' "$CALLS"
}

@test "a failed run whose review head went stale is not counted against the model" {
    run_row failed
    failed_nodes review__publish "$REVIEW_STALE"
    trial_settle proj 7
    uncounted_release
    run ! grep -q 'pr close' "$CALLS"
}

@test "a moved-branch run with an open PR on the trial's own branch closes that PR without counting" {
    run_row failed
    failed_nodes pr__publish "$PUSH_REJECTED"
    echo "9 OPEN" > "$T/pr"
    trial_settle proj 7
    uncounted_release
    grep -q '^gh pr close 9 --repo alexsiri7/proj --comment .*not held against the model.*<!-- lachesis:automated -->' "$CALLS"
    run ! grep -q delete-branch "$CALLS"
}

@test "a refused push for another reason, or a moved push beside an unrelated failure, is still counted" {
    run_row failed
    failed_nodes pr__publish $'git push origin HEAD:refs/heads/archon/task-archon-ship-1 refused: remote: Invalid username or token.'
    trial_settle proj 7
    discarded retry

    rm "$TRIAL_DIR/failed"; : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    run_row failed
    failed_nodes pr__publish "$PUSH_REJECTED"
    sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_events
      VALUES ('r1', 'node_failed', 'build__deliver__rounds.ci', json_object('error', 'boom'));"
    trial_settle proj 7
    discarded retry
}

@test "a refused push while the remote is still at the run's last pushed head is counted as the model's failure" {
    run_row failed
    node_output r1 build__deliver__rounds.review__mode '{"head":"aaa1111"}'
    failed_nodes pr__publish "$PUSH_REJECTED"
    printf '[{"ref":"refs/heads/archon/task-archon-security-audit-1","object":{"sha":"aaa1111"}}]\n' > "$T/refs"
    trial_settle proj 7
    discarded retry
}

@test "an unreadable GitHub ref at the moved-branch check changes nothing this tick" {
    run_row failed
    node_output r1 build__deliver__rounds.review__mode '{"head":"aaa1111"}'
    failed_nodes pr__publish "$PUSH_REJECTED"
    touch "$T/refs-down"
    run trial_settle proj 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not tell whether its branch moved"* ]]
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"
}

@test "a failed run whose push was refused (fetch first) after the remote moved past its recorded head is not counted" {
    run_row failed
    node_output r1 build__deliver__rounds.review__mode '{"head":"aaa1111"}'
    failed_nodes pr__publish "$PUSH_FETCH_FIRST"
    printf '[{"ref":"refs/heads/archon/task-archon-security-audit-1","object":{"sha":"bbb2222"}}]\n' > "$T/refs"
    trial_settle proj 7
    uncounted_release
}

@test "a fix run that rewrites history before recording its own head is checked against the branch's earlier head" {
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    node_output r1 build__deliver__rounds.review__mode '{"head":"aaa1111"}'
    fix_row failed
    failed_nodes pr__publish "$PUSH_REJECTED_OWN" f1
    printf '[{"ref":"refs/heads/%s","object":{"sha":"aaa1111"}}]\n' "$BRANCH" > "$T/refs"
    trial_settle proj 7
    discarded rework
}

@test "an unparseable review__mode head or unreadable DB at the moved-branch check retries next tick" {
    run_row failed
    node_output r1 build__deliver__rounds.review__mode 'not-json'
    failed_nodes pr__publish "$PUSH_REJECTED"
    run trial_settle proj 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not tell whether its branch moved"* ]]
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"

    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_events WHERE step_name LIKE '%review__mode%'"
    node_output r1 build__deliver__rounds.review__mode '{}'
    run trial_settle proj 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not tell whether its branch moved"* ]]
    [ ! -s "$CALLS" ]
    trial_branch proj "$BRANCH"

    ARCHON_DB="$T/missing.db" run _trial_branch_moved proj r1 "$BRANCH"
    [ "$status" -eq 2 ]
}

@test "a counted failure is not reclassified as uncounted on a retry tick after the remote moves" {
    run_row failed
    node_output r1 build__deliver__rounds.review__mode '{"head":"aaa1111"}'
    failed_nodes pr__publish "$PUSH_REJECTED"
    printf '[{"ref":"refs/heads/archon/task-archon-security-audit-1","object":{"sha":"aaa1111"}}]\n' > "$T/refs"
    touch "$T/lachesis-refuses"
    trial_settle proj 7
    trial_failed_before proj 7
    trial_branch proj "$BRANCH"

    rm "$T/lachesis-refuses"; : > "$CALLS"
    printf '[{"ref":"refs/heads/archon/task-archon-security-audit-1","object":{"sha":"bbb2222"}}]\n' > "$T/refs"
    trial_settle proj 7
    discarded retry
    run ! grep -q 'not held against the model' "$CALLS"
}

@test "a refused push compares against the newest recorded head across rounds and earlier runs" {
    # Latest review round within the same run beats an older round.
    run_row failed
    node_output r1 build__deliver__rounds.review__mode '{"head":"old1111"}'
    node_output r1 build__deliver__rounds.review__mode '{"head":"new2222"}'
    failed_nodes pr__publish "$PUSH_REJECTED"
    printf '[{"ref":"refs/heads/archon/task-archon-security-audit-1","object":{"sha":"new2222"}}]\n' > "$T/refs"
    trial_settle proj 7
    discarded retry

    # Current run's recorded head beats an earlier run's recorded head.
    rm "$TRIAL_DIR/failed"; : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    run_row completed "$ready"; echo "9 OPEN" > "$T/pr"
    node_output r1 build__deliver__rounds.review__mode '{"head":"old1111"}'
    fix_row failed
    node_output f1 rounds.review__mode '{"head":"new2222"}'
    failed_nodes pr__publish "$PUSH_REJECTED_OWN" f1
    printf '[{"ref":"refs/heads/%s","object":{"sha":"new2222"}}]\n' "$BRANCH" > "$T/refs"
    trial_settle proj 7
    discarded rework

    # When the current run recorded no head, the newest earlier run beats an older one (even on tied started_at).
    rm "$TRIAL_DIR/failed"; : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_runs VALUES ('r1', 'archon-ship', 'completed', '/wt/$BRANCH', '2027-01-01 09:00:00', '2027-01-01 09:10:00');
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_started', '$STEP', '{}');
      INSERT INTO remote_agent_workflow_runs VALUES ('f1', 'archon-deliver', 'completed', '/wt/$BRANCH', '2027-01-01 09:00:00', '2027-01-01 09:20:00');
      INSERT INTO remote_agent_workflow_events VALUES ('f1', 'node_started', 'rounds.implement__implement', '{}');
      INSERT INTO remote_agent_workflow_runs VALUES ('f2', 'archon-deliver', 'failed', '/wt/$BRANCH', '2027-01-01 10:00:00', '2027-01-01 10:05:00');
      INSERT INTO remote_agent_workflow_events VALUES ('f2', 'node_started', 'rounds.implement__implement', '{}');"
    node_output r1 build__deliver__rounds.review__mode '{"head":"old1111"}'
    node_output f1 rounds.review__mode '{"head":"mid2222"}'
    failed_nodes pr__publish "$PUSH_REJECTED_OWN" f2
    printf '[{"ref":"refs/heads/%s","object":{"sha":"mid2222"}}]\n' "$BRANCH" > "$T/refs"
    trial_settle proj 7
    discarded rework
}

@test "a recovered node failure or a failure before resume does not turn a moved-branch run into a counted one" {
    # Retried node_failed that later completed (e.g. review__route) is not standing.
    run_row failed
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_failed', 'build__deliver__rounds.review__route', json_object('error', 'schema unmet'));
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_completed', 'build__deliver__rounds.review__route', '{}');"
    failed_nodes pr__publish "$PUSH_REJECTED"
    trial_settle proj 7
    uncounted_release

    # Earlier attempt's node_failed before workflow_resumed is not standing even if that node never re-runs.
    : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    run_row failed
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_failed', 'build__plan', json_object('error', 'earlier failure'));
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'workflow_failed', NULL, '{}');
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'workflow_resumed', NULL, '{}');
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'workflow_started', NULL, '{}');"
    failed_nodes pr__publish "$PUSH_REJECTED"
    trial_settle proj 7
    uncounted_release

    # A standing unrelated failure after resume still counts, and logs the pattern mismatch.
    : > "$CALLS"
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events"
    trial_record proj 7 "$BRANCH" antigravity/gemini-4-neon-high
    run_row failed
    sqlite3 "$ARCHON_DB" "
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_failed', 'build__plan', json_object('error', 'earlier failure'));
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'workflow_resumed', NULL, '{}');
      INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_failed', 'build__deliver__rounds.ci', json_object('error', 'boom'));"
    failed_nodes pr__publish "$PUSH_REJECTED"
    run trial_settle proj 7
    [ "$status" -eq 0 ]
    [[ "$output" == *"3/4 standing node_failed matched moved-branch patterns"* ]]
    discarded retry
}

@test "a moved-branch discard whose PR closed on an earlier tick still releases uncounted on retry" {
    run_row failed
    failed_nodes pr__publish "$PUSH_REJECTED"
    echo "9 OPEN" > "$T/pr"
    touch "$T/edit-fails"

    # Tick 1: PR #9 closes uncounted, then releasing the issue fails transiently.
    trial_settle proj 7
    grep -q '^gh pr close 9 --repo alexsiri7/proj --comment .*not held against the model.*<!-- lachesis:automated -->' "$CALLS"
    run ! grep -q '^report_run_outcome ' "$CALLS"
    run ! trial_failed_before proj 7
    trial_branch proj "$BRANCH"

    # Tick 2: PR #9 is now CLOSED; issue release succeeds and remains uncounted.
    echo "9 CLOSED" > "$T/pr"
    rm "$T/edit-fails"; : > "$CALLS"
    trial_settle proj 7
    uncounted_release
    run ! grep -q 'pr close' "$CALLS"
}
