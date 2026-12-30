#!/usr/bin/env bats
# Tests for pr-maintenance-cron.sh Phase 2's review corrections (#173): a
# CLEAN PR Phase 1 did not merge, whose latest trusted review report on its
# current head says ready: false, action: correct, gets one archon-assist
# correction per head SHA. A report on an earlier head starts nothing, so the
# correction's own push waits for pr-review-cron's re-review. A correction
# whose run was cancelled or failed at that head is launched again, a bounded
# number of times (#472).
#
# Same harness as pr-maintenance-review-not-ready.bats: the real script end to
# end, with `gh` and `archon` stubbed in $HOME/.local/bin under a temp HOME.
# The gh stub refuses `pr merge`, so a CLEAN PR stays open past Phase 1 as an
# ops/ PR held for the owner does.
#
# Run: npx bats@1.13.0 ops/cron/tests/pr-maintenance-review-correction.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TMPDIR/review-correction-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/base/proj/.git" "$HOME/.config/archon-cron"
    export BASE_DIR="$T/base"
    export ARCHON_CRON_FORCE_TICK=1
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo "proj" > "$ARCHON_PROJECTS_FILE"
    printf 'NTFY_TOPIC=test-topic\n' > "$HOME/.config/archon-cron/secrets.env"
    unset NTFY_TOPIC _ARCHON_TRUST_SH _ARCHON_DEADLINES_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS TRUST_STATE_DIR ARCHON_CRON_TRUST_FILE ARCHON_CRON_SECRETS DEADLINE_STATE_DIR

    export STUB_ARCHON_ARGV="$T/archon-argv"
    : > "$STUB_ARCHON_ARGV"
    export GH_COMMENTS_DIR="$T/comments"
    mkdir -p "$GH_COMMENTS_DIR"
    export ARCHON_OPEN_RUNS='{"runs": [], "total": 0}'
    export ARCHON_PAUSED_RUNS='{"runs": [], "total": 0}'
    export ARCHON_CANCELLED_RUNS='{"runs": [], "total": 0}'
    export ARCHON_FAILED_RUNS='{"runs": [], "total": 0}'
    export ARCHON_COMPLETED_RUNS='{"runs": [], "total": 0}'

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "pr list" ]; then printf '%s' "$GH_PR_LIST"; fi
if [ "$1 $2" = "pr view" ]; then printf '{"title":"t","body":"b","statusCheckRollup":[%s]}' "${GH_CHECKS:-}"; fi
[ "$1 $2" = "pr merge" ] && exit 1
[ "$1 $2" = "pr ready" ] && echo "$3" >> "$T/readied"
case "$1 $2" in
  "api "*/jobs*) printf '{"jobs":[{"id":1,"name":"tests","status":"completed","conclusion":"failure","steps":[],"runner_id":0}]}' ;;
  "api "*/annotations) printf '[{"message":"The job was not started because recent account payments have failed"}]' ;;
esac
if [ "$1 $2" = "api --paginate" ]; then
  key=$(sed -E 's#^repos/[^/]+/[^/]+/(issues|pulls)/([0-9]+)/(comments|reviews)$#\1-\2-\3#' <<<"$3")
  json=$(cat "$GH_COMMENTS_DIR/$key.json" 2>/dev/null || echo '[]')
  if [ "$4" = "--jq" ]; then printf '%s' "$json" | jq -r "$5"; else printf '%s' "$json"; fi
fi
exit 0
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
if [ "$1 $2" = "workflow runs" ]; then
  case " $* " in
    *" --open "*) printf '%s' "$ARCHON_OPEN_RUNS" ;;
    *" --status paused "*) printf '%s' "$ARCHON_PAUSED_RUNS" ;;
    *" --status cancelled "*) printf '%s' "$ARCHON_CANCELLED_RUNS" ;;
    *" --status failed "*) printf '%s' "$ARCHON_FAILED_RUNS" ;;
    *" --status completed "*) printf '%s' "$ARCHON_COMPLETED_RUNS" ;;
    *) printf '{"runs": [], "total": 0}' ;;
  esac
fi
exit 0
STUB
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/archon"
    export PATH="$STUB_BIN:$PATH"
}

