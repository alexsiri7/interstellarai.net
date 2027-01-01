#!/usr/bin/env bats
# Tests for pr-maintenance-cron.sh's review-stage retry: a PR left by a failed
# archon-ship-block run whose ONLY failure is its AI review stage is resumed
# (never adopted, never merged here) once its checks are green, at most once
# per project per tick and REVIEW_RETRY_MAX times per PR (REVIEW_INFRA_RETRY_MAX
# for a broken review script, counted apart). A failed run's PR reviewed ready
# at its head with green checks is released to merge; one parked and not ready
# at its head is closed after FAILED_RUN_CLOSE_SECONDS and its issue released
# (#331). And for the failure classifier in lib/archon-active-runs.sh, which
# fails closed.
#
# Same harness as pr-maintenance-failed-run.bats: the real script end to end,
# with `gh` and `archon` stubbed in $HOME/.local/bin under a temp HOME.
#
# Run: npx bats@1.13.0 ops/cron/tests/pr-maintenance-review-retry.bats

bats_require_minimum_version 1.5.0

# Real metadata.error strings from the 2026-10-26 parked runs.
ROUTE_ERR="DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 3: 'review__route': Node 'review__route': output_format declared but the provider returned no schema-valid structured output. The model likely replied with prose, refused, or emitted unparseable JSON.; 'review__synthesize': '\$review__route.output' references node 'review__route', but it failed (Node 'review__route': output_format declared but the provider returned no schema-valid structured output. The model likely replied with prose, refused, or emitted unparseable JSON.), so its output cannot be spliced into this node's prompt/script — a failed producer's stale output is never trusted. Fix the failure, or guard this node with a 'when:' condition that excludes the failed branch."
# A review script broke (#313's publish storm, a scratch worktree removal).
PUBLISH_ERR="DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__publish': Script node 'review__publish' failed [exit 1]: publish-review: comment 6727528088 does not read back as written"
PRUNE_ERR="DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 2: 'review__prune-scratch': Script node 'review__prune-scratch' failed [exit 1]: prune-scratch: git worktree remove /tmp/x failed"
SCOPE_ERR="DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 2: 'review__scope': Node \`review__scope\` declared \`mutates_checkout: false\` but modified the working tree: openspec/specs/in-app-feedback/spec.md; 'review__review-complete': '\$review__scope.output.head_matches' references field 'head_matches', but node 'review__scope' failed, so its output cannot be trusted. Guard this reference with a 'when:' condition, or fix the failure."