teardown() {
    rm -rf "$T"
}

pr() { # pr <number> <sha> [mergeState] — an owner's ready archon-branch PR
    printf '{"number": %s, "isDraft": false, "mergeStateStatus": "%s", "headRefName": "archon/task-archon-ship-block-%s", "headRefOid": "%s", "body": "Refs #30", "labels": [], "author": {"login": "alexsiri7"}, "isCrossRepository": false, "title": "t", "createdAt": "2026-10-20T00:00:00Z"}' \
        "$1" "${3:-CLEAN}" "$1" "$2"
}

report() { # report <number> <reviewed sha> <verdict line> <ready/action line> — the PR's one review-report comment
    jq -nc --arg sha "$2" --arg v "$3" --arg a "$4" \
      '[{user: {login: "alexsiri7", type: "User"}, created_at: "2026-10-26T00:00:00Z", updated_at: "2026-10-26T00:00:00Z", html_url: "https://github.com/alexsiri7/proj/pull/600#issuecomment-1",
         body: ("<!-- archon-review-report -->\nReviewed commit: `" + $sha + "`\n" + $v + "\n\n# Review report\n\n## 1. Verdict\n\n" + $a + "\n")}]' \
      > "$GH_COMMENTS_DIR/issues-$1-comments.json"
}
correct() { report "$1" "$2" "Verdict: not ready" "**ready: false** — action: **correct**."; }

tick() { run "$CRON_DIR/pr-maintenance-cron.sh"; [ "$status" -eq 0 ]; }
launches() { grep -c "^workflow run " "$STUB_ARCHON_ARGV" || true; }

@test "a CLEAN PR its review on this head says to correct gets one archon-assist run per head" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    tick
    [ "$(launches)" -eq 1 ]
    grep -q "^workflow run archon-assist --cwd $BASE_DIR/proj PR #600 on alexsiri7/proj is green, but its latest archon review report says ready: false, action: correct" "$STUB_ARCHON_ARGV"
    [[ "$output" == *"proj: PR #600 already had a review correction launched at aaaaaaa — waiting for a new head and its review"* ]]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-600.corrected")" = aaaaaaa1 ]
}

@test "the correction's push waits for a review of the new head, which re-arms it" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    export GH_PR_LIST="[$(pr 600 bbbbbbb2)]"
    tick
    [ "$(launches)" -eq 1 ]
    correct 600 bbbbbbb2
    tick
    tick
    [ "$(launches)" -eq 2 ]
}

@test "a merge-state change at the same head does not launch a second correction" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 BEHIND)]"
    tick
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    tick
    [ "$(grep -c '^workflow run archon-assist ' "$STUB_ARCHON_ARGV")" -eq 1 ]
}

@test "a review that is ready, or says replan or needs_human, starts no correction" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1), $(pr 601 ccccccc3), $(pr 602 ddddddd4)]"
    report 600 aaaaaaa1 "Verdict: ready" "**ready: true** — **action: none**."
    report 601 ccccccc3 "Verdict: not ready" "**ready: false** — **action: replan**."
    report 602 ddddddd4 "Verdict: not ready" "**ready: false** — **action: needs_human**."
    tick
    [ "$(launches)" -eq 0 ]
    [[ "$output" == *"proj: no PRs need AI maintenance"* ]]
}

@test "a PR carrying the factory's review report and a newer ops block report from the owner is corrected from the owner's (#471)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    jq -nc '[
      {user: {login: "alex-siri-ltd-factory[bot]", type: "Bot"}, created_at: "2026-10-26T00:00:00Z", updated_at: "2026-10-26T00:00:00Z", html_url: "https://github.com/alexsiri7/proj/pull/600#issuecomment-1",
       body: "<!-- archon-review-report -->\nReviewed commit: `aaaaaaa1`\nVerdict: ready\nContract: complete\n\n# Review report\n"},
      {user: {login: "alexsiri7", type: "User"}, created_at: "2026-10-26T01:00:00Z", updated_at: "2026-10-26T01:00:00Z", html_url: "https://github.com/alexsiri7/proj/pull/600#issuecomment-1",
       body: "# Ops review (ops-pr-review.sh, owner'"'"'s account)\n\n<!-- archon-review-report -->\nReviewed commit: `aaaaaaa1`\nVerdict: not ready\n\n**ready: false** — action: **correct**.\n"}
    ]' > "$GH_COMMENTS_DIR/issues-600-comments.json"
    tick
    [ "$(launches)" -eq 1 ]
    grep -q "^workflow run archon-assist --cwd $BASE_DIR/proj PR #600 on alexsiri7/proj is green, but its latest archon review report says ready: false, action: correct" "$STUB_ARCHON_ARGV"
}

@test "a CLEAN PR left by a failed run is the review retry's, not a correction's" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    ARCHON_OPEN_RUNS=$(jq -nc --arg wp "$T/wt/archon/task-archon-ship-block-600" '{runs: [{id: "run-f", workflow_name: "archon-ship-block", status: "failed", user_message: "fix #30", working_path: $wp, metadata: {error: "Process terminated (SIGTERM)"}}], total: 1}')
    tick
    [ "$(launches)" -eq 0 ]
}

@test "a PR held-pr-review blocked at its head is corrected in its UNSTABLE or BLOCKED state; a BLOCKED one without is left" {
    local a b c
    a=$(printf 'a%.0s' {1..40}); b=$(printf 'b%.0s' {1..40}); c=$(printf 'c%.0s' {1..40})
    export GH_PR_LIST="[$(pr 600 "$a" UNSTABLE), $(pr 601 "$b" BLOCKED), $(pr 602 "$c" BLOCKED)]"
    mkdir -p "$HOME/.archon/state/held-review"
    echo "$a block needs-owner-review" > "$HOME/.archon/state/held-review/proj-600"
    echo "$b block needs-owner-review" > "$HOME/.archon/state/held-review/proj-601"
    correct 600 "$a"
    correct 601 "$b"
    correct 602 "$c"
    tick
    grep -q "^workflow run archon-assist --cwd $BASE_DIR/proj PR #600 " "$STUB_ARCHON_ARGV"
    tick
    grep -q "^workflow run archon-assist --cwd $BASE_DIR/proj PR #601 " "$STUB_ARCHON_ARGV"
    tick
    [ "$(launches)" -eq 2 ]
    ! grep -q "PR #602" "$STUB_ARCHON_ARGV"
}

@test "a PR under a live archon-review at its head gets neither a correction nor maintenance until the review exits (#336)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1), $(pr 601 bbbbbbb2 BEHIND)]"
    correct 600 aaaaaaa1
    mkdir -p "$HOME/.archon/state/pr-review"
    sleep 60 &
    local reviewer=$!
    echo "$reviewer:aaaaaaa1" > "$HOME/.archon/state/pr-review/proj-600.pid"
    echo "$reviewer:bbbbbbb2" > "$HOME/.archon/state/pr-review/proj-601.pid"
    tick
    [ "$(launches)" -eq 0 ]
    [[ "$output" == *"proj: PR #600 is under a live archon-review at aaaaaaa — waiting for it to finish"* ]]
    [[ "$output" == *"proj: PR #601 is under a live archon-review at bbbbbbb — waiting for it to finish"* ]]
    kill "$reviewer"; wait "$reviewer" || true
    tick
    tick
    grep -q "^workflow run archon-assist --cwd $BASE_DIR/proj PR #600 " "$STUB_ARCHON_ARGV"
    grep -q "^workflow run archon-pr-maintenance --cwd $BASE_DIR/proj PR #601$" "$STUB_ARCHON_ARGV"
}

@test "a live archon-review of an older head does not hold the PR back" {
    export GH_PR_LIST="[$(pr 600 bbbbbbb2)]"
    correct 600 bbbbbbb2
    mkdir -p "$HOME/.archon/state/pr-review"
    sleep 60 &
    local reviewer=$!
    echo "$reviewer:aaaaaaa1" > "$HOME/.archon/state/pr-review/proj-600.pid"
    tick
    kill "$reviewer"; wait "$reviewer" || true
    [ "$(launches)" -eq 1 ]
}