setup() {
    export T="$BATS_TMPDIR/review-retry-$$"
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
    unset NTFY_TOPIC _ARCHON_TRUST_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS TRUST_STATE_DIR ARCHON_CRON_TRUST_FILE ARCHON_CRON_SECRETS TRUST_LAUNCH_DIR REVIEW_RETRY_MAX REVIEW_INFRA_RETRY_MAX FAILED_RUN_CLOSE_SECONDS DEADLINE_NOW

    export STUB_GH_ARGV="$T/gh-argv" STUB_ARCHON_ARGV="$T/archon-argv"
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    # Phase 1 merges archon/task-b only as the branch of a launch on record.
    mkdir -p "$HOME/.archon/state/launches"
    printf '1700000000\t1\tarchon/task-b\n' > "$HOME/.archon/state/launches/proj"
    export GH_CHECKS='{"createdAt":"2026-10-20T00:00:00Z","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    export GH_COMMENTS_DIR="$T/comments"
    mkdir -p "$GH_COMMENTS_DIR"
    export ARCHON_OPEN_RUNS='{"runs": [], "total": 0}'
    export ARCHON_LIVE_RUNS='{"runs": [], "total": 0}'

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GH_ARGV"
case "$1 $2" in "api repos/"*"/contents/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac   # no unsafe-change policy
if [ "$1 $2" = "pr list" ]; then printf '%s' "$GH_PR_LIST"; fi
if [ -n "${GH_JOBS:-}" ]; then
  case "$1 $2" in
    "api "*/actions/runs/*/jobs*) printf '%s' "$GH_JOBS" ;;
    "api "*/check-runs/*/annotations) printf '[{"message":"The job was not started because recent account payments have failed"}]' ;;
  esac
fi
if [ "$1 $2" = "pr view" ]; then
  case " $* " in *statusCheckRollup*) printf '%s' "$GH_CHECKS" ;; *) printf '{"title":"t","body":"b"}' ;; esac
fi
[ "$1 $2" = "issue view" ] && printf '{"labels":[]}'
if [ "$1 $2" = "api --paginate" ]; then
  [ -n "${GH_COMMENTS_FAIL:-}" ] && exit 1
  key=$(sed -E 's#^repos/[^/]+/[^/]+/(issues|pulls)/([0-9]+)/(comments|reviews)$#\1-\2-\3#' <<<"$3")
  # A <key>.json fixture gets the caller's --jq; a bare <key> file is the output.
  if [ -f "$GH_COMMENTS_DIR/$key.json" ]; then
    jq -r "$5" "$GH_COMMENTS_DIR/$key.json"
  else
    cat "$GH_COMMENTS_DIR/$key" 2>/dev/null || true
  fi
fi
exit 0
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
if [ "$1 $2" = "workflow runs" ]; then
  case " $* " in
    *" --open "*) printf '%s' "$ARCHON_OPEN_RUNS" ;;
    *" --status running "*) printf '%s' "$ARCHON_LIVE_RUNS" ;;
    *) printf '{"runs": [], "total": 0}' ;;
  esac
fi
[ "$1 $2" = "workflow resume" ] && echo '{"ok":true,"action":"resume"}'
exit 0
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_BIN/curl"
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/archon" "$STUB_BIN/curl"
    export PATH="$STUB_BIN:$PATH"
}

teardown() {
    rm -rf "$T"
}

pr() { # pr <number> <branch> [author] — a non-draft, BLOCKED owner PR (not CLEAN: Phase 1 must not matter)
    printf '{"number": %s, "isDraft": false, "mergeStateStatus": "BLOCKED", "headRefName": "%s", "headRefOid": "sha%s", "body": "Fixes #1", "labels": [], "author": {"login": "%s"}, "isCrossRepository": false, "title": "t", "createdAt": "2026-10-20T00:00:00Z"}' \
        "$1" "$2" "$1" "${3:-alexsiri7}"
}

pr_in() { # pr_in <number> <branch> <mergeStateStatus> [draft] — pr with another state
    pr "$1" "$2" | jq -c --arg s "$3" --argjson d "${4:-false}" '.mergeStateStatus = $s | .isDraft = $d'
}

report() { # report <number> <reviewed sha> <verdict line> [login] — the PR's one review report
    rm -f "$GH_COMMENTS_DIR/issues-$1-comments.json"
    add_report "$1" "$2" "$3" 2026-11-14T20:26:34Z 9 "${4:-alexsiri7}"
}

add_report() { # add_report <number> <reviewed sha> <verdict line> <updated_at> <comment id> [login] — one more
    local f="$GH_COMMENTS_DIR/issues-$1-comments.json"
    [ -f "$f" ] || echo '[]' > "$f"
    jq -c --arg sha "$2" --arg v "$3" --arg at "$4" --arg id "$5" --arg u "${6:-alexsiri7}" --arg n "$1" \
      '. + [{user: {login: $u, type: "User"}, updated_at: $at,
         html_url: ("https://github.com/alexsiri7/proj/pull/" + $n + "#issuecomment-" + $id),
         body: ("<!-- archon-review-report -->\nReviewed commit: `" + $sha + "`\n" + $v + "\n\n# Review report\n")}]' \
      "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

wt() { mkdir -p "$T/wt/$1"; printf '%s' "$T/wt/$1"; }

run_obj() { # run_obj <id> <branch> <error> — a failed run whose worktree exists
    jq -nc --arg id "$1" --arg wp "$(wt "$2")" --arg e "$3" \
      '{id: $id, workflow_name: "archon-ship-block", status: "failed", user_message: "fix #1", working_path: $wp, metadata: {error: $e}}'
}

runs() { printf '{"runs": [%s], "total": %s}' "$(IFS=,; echo "$*")" "$#"; }

resumed() { grep -cE "^workflow resume $1 --detach --json" "$STUB_ARCHON_ARGV" || true; }
gh_called() { grep -qE "$1" "$STUB_GH_ARGV"; }
# Negations as functions: bash's errexit ignores a "! cmd" before a test's last line.
gh_not_called() { ! grep -qE "$1" "$STUB_GH_ARGV"; }
not_launched() { ! grep -qE "^workflow run $1 " "$STUB_ARCHON_ARGV"; }

# ── classifier (lib/archon-active-runs.sh) ───────────────────────────────────

classify() { # classify <error or "null"> — print the class of one failed run
    export ARCHON_OPEN_RUNS
    if [ "$1" = null ]; then
        ARCHON_OPEN_RUNS='{"runs":[{"id":"r1","working_path":"/w/b","metadata":{}}],"total":1}'
    else
        ARCHON_OPEN_RUNS=$(jq -nc --arg e "$1" '{runs:[{id:"r1",working_path:"/w/b",metadata:{error:$e}}],total:1}')
    fi
    (
        # shellcheck source=../lib/archon-active-runs.sh
        source "$CRON_DIR/lib/archon-active-runs.sh"
        archon_failed_runs_snapshot
        archon_failed_run_class r1
    )
}

@test "classifier: the real review-stage failures are review" {
    [ "$(classify "$ROUTE_ERR")" = review ]
    [ "$(classify "$SCOPE_ERR")" = review ]
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__seams': Claude API error")" = review ]
}

@test "classifier: a failure of review script nodes only is review-infra" {
    [ "$(classify "$PUBLISH_ERR")" = review-infra ]
    [ "$(classify "$PRUNE_ERR")" = review-infra ]
    [ "$(classify "$PUBLISH_ERR; 'review__result': Script node 'review__result' failed [exit 1]: x")" = review-infra ]
    # An AI review node beside the script node keeps it review.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__tests': Node 'review__tests': boom; 'review__publish': Script node 'review__publish' failed [exit 1]: x")" = review ]
    # A script node's wording under another node's id is not its own failure.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__code': Script node 'review__publish' failed")" = review ]
    # A script node outside the review stage stays other.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'pr__publish': Script node 'pr__publish' failed [exit 1]: x")" = other ]
}

@test "classifier: anything else is other (fail closed)" {
    # A top-level review node of archon-ship, not the rounds loop.
    [ "$(classify "DAG workflow 'archon-ship' completed with failures: 'deliver__review__code': Claude API error (rate_limit)")" = other ]
    # An implementation node failed inside the rounds.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'impl__implement': boom")" = other ]
    # Review plus a non-review node inside the rounds.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__code': x; 'pr__publish': y")" = other ]
    # The rounds plus a second top-level failure, after it or before it.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__code': x; 'outcome': y")" = other ]
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'triage__triage': x; 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'review__code': y")" = other ]
    # No inner node named at all.
    [ "$(classify "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: ")" = other ]
    # Other shapes.
    [ "$(classify "DAG workflow 'archon-ship' failed: node triage__triage failed. 3 downstream nodes were skipped.")" = other ]
    [ "$(classify "Process terminated (SIGTERM)")" = other ]
    [ "$(classify "")" = other ]
    [ "$(classify null)" = other ]
}

@test "classifier: an unknown run id is other" {
    ARCHON_OPEN_RUNS='{"runs":[],"total":0}'
    run bash -c 'source "$0"; archon_failed_runs_snapshot; archon_failed_run_class nope' "$CRON_DIR/lib/archon-active-runs.sh"
    [ "$output" = other ]
}

# ── pr-maintenance-cron.sh ───────────────────────────────────────────────────

@test "a green PR left by a review-stage failure is resumed once, counted first, never merged or adopted" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(resumed run-361)" -eq 1 ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-361.review-retries")" = 1 ]
    [[ "$output" == *"PR #361 is green and run run-361 failed only in review — resuming it (review retry 1/2)"* ]]
    ! grep -q -- '--adopt' "$STUB_ARCHON_ARGV"
    ! gh_called '^pr merge'
    ! gh_called '^pr ready'
}

@test "a PR is retried at most twice" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 2 ]
    [[ "$output" == *"PR #361 — not retrying failed run run-361: out of review retries (2/2)"* ]]
}

@test "at most one retry per project per tick" {
    export GH_PR_LIST="[$(pr 361 archon/task-a), $(pr 362 archon/task-b)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")" "$(run_obj run-362 archon/task-b "$SCOPE_ERR")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(( $(resumed run-361) + $(resumed run-362) ))" -eq 1 ]
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 1 ] || [ "$(resumed run-361)" -eq 2 ]
    [ "$(( $(resumed run-361) + $(resumed run-362) ))" -eq 2 ]
}

@test "a non-review failure is never resumed" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "DAG workflow 'archon-ship-block' completed with failures: 'deliver__rounds': Loop-group node 'deliver__rounds' failed at iteration 1: 'impl__implement': boom")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 0 ]
    [[ "$output" == *"PR #361 — not retrying failed run run-361: its failure is not review-stage only"* ]]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-361.review-retries" ]
}

@test "red, pending or missing checks hold the retry, and spend none" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    for checks in '{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' \
                  '{"statusCheckRollup":[{"name":"ci","status":"IN_PROGRESS"}]}' \
                  '{"statusCheckRollup":[]}'; do
        GH_CHECKS="$checks" run "$CRON_DIR/pr-maintenance-cron.sh"
        [[ "$output" == *"not retrying failed run run-361: its checks are not all green"* ]]
    done
    [ "$(resumed run-361)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-361.review-retries" ]
}

@test "the Claude rate-limit hold keeps the retry, and spends none" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    # A recent rate-limit error in the run DB is what quota_may_launch reads.
    export ARCHON_DB="$T/archon.db"
    local spec; spec=$(TZ=Europe/London date -d '+2 hours' '+%-I%P')
    sqlite3 "$ARCHON_DB" "CREATE TABLE remote_agent_workflow_events (id INTEGER PRIMARY KEY,
        workflow_run_id TEXT, event_type TEXT, data TEXT, created_at TEXT DEFAULT (datetime('now')));
      INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, data)
        VALUES ('r1', 'node_failed', '{\"error\":\"You have hit your weekly limit · resets $spec (Europe/London)\"}');"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"failed run run-361 may retry its review, held: Claude rate limit in effect"* ]]
    [ "$(resumed run-361)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-361.review-retries" ]
}

@test "a gone worktree, a held PR, untrusted or unreadable comments, or a live run hold the retry" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    # Untrusted comment.
    echo stranger > "$GH_COMMENTS_DIR/issues-361-comments"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not retrying failed run run-361: it has untrusted comments or reviews"* ]]
    rm "$GH_COMMENTS_DIR/issues-361-comments"
    # Unreadable comments.
    GH_COMMENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not retrying failed run run-361: its comments could not be read"* ]]
    # A live run in the same worktree.
    ARCHON_LIVE_RUNS=$(jq -nc --arg wp "$T/wt/archon/task-a" '{runs:[{id:"live-1",workflow_name:"archon-assist",status:"running",user_message:"x",working_path:$wp,metadata:{}}],total:1}') \
        run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not retrying failed run run-361: a live archon run holds its worktree"* ]]
    # Hold label.
    GH_PR_LIST="[$(pr 361 archon/task-a | jq -c '.labels = [{"name":"hold"}]')]" run "$CRON_DIR/pr-maintenance-cron.sh"
    # Worktree gone.
    rm -rf "$T/wt/archon/task-a"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not retrying failed run run-361: its worktree $T/wt/archon/task-a is gone"* ]]
    [ "$(resumed run-361)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-361.review-retries" ]
}

@test "an unreadable retry counter counts as spent" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    mkdir -p "$HOME/.archon/state/pr-maintenance"
    echo garbage > "$HOME/.archon/state/pr-maintenance/proj-361.review-retries"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 0 ]
    [[ "$output" == *"out of review retries"* ]]
}

@test "an unreadable failed-run listing retries nothing" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    export ARCHON_OPEN_RUNS='{"ok": false, "error": "db down"}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! grep -q '^workflow resume' "$STUB_ARCHON_ARGV"
}

@test "a stranger's PR on a failed branch is never retried" {
    export GH_PR_LIST="[$(pr 361 archon/task-a stranger)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 0 ]
}

# ── deadline marks (lib/deadlines.sh) ────────────────────────────────────────

@test "a PR the retry cannot help is marked failed-run; a live run's is not" {
    export GH_PR_LIST="[$(pr 361 archon/task-a), $(pr 362 archon/task-b), $(pr 363 archon/task-c)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "DAG workflow 'archon-ship-block' completed with failures: 'outcome': x")" "$(run_obj run-362 archon/task-b "$ROUTE_ERR")" \
        "$(run_obj run-363 archon/task-c "Process terminated (SIGTERM)")")
    ARCHON_LIVE_RUNS=$(jq -nc --arg wp "$T/wt/archon/task-c" '{runs:[{id:"live-1",workflow_name:"archon-assist",status:"running",user_message:"x",working_path:$wp,metadata:{}}],total:1}')
    GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' run "$CRON_DIR/pr-maintenance-cron.sh"
    local d="$HOME/.archon/state/deadlines"
    grep -q '^reason=left by failed archon run run-361, its failure is not review-stage only$' "$d/failed-run--proj--361"
    grep -q '^sha=sha361$' "$d/failed-run--proj--361"
    grep -q '^branch=archon/task-a$' "$d/failed-run--proj--361"
    # Phase 2 pushes nothing to a failed run's branch, so red checks are parked too.
    grep -q '^reason=left by failed archon run run-362, its checks are not all green$' "$d/failed-run--proj--362"
    [ ! -e "$d/failed-run--proj--363" ]
}

@test "after this tick's retry the loop still marks the PRs behind it" {
    export GH_PR_LIST="[$(pr 361 archon/task-a), $(pr 362 archon/task-b)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")" "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 1 ]
    [ -f "$HOME/.archon/state/deadlines/failed-run--proj--362" ]
}

@test "a failed-run PR with a stranger's comment is marked untrusted" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$ROUTE_ERR")")
    echo stranger > "$GH_COMMENTS_DIR/issues-361-comments"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ -f "$HOME/.archon/state/deadlines/untrusted--proj--361" ]
    # Unreadable comments are no stranger.
    rm -rf "$HOME/.archon/state/deadlines"
    GH_COMMENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [ ! -e "$HOME/.archon/state/deadlines/untrusted--proj--361" ]
}

# ── review-infra budget (#331) ───────────────────────────────────────────────

@test "a review-infra failure spends its own retries, never a review retry" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "$PUBLISH_ERR")")
    mkdir -p "$HOME/.archon/state/pr-maintenance"
    echo 2 > "$HOME/.archon/state/pr-maintenance/proj-361.review-retries"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #361 is green and run run-361 failed only in review — resuming it (infra retry 1/2)"* ]]
    run "$CRON_DIR/pr-maintenance-cron.sh"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(resumed run-361)" -eq 2 ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-361.review-infra-retries")" = 2 ]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-361.review-retries")" = 2 ]
    [[ "$output" == *"PR #361 — not retrying failed run run-361: out of infra retries (2/2)"* ]]
    grep -q '^reason=left by failed archon run run-361, out of infra retries (2/2)$' "$HOME/.archon/state/deadlines/failed-run--proj--361"
}

# ── release: reviewed ready at its head with green checks (#331) ─────────────

@test "a failed run's PR reviewed ready at its head with green checks is released, promoted and merged" {
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")" "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")")
    export GH_PR_LIST="[$(pr_in 361 archon/task-a CLEAN true), $(pr_in 362 archon/task-b CLEAN)]"
    report 361 sha361 "Verdict: ready"
    report 362 sha362 "**Verdict:** ready"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #362 — left by failed run run-362, but reviewed ready"* ]]
    [[ "$output" == *"PR #361 — left by failed run run-361, but reviewed ready at sha361 with green checks — releasing it to merge like any other PR"* ]]
    [ "$(cat "$HOME/.archon/state/pr-maintenance/proj-361.failed-run-released")" = run-361 ]
    gh_called '^pr ready 361'
    gh_called '^pr merge 362 '
    [ "$(resumed run-361)" -eq 0 ]
    gh_not_called '^pr close'
    [ ! -e "$HOME/.archon/state/deadlines/failed-run--proj--362" ]
    # The release is the run's: a maintenance rebase moves the head, and it still merges.
    : > "$STUB_GH_ARGV"
    GH_PR_LIST="[$(pr_in 362 archon/task-b CLEAN | jq -c '.headRefOid = "rebased"')]" run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 362 '
}

@test "a failed run's PR not reviewed ready at its very head, or not green, is never released" {
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")")
    export GH_PR_LIST="[$(pr_in 362 archon/task-b CLEAN)]"
    for v in "older:Verdict: ready" "sha362:Verdict: not ready" "sha362:Verdict: ready, with notes" "sha362:ready: false"; do
        report 362 "${v%%:*}" "${v#*:}"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        gh_not_called '^pr merge'
    done
    # A stranger's report counts for nothing.
    report 362 sha362 "Verdict: ready" stranger
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_not_called '^pr merge'
    # Ready at its head with red checks.
    report 362 sha362 "Verdict: ready"
    GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_not_called '^pr merge'
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-362.failed-run-released" ]
    [[ "$output" == *"PR #362 (archon/task-b) was left by failed archon run run-362 — not promoting or merging it"* ]]
}

@test "a legacy report with no Verdict line releases on ready: true, as the review-not-ready mark reads it" {
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")")
    export GH_PR_LIST="[$(pr_in 362 archon/task-b CLEAN)]"
    report 362 sha362 "ready: true"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 362 '
    gh_not_called '^pr close'
}

@test "the newest trusted report decides the release, whichever order the comments come in" {
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")")
    export GH_PR_LIST="[$(pr_in 362 archon/task-b CLEAN)]"
    # A newer not ready report listed first outweighs an older ready one.
    add_report 362 sha362 "Verdict: not ready" 2026-11-15T10:00:00Z 2
    add_report 362 sha362 "Verdict: ready" 2026-11-14T10:00:00Z 1
    FAILED_RUN_CLOSE_SECONDS=0 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_not_called '^pr merge'
    gh_called '^pr close 362 .*issuecomment-2\.'
    # A newer ready report listed last outweighs an older not ready one.
    : > "$STUB_GH_ARGV"
    rm "$GH_COMMENTS_DIR/issues-362-comments.json"
    add_report 362 sha362 "Verdict: not ready" 2026-11-14T10:00:00Z 1
    add_report 362 sha362 "Verdict: ready" 2026-11-15T10:00:00Z 2
    FAILED_RUN_CLOSE_SECONDS=0 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 362 '
    gh_not_called '^pr close'
}

# ── close: parked and not ready at its head (#331) ───────────────────────────

T0=1800000000
tick() { DEADLINE_NOW=$((T0 + $1)) run "$CRON_DIR/pr-maintenance-cron.sh"; } # tick <seconds after T0>

@test "a parked PR not reviewed ready at a head unchanged 6h is closed and its issue released" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    report 361 sha361 "Verdict: not ready"
    tick 0
    tick $((6 * 3600 - 1))
    gh_not_called '^pr close'
    tick $((6 * 3600))
    gh_called "^pr close 361 --comment Closing this PR: failed archon run run-361 left it behind \(its failure is not review-stage only\), and it is not reviewed ready at its head sha361\. A fresh run redoes the work; the next run must address the blocking findings in the last review: https://github.com/alexsiri7/proj/pull/361#issuecomment-9\."
    grep -q '^<!-- lachesis:automated -->$' "$STUB_GH_ARGV"
    # Lachesis pickup is off: the label scan finds only archon:queued.
    gh_called '^issue edit 1 --repo alexsiri7/proj --remove-label archon:in-progress --add-label archon:queued$'
    [ "$(grep -c '^issue comment 1 --repo alexsiri7/proj --body PR #361 was orphaned by failed archon run run-361' "$STUB_GH_ARGV")" -eq 1 ]
    gh_called 'Released archon:in-progress: Re-queued as archon:queued\.$' 
    [[ "$output" == *"closed PR #361, left by failed archon run run-361"* ]]
    gh_not_called '^pr merge'
}

@test "with Lachesis pickup on, a closed PR's issue is only released, for next_issue" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    export LACHESIS_FLAG_TEST=1 LACHESIS_PICKUP_FLAG="$T/lachesis-pickup"
    echo LACHESIS_PICKUP=on > "$LACHESIS_PICKUP_FLAG"
    FAILED_RUN_CLOSE_SECONDS=0 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^issue edit 1 --repo alexsiri7/proj --remove-label archon:in-progress$'
    gh_called 'Released archon:in-progress: Lachesis next_issue decides when it runs again\.$'
}

@test "a live run on the branch keeps a parked PR open, however long it has been parked" {
    export GH_PR_LIST="[$(pr 362 archon/task-b)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-362 archon/task-b "$ROUTE_ERR")")
    mkdir -p "$HOME/.archon/state/pr-maintenance"
    echo 2 > "$HOME/.archon/state/pr-maintenance/proj-362.review-retries"
    tick 0
    # An operator resumed the run by hand after it sat parked past the grace.
    ARCHON_LIVE_RUNS=$(jq -nc --arg wp "$T/wt/archon/task-b" '{runs:[{id:"run-362",workflow_name:"archon-ship-block",status:"running",user_message:"fix #1",working_path:$wp,metadata:{}}],total:1}') \
        tick $((7 * 3600))
    gh_not_called '^pr close'
    gh_not_called '^issue (edit|comment|close) '
    [[ "$output" == *"not retrying failed run run-362: a live archon run holds its worktree"* ]]
    tick $((8 * 3600))
    gh_called '^pr close 362 .*\(out of review retries \(2/2\)\)'
}

@test "a parked PR with no review is closed saying so, and one out of retries closes too" {
    export GH_PR_LIST="[$(pr 361 archon/task-a), $(pr 362 archon/task-b)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")" "$(run_obj run-362 archon/task-b "$ROUTE_ERR")")
    report 362 "" "Verdict: ready"
    mkdir -p "$HOME/.archon/state/pr-maintenance"
    echo 2 > "$HOME/.archon/state/pr-maintenance/proj-362.review-retries"
    tick 0
    tick $((6 * 3600))
    gh_called '^pr close 361 --comment .*the run left no review of this head\.'
    gh_called '^pr close 362 --comment .*\(out of review retries \(2/2\)\).*issuecomment-9'
}

@test "no close under the grace, on unreadable comments, or ready at its head but red; red with retries left closes" {
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")" "$(run_obj run-362 archon/task-b "Process terminated (SIGTERM)")" \
        "$(run_obj run-363 archon/task-c "$ROUTE_ERR")" "$(run_obj run-364 archon/task-d "Process terminated (SIGTERM)")")
    export GH_PR_LIST="[$(pr 361 archon/task-a), $(pr 362 archon/task-b), $(pr 363 archon/task-c), $(pr 364 archon/task-d)]"
    report 362 sha362 "Verdict: ready"
    echo stranger > "$GH_COMMENTS_DIR/issues-364-comments"
    GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' tick 0
    GH_COMMENTS_FAIL=1 GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' tick $((6 * 3600))
    gh_not_called '^pr close'
    GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE"}]}' tick $((6 * 3600))
    # 361 (no review, parked) closes; 362 is ready at its head but red.
    gh_called '^pr close 361 '
    gh_not_called '^pr close 362 '
    # 363 still has retries, but nothing will turn its checks green.
    gh_called '^pr close 363 .*\(its checks are not all green\)'
    # A stranger in the thread does not keep a parked, not ready PR open: nothing reads it.
    gh_called '^pr close 364 '
    [ -f "$HOME/.archon/state/deadlines/failed-run--proj--362" ]
}

@test "unreadable checks neither park nor close a PR with retries left" {
    export GH_PR_LIST="[$(pr 363 archon/task-c)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-363 archon/task-c "$ROUTE_ERR")")
    report 363 sha363 "Verdict: not ready"
    GH_CHECKS='{"statusCheckRollup":[{"name":"ci","state":"IN_PROGRESS"}]}' tick 0
    tick 3600
    GH_CHECKS='not json' tick $((6 * 3600))
    gh_not_called '^pr close'
    [[ "$output" == *"not retrying failed run run-363: its checks could not be read"* ]]
    sed -i 's/^exit 0$/[ "$1 $2" = "pr view" ] \&\& exit 1\nexit 0/' "$HOME/.local/bin/gh"
    tick $((7 * 3600))
    gh_not_called '^pr close'
    [[ "$output" == *"not retrying failed run run-363: its checks could not be read"* ]]
}

@test "a release GitHub refuses is reported on the issue as not done" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    sed -i 's/^exit 0$/[ "$1 $2" = "issue edit" ] \&\& exit 1\nexit 0/' "$HOME/.local/bin/gh"
    FAILED_RUN_CLOSE_SECONDS=0 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr close 361 '
    gh_called 'Could not release archon:in-progress: it needs re-queueing by hand\.$'
    gh_not_called 'Released archon:in-progress'
    [[ "$output" == *"#1 — could not release it for a fresh run after closing PR #361"* ]]
}

@test "a close that fails leaves the issue alone and the PR marked" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    sed -i 's/^exit 0$/[ "$1 $2" = "pr close" ] \&\& exit 1\nexit 0/' "$HOME/.local/bin/gh"
    FAILED_RUN_CLOSE_SECONDS=0 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr close 361 '
    gh_not_called '^issue '
    [[ "$output" == *"PR #361 — could not close it"* ]]
    [ -f "$HOME/.archon/state/deadlines/failed-run--proj--361" ]
}

# ── Phase 2: no rebase under a failed run (#331) ─────────────────────────────

@test "Phase 2 leaves a failed run's BEHIND PR alone until it is released" {
    export GH_PR_LIST="[$(pr_in 361 archon/task-a BEHIND)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    report 361 older "Verdict: ready"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    not_launched archon-pr-maintenance
    [[ "$output" == *"PR #361 (archon/task-a) was left by failed archon run run-361 — not promoting or merging it"* ]]
    report 361 sha361 "Verdict: ready"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    grep -q '^workflow run archon-pr-maintenance --cwd .* PR #361$' "$STUB_ARCHON_ARGV"
}

@test "a failed run's PR whose CI GitHub refused over billing is not closed" {
    export GH_PR_LIST="[$(pr 361 archon/task-a)]"
    ARCHON_OPEN_RUNS=$(runs "$(run_obj run-361 archon/task-a "Process terminated (SIGTERM)")")
    export GH_CHECKS='{"statusCheckRollup":[{"name":"ci","conclusion":"FAILURE","detailsUrl":"https://github.com/alexsiri7/proj/actions/runs/10/job/101"}]}'
    export GH_JOBS='{"jobs":[{"id":101,"status":"completed","conclusion":"failure","runner_id":0,"steps":[]}]}'
    tick 0
    tick $((7 * 3600))
    gh_not_called '^pr close'

    # The 6h start once CI really ran.
    GH_JOBS="${GH_JOBS/\"runner_id\":0/\"runner_id\":7}"
    tick $((8 * 3600))
    gh_not_called '^pr close'
    tick $((14 * 3600))
    gh_called '^pr close 361 '
}