paused_review() { # paused_review <number> — a paused archon-review run on proj for PR #<number>
    jq -nc --arg msg "review PR #$1" --arg origin "$BASE_DIR/proj" \
        '{runs: [{id: "run-r", workflow_name: "archon-review", status: "paused", user_message: $msg, metadata: {workflow_source: {origin: $origin}}}], total: 1}'
}

@test "a paused archon-review at the PR's head holds it back like a running one, before and after pr-review-cron reaps its pidfile (#336)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    mkdir -p "$HOME/.archon/state/pr-review"
    sleep 0 &
    local reviewer=$!
    wait "$reviewer"
    echo "$reviewer:aaaaaaa1" > "$HOME/.archon/state/pr-review/proj-600.pid"
    ARCHON_PAUSED_RUNS=$(paused_review 600)
    tick
    [ "$(launches)" -eq 0 ]
    [[ "$output" == *"proj: PR #600 is under a live archon-review at aaaaaaa — waiting for it to finish"* ]]
    rm "$HOME/.archon/state/pr-review/proj-600.pid"
    echo aaaaaaa1 > "$HOME/.archon/state/pr-review/proj-600-reviewed.sha"
    tick
    [ "$(launches)" -eq 0 ]
    ARCHON_PAUSED_RUNS='{"runs": [], "total": 0}'
    tick
    [ "$(launches)" -eq 1 ]
}

@test "a paused archon-review of an older head does not hold the PR back" {
    export GH_PR_LIST="[$(pr 600 bbbbbbb2)]"
    correct 600 bbbbbbb2
    mkdir -p "$HOME/.archon/state/pr-review"
    echo aaaaaaa1 > "$HOME/.archon/state/pr-review/proj-600-reviewed.sha"
    ARCHON_PAUSED_RUNS=$(paused_review 600)
    tick
    [ "$(launches)" -eq 1 ]
}

@test "a PR with no review in flight logs nothing about pr-review's markers" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    [ "$(launches)" -eq 1 ]
    [[ "$output" != *"No such file or directory"* ]]
}

@test "a paused archon-review holds only its own PR back" {
    export GH_PR_LIST="[$(pr 601 bbbbbbb2), $(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    correct 601 bbbbbbb2
    mkdir -p "$HOME/.archon/state/pr-review"
    echo aaaaaaa1 > "$HOME/.archon/state/pr-review/proj-600-reviewed.sha"
    echo bbbbbbb2 > "$HOME/.archon/state/pr-review/proj-601-reviewed.sha"
    ARCHON_PAUSED_RUNS=$(paused_review 601)
    tick
    [ "$(launches)" -eq 1 ]
    grep "^workflow run " "$STUB_ARCHON_ARGV" | grep -q "PR #600 "
    [[ "$output" == *"proj: PR #601 is under a live archon-review at bbbbbbb — waiting for it to finish"* ]]
    [[ "$output" != *"PR #600 is under a live archon-review"* ]]
}

@test "without a run snapshot a reaped review at the PR's head still holds it back (#336)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 | sed 's#archon/task-archon-ship-block-600#feat/x#')]"
    correct 600 aaaaaaa1
    mkdir -p "$HOME/.archon/state/pr-review"
    echo aaaaaaa1 > "$HOME/.archon/state/pr-review/proj-600-reviewed.sha"
    ARCHON_PAUSED_RUNS='{"ok": false, "error": "db locked"}' tick
    [ "$(launches)" -eq 0 ]
    [[ "$output" == *"proj: PR #600 — no archon run snapshot this tick, treating its review at aaaaaaa as live"* ]]
    tick
    [ "$(launches)" -eq 1 ]
}

ended_run() { # ended_run <id> <status> <number> [<started_at>] — one archon-assist correction run for PR #<number>
    jq -nc --arg id "$1" --arg st "$2" --arg at "${4:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" \
        --arg msg "PR #$3 on alexsiri7/proj is green, but its latest archon review report says ready: false, action: correct. Read that report." \
        '{runs: [{id: $id, workflow_name: "archon-assist", status: $st, started_at: $at, user_message: $msg}], total: 1}'
}

# The run is matched to the launch by the .corrected marker's mtime, to the
# second: each ended run is built after the launching tick, and a relaunching
# tick waits a second so its rewritten marker is newer than the run it retried.

@test "a correction whose run was cancelled or failed without a new head is launched again, at most CORRECTION_RETRY_MAX times (#472)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    [ "$(launches)" -eq 1 ]
    sleep 1
    ARCHON_CANCELLED_RUNS=$(ended_run run-c1 cancelled 600)
    tick
    [ "$(launches)" -eq 2 ]
    [[ "$output" != *"No such file"* ]]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-600.correction-retries")" = "aaaaaaa1 1" ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-600.corrected")" = aaaaaaa1 ]
    sleep 1
    ARCHON_CANCELLED_RUNS='{"runs": [], "total": 0}'
    ARCHON_FAILED_RUNS=$(ended_run run-f2 failed 600)
    tick
    [ "$(launches)" -eq 3 ]
    sleep 1
    ARCHON_FAILED_RUNS='{"runs": [], "total": 0}'
    ARCHON_CANCELLED_RUNS=$(ended_run run-c3 cancelled 600)
    tick
    tick
    [ "$(launches)" -eq 3 ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-600.correction-retries")" = "aaaaaaa1 2" ]
    sleep 1
    export GH_PR_LIST="[$(pr 600 bbbbbbb2)]"
    correct 600 bbbbbbb2
    tick
    [ "$(launches)" -eq 4 ]
    sleep 1
    ARCHON_CANCELLED_RUNS=$(ended_run run-c4 cancelled 600)
    tick
    [ "$(launches)" -eq 5 ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-600.correction-retries")" = "bbbbbbb2 1" ]
}

@test "a correction that ran to its end without a new head is not launched again (#472)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    sleep 1
    ARCHON_COMPLETED_RUNS=$(ended_run run-ok completed 600)
    tick
    tick
    [ "$(launches)" -eq 1 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-600.correction-retries" ]
}

@test "a cancelled correction from before the current launch, or another PR's, does not relaunch it (#472)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    sleep 1
    ARCHON_CANCELLED_RUNS=$(jq -nc --argjson old "$(ended_run run-old cancelled 600 2026-01-01T00:00:00Z)" \
        --argjson other "$(ended_run run-other cancelled 6000)" '{runs: ($old.runs + $other.runs), total: 2}')
    tick
    [ "$(launches)" -eq 1 ]
}

@test "an unreadable ended-run listing relaunches no correction (#472)" {
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    sleep 1
    ARCHON_CANCELLED_RUNS=$(ended_run run-c1 cancelled 600)
    ARCHON_FAILED_RUNS='{"ok": false, "error": "db locked"}'
    tick
    [ "$(launches)" -eq 1 ]
}

# --- Coding trials (lib/trials.sh): the model that wrote the code fixes it ---

trial_on() { # trial_on <pr number> — its branch was written by a model on trial, in run t1
    export TRIAL_DIR="$T/trials" ARCHON_DB="$T/trial.db"; mkdir -p "$TRIAL_DIR"
    printf 'at=1\nbranch=archon/task-archon-ship-block-%s\nmodel=antigravity/m\n' "$1" > "$TRIAL_DIR/proj--30"
    sqlite3 "$ARCHON_DB" "
      CREATE TABLE remote_agent_workflow_runs (id TEXT, workflow_name TEXT, status TEXT, working_path TEXT, started_at TEXT, completed_at TEXT);
      CREATE TABLE remote_agent_workflow_events (workflow_run_id TEXT, event_type TEXT, step_name TEXT, data TEXT);
      INSERT INTO remote_agent_workflow_runs VALUES ('t1', 'archon-ship', 'completed', '/wt/archon/task-archon-ship-block-$1', '2026-01-01', '2026-01-01');"
}

@test "a trial's PR its review says to correct is fixed in a run that adopts the trial's, once" {
    trial_on 600
    export GH_PR_LIST="[$(pr 600 aaaaaaa1)]"
    correct 600 aaaaaaa1
    tick
    tick
    [ "$(launches)" -eq 1 ]
    grep -q "^workflow run archon-deliver --cwd $BASE_DIR/proj --adopt t1 --input pull_request=600 --input work=Finish PR #600" "$STUB_ARCHON_ARGV"
    grep -q '^fix_at=[0-9]\+$' "$TRIAL_DIR/proj--30"
}

@test "a trial's PR in conflict with main is still brought up to date by archon-pr-maintenance" {
    trial_on 600
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 DIRTY)]"
    tick
    grep -q '^workflow run archon-pr-maintenance' "$STUB_ARCHON_ARGV"
    ! grep -q 'archon-deliver' "$STUB_ARCHON_ARGV"
}

@test "a conflicting trial PR whose fix launch is pending gets no maintenance run and no marker" {
    trial_on 600
    printf 'fix_at=%s\n' "$(date +%s)" >> "$TRIAL_DIR/proj--30"
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 DIRTY)]"
    tick
    [ "$(launches)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-600.launched" ]
}

@test "a conflicting trial PR whose fix_at is written mid-tick gets no maintenance run and no marker" {
    trial_on 600
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 DIRTY)]"
    mv "$STUB_BIN/gh" "$STUB_BIN/gh.real"
    cat > "$STUB_BIN/gh" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr list" ]; then
  echo x >> "$T/pr-list-n"
  # 2nd pr list is after the release loop: simulate pipeline-health recording a fix launch mid-tick.
  if [ "\$(wc -l < "$T/pr-list-n")" -eq 2 ]; then
    printf 'fix_at=%s\n' "\$(date +%s)" >> "$TRIAL_DIR/proj--30"
  fi
fi
exec "$STUB_BIN/gh.real" "\$@"
STUB
    chmod +x "$STUB_BIN/gh"
    tick
    [ "$(launches)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-600.launched" ]
}

red='{"name":"tests","conclusion":"FAILURE"}'
gate='{"name":"unsafe-change","conclusion":"FAILURE"}'

@test "a trial's red draft is fixed by its model once its review had passed it, and only then" {
    for state in UNSTABLE BLOCKED; do
        rm -rf "$T/trials" "$T/trial.db" "$HOME/.archon"; : > "$STUB_ARCHON_ARGV"
        trial_on 600
        export TRIAL_RED_SECONDS=0 GH_CHECKS="$red,$gate"
        export GH_PR_LIST="[$(pr 600 aaaaaaa1 "$state" | jq -c '.isDraft = true')]"
        tick
        run ! grep -q '^workflow run ' "$STUB_ARCHON_ARGV"
        echo passed=t1 >> "$TRIAL_DIR/proj--30"
        tick
        grep -q '^workflow run archon-deliver .*--adopt t1 .*its checks fail: tests\.' "$STUB_ARCHON_ARGV"
        [ ! -e "$T/readied" ]
    done
}

@test "a trial's PR blocked by a failed required check is fixed by its model" {
    trial_on 600
    export TRIAL_RED_SECONDS=0 GH_CHECKS="$red"
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 BLOCKED)]"
    tick
    grep -q '^workflow run archon-deliver .*--adopt t1 ' "$STUB_ARCHON_ARGV"
    run ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
}

@test "a trial's PR whose checks GitHub refused to start over billing is not fixed" {
    trial_on 600
    export TRIAL_RED_SECONDS=0
    export GH_CHECKS='{"name":"tests","conclusion":"FAILURE","detailsUrl":"https://github.com/alexsiri7/proj/actions/runs/5/job/1"}'
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 BLOCKED)]"
    tick
    run ! grep -q '^workflow run ' "$STUB_ARCHON_ARGV"
}

@test "a trial's draft with only the owner's gate red is marked ready for the owner, not fixed" {
    trial_on 600; echo passed=t1 >> "$TRIAL_DIR/proj--30"
    export TRIAL_RED_SECONDS=0 GH_CHECKS="{\"name\":\"tests\",\"conclusion\":\"SUCCESS\"},$gate"
    export GH_PR_LIST="[$(pr 600 aaaaaaa1 BLOCKED | jq -c '.isDraft = true')]"
    tick
    [ "$(cat "$T/readied")" = 600 ]
    run ! grep -q '^workflow run ' "$STUB_ARCHON_ARGV"
    run ! grep -q '^discard=' "$TRIAL_DIR/proj--30"
}
