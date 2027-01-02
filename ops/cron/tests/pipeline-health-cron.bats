#!/usr/bin/env bats
# Unit tests for pipeline-health-cron.sh
#
# Run: bats ops/cron/tests/pipeline-health-cron.bats

setup() {
    export STATE_DIR="$BATS_TMPDIR/state-$$"
    mkdir -p "$STATE_DIR"
    BASE_DIR="$STATE_DIR/repos"
    export TRUST_LAUNCH_DIR="$STATE_DIR/launches"

    # Stub external dependencies so the function can be sourced standalone.
    log() { :; }
    export -f log

    gh() { :; }
    export -f gh

    sleep() { :; }
    export -f sleep

    # No run here was refused over billing; ci-refused.bats covers those.
    ci_run_refused() { return 1; }
    ci_view_refused() { return 1; }
    ci_pr_refused() { return 1; }
    main_ci_refused() { return 1; }
    declare -gA CI_REFUSED_PROJECTS=()

    # Declare global arrays expected by the functions under test.
    declare -gA DEPLOY_URLS=(
        ["test-project"]="https://test.example.com/healthz"
    )

    SCRIPT_FILE="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/pipeline-health-cron.sh"
    # shellcheck source=../lib/project-repo.sh
    source "${SCRIPT_FILE%/*}/lib/project-repo.sh"
}

teardown() {
    rm -rf "$BATS_TMPDIR/state-$$"
}

# ── Helper: load only the function under test ────────────────────────────────
# Extract check_deploy_http from the script without executing it.
load_check_deploy_http() {
    # shellcheck disable=SC1090
    source <(
        awk '/^check_deploy_http\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE"
    )
    load_escalation_closes
}

# The healthy and deployed paths close their alerts through these.
load_escalation_closes() {
    source "${SCRIPT_FILE%/*}/lib/factory-close.sh"
    load_fn open_escalations
    load_fn close_escalation
    load_fn factory_close_escalation
}

# Same extraction for any named function. Only the body is sourced, so each
# test must supply the globals that body reads.
load_fn() {
    # shellcheck disable=SC1090
    source <(awk -v fn="^$1\\(\\)" '$0 ~ fn {p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
}

load_fire_ship_and_settle() {
    load_fn fire_ship_and_settle
    # shellcheck disable=SC1090
    source <(awk '/^trust_record_launch\(\)/{p=1} p{print} p && /^}$/{p=0}' "${SCRIPT_FILE%/*}/lib/trust.sh")
}

# Load the real TRACKED_*_LABELS lists rather than restating them here, so a
# drift in the script is a test failure and not a silently-stale fixture.
load_tracked_labels() {
    # shellcheck disable=SC1090
    source <(awk '/^TRACKED_(HUMAN|ACTIVE)_LABELS=/{print}' "$SCRIPT_FILE")
}

# gh stub shared by the check_main_ci cases. Dispatch on the subcommand, not on
# "$*": the filed issue body quotes `gh run view`, which a whole-argument-list
# match would mistake for a run-view call.
stub_gh_for_main_ci() {
    gh() {
        case "$1 $2" in
            "run list")
                case "$*" in
                    *"--event push"*) echo "$RUNS_FIXTURE" ;;
                    # Unfiltered: the pre-#75 query, which read a red scheduled
                    # run as main CI red.
                    *) echo "$SCHEDULE_FIXTURE" ;;
                esac ;;
            "run view") echo "build" ;;
            "api repos/alexsiri7/test-project/commits/main") echo "$HEAD_SHA_FIXTURE" ;;
            "issue list") echo "${ISSUE_LIST_FIXTURE:-[]}" ;;
            "issue create") touch "$ISSUE_SENTINEL"; record_issue_body "$@"; echo "https://github.com/alexsiri7/test-project/issues/42" ;;
            "issue close") echo "$3" >> "$STATE_DIR/closed" ;;
            *) echo "" ;;
        esac
    }
}

record_issue_body() {
    while [ $# -gt 1 ]; do
        [ "$1" = "--body" ] && printf '%s\n' "$2" > "$STATE_DIR/issue-body"
        shift
    done
}

# #107: settle-ship-outcome.sh must recognise the body a fire site really
# filed, so a verdict citing the merged PR that broke CI parks the issue rather
# than closing it. Runs the real settle script against the captured body.
assert_settle_parks_filed_body() {
    local bin="$STATE_DIR/settle-bin" run_log="$STATE_DIR/settle-run.log"
    mkdir -p "$bin"
    cat > "$bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STATE_DIR/settle-gh-argv"
case "$*" in
  *sub_issues*)         printf '0\t0\n' ;;
  "api "*/issues/49*)   echo merged-pr ;;
  *"issue view"*)       cat "$STATE_DIR/issue-body" ;;
esac
STUB
    chmod +x "$bin/gh"
    printf 'No delivery needed: main is red because merged PR #49 added a guard.\nReport: /x\n' > "$run_log"

    (unset -f gh; PATH="$bin:$PATH" "$(dirname "$SCRIPT_FILE")/lib/settle-ship-outcome.sh" test-project 42 "$run_log")

    grep -q -- "issue edit 42 --repo alexsiri7/test-project --remove-label archon:in-progress --add-label archon:skipped" "$STATE_DIR/settle-gh-argv"
    [ "$(grep -c -- "issue close" "$STATE_DIR/settle-gh-argv")" -eq 0 ]
}

# $1 is the log name's prefix; the path is repo-relative so no argv carries the
# project's directory.
assert_settled_launch() {
    # pr-maintenance finds the PR's source issue from this record (#462).
    local branch; branch=$(sed -n 3p "$STATE_DIR/nohup-argv")
    [[ "$branch" == archon/task-archon-ship-* ]]
    [ "$(cut -f2,3 "$TRUST_LAUNCH_DIR/test-project")" = "42"$'\t'"$branch" ]
    grep -qF -- '--branch "$SHIP_BRANCH"' "$STATE_DIR/nohup-argv"
    grep -qxF "$SCRIPT_DIR/lib/settle-ship-outcome.sh" "$STATE_DIR/nohup-argv"
    grep -qxF "test-project" "$STATE_DIR/nohup-argv"
    grep -qxF "bash" "$STATE_DIR/nohup-argv"
    grep -qxF "42" "$STATE_DIR/nohup-argv"
    grep -qE "^\.archon-logs/$1-issue-42-[0-9-]+\.log\$" "$STATE_DIR/nohup-argv"
}

# Globals and stubs check_main_ci reads that live outside its own body.
setup_main_ci_env() {
    mkdir -p "$STATE_DIR/main-ci" "$STATE_DIR/escalated-main"
    BASE_DIR="$STATE_DIR/repos"
    mkdir -p "$BASE_DIR/test-project/.git"
    MAX_ATTEMPTS=3
    # What `gh api .../commits/main --jq .sha` answers; every RUNS_FIXTURE
    # below is at "aaa" unless the case is about HEAD drifting from the listing.
    HEAD_SHA_FIXTURE="aaa"
    SCHEDULE_FIXTURE='[{"databaseId":9,"conclusion":"failure","headSha":"bbb","workflowName":"Scheduled Run Health Check"}]'
    ISSUE_SENTINEL="$STATE_DIR/issue-created"
    NOTIFY_SENTINEL="$STATE_DIR/notified"
    notify() { touch "$NOTIFY_SENTINEL"; }
    # Set NOTIFY_FAILS=1 to play a failed ntfy delivery.
    notify_checked() { touch "$NOTIFY_SENTINEL"; return "${NOTIFY_FAILS:-0}"; }
    add_to_project() { :; }
    file_stuck_issue() { :; }
    archon() { :; }
    SCRIPT_DIR="$STATE_DIR/scriptdir"
    # Records the settle wrapper's environment and argv; see assert_settled_launch.
    nohup() { printf '%s\n' "$SETTLE_SCRIPT" "$SETTLE_PROJECT" "$SHIP_BRANCH" "$@" > "$STATE_DIR/nohup-argv"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    load_tracked_labels
    load_fn find_tracked_issue
    load_fn sha_attempt_decide
    health_launch_gate() { :; }  # launches allowed; the gate has its own tests
    load_fire_ship_and_settle
    load_fn open_escalations
    load_fn close_escalation
    load_fn check_main_ci
}

# ── curl "000" regression tests ──────────────────────────────────────────────

@test "check_deploy_http treats curl 000 (connection failure) as deploy-down" {
    # Stub curl to return exactly "000" — what curl -w %{http_code} emits on failure.
    curl() { printf "000"; return 6; }
    export -f curl

    load_check_deploy_http

    # check_deploy_http files only on the second consecutive down tick, so the
    # suspect marker stands in for the first one.
    touch "$STATE_DIR/deploy-suspect-test-project"

    run check_deploy_http "test-project"

    # Marker file must be created (deploy-down path taken).
    [ -f "$STATE_DIR/deploy-down-test-project" ]
}

@test "check_deploy_http does NOT file issue when first probe fails but second succeeds" {
    # Stub curl to fail once then succeed on the second call.
    # Use STATE_DIR so teardown cleans it up even if an assertion fails.
    stub_file="$STATE_DIR/curl-calls"
    printf '0' > "$stub_file"
    curl() {
        local n; n=$(cat "$stub_file")
        n=$((n + 1)); printf '%s' "$n" > "$stub_file"
        if [ "$n" -eq 1 ]; then
            printf '000'; return 6
        fi
        printf '200'; return 0
    }
    export -f curl
    export stub_file

    load_check_deploy_http

    run check_deploy_http "test-project"

    [ ! -f "$STATE_DIR/deploy-down-test-project" ]
    # stub_file cleaned by teardown — no explicit rm needed
}

@test "check_deploy_http files issue only after all 3 probes fail" {
    # Counter stub to verify curl is called exactly 3 times (all probes attempted).
    # Use STATE_DIR so teardown cleans it up even if an assertion fails.
    stub_file="$STATE_DIR/curl-calls3"
    printf '0' > "$stub_file"
    curl() {
        local n; n=$(cat "$stub_file")
        n=$((n + 1)); printf '%s' "$n" > "$stub_file"
        printf '000'; return 6
    }
    export -f curl
    export stub_file

    load_check_deploy_http

    # Second consecutive down tick — the first only arms the suspect marker.
    touch "$STATE_DIR/deploy-suspect-test-project"

    run check_deploy_http "test-project"

    [ -f "$STATE_DIR/deploy-down-test-project" ]
    # Verify curl was called exactly 3 times (all probes attempted).
    [ "$(cat "$stub_file")" -eq 3 ]
    # stub_file cleaned by teardown — no explicit rm needed
}

@test "check_deploy_http does NOT create marker when curl returns 200" {
    curl() { printf "200"; return 0; }
    export -f curl

    load_check_deploy_http

    run check_deploy_http "test-project"

    [ ! -f "$STATE_DIR/deploy-down-test-project" ]
}

@test "check_deploy_http skips re-filing when marker already exists" {
    curl() { printf "000"; return 6; }
    export -f curl

    load_check_deploy_http

    # Pre-create marker — simulates a previously-filed issue.
    touch "$STATE_DIR/deploy-down-test-project"

    # Sentinel file: if gh is called inside run's subshell, it creates this file.
    local gh_sentinel="$BATS_TMPDIR/gh-called-$$"
    gh() { touch "$gh_sentinel"; }
    export -f gh

    run check_deploy_http "test-project"

    # Marker still present, gh issue create NOT called.
    [ -f "$STATE_DIR/deploy-down-test-project" ]
    [ ! -f "$gh_sentinel" ]
}

@test "check_deploy_http clears marker when deploy recovers (200)" {
    curl() { printf "200"; return 0; }
    export -f curl

    load_check_deploy_http

    # Pre-create marker — simulates a previously-down deploy now recovered.
    touch "$STATE_DIR/deploy-down-test-project"

    run check_deploy_http "test-project"

    # Marker must be removed on recovery.
    [ ! -f "$STATE_DIR/deploy-down-test-project" ]
}

# ── check_deploy_http: close the Deploy down alert on recovery (#276) ───────

DEPLOY_DOWN_FIXTURE='[
  {"number":40,"title":"Deploy down: https://test.example.com/healthz returning HTTP 502","body":"## Deploy health check failure\n\n**URL**: https://test.example.com/healthz","labels":[{"name":"bug"}]},
  {"number":41,"title":"Deploy down: the site looks odd","body":"Filed by hand.","labels":[{"name":"bug"}]},
  {"number":42,"title":"Prod deploy lagging main","body":"## Prod deploy lagging main\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"}]}
]'

# Records closes ("<issue> <comment>") and edits; CLOSE_FAILS=1 plays a failed
# close, ISSUE_LIST_FAILS=1 a failed listing.
stub_gh_for_alert_closes() {
    gh() {
        printf '%s\n' "$*" >> "$STATE_DIR/gh-argv"
        case "$1 $2" in
            "issue list") [ "${ISSUE_LIST_FAILS:-0}" = 1 ] && return 1
                          case "$*" in *--jq*) echo "" ;; *) echo "${ISSUE_LIST_FIXTURE:-[]}" ;; esac ;;
            "issue close") [ "${CLOSE_FAILS:-0}" = 1 ] && return 1
                           printf '%s %s\n' "$3" "$7" >> "$STATE_DIR/closed" ;;
            "issue edit") printf '%s\n' "$*" >> "$STATE_DIR/edited" ;;
            "issue create") echo "$*" > "$ISSUE_SENTINEL"; record_issue_body "$@"; echo "https://github.com/alexsiri7/test-project/issues/42" ;;
            *) "${GH_FALLBACK:-true}" "$@" ;;
        esac
    }
}

@test "check_deploy_http closes the open Deploy down alert, labelled factory-closed, then clears the marker" {
    curl() { printf "200"; return 0; }
    load_check_deploy_http
    ISSUE_LIST_FIXTURE="$DEPLOY_DOWN_FIXTURE"
    stub_gh_for_alert_closes
    touch "$STATE_DIR/deploy-down-test-project"

    check_deploy_http "test-project"

    [ "$(cut -d' ' -f1 "$STATE_DIR/closed" | grep -E '^[0-9]+$' | tr '\n' ' ')" = "40 " ]
    grep -q "^40 Resolved: https://test.example.com/healthz answers HTTP 200 again" "$STATE_DIR/closed"
    grep -qx "issue edit 40 --repo alexsiri7/test-project --add-label factory-closed" "$STATE_DIR/edited"
    grep -q "^label create factory-closed --repo alexsiri7/test-project" "$STATE_DIR/gh-argv"
    [ ! -f "$STATE_DIR/deploy-down-test-project" ]
}

@test "check_deploy_http keeps the marker when the close fails, and the next healthy tick retries" {
    curl() { printf "200"; return 0; }
    load_check_deploy_http
    ISSUE_LIST_FIXTURE="$DEPLOY_DOWN_FIXTURE"
    stub_gh_for_alert_closes
    touch "$STATE_DIR/deploy-down-test-project"

    CLOSE_FAILS=1 check_deploy_http "test-project"

    [ ! -f "$STATE_DIR/closed" ]
    [ ! -f "$STATE_DIR/edited" ]
    [ -f "$STATE_DIR/deploy-down-test-project" ]

    check_deploy_http "test-project"

    grep -q "^40 Resolved:" "$STATE_DIR/closed"
    [ ! -f "$STATE_DIR/deploy-down-test-project" ]
}

@test "check_deploy_http keeps the marker when the open issues cannot be listed" {
    curl() { printf "200"; return 0; }
    load_check_deploy_http
    stub_gh_for_alert_closes
    touch "$STATE_DIR/deploy-down-test-project"

    ISSUE_LIST_FAILS=1 check_deploy_http "test-project" 2>/dev/null

    [ -f "$STATE_DIR/deploy-down-test-project" ]
    [ ! -f "$STATE_DIR/closed" ]
}

@test "check_deploy_http closes nothing while the deploy is still down" {
    curl() { printf "502"; return 0; }
    load_check_deploy_http
    ISSUE_LIST_FIXTURE="$DEPLOY_DOWN_FIXTURE"
    stub_gh_for_alert_closes
    touch "$STATE_DIR/deploy-down-test-project"

    check_deploy_http "test-project"

    [ ! -f "$STATE_DIR/closed" ]
    [ -f "$STATE_DIR/deploy-down-test-project" ]
}

# The close loop reads the body check_deploy_http really files.
@test "open_escalations reads the Deploy down issue check_deploy_http files" {
    curl() { printf "000"; return 6; }
    load_check_deploy_http
    ISSUE_SENTINEL="$STATE_DIR/issue-created"
    stub_gh_for_alert_closes
    touch "$STATE_DIR/deploy-suspect-test-project"
    run check_deploy_http "test-project"
    title=$(sed -nE 's/.*--title (Deploy down: .* returning HTTP [0-9]+) --label.*/\1/p' "$ISSUE_SENTINEL")
    [ -n "$title" ]
    ISSUE_LIST_FIXTURE=$(jq -n --arg t "$title" --rawfile b "$STATE_DIR/issue-body" \
        '[{number: 43, title: $t, body: $b, labels: [{name: "bug"}]}]')

    run open_escalations "alexsiri7/test-project"

    [ "$output" = "$(printf '43\tdeploy-down\t')" ]
}

@test "check_deploy_http returns early for unconfigured project" {
    curl() { printf "200"; return 0; }
    export -f curl

    load_check_deploy_http

    run check_deploy_http "no-such-project"

    # No marker created, exit 0.
    [ "$status" -eq 0 ]
    [ ! -f "$STATE_DIR/deploy-down-no-such-project" ]
}

# ── URL map regression tests ─────────────────────────────────────────────────
# Reli's backend (v4) serves nothing at "/" (404); health lives at /healthz.
# Probing the root would file a false "Deploy down" issue every tick.

@test "DEPLOY_URLS probes reli at /healthz, not the site root" {
    # shellcheck disable=SC1090
    source <(awk '/^declare -A DEPLOY_URLS=\(/{p=1} p{print} p && /^\)$/{p=0}' "$SCRIPT_FILE")
    [ "${DEPLOY_URLS[reli]}" = "https://reli.interstellarai.net/healthz" ]
}

@test "DEPLOY_URLS probes kith at /readyz, so a lost database counts as down" {
    # shellcheck disable=SC1090
    source <(awk '/^declare -A DEPLOY_URLS=\(/{p=1} p{print} p && /^\)$/{p=0}' "$SCRIPT_FILE")
    [ "${DEPLOY_URLS[kith]}" = "https://kith.interstellarai.net/readyz" ]
}

@test "STAGING_DEPLOY_URLS probes reli staging at /healthz, not the site root" {
    # shellcheck disable=SC1090
    source <(awk '/^declare -A STAGING_DEPLOY_URLS=\(/{p=1} p{print} p && /^\)$/{p=0}' "$SCRIPT_FILE")
    [ "${STAGING_DEPLOY_URLS[reli]}" = "https://reli-staging.up.railway.app/healthz" ]
}

# FilmDuel's staging service lives at Railway's generated domain; the
# project-named one 404s and kept the staging alarm permanently raised (#221).
@test "STAGING_DEPLOY_URLS probes filmduel staging at its Railway service domain" {
    # shellcheck disable=SC1090
    source <(awk '/^declare -A STAGING_DEPLOY_URLS=\(/{p=1} p{print} p && /^\)$/{p=0}' "$SCRIPT_FILE")
    [ "${STAGING_DEPLOY_URLS[filmduel]}" = "https://web-staging-68e8.up.railway.app" ]
}

@test "check_staging_deploy_http treats a 404 on the configured URL as staging-down" {
    curl() { printf "404"; return 0; }
    export -f curl
    notify() { echo "notify: $1" >> "$STATE_DIR/notified"; }
    declare -gA STAGING_DEPLOY_URLS=(["test-project"]="https://staging.example.com/")
    mkdir -p "$STATE_DIR/staging-health"
    load_fn check_staging_deploy_http

    check_staging_deploy_http "test-project"

    [ -f "$STATE_DIR/staging-health/deploy-down-test-project" ]
    grep -qx "notify: Staging down: test-project" "$STATE_DIR/notified"
}

@test "check_staging_deploy_http tolerates a slow first answer without alerting" {
    curl() {
        if [[ "$*" =~ --max-time[[:space:]]+([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -ge 30 ]; then
            printf "200"
        else
            printf "000"
        fi
        return 0
    }
    export -f curl
    notify() { echo "notify: $1" >> "$STATE_DIR/notified"; }
    declare -gA STAGING_DEPLOY_URLS=(["test-project"]="https://staging.example.com/")
    mkdir -p "$STATE_DIR/staging-health"
    load_fn check_staging_deploy_http

    check_staging_deploy_http "test-project"

    [ ! -f "$STATE_DIR/staging-health/deploy-down-test-project" ]
    [ ! -e "$STATE_DIR/notified" ]
}

@test "check_staging_deploy_http alerts when the staging site stays down" {
    curl() { printf "000"; return 0; }
    export -f curl
    notify() { echo "notify: $1" >> "$STATE_DIR/notified"; }
    declare -gA STAGING_DEPLOY_URLS=(["test-project"]="https://staging.example.com/")
    mkdir -p "$STATE_DIR/staging-health"
    load_fn check_staging_deploy_http

    check_staging_deploy_http "test-project"

    [ -f "$STATE_DIR/staging-health/deploy-down-test-project" ]
    grep -qx "notify: Staging down: test-project" "$STATE_DIR/notified"
}


# ── find_tracked_issue: the #75 dedup predicate ──────────────────────────────
# Relabelling an auto-filed "Main CI" issue `human-needed` used to slip past the
# old two-label guard, refiling a fresh issue every tick (reli #1472–#1474).

stub_gh_issues() {
    gh() { printf '%s\n' "$@" > "$STATE_DIR/issue-list-argv"; echo "$ISSUE_LIST_FIXTURE"; }
}

@test "find_tracked_issue: a human-needed issue is tracked and active (the #75 refile)" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[{"number":11,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"human-needed"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ "$output" = "11 active" ]
}

@test "find_tracked_issue: archon:skipped is tracked but stalled" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[{"number":14,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"archon:skipped"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ "$output" = "14 stalled" ]
}

@test "find_tracked_issue: archon:failed is tracked but stalled" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[{"number":10,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:failed"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ "$output" = "10 stalled" ]
}

@test "find_tracked_issue: in-progress plus human-needed is active, not stalled" {
    load_tracked_labels
    load_fn find_tracked_issue
    # The operator's own 2026-09-11 workaround shape (reli #1474) — no nag.
    ISSUE_LIST_FIXTURE='[{"number":13,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"archon:in-progress"},{"name":"human-needed"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ "$output" = "13 active" ]
}

@test "find_tracked_issue: an untracked bug-only issue does not suppress detection" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[{"number":15,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ -z "$output" ]
}

@test "find_tracked_issue: no open issues yields nothing" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ -z "$output" ]
}

# #126: the predicate below reads title and body, and a stub answers whatever
# fields are asked for — so pin that gh is asked for them.
@test "find_tracked_issue: asks gh for the title and body it matches on" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[]'
    stub_gh_issues

    find_tracked_issue "alexsiri7/test-project" "Main CI red"

    grep -qxF "Main CI red in:title" "$STATE_DIR/issue-list-argv"
    grep -qxF "number,title,body,labels" "$STATE_DIR/issue-list-argv"
}

@test "find_tracked_issue: an archon issue this script did not file is not tracked" {
    load_tracked_labels
    load_fn find_tracked_issue
    ISSUE_LIST_FIXTURE='[{"number":16,"title":"Main CI red: flaky login test","body":"Seen twice this week.","labels":[{"name":"archon:in-progress"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ -z "$output" ]
}

@test "find_tracked_issue: an auto-filed issue under another title is not tracked" {
    load_tracked_labels
    load_fn find_tracked_issue
    # file_stuck_issue's escalation also says "main CI red" and is auto-filed.
    ISSUE_LIST_FIXTURE='[{"number":17,"title":"factory stuck: test-project main CI red after 3 attempts (SHA aaa)","body":"Auto-filed by `pipeline-health-cron.sh` after `sha_attempt_decide` exhausted the remediation budget.","labels":[{"name":"manual-review"}]}]'
    stub_gh_issues

    run find_tracked_issue "alexsiri7/test-project" "Main CI red"

    [ -z "$output" ]
}

# ── check_main_ci run selection ──────────────────────────────────────────────

@test "check_main_ci ignores non-push workflows and clears markers when push CI is green" {
    setup_main_ci_env
    # The #75 regression: push CI is green, but a scheduled workflow is red. Drop
    # the --event push filter and the stub hands back that red schedule run and
    # an issue gets filed.
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"success","headSha":"aaa","workflowName":"CI"},
                   {"databaseId":2,"conclusion":"success","headSha":"aaa","workflowName":"Release"}]'
    stub_gh_for_main_ci
    touch "$STATE_DIR/main-ci/test-project" "$STATE_DIR/main-ci-cooldown-test-project"

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/main-ci/test-project" ]
    [ ! -f "$STATE_DIR/main-ci-cooldown-test-project" ]
}

# #107: a run that ends with no PR must not leave the issue archon:in-progress.
@test "check_main_ci launches archon-ship through the settle wrapper" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    assert_settled_launch health-ci-fix-aaa
    assert_settle_parks_filed_body
}

@test "check_main_ci starts no run, and says so, when its launch cannot be recorded" {
    setup_main_ci_env
    : > "$STATE_DIR/not-a-dir"
    TRUST_LAUNCH_DIR="$STATE_DIR/not-a-dir"
    log() { echo "$*" >> "$STATE_DIR/log"; }
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    [ ! -e "$STATE_DIR/nohup-argv" ]
    run grep -c 'archon fired' "$STATE_DIR/log"
    [ "$output" = 0 ]
}

@test "check_main_ci sees a red CI masked by a later green Release at the same SHA" {
    setup_main_ci_env
    # Newest-run-wins (the old --limit 1) would read "success" here.
    RUNS_FIXTURE='[{"databaseId":2,"conclusion":"success","headSha":"aaa","workflowName":"Release"},
                   {"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ -f "$ISSUE_SENTINEL" ]
}

@test "check_main_ci treats an in-flight run as neither red nor a recovery" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    touch "$STATE_DIR/main-ci/test-project"

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/main-ci/test-project" ]
}

@test "check_main_ci judges runs at main HEAD, not the run the listing puts first" {
    setup_main_ci_env
    # cosmic-match#246: the runs endpoint led with a months-old failure. HEAD
    # is green, so this is a recovery, not a red.
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"old","workflowName":"Integration"},
                   {"databaseId":2,"conclusion":"success","headSha":"aaa","workflowName":"Integration"},
                   {"databaseId":3,"conclusion":"success","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    touch "$STATE_DIR/main-ci/test-project"

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/main-ci/test-project" ]
}

@test "check_main_ci does nothing when main HEAD has no listed push run" {
    setup_main_ci_env
    # A HEAD with no run is Check 1b's case: neither red nor a recovery here.
    HEAD_SHA_FIXTURE="ccc"
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    touch "$STATE_DIR/main-ci/test-project"

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/main-ci/test-project" ]
}

@test "check_main_ci skips the tick when commits/main answers nothing" {
    setup_main_ci_env
    HEAD_SHA_FIXTURE=""
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    touch "$STATE_DIR/main-ci/test-project"

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/main-ci/test-project" ]
}

# ── #148: closing escalations once their condition clears ───────────────────

# One of each escalation this script files, plus a manual-review issue a human
# filed by hand, which must never be touched.
ESCALATIONS_FIXTURE='[
  {"number":20,"title":"Main CI red: build","body":"## Main CI red\n\n**SHA**: `old`\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:in-progress"}]},
  {"number":21,"title":"factory stuck: test-project main CI red after 3 attempts (SHA old)","body":"**Kind**: main-ci\n**Evidence**: https://github.com/alexsiri7/test-project/actions/runs/5\n\nAuto-filed by `pipeline-health-cron.sh` after it gave up.","labels":[{"name":"manual-review"}]},
  {"number":22,"title":"factory stuck: test-project PR #7 CI red after 3 attempts (SHA p7)","body":"**Kind**: pr-ci\n**Evidence**: https://github.com/alexsiri7/test-project/pull/7\n\nAuto-filed by `pipeline-health-cron.sh` after it gave up.","labels":[{"name":"manual-review"}]},
  {"number":23,"title":"factory stuck: test-project PR #8 stuck (DIRTY) after 3 attempts (SHA p8)","body":"**Kind**: stuck-pr\n**Evidence**: https://github.com/alexsiri7/test-project/pull/8\n\nAuto-filed by `pipeline-health-cron.sh` after it gave up.","labels":[{"name":"manual-review"}]},
  {"number":24,"title":"factory stuck: test-project PR #9 CI red after 3 attempts (SHA p9)","body":"**Kind**: pr-ci\n**Evidence**: https://github.com/alexsiri7/test-project/pull/9\n\nAuto-filed by `pipeline-health-cron.sh` after it gave up.","labels":[{"name":"manual-review"}]},
  {"number":25,"title":"PR #7 needs a look","body":"**Kind**: pr-ci\n**Evidence**: https://github.com/alexsiri7/test-project/pull/7","labels":[{"name":"manual-review"}]}
]'

@test "open_escalations reads kind and PR off only the issues this script filed" {
    load_fn open_escalations
    ISSUE_LIST_FIXTURE="$ESCALATIONS_FIXTURE"
    stub_gh_issues

    run open_escalations "alexsiri7/test-project"

    [ "$output" = "$(printf '20\tmain-ci\t\n21\tmain-ci\t\n22\tpr-ci\t7\n23\tstuck-pr\t8\n24\tpr-ci\t9')" ]
}

@test "open_escalations reads kinds prod-deploy and deploy-down, and not a hand-filed Deploy down" {
    load_fn open_escalations
    ISSUE_LIST_FIXTURE="$DEPLOY_DOWN_FIXTURE"
    stub_gh_issues

    run open_escalations "alexsiri7/test-project"

    [ "$output" = "$(printf '40\tdeploy-down\t\n42\tprod-deploy\t')" ]
}

@test "open_escalations reads kind system-maintenance, which no PR or main-CI close loop acts on" {
    load_fn open_escalations
    ISSUE_LIST_FIXTURE='[{"number":30,"title":"host maintenance failing on box","body":"**Kind**: system-maintenance\n**Problem**: apt failed\n\nAuto-filed by `pipeline-health-cron.sh` (`check_system_maintenance`).","labels":[{"name":"manual-review"}]}]'
    stub_gh_issues

    run open_escalations "alexsiri7/interstellarai.net"

    [ "$output" = "$(printf '30\tsystem-maintenance\t')" ]
}

@test "close_resolved_pr_escalations closes escalations whose PR merged or closed, and no others" {
    load_fn open_escalations
    load_fn close_escalation
    load_fn close_resolved_pr_escalations
    source "${SCRIPT_FILE%/*}/lib/merged-reviews.sh"
    gh() {
        case "$1 $2" in
            "issue list") echo "$ESCALATIONS_FIXTURE" ;;
            "pr view") case "$3" in 7) echo MERGED ;; 8) echo CLOSED ;; 9) echo OPEN ;; esac ;;
            "issue close") printf '%s %s\n' "$3" "$7" >> "$STATE_DIR/closed" ;;
        esac
    }

    close_resolved_pr_escalations "test-project"

    [ "$(grep -oE '^[0-9]+ Resolved' "$STATE_DIR/closed" | cut -d' ' -f1 | tr '\n' ' ')" = "22 23 " ]
    grep -q "^22 Resolved: PR #7 has been merged\." "$STATE_DIR/closed"
    grep -q "^23 Resolved: PR #8 has been closed without merging\." "$STATE_DIR/closed"
    grep -qx -- '<!-- lachesis:automated -->' "$STATE_DIR/closed"
}

@test "close_resolved_pr_escalations leaves the escalation open when the PR lookup fails" {
    load_fn open_escalations
    load_fn close_escalation
    load_fn close_resolved_pr_escalations
    source "${SCRIPT_FILE%/*}/lib/merged-reviews.sh"
    gh() {
        case "$1 $2" in
            "issue list") echo "$ESCALATIONS_FIXTURE" ;;
            "pr view") return 1 ;;
            "issue close") echo "$3" >> "$STATE_DIR/closed" ;;
        esac
    }
    log() { printf '%s\n' "$*" >> "$STATE_DIR/log"; }

    close_resolved_pr_escalations "test-project"

    [ ! -f "$STATE_DIR/closed" ]
    grep -q "gh pr view #7 failed — escalation #22 left open" "$STATE_DIR/log"
}

@test "open_escalations logs a failed issue listing to stderr, lists nothing and fails" {
    load_fn open_escalations
    gh() { return 1; }
    log() { echo "LOG: $*"; }

    ! open_escalations "alexsiri7/test-project" > "$STATE_DIR/out" 2> "$STATE_DIR/err"

    [ ! -s "$STATE_DIR/out" ]
    grep -q "alexsiri7/test-project: gh issue list failed" "$STATE_DIR/err"
}

@test "check_main_ci closes the main-CI escalations once main is green, not the PR ones" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"success","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE="$ESCALATIONS_FIXTURE"
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ "$(tr '\n' ' ' < "$STATE_DIR/closed")" = "20 21 " ]
}

# A drift issue (lib/build-drift.sh) is about a workflow that may not run at HEAD
# at all, so a green HEAD says nothing about it: only the drift check closes it.
@test "check_main_ci leaves an open build-drift issue alone when main is green" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"success","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":30,"title":"Main CI drift: OpenSpec","body":"## Main CI drift: OpenSpec\n\nAuto-filed by `pipeline-health-cron.sh` (build drift check).","labels":[{"name":"bug"},{"name":"archon:in-progress"}]}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ ! -f "$STATE_DIR/closed" ]
}

@test "check_main_ci does not let an open build-drift issue suppress a real Main CI red" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":30,"title":"Main CI drift: OpenSpec","body":"Auto-filed by `pipeline-health-cron.sh` (build drift check).","labels":[{"name":"archon:in-progress"}]}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    ! grep -q "build drift" "$STATE_DIR/issue-body"
}

@test "check_main_ci says build drift when the red run is a drift re-run at HEAD" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    mkdir -p "$STATE_DIR/build-drift"
    touch "$STATE_DIR/build-drift/rerun-1"

    check_main_ci "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q '^\*\*Cause\*\*: build drift, not a commit' "$STATE_DIR/issue-body"
    grep -qF 'Auto-filed by `pipeline-health-cron.sh`' "$STATE_DIR/issue-body"
}

@test "check_main_ci closes nothing while main is red or in flight" {
    setup_main_ci_env
    ISSUE_LIST_FIXTURE="$ESCALATIONS_FIXTURE"
    stub_gh_for_main_ci
    for runs in '[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]' \
                '[{"databaseId":1,"conclusion":"","headSha":"aaa","workflowName":"CI"}]'; do
        RUNS_FIXTURE="$runs"
        check_main_ci "test-project"
    done

    [ ! -f "$STATE_DIR/closed" ]
}

# ── check_main_ci 2h cooldown ────────────────────────────────────────────────

@test "check_main_ci holds off inside the 2h cooldown and files once it lapses" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci

    date +%s > "$STATE_DIR/main-ci-cooldown-test-project"
    check_main_ci "test-project"
    [ ! -f "$ISSUE_SENTINEL" ]

    echo $(( $(date +%s) - 7300 )) > "$STATE_DIR/main-ci-cooldown-test-project"
    check_main_ci "test-project"
    [ -f "$ISSUE_SENTINEL" ]
}

@test "check_main_ci cooldown suppression never consumes the attempt budget" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci

    # More suppressed ticks than MAX_ATTEMPTS: if the cooldown spent an attempt
    # each time, the budget would be exhausted before it lapses and this SHA
    # would go permanently silent.
    date +%s > "$STATE_DIR/main-ci-cooldown-test-project"
    for _ in 1 2 3 4 5; do
        check_main_ci "test-project"
    done
    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/main-ci/test-project" ]

    echo $(( $(date +%s) - 7300 )) > "$STATE_DIR/main-ci-cooldown-test-project"
    check_main_ci "test-project"
    [ -f "$ISSUE_SENTINEL" ]
}

# ── check_main_ci dedup against a tracked issue ──────────────────────────────

@test "check_main_ci suppresses and alerts once when the open issue is stalled" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":10,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:failed"}]}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$NOTIFY_SENTINEL" ]
    [ -f "$STATE_DIR/escalated-main/test-project-stalled-10" ]

    rm -f "$NOTIFY_SENTINEL"
    check_main_ci "test-project"
    [ ! -f "$NOTIFY_SENTINEL" ]
}

@test "check_main_ci keeps the stalled alert armed when the ntfy fails to send" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":10,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:failed"}]}]'
    stub_gh_for_main_ci

    NOTIFY_FAILS=1
    check_main_ci "test-project"
    [ ! -f "$STATE_DIR/escalated-main/test-project-stalled-10" ]

    NOTIFY_FAILS=0
    rm -f "$NOTIFY_SENTINEL"
    check_main_ci "test-project"
    [ -f "$NOTIFY_SENTINEL" ]
    [ -f "$STATE_DIR/escalated-main/test-project-stalled-10" ]
}

@test "check_main_ci reads the issue it filed as tracked on the next tick" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    stub_gh_for_main_ci
    check_main_ci "test-project"
    [ -f "$ISSUE_SENTINEL" ]

    ISSUE_LIST_FIXTURE=$(jq -nc --rawfile body "$STATE_DIR/issue-body" \
        '[{number:42, title:"Main CI red: build", body:$body, labels:[{name:"archon:in-progress"}]}]')
    rm -f "$ISSUE_SENTINEL" "$STATE_DIR/main-ci-cooldown-test-project"
    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
}

@test "check_main_ci suppresses silently when archon is working the open issue" {
    setup_main_ci_env
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":12,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"archon:in-progress"}]}]'
    stub_gh_for_main_ci

    check_main_ci "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$NOTIFY_SENTINEL" ]
}

moved_test_project() {
    rm -rf "$BASE_DIR/test-project"
    git init -q "$BASE_DIR/test-project"
    git -C "$BASE_DIR/test-project" remote add origin https://github.com/Alex-Siri-ltd/test-project.git
}

@test "check_main_ci dedups and escalates a moved repo at the owner its clone names" {
    setup_main_ci_env
    moved_test_project
    RUNS_FIXTURE='[{"databaseId":1,"conclusion":"failure","headSha":"aaa","workflowName":"CI"}]'
    ISSUE_LIST_FIXTURE='[{"number":12,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"archon:in-progress"}]}]'
    gh() {
        printf '%s\n' "$*" >> "$STATE_DIR/gh-argv"
        case "$1 $2" in
            "run list") echo "$RUNS_FIXTURE" ;;
            "api repos/alexsiri7/test-project/commits/main") echo "$HEAD_SHA_FIXTURE" ;;
            "issue list")
                [[ " $* " == *" --repo Alex-Siri-ltd/test-project "* ]] && echo "$ISSUE_LIST_FIXTURE" || echo '[]' ;;
            "issue create") touch "$ISSUE_SENTINEL"; echo "https://github.com/alexsiri7/test-project/issues/42" ;;
        esac
    }

    check_main_ci "test-project"
    [ ! -f "$ISSUE_SENTINEL" ]
    grep -q -- 'issue list --repo Alex-Siri-ltd/test-project --state open --search Main CI red in:title' "$STATE_DIR/gh-argv"

    # At MAX_ATTEMPTS with no tracked issue, file_stuck_issue gets the current owner.
    ISSUE_LIST_FIXTURE='[]'
    printf 'aaa:%s\n' "$MAX_ATTEMPTS" > "$STATE_DIR/main-ci/test-project"
    file_stuck_issue() { printf '%s\n' "$*" > "$STATE_DIR/stuck-args"; }

    check_main_ci "test-project"
    grep -q '^Alex-Siri-ltd/test-project main-ci aaa ' "$STATE_DIR/stuck-args"
}

@test "check_prod_deploy sees an already queued issue on a moved repo at the owner its clone names" {
    setup_prod_deploy_env
    moved_test_project
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":"failure","createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
    gh() {
        printf '%s\n' "$*" >> "$STATE_DIR/gh-argv"
        case "$1 $2" in
            "run list") [[ "$*" == *"--commit"* ]] && echo "$HEAD_RUNS_FIXTURE" || echo "$RUNS_FIXTURE" ;;
            "api repos/alexsiri7/test-project/commits/main") echo "$HEAD_FIXTURE" ;;
            "api repos/alexsiri7/test-project/deployments"*) echo '[]' ;;
            "issue list")
                if [[ " $* " == *" --search Prod deploy in:title "* ]]; then
                    [[ " $* " == *" --repo Alex-Siri-ltd/test-project "* ]] && echo "77" || echo ""
                else
                    echo '[]'
                fi ;;
            "issue create") touch "$ISSUE_SENTINEL"; echo "https://github.com/alexsiri7/test-project/issues/42" ;;
        esac
    }

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/prod-deploy-failed-test-project-aaa" ]
    grep -q -- 'issue list --repo Alex-Siri-ltd/test-project --state open --search Prod deploy in:title' "$STATE_DIR/gh-argv"
}

@test "sweep_stale_labels lists closed in-progress issues on a moved repo at the owner its clone names" {
    moved_test_project
    load_fn sweep_stale_labels
    gh() {
        printf '%s\n' "$*" >> "$STATE_DIR/gh-argv"
        case "$1 $2" in
            "issue list")
                [[ " $* " == *" --repo Alex-Siri-ltd/test-project "* ]] && printf '11\n12\n' || true ;;
            "issue edit") return 0 ;;
        esac
    }

    sweep_stale_labels "test-project"

    grep -q -- 'issue list --repo Alex-Siri-ltd/test-project --state closed --label archon:in-progress' "$STATE_DIR/gh-argv"
    grep -q -- 'issue edit 11 --repo alexsiri7/test-project --remove-label archon:in-progress --add-label archon:done' "$STATE_DIR/gh-argv"
    grep -q -- 'issue edit 12 --repo alexsiri7/test-project --remove-label archon:in-progress --add-label archon:done' "$STATE_DIR/gh-argv"
}

# ── check_stuck_prs: the listing gh accepts, and the trust gate ──────────────
# #126: the listing once handed gh `--jq --arg cutoff …`, which gh rejects as
# unknown arguments, so the check never saw a PR.

stub_gh_for_stuck_prs() {
    gh() {
        case "$1 $2" in
            "pr list") printf '%s\n' "$@" > "$STATE_DIR/pr-list-argv"; echo "$PR_LIST_FIXTURE" ;;
            "pr view") echo "{\"number\":$3,\"author\":{\"login\":\"${PR_AUTHOR:-alexsiri7}\"},\"isCrossRepository\":false}" ;;
            "api --paginate") echo "${COMMENT_LOGINS:-}" ;;
            *) echo "" ;;
        esac
    }
}

setup_stuck_prs_env() {
    BASE_DIR="$STATE_DIR/repos"
    mkdir -p "$BASE_DIR/test-project/.git" "$STATE_DIR/escalated"
    MAX_ATTEMPTS=3
    notify() { :; }
    file_stuck_issue() { :; }
    archon() { :; }
    nohup() { printf '%s\n' "$@" >> "$STATE_DIR/nohup-argv"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    load_fn sha_attempt_decide
    # shellcheck source=../lib/archon-active-runs.sh
    source "${SCRIPT_FILE%/*}/lib/archon-active-runs.sh"
    health_launch_gate() { :; }  # launches allowed; the gate has its own tests
    load_fn check_stuck_prs
    load_trust
    local old="2026-01-01T00:00:00Z" new
    new=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    PR_LIST_FIXTURE='[
      {"number":1,"title":"stuck","headRefName":"archon/a","headRefOid":"s1","isDraft":false,"updatedAt":"'"$old"'","mergeStateStatus":"DIRTY"},
      {"number":2,"title":"fresh","headRefName":"archon/b","headRefOid":"s2","isDraft":false,"updatedAt":"'"$new"'","mergeStateStatus":"DIRTY"},
      {"number":3,"title":"draft","headRefName":"archon/c","headRefOid":"s3","isDraft":true,"updatedAt":"'"$old"'","mergeStateStatus":"DIRTY"},
      {"number":4,"title":"clean","headRefName":"archon/d","headRefOid":"s4","isDraft":false,"updatedAt":"'"$old"'","mergeStateStatus":"CLEAN"},
      {"number":5,"title":"blocked","headRefName":"archon/e","headRefOid":"s5","isDraft":false,"updatedAt":"'"$old"'","mergeStateStatus":"BLOCKED"},
      {"number":6,"title":"human","headRefName":"feature/f","headRefOid":"s6","isDraft":false,"updatedAt":"'"$old"'","mergeStateStatus":"DIRTY"}]'
}

@test "check_stuck_prs lists PRs with arguments gh accepts" {
    setup_stuck_prs_env
    stub_gh_for_stuck_prs

    check_stuck_prs "test-project"

    diff - "$STATE_DIR/pr-list-argv" <<'ARGV'
pr
list
--repo
alexsiri7/test-project
--state
open
--json
number,title,headRefName,headRefOid,isDraft,updatedAt,mergeStateStatus
ARGV
}

@test "check_stuck_prs fires archon-pr-maintenance on only the stuck archon PR" {
    setup_stuck_prs_env
    stub_gh_for_stuck_prs

    check_stuck_prs "test-project"

    [ "$(cat "$STATE_DIR/stuck-pr/test-project-pr1")" = "s1:1" ]
    [ "$(ls "$STATE_DIR/stuck-pr")" = "test-project-pr1" ]
    grep -qxF "archon-pr-maintenance" "$STATE_DIR/nohup-argv"
    grep -qxF "PR #1" "$STATE_DIR/nohup-argv"
}

@test "check_stuck_prs does not fire on a stuck PR by an untrusted author" {
    setup_stuck_prs_env
    PR_AUTHOR=stranger
    stub_gh_for_stuck_prs

    check_stuck_prs "test-project"

    [ ! -e "$STATE_DIR/stuck-pr/test-project-pr1" ]
    [ ! -e "$STATE_DIR/nohup-argv" ]
}

@test "check_stuck_prs does not fire on a stuck PR with an untrusted comment" {
    setup_stuck_prs_env
    COMMENT_LOGINS=stranger
    stub_gh_for_stuck_prs

    check_stuck_prs "test-project"

    [ ! -e "$STATE_DIR/stuck-pr/test-project-pr1" ]
    [ ! -e "$STATE_DIR/nohup-argv" ]
}

@test "check_stuck_prs logs a failed PR listing instead of reading it as nothing stuck" {
    setup_stuck_prs_env
    stub_gh_for_stuck_prs
    log() { printf '%s\n' "$*" >> "$STATE_DIR/log"; }
    gh() { return 1; }

    check_stuck_prs "test-project"

    grep -qxF "test-project: stuck-PR listing failed — skipping" "$STATE_DIR/log"
    [ ! -e "$STATE_DIR/stuck-pr" ]
}

@test "check_stuck_prs logs a PR listing jq cannot read" {
    setup_stuck_prs_env
    PR_LIST_FIXTURE='<html>502 Bad Gateway</html>'
    stub_gh_for_stuck_prs
    log() { printf '%s\n' "$*" >> "$STATE_DIR/log"; }

    check_stuck_prs "test-project"

    grep -qxF "test-project: stuck-PR listing failed — skipping" "$STATE_DIR/log"
    [ ! -e "$STATE_DIR/stuck-pr" ]
}

# ── check_scheduled_workflows: operator ntfy only, never archon ──────────────

setup_scheduled_env() {
    mkdir -p "$STATE_DIR/scheduled-health"
    NOTIFY_SENTINEL="$STATE_DIR/notified"
    ISSUE_SENTINEL="$STATE_DIR/issue-created"
    notify() { touch "$NOTIFY_SENTINEL"; }
    notify_checked() { touch "$NOTIFY_SENTINEL"; return "${NOTIFY_FAILS:-0}"; }
    gh() {
        case "$1 $2" in
            "issue create") touch "$ISSUE_SENTINEL" ;;
            *) echo "$RUNS_FIXTURE" ;;
        esac
    }
    load_fn check_scheduled_workflows
}

@test "check_scheduled_workflows notifies on a red scheduled run and files no issue" {
    setup_scheduled_env
    RUNS_FIXTURE='[{"conclusion":"failure","status":"completed","workflowName":"Uptime Monitor","url":"https://x/1"}]'

    check_scheduled_workflows "test-project"

    [ -f "$NOTIFY_SENTINEL" ]
    [ -f "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor" ]
    [ ! -f "$ISSUE_SENTINEL" ]
}

@test "check_scheduled_workflows alerts once per failure episode" {
    setup_scheduled_env
    RUNS_FIXTURE='[{"conclusion":"failure","status":"completed","workflowName":"Uptime Monitor","url":"https://x/1"}]'
    touch "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor"

    check_scheduled_workflows "test-project"

    [ ! -f "$NOTIFY_SENTINEL" ]
}

@test "check_scheduled_workflows clears the marker when the workflow recovers" {
    setup_scheduled_env
    RUNS_FIXTURE='[{"conclusion":"success","status":"completed","workflowName":"Uptime Monitor","url":"https://x/2"}]'
    touch "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor"

    check_scheduled_workflows "test-project"

    [ ! -f "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor" ]
    [ ! -f "$NOTIFY_SENTINEL" ]
}

@test "check_scheduled_workflows judges each workflow by its newest run only" {
    setup_scheduled_env
    # Uptime Monitor's newest run is green; only Disk Monitor is still red.
    RUNS_FIXTURE='[{"conclusion":"success","status":"completed","workflowName":"Uptime Monitor","url":"https://x/3"},
                   {"conclusion":"failure","status":"completed","workflowName":"Disk Monitor","url":"https://x/2"},
                   {"conclusion":"failure","status":"completed","workflowName":"Uptime Monitor","url":"https://x/1"}]'

    check_scheduled_workflows "test-project"

    [ -f "$STATE_DIR/scheduled-health/test-project-Disk-Monitor" ]
    [ ! -f "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor" ]
}

@test "check_scheduled_workflows keeps the episode armed when the ntfy fails to send" {
    setup_scheduled_env
    RUNS_FIXTURE='[{"conclusion":"failure","status":"completed","workflowName":"Uptime Monitor","url":"https://x/1"}]'

    NOTIFY_FAILS=1
    check_scheduled_workflows "test-project"
    [ ! -f "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor" ]

    NOTIFY_FAILS=0
    rm -f "$NOTIFY_SENTINEL"
    check_scheduled_workflows "test-project"
    [ -f "$NOTIFY_SENTINEL" ]
    [ -f "$STATE_DIR/scheduled-health/test-project-Uptime-Monitor" ]
}

# ── check_prod_deploy: judge the deploy at HEAD ─────────────────────────────

# gh stub for check_prod_deploy. The function filters listings with a local
# jq, so run and deployment fixtures are raw gh/API JSON and the real filters
# are under test. commits/main and the deployment status keep an inline --jq,
# so those fixtures are the post-jq answer. `run view <id>` answers with
# $RUN_VIEW_<id> and fails when that is unset.
stub_gh_for_prod_deploy() {
    gh() {
        case "$1 $2" in
            "run view") local v="RUN_VIEW_$3"; [ -n "${!v:-}" ] || return 1; echo "${!v}" ;;
            "run list")
                case "$*" in
                    *"--commit"*) echo "$HEAD_RUNS_FIXTURE" ;;
                    *) echo "$RUNS_FIXTURE" ;;
                esac ;;
            "api repos/alexsiri7/test-project/commits/main") echo "$HEAD_FIXTURE" ;;
            "api repos/alexsiri7/test-project/deployments?sha="*) echo "$HEAD_DEPLOYMENTS_FIXTURE" ;;
            "api repos/alexsiri7/test-project/deployments?per_page=10") echo "$DEPLOYMENTS_FIXTURE" ;;
            "api repos/alexsiri7/test-project/deployments/"*) echo "$DEPLOY_STATUS_FIXTURE" ;;
            "api repos/alexsiri7/test-project/actions/workflows/123/runs?"*) echo "${WORKFLOW_RUNS_FIXTURE:-}" ;;
            "issue list") case "$*" in *--jq*) echo "" ;; *) echo "${ISSUE_LIST_FIXTURE:-[]}" ;; esac ;;
            "issue create") echo "$*" > "$ISSUE_SENTINEL"; record_issue_body "$@"; echo "https://github.com/alexsiri7/test-project/issues/42" ;;
            "issue close") printf '%s %s\n' "$3" "$7" >> "$STATE_DIR/closed" ;;
            "issue edit") printf '%s\n' "$*" >> "$STATE_DIR/edited" ;;
            "issue comment") [ -z "${COMMENT_FAILS:-}" ] || return 1; printf '%s\n' "$*" >> "$STATE_DIR/commented" ;;
            *) echo "" ;;
        esac
    }
}

setup_prod_deploy_env() {
    BASE_DIR="$STATE_DIR/repos"
    mkdir -p "$BASE_DIR/test-project/.git"
    ISSUE_SENTINEL="$STATE_DIR/issue-created"
    archon() { :; }
    SCRIPT_DIR="$STATE_DIR/scriptdir"
    # Records the settle wrapper's environment and argv; see assert_settled_launch.
    nohup() { printf '%s\n' "$SETTLE_SCRIPT" "$SETTLE_PROJECT" "$SHIP_BRANCH" "$@" > "$STATE_DIR/nohup-argv"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    # HEAD "aaa" is hours old unless a case is about a fresh push.
    HEAD_FIXTURE='{"sha":"aaa","ts":"2026-01-01T00:00:00Z"}'
    # The listing leads with a stale run, which is what filed reli#1512.
    # Its workflow, 123, is the only one whose run history the stub serves.
    RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","headSha":"old","updatedAt":"2026-08-26T05:16:16Z","url":"https://example.com/runs/1","workflowDatabaseId":123}]'
    HEAD_RUNS_FIXTURE='[]'
    DEPLOYMENTS_FIXTURE='[]'
    HEAD_DEPLOYMENTS_FIXTURE='[]'
    DEPLOY_STATUS_FIXTURE='success'
    load_fire_ship_and_settle
    # shellcheck disable=SC1090
    source <(awk '/^DEPLOY_LAG_FLOOR_SECONDS=/{print}' "$SCRIPT_FILE")
    load_fn deploy_lag_threshold
    load_fn deploy_failure_step
    load_fn open_deploy_failure_issue
    load_fn prod_deploy_failure_comment
    load_fn check_prod_deploy
    load_escalation_closes
    railway_evidence() { return 1; }  # as without a Railway token
}

PROD_DEPLOY_ALERTS_FIXTURE='[
  {"number":50,"title":"Prod deploy failed on main","body":"## Prod deploy failed\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:skipped"}]},
  {"number":51,"title":"Prod deploy lagging main","body":"## Prod deploy lagging main\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"},{"name":"archon:queued"}]},
  {"number":52,"title":"Main CI red: build","body":"## Main CI red\n\nAuto-filed by `pipeline-health-cron.sh`.","labels":[{"name":"bug"}]},
  {"number":53,"title":"Prod deploy is slow","body":"Filed by hand.","labels":[{"name":"bug"}]}
]'

# Successful Production runs on <count> distinct SHAs, each created <latency>
# seconds after its commit: raw API JSON for the workflow runs endpoint.
workflow_runs_fixture() {
    jq -n --argjson lat "$1" --argjson n "$2" --argjson now "$(date +%s)" '
        {workflow_runs: [range($n) | {head_sha: "s\(.)",
            head_commit: {timestamp: ($now - 86400 - . * 3600 | todateiso8601)},
            created_at: ($now - 86400 - . * 3600 + $lat | todateiso8601)}]}'
}

head_aged() { HEAD_FIXTURE='{"sha":"aaa","ts":"'"$(date -u -d "@$(( $(date +%s) - $1 ))" '+%Y-%m-%dT%H:%M:%SZ')"'"}'; }

@test "check_prod_deploy judges the deploy at main HEAD, not the run the listing puts first" {
    setup_prod_deploy_env
    HEAD_RUNS_FIXTURE='[{"name":"CI","conclusion":"success","createdAt":"2026-09-16T01:45:16Z","updatedAt":"2026-09-16T01:46:06Z","url":"https://example.com/runs/2"},
                        {"name":"Staging → Production Pipeline","conclusion":"success","createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
    stub_gh_for_prod_deploy
    touch "$STATE_DIR/prod-deploy-stale-test-project-aaa"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
}

@test "check_prod_deploy files a queued lag issue when nothing has deployed an old HEAD" {
    setup_prod_deploy_env
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q "Prod deploy lagging main" "$ISSUE_SENTINEL"
    grep -q "archon:queued" "$ISSUE_SENTINEL"
    [ -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
    assert_settle_parks_filed_body
}

@test "check_prod_deploy trusts a production deployment at HEAD when no run lists it" {
    setup_prod_deploy_env
    HEAD_DEPLOYMENTS_FIXTURE='[{"id":7,"sha":"aaa","environment":"production","created_at":"2026-09-16T01:49:26Z"}]'
    stub_gh_for_prod_deploy
    touch "$STATE_DIR/prod-deploy-stale-test-project-aaa"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
}

@test "check_prod_deploy files an in-progress failure issue for a red run at HEAD" {
    setup_prod_deploy_env
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":"failure","createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q "Prod deploy failed on main" "$ISSUE_SENTINEL"
    grep -q "archon:in-progress" "$ISSUE_SENTINEL"
    [ -f "$STATE_DIR/prod-deploy-failed-test-project-aaa" ]
    assert_settled_launch health-prod-deploy-aaa
    assert_settle_parks_filed_body
}

@test "check_prod_deploy names the stored Railway evidence in the issue, and only its path" {
    setup_prod_deploy_env
    source "${SCRIPT_FILE%/*}/lib/markdown.sh"
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":"failure","createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
    railway_evidence() { printf '%s\n' "$*" > "$STATE_DIR/evidence-args"; echo "/state/test-project-aaa.md"; }
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ "$(cat "$STATE_DIR/evidence-args")" = "test-project aaa 2026-09-16T01:46:08Z 2026-09-16T01:49:29Z" ]
    grep -q '^\*\*Railway evidence\*\*: `/state/test-project-aaa.md` .*untrusted' "$STATE_DIR/issue-body"
    assert_settled_launch health-prod-deploy-aaa
    assert_settle_parks_filed_body
}

@test "check_prod_deploy without Railway evidence files the issue as it did before" {
    setup_prod_deploy_env
    HEAD_DEPLOYMENTS_FIXTURE='[{"id":7,"sha":"aaa","environment":"production","created_at":"2026-09-16T01:49:26Z"}]'
    DEPLOY_STATUS_FIXTURE=failure
    railway_evidence() { printf '%s|' "$@" > "$STATE_DIR/evidence-args"; return 1; }
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    # A deployments-API signal has no run to match a commitless deployment to.
    [ "$(cat "$STATE_DIR/evidence-args")" = "test-project|aaa|||" ]
    [ "$(sed -n '/^\*\*Deployed at/,$p' "$STATE_DIR/issue-body")" = '**Deployed at**: 2026-09-16T01:49:26Z

Auto-filed by `pipeline-health-cron.sh`. Prod deploy is a pipeline bottleneck — archon has been fired immediately. This issue is tagged `archon:in-progress` so the pickup cron will not double-fire.

### Steps
1. Inspect deploy logs at https://github.com/alexsiri7/test-project/deployments
2. Identify root cause (Railway config? env var? build error? migration?)
3. Fix on a branch, land, confirm next deploy goes green' ]
    assert_settled_launch health-prod-deploy-aaa
}

# ── check_prod_deploy: one open issue per failing deploy step (#325) ───────

# run_view_fixture <job> <step> — raw `gh run view --json name,jobs` of a
# Production run whose <job> failed at <step>, after a green job.
run_view_fixture() {
    jq -nc --arg j "$1" --arg s "$2" '{name: "Staging → Production Pipeline", jobs: [
        {name: "Build", conclusion: "success", steps: [{name: "Checkout", conclusion: "success"}]},
        {name: $j, conclusion: "failure", steps: [{name: "Checkout", conclusion: "success"},
            {name: $s, conclusion: "failure"}, {name: "Deploy", conclusion: "skipped"}]}]}'
}

# The reli#1842 case: HEAD "aaa" fails in run 222, and the open issue this
# script filed for run 111 is parked for the owner, no archon label left.
setup_repeat_deploy_failure() {
    setup_prod_deploy_env
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":"failure","createdAt":"2026-11-16T01:46:08Z","updatedAt":"2026-11-16T01:49:29Z","url":"https://github.com/alexsiri7/test-project/actions/runs/222"}]'
    RUN_VIEW_222=$(run_view_fixture "Deploy to staging" "Validate Railway secrets")
    RUN_VIEW_111=$(run_view_fixture "Deploy to staging" "Validate Railway secrets")
    ISSUE_LIST_FIXTURE=$(jq -nc '[
        {number: 1865, title: "Prod deploy failed on main", body: "## Prod deploy failed\n\n**Deploy run/status**: https://github.com/alexsiri7/test-project/actions/runs/111\n\nAuto-filed by `pipeline-health-cron.sh`."},
        {number: 1842, title: "Prod deploy failed on main", body: "## Prod deploy failed\n\n**SHA**: `old`\n**Deploy run/status**: https://github.com/alexsiri7/test-project/actions/runs/111\n**State**: failure\n\nAuto-filed by `pipeline-health-cron.sh`. Prod deploy is a pipeline bottleneck."},
        {number: 1800, title: "Prod deploy failed on main", body: "Filed by hand. **Deploy run/status**: https://github.com/alexsiri7/test-project/actions/runs/111"}]')
    stub_gh_for_prod_deploy
}

@test "check_prod_deploy comments on the open issue whose deploy failed at the same step, filing and firing nothing" {
    setup_repeat_deploy_failure

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/nohup-argv" ]
    [ "$(grep -c "^issue comment " "$STATE_DIR/commented")" -eq 1 ]
    grep -q '^issue comment 1842 --repo alexsiri7/test-project --body ' "$STATE_DIR/commented"
    grep -qF '**Failed step**: `Staging → Production Pipeline / Deploy to staging / Validate Railway secrets`' "$STATE_DIR/commented"
    grep -qF '**SHA**: `aaa`' "$STATE_DIR/commented"
    grep -qF '**Deploy run/status**: https://github.com/alexsiri7/test-project/actions/runs/222' "$STATE_DIR/commented"
    grep -qF '<!-- lachesis:automated -->' "$STATE_DIR/commented"
    [ -f "$STATE_DIR/prod-deploy-failed-test-project-aaa" ]
    [ ! -f "$STATE_DIR/prod-deploy-cooldown-test-project" ]
}

@test "check_prod_deploy files and fires as before when the open issue failed at another step" {
    setup_repeat_deploy_failure
    RUN_VIEW_111=$(run_view_fixture "Deploy to staging" "Run migrations")

    check_prod_deploy "test-project"

    [ ! -f "$STATE_DIR/commented" ]
    grep -q "Prod deploy failed on main" "$ISSUE_SENTINEL"
    [ -f "$STATE_DIR/prod-deploy-failed-test-project-aaa" ]
    assert_settled_launch health-prod-deploy-aaa
}

@test "check_prod_deploy keeps the SHA unmarked when the comment fails, so the next tick retries" {
    setup_repeat_deploy_failure
    COMMENT_FAILS=1

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-failed-test-project-aaa" ]
}

@test "deploy_failure_step names the failed job when no step failed, and fails on a run with no failed job or a deployments-API signal" {
    setup_prod_deploy_env
    stub_gh_for_prod_deploy
    RUN_VIEW_5='{"name":"Production","jobs":[{"name":"deploy","conclusion":"timed_out","steps":[]}]}'
    RUN_VIEW_6='{"name":"Production","jobs":[{"name":"deploy","conclusion":"success","steps":[]}]}'

    [ "$(deploy_failure_step test-project https://github.com/alexsiri7/test-project/actions/runs/5)" = "Production / deploy" ]
    run deploy_failure_step test-project https://github.com/alexsiri7/test-project/actions/runs/6
    [ "$status" -eq 1 ]
    run deploy_failure_step test-project https://github.com/alexsiri7/test-project/actions/runs/7
    [ "$status" -eq 1 ]
    run deploy_failure_step test-project https://github.com/alexsiri7/test-project/deployments
    [ "$status" -eq 1 ]
}

@test "check_prod_deploy waits on a fresh HEAD that no deploy has reached yet" {
    setup_prod_deploy_env
    HEAD_FIXTURE='{"sha":"aaa","ts":"'"$(date -u -d '-1 minute' '+%Y-%m-%dT%H:%M:%SZ')"'"}'
    stub_gh_for_prod_deploy
    touch "$STATE_DIR/prod-deploy-stale-test-project-zzz"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/prod-deploy-stale-test-project-zzz" ]
}

@test "check_prod_deploy waits while the run at HEAD is in flight" {
    setup_prod_deploy_env
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":null,"createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:46:08Z","url":"https://example.com/runs/3"}]'
    stub_gh_for_prod_deploy
    touch "$STATE_DIR/prod-deploy-stale-test-project-zzz"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ -f "$STATE_DIR/prod-deploy-stale-test-project-zzz" ]
}

# ── check_prod_deploy: close the prod-deploy alerts on a deploy (#276) ──────

@test "check_prod_deploy closes every open prod-deploy alert once HEAD deployed, citing the deploy" {
    setup_prod_deploy_env
    HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":"success","createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
    ISSUE_LIST_FIXTURE="$PROD_DEPLOY_ALERTS_FIXTURE"
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ "$(grep -oE '^[0-9]+ Resolved' "$STATE_DIR/closed" | cut -d' ' -f1 | tr '\n' ' ')" = "50 51 " ]
    grep -qF '50 Resolved: prod deployed `aaa` successfully at 2026-09-16T01:49:29Z (https://example.com/runs/3).' "$STATE_DIR/closed"
    [ "$(grep -c -- "--add-label factory-closed" "$STATE_DIR/edited")" -eq 2 ]
    grep -qx "issue edit 51 --repo alexsiri7/test-project --add-label factory-closed" "$STATE_DIR/edited"
}

@test "check_prod_deploy closes no prod-deploy alert while the deploy is failing, lagging or in flight" {
    setup_prod_deploy_env
    ISSUE_LIST_FIXTURE="$PROD_DEPLOY_ALERTS_FIXTURE"
    stub_gh_for_prod_deploy
    for conclusion in '"failure"' null NONE; do
        if [ "$conclusion" = NONE ]; then
            HEAD_RUNS_FIXTURE='[]'
        else
            HEAD_RUNS_FIXTURE='[{"name":"Staging → Production Pipeline","conclusion":'"$conclusion"',"createdAt":"2026-09-16T01:46:08Z","updatedAt":"2026-09-16T01:49:29Z","url":"https://example.com/runs/3"}]'
        fi
        check_prod_deploy "test-project"
    done

    [ -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/closed" ]
    [ ! -f "$STATE_DIR/edited" ]
}

# #261: word-coach-annie's CI → dispatch → deploy chain runs 13-16 min, so a
# flat 15-min cutoff filed lag issues for deploys that were on their way.
@test "check_prod_deploy does not call a 16-minute undeployed HEAD lagging when the repo's p95 is 15 minutes" {
    setup_prod_deploy_env
    WORKFLOW_RUNS_FIXTURE=$(workflow_runs_fixture 900 20)
    head_aged 960
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
}

@test "check_prod_deploy files lag once HEAD outlives the repo's p95 plus margin" {
    setup_prod_deploy_env
    WORKFLOW_RUNS_FIXTURE=$(workflow_runs_fixture 900 20)
    head_aged 1260
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q ">20 minutes" "$STATE_DIR/issue-body"
    [ -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
}

@test "check_prod_deploy caps the lag threshold at an hour" {
    setup_prod_deploy_env
    WORKFLOW_RUNS_FIXTURE=$(workflow_runs_fixture 7200 20)
    head_aged 3700
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q ">60 minutes" "$STATE_DIR/issue-body"
}

@test "deploy_lag_threshold counts a re-dispatched commit once, at its first run" {
    setup_prod_deploy_env
    # 20 commits deployed 10 minutes after landing, and s0 re-dispatched six
    # times 50 minutes later. As separate samples the re-runs would be the p95.
    WORKFLOW_RUNS_FIXTURE=$(workflow_runs_fixture 600 20 | jq --argjson now "$(date +%s)" '
        .workflow_runs += [range(6) | {head_sha: "s0",
            head_commit: {timestamp: ($now - 86400 | todateiso8601)},
            created_at: ($now - 86400 + 3000 | todateiso8601)}]')
    stub_gh_for_prod_deploy

    [ "$(deploy_lag_threshold test-project 123)" = 900 ]
}

@test "check_prod_deploy keeps the 15-minute floor with too little run history" {
    setup_prod_deploy_env
    WORKFLOW_RUNS_FIXTURE=$(workflow_runs_fixture 1800 4)
    head_aged 960
    stub_gh_for_prod_deploy

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
}

# ── check_prod_deploy: Railway watchPatterns ────────────────────────────────
# punland#47: the API deploys on Railway with watchPatterns ["/backend/**"] and
# the frontend ships via Cloudflare Pages, so a frontend-only main never gets a
# GitHub Deployment. That is not lag; a backend change nobody deployed is.

# Layers the Railway endpoints over stub_gh_for_prod_deploy. The tree, contents
# and compare calls keep an inline --jq, so their fixtures are post-jq answers.
stub_gh_for_railway_watch() {
    stub_gh_for_prod_deploy
    eval "_prod_deploy_gh() $(declare -f gh | tail -n +2)"
    gh() {
        case "$1 $2" in
            "api repos/alexsiri7/test-project/git/trees/main?recursive=1") printf '%s\n' "$RAILWAY_CONFIGS" ;;
            "api repos/alexsiri7/test-project/contents/"*) printf '%s' "$RAILWAY_TOML" | base64 -w0 ;;
            "api repos/alexsiri7/test-project/compare/"*) echo "$COMPARE_FIXTURE" ;;
            *) _prod_deploy_gh "$@" ;;
        esac
    }
}

setup_railway_watch_env() {
    setup_prod_deploy_env
    RUNS_FIXTURE='[]'
    DEPLOYMENTS_FIXTURE='[{"id":9,"sha":"dep","environment":"punland / production","created_at":"2025-12-31T00:00:00Z"}]'
    RAILWAY_CONFIGS='backend/railway.toml'
    RAILWAY_TOML=$'[build]\nwatchPatterns = ["/backend/**"]\n'
    load_fn railway_watch_patterns
    load_fn paths_match_watch_patterns
    load_fn deploy_relevant_change
    load_fn deploy_workflow_paths
}

@test "check_prod_deploy does not call a frontend-only main lag behind a watchPatterns deploy" {
    setup_railway_watch_env
    COMPARE_FIXTURE='{"status":"ahead","n":2,"files":["frontend/src/main.ts","docs/ARCHITECTURE.md"]}'
    stub_gh_for_railway_watch
    touch "$STATE_DIR/prod-deploy-stale-test-project-aaa"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
}

@test "check_prod_deploy still files lag when a watched path changed since the deploy" {
    setup_railway_watch_env
    COMPARE_FIXTURE='{"status":"ahead","n":2,"files":["frontend/src/main.ts","backend/app/main.py"]}'
    stub_gh_for_railway_watch

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q "Prod deploy lagging main" "$ISSUE_SENTINEL"
}

@test "check_prod_deploy still files lag when a Railway config sets no watchPatterns" {
    setup_railway_watch_env
    RAILWAY_TOML=$'[build]\nbuilder = "DOCKERFILE"\n'
    COMPARE_FIXTURE='{"status":"ahead","n":1,"files":["frontend/src/main.ts"]}'
    stub_gh_for_railway_watch

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q "Prod deploy lagging main" "$ISSUE_SENTINEL"
}

@test "check_prod_deploy still files lag when the compare is not a clean fast-forward" {
    setup_railway_watch_env
    COMPARE_FIXTURE='{"status":"diverged","n":1,"files":["frontend/src/main.ts"]}'
    stub_gh_for_railway_watch

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
}

@test "check_prod_deploy reports a failed watchPatterns deploy that main has not moved past" {
    setup_railway_watch_env
    COMPARE_FIXTURE='{"status":"ahead","n":1,"files":["frontend/src/main.ts"]}'
    DEPLOY_STATUS_FIXTURE='failure'
    stub_gh_for_railway_watch

    check_prod_deploy "test-project"

    [ -f "$ISSUE_SENTINEL" ]
    grep -q "Prod deploy failed on main" "$ISSUE_SENTINEL"
    [ -f "$STATE_DIR/prod-deploy-failed-test-project-dep" ]
}

@test "paths_match_watch_patterns follows gitignore-style rules from the repo root" {
    load_fn paths_match_watch_patterns
    echo "backend/app/main.py" | paths_match_watch_patterns "/backend/**"
    ! echo "frontend/src/a.ts" | paths_match_watch_patterns "/backend/**"
    ! echo "docs/backend/x.md" | paths_match_watch_patterns "/backend/**"
    echo "a/b/c.py" | paths_match_watch_patterns "*.py"
    ! echo "backend/README.md" | paths_match_watch_patterns $'/backend/**\n!/backend/**/*.md'
}

# ── check_prod_deploy: the deploying workflow's paths filter (#604) ─────────
# gut-tracker#47: Web releases production through a reusable workflow, and its
# push trigger skips Android and docs commits, so those deploy nothing.

setup_workflow_paths_env() {
    setup_railway_watch_env
    RAILWAY_CONFIGS=''
    DEPLOYMENTS_FIXTURE='[{"id":9,"sha":"dep","environment":"production","created_at":"2025-12-31T00:00:00Z"},
                          {"id":8,"sha":"dep","environment":"staging","created_at":"2025-12-31T00:00:00Z"},
                          {"id":7,"sha":"older","environment":"production","created_at":"2025-12-30T00:00:00Z"}]'
    RUN_PATH_9=.github/workflows/web.yml
    RUN_PATH_7=.github/workflows/web.yml
    WORKFLOW_YML='name: Web
on:
  pull_request:
    paths: &paths
      - "web/**"
      - "*.toml"
      - ".github/workflows/web-release.yml"
  push:
    branches: [main]
    paths: *paths
  workflow_dispatch:
'
    COMPARE_FIXTURE='{"status":"ahead","n":3,"files":["README.md","android/app/src/main/AndroidManifest.xml","android/gradle/libs.versions.toml"]}'
    ISSUE_LIST_FIXTURE="$PROD_DEPLOY_ALERTS_FIXTURE"
}

# Deployment <id> links run <id>, whose workflow is $RUN_PATH_<id>; a deployment
# with none links no run. Every workflow file reads as $WORKFLOW_YML.
stub_gh_for_workflow_paths() {
    stub_gh_for_railway_watch
    eval "_railway_gh() $(declare -f gh | tail -n +2)"
    gh() {
        local id v
        case "$1 $2" in
            "api repos/alexsiri7/test-project/deployments/"*"/statuses")
                id="${2%/statuses}"; id="${id##*/}"; v="RUN_PATH_$id"
                [ -z "${!v:-}" ] || echo "https://github.com/alexsiri7/test-project/actions/runs/$id/job/1" ;;
            "api repos/alexsiri7/test-project/actions/runs/"*) v="RUN_PATH_${2##*/}"; echo "${!v}" ;;
            "api repos/alexsiri7/test-project/contents/.github/workflows/"*".yml?ref=aaa") printf '%s' "$WORKFLOW_YML" | base64 ;;
            *) _railway_gh "$@" ;;
        esac
    }
}

assert_lag_filed() {
    [ -f "$ISSUE_SENTINEL" ] && grep -q "Prod deploy lagging main" "$ISSUE_SENTINEL" && [ ! -f "$STATE_DIR/closed" ]
}

@test "check_prod_deploy closes an open lag issue, with the evidence, when main only moved outside the deploy workflow's paths" {
    setup_workflow_paths_env
    stub_gh_for_workflow_paths
    touch "$STATE_DIR/prod-deploy-stale-test-project-aaa"

    check_prod_deploy "test-project"

    [ ! -f "$ISSUE_SENTINEL" ]
    [ ! -f "$STATE_DIR/prod-deploy-stale-test-project-aaa" ]
    grep -qF '51 Resolved: prod deployed `dep` successfully at 2025-12-31T00:00:00Z' "$STATE_DIR/closed"
    grep -qF 'https://github.com/alexsiri7/test-project/compare/dep...aaa' "$STATE_DIR/closed"
}

@test "check_prod_deploy still files lag when a commit matches the deploy workflow's paths, or changes that workflow" {
    setup_workflow_paths_env
    stub_gh_for_workflow_paths
    for changed in web/backend/app.py pyproject.toml .github/workflows/web.yml; do
        rm -f "$ISSUE_SENTINEL" "$STATE_DIR"/prod-deploy-stale-*
        COMPARE_FIXTURE='{"status":"ahead","n":2,"files":["README.md","'"$changed"'"]}'
        check_prod_deploy "test-project"
        assert_lag_filed || { echo "not filed: $changed"; return 1; }
    done
}

@test "check_prod_deploy still files lag when the deploy workflow's paths cannot settle it" {
    setup_workflow_paths_env
    stub_gh_for_workflow_paths
    local filtered="$WORKFLOW_YML"
    for doubt in no-filter negated other-trigger not-yaml unlinked second-workflow; do
        rm -f "$ISSUE_SENTINEL" "$STATE_DIR"/prod-deploy-stale-*
        WORKFLOW_YML="$filtered"
        RUN_PATH_7=.github/workflows/web.yml
        case "$doubt" in
            no-filter) WORKFLOW_YML=$'on:\n  push:\n    branches: [main]\n' ;;
            negated) WORKFLOW_YML=$'on:\n  push:\n    paths: ["web/**", "!web/docs/**"]\n' ;;
            other-trigger) WORKFLOW_YML+=$'  workflow_run:\n    workflows: [CI]\n' ;;
            not-yaml) WORKFLOW_YML='on: [' ;;
            unlinked) RUN_PATH_7='' ;;
            second-workflow) RUN_PATH_7=.github/workflows/api.yml ;;
        esac
        check_prod_deploy "test-project"
        assert_lag_filed || { echo "not filed: $doubt"; return 1; }
    done
}

# ── check_progress: only work that had a window counts as pending ───────────

stub_gh_for_progress() {
    gh() {
        case "$1 $2" in
            "api repos/alexsiri7/test-project/commits?sha=main&since="*) echo 0 ;;
            "issue list") echo "$ISSUE_LIST_FIXTURE" ;;
            "pr list") echo "${PR_LIST_FIXTURE:-[]}" ;;
            *) echo "" ;;
        esac
    }
}

setup_progress_env() {
    BASE_DIR="$STATE_DIR/repos"
    mkdir -p "$BASE_DIR/archon" "$BASE_DIR/test-project"
    LOG_DIR="$STATE_DIR/logs"                    # the diagnostic's nohup output lands here
    mkdir -p "$LOG_DIR"
    REPOS=("test-project")
    archon() { :; }
    nohup() { :; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    echo $(( $(date +%s) - 1800 )) > "$STATE_DIR/last-progress-ts"
    STALL_MARKER="$STATE_DIR/last-stall-diagnostic-ts"
    STALL_SET="$STATE_DIR/last-stall-diagnostic-set"
    load_fn check_progress
    # shellcheck source=../lib/usage-limit.sh
    source "$(dirname "$SCRIPT_FILE")/lib/usage-limit.sh"
    load_fn token_limit_error
    load_trust
    export DEADLINE_STATE_DIR="$STATE_DIR/deadlines"
    unset _ARCHON_DEADLINES_SH DEADLINE_NOW
    # shellcheck source=../lib/deadlines.sh
    source "$(dirname "$SCRIPT_FILE")/lib/deadlines.sh"
}

# The real lib/trust.sh, state and config kept under $STATE_DIR, ntfy recorded.
load_trust() {
    export TRUST_STATE_DIR="$STATE_DIR/trust"
    export ARCHON_CRON_TRUST_FILE="$STATE_DIR/no-trust.env"
    export ARCHON_CRON_SECRETS="$STATE_DIR/no-secrets.env"
    export NTFY_TOPIC="test-topic"
    CURL_ARGV="$STATE_DIR/curl-argv"
    : > "$CURL_ARGV"
    curl() { printf '%s\n' "$*" >> "$CURL_ARGV"; }
    unset _ARCHON_TRUST_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS
    # shellcheck source=../lib/trust.sh
    source "$(dirname "$SCRIPT_FILE")/lib/trust.sh"
}

@test "check_progress does not count an issue filed after the last tick as pending" {
    setup_progress_env
    # reli#1512: check_prod_deploy filed this seconds before check_progress ran.
    ISSUE_LIST_FIXTURE='[{"createdAt":"'"$(date -u '+%Y-%m-%dT%H:%M:%SZ')"'","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress

    check_progress

    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress fires the diagnostic for an issue queued before the last tick" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress

    check_progress

    [ -f "$STALL_MARKER" ]
}

@test "check_progress holds the diagnostic on a status 429 or a quota error, not on a number that reads 429" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    mkdir -p "$BASE_DIR/test-project/.archon-logs"
    log() { echo "$*"; }
    echo "Script node 'pr__publish' failed [exit 1]: publish-pr: PR #429 does not read back as written" \
        > "$BASE_DIR/test-project/.archon-logs/cron-issue-7-20261011-094656.log"

    run check_progress

    [[ "$output" != *"token-limit markers found"* ]]
    [ -f "$STALL_MARKER" ]

    rm -f "$STALL_MARKER" "$STALL_SET"
    echo "HTTP 429 Too Many Requests" \
        > "$BASE_DIR/test-project/.archon-logs/cron-issue-8-20261011-094656.log"

    run check_progress

    [[ "$output" == *"token-limit markers found"* ]]
    [ ! -f "$STALL_MARKER" ]

    echo "Claude API error (rate_limit): You've hit your weekly limit · resets 3pm (Europe/London)" \
        > "$BASE_DIR/test-project/.archon-logs/cron-issue-8-20261011-094656.log"

    run check_progress

    [[ "$output" == *"token-limit markers found"* ]]
    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress gives no idle verdict when it could not list the PRs" {
    setup_progress_env
    gh() {
        case "$1 $2" in
            "pr list") return 1 ;;
            "issue list") echo '[]' ;;
            *) echo 0 ;;
        esac
    }
    log() { echo "$*"; }

    run check_progress

    [[ "$output" == *"could not list issues/PRs for test-project"* ]]
    [[ "$output" != *"idle, not stalled"* ]]
    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress does not count a stranger's queued issue or fork PR as pending" {
    setup_progress_env
    # The factory never works these, so counting them would fire the
    # diagnostic every 2h — and point archon-assist at untrusted content.
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"stranger"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    PR_LIST_FIXTURE='[{"number":8,"author":{"login":"alexsiri7"},"isCrossRepository":true,"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"mergeStateStatus":"DIRTY"}]'
    stub_gh_for_progress

    check_progress

    [ ! -f "$STALL_MARKER" ]
}

# Archon >= 0.10 run logs end in "Workflow finished." (or, older, "Workflow
# completed successfully."); the pino dag_workflow_finished line is gone.
@test "check_progress counts a run log that ended since the last tick as progress" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    mkdir -p "$BASE_DIR/test-project/.archon-logs"
    log() { echo "$*"; }
    printf '[outcome] Completed (83ms)\n\nWorkflow finished.\n  Status: completed\n' \
        > "$BASE_DIR/test-project/.archon-logs/cron-issue-7-20261011-094656.log"

    run check_progress

    [[ "$output" == *"0 commits on main, 1 archon completions"* ]]
    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress still counts a pre-0.10 completion line" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    mkdir -p "$BASE_DIR/test-project/.archon-logs"
    log() { echo "$*"; }
    printf 'Workflow completed successfully.\n' > "$BASE_DIR/test-project/.archon-logs/a.log"
    printf '{"level":30,"msg":"dag_workflow_finished"}\n' > "$BASE_DIR/test-project/.archon-logs/b.log"
    printf 'Workflow completed successfully. Let me verify.\n' > "$BASE_DIR/test-project/.archon-logs/c.log"

    run check_progress

    [[ "$output" == *"2 archon completions"* ]]
    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress does not count a PR opened after the last tick as pending" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[]'
    PR_LIST_FIXTURE='[{"createdAt":"'"$(date -u '+%Y-%m-%dT%H:%M:%SZ')"'","isDraft":false,"mergeStateStatus":"CLEAN"}]'
    stub_gh_for_progress

    check_progress

    [ ! -f "$STALL_MARKER" ]
}

# #261: the diagnostic fired 84 times at work that was waiting on a person.
@test "check_progress fires no diagnostic when every pending item waits on its author" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:in-progress"},{"name":"needs-author"}]}]'
    PR_LIST_FIXTURE='[{"number":8,"author":{"login":"alexsiri7"},"isCrossRepository":false,"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"mergeStateStatus":"CLEAN","labels":[{"name":"hold"}]}]'
    stub_gh_for_progress

    check_progress

    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress does not count a PR parked by pr-maintenance" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[]'
    PR_LIST_FIXTURE='[{"number":8,"author":{"login":"alexsiri7"},"isCrossRepository":false,"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"mergeStateStatus":"CLEAN","labels":[]}]'
    stub_gh_for_progress
    deadline_mark ops-merge test-project 8 abc branch "needs a human merge"

    check_progress

    [ ! -f "$STALL_MARKER" ]
}

@test "check_progress counts a PR whose parked mark has gone stale" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[]'
    PR_LIST_FIXTURE='[{"number":8,"author":{"login":"alexsiri7"},"isCrossRepository":false,"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"mergeStateStatus":"CLEAN","labels":[]}]'
    stub_gh_for_progress
    DEADLINE_NOW=$(( $(date +%s) - 7200 )) deadline_mark ops-merge test-project 8 abc branch "needs a human merge"

    check_progress

    [ -f "$STALL_MARKER" ]
    [ "$(cat "$STALL_SET")" = "test-project#8" ]
}

@test "check_progress backs off while the pending set is unchanged" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    local stamp=$(( $(date +%s) - 3 * 3600 ))
    echo "$stamp" > "$STALL_MARKER"
    echo "test-project#7" > "$STALL_SET"

    check_progress

    [ "$(cat "$STALL_MARKER")" = "$stamp" ]
}

@test "check_progress fires again when the pending set changed" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    local stamp=$(( $(date +%s) - 3 * 3600 ))
    echo "$stamp" > "$STALL_MARKER"
    echo "test-project#6" > "$STALL_SET"

    check_progress

    [ "$(cat "$STALL_MARKER")" != "$stamp" ]
    [ "$(cat "$STALL_SET")" = "test-project#7" ]
}

@test "check_progress fires again for the same pending set after 12h" {
    setup_progress_env
    ISSUE_LIST_FIXTURE='[{"number":7,"author":{"login":"alexsiri7"},"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"archon:queued"}]}]'
    stub_gh_for_progress
    local stamp=$(( $(date +%s) - 13 * 3600 ))
    echo "$stamp" > "$STALL_MARKER"
    echo "test-project#7" > "$STALL_SET"

    check_progress

    [ "$(cat "$STALL_MARKER")" != "$stamp" ]
}

@test "check_cron_heartbeats watches issue-pickup and pr-maintenance at their 15-minute periods, the rest by their logs" {
    load_fn check_cron_heartbeats
    heartbeat_watch() { echo "$*" >> "$STATE_DIR/watched"; }
    heartbeat_watch_mtime() { echo "$*" >> "$STATE_DIR/watched-mtime"; }
    LOG_DIR="$STATE_DIR/logs"
    check_cron_heartbeats
    [ "$(cat "$STATE_DIR/watched")" = "$(printf 'issue-pickup 15\npr-maintenance 15')" ]
    [ "$(grep -c . "$STATE_DIR/watched-mtime")" -eq 14 ]
    grep -qx "google-setup 60 $STATE_DIR/logs/google-setup.log" "$STATE_DIR/watched-mtime"
    grep -qx "onboard-projects 15 $STATE_DIR/logs/onboard-projects.log" "$STATE_DIR/watched-mtime"
    grep -qx "pr-review 5 $STATE_DIR/logs/pr-review.log" "$STATE_DIR/watched-mtime"
    grep -qx "sweep-audits-spare 30 $STATE_DIR/logs/sweep-audits-spare.log" "$STATE_DIR/watched-mtime"
    grep -qx "ops-self-update 10 $HOME/.local/state/archon-cron/ops-self-update/last-tick" "$STATE_DIR/watched-mtime"
}

@test "the per-project tick loop still calls release_lag_check (#248 R5: dropping it silently ends the only production trigger for the unreleased-main flag)" {
    loop=$(awk '/pipeline health check/{p=1} p{print} p && /^done$/{exit}' "$SCRIPT_FILE")
    [[ "$loop" == *'release_lag_check "$project"'* ]]
}

@test "the per-project tick loop still calls check_checkout (#340: dropping it brings back the silent skip of a project with no clone)" {
    loop=$(awk '/pipeline health check/{p=1} p{print} p && /^done$/{exit}' "$SCRIPT_FILE")
    [[ "$loop" == *'check_checkout "$project"'* ]]
}

# Unlike the grep checks above, this actually runs the tick loop: a future
# comment-out or flag-gate of release_lag_check or check_checkout would keep
# the grep green while this test catches the call never happening (#248 R2).
@test "the tick actually invokes check_checkout, release_lag_check and send_shipped_digest" {
    check_checkout() { echo "called:$1" >> "$STATE_DIR/checkout-calls"; }
    ci_refused_scan() { :; }
    check_main_ci() { :; }
    check_main_push_ci() { :; }
    check_build_drift() { :; }
    check_scheduled_workflows() { :; }
    check_prod_deploy() { :; }
    check_pr_ci_retry() { :; }
    check_stuck_prs() { :; }
    close_resolved_pr_escalations() { :; }
    check_deploy_http() { :; }
    check_staging_deploy_http() { :; }
    check_shipped_prs() { :; }
    send_shipped_digest() { echo called >> "$STATE_DIR/digest-calls"; }
    check_published_prs() { :; }
    sweep_stale_labels() { :; }
    release_lag_check() { echo "called:$1" >> "$STATE_DIR/lag-calls"; }
    # shellcheck disable=SC2034  # read by the sourced tick-loop snippet below
    REPOS=(test-project)

    # shellcheck disable=SC1090
    source <(awk '/pipeline health check/{p=1} p && /^check_ci_refused$/{exit} p{print}' "$SCRIPT_FILE")

    [ "$(cat "$STATE_DIR/lag-calls")" = "called:test-project" ]
    [ "$(cat "$STATE_DIR/checkout-calls")" = "called:test-project" ]
    [ "$(cat "$STATE_DIR/digest-calls")" = called ]
}

@test "a tick resends the queued alerts, during a run-as drain too (#599)" {
    export HOME="$STATE_DIR/home" NTFY_QUEUE_DIR="$STATE_DIR/queue" NTFY_TOPIC=test-topic
    mkdir -p "$HOME/.local/bin" "$NTFY_QUEUE_DIR"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "%s/curl"\n' "$STATE_DIR" > "$HOME/.local/bin/curl"
    chmod +x "$HOME/.local/bin/curl"
    printf '%s\n' "$(date +%s)" urgent robot "" "DB backup FAILED" "no dump" > "$NTFY_QUEUE_DIR/entry"
    ARCHON_RUN_AS=drain ARCHON_CRON_FORCE_TICK=1 run "$SCRIPT_FILE"
    [ "$status" -eq 0 ]
    [[ "$output" != *"pipeline health check"* ]]
    grep -qx 'Title: DB backup FAILED' "$STATE_DIR/curl"
    [ ! -e "$NTFY_QUEUE_DIR/entry" ]
}

# ── shipped digest (#599) ────────────────────────────────────────────────────
setup_shipped_env() {
    curl() { printf 200; }
    gh() {
        case "$1 $2" in
            "pr list") echo '[{"number":10,"title":"Add x","body":"Fixes #7"},{"number":11,"title":"Add y","body":""}]' ;;
            "issue view") echo "Want x" ;;
        esac
    }
    notify() { echo "notify|$1" >> "$STATE_DIR/sent"; }
    notify_checked() { printf '%s|%s\n' "$1" "$2" >> "$STATE_DIR/sent"; return "${NOTIFY_RC:-0}"; }
    load_fn check_shipped_prs
    load_fn send_shipped_digest
}

@test "shipped PRs are collected once each, without an ntfy, and go out as one a day" {
    setup_shipped_env
    check_shipped_prs test-project
    check_shipped_prs test-project
    [ ! -e "$STATE_DIR/sent" ]
    diff "$STATE_DIR/shipped-digest" - <<<$'test-project #7: Want x (PR #10)\ntest-project PR #11: Add y'

    SHIPPED_DIGEST_HOUR=24 send_shipped_digest
    [ ! -e "$STATE_DIR/sent" ]

    SHIPPED_DIGEST_HOUR=0
    send_shipped_digest
    grep -q '^Shipped: 2 change(s)|test-project #7' "$STATE_DIR/sent"
    [ ! -e "$STATE_DIR/shipped-digest" ]

    echo "test-project #8: later" > "$STATE_DIR/shipped-digest"
    send_shipped_digest
    [ "$(grep -c '^Shipped' "$STATE_DIR/sent")" -eq 1 ]
    [ -s "$STATE_DIR/shipped-digest" ]
}

@test "an undelivered shipped digest is kept and sent by the next tick" {
    setup_shipped_env
    echo "test-project #7: x" > "$STATE_DIR/shipped-digest"
    SHIPPED_DIGEST_HOUR=0 NOTIFY_RC=1
    send_shipped_digest
    [ -s "$STATE_DIR/shipped-digest" ]
    NOTIFY_RC=0
    send_shipped_digest
    [ "$(grep -c '^Shipped' "$STATE_DIR/sent")" -eq 2 ]
    [ ! -e "$STATE_DIR/shipped-digest" ]
}

@test "a long shipped digest stays under ntfy's 4096 bytes and says what it left out" {
    setup_shipped_env
    for i in $(seq 100 199); do echo "test-project #$i: $(printf 'é%.0s' {1..40})"; done > "$STATE_DIR/shipped-digest"
    SHIPPED_DIGEST_HOUR=0
    send_shipped_digest
    [ "$(wc -c < "$STATE_DIR/sent")" -lt 4000 ]
    shown=$(grep -c 'test-project #' "$STATE_DIR/sent")
    grep -qx "\.\.\. and $((100 - shown)) more" "$STATE_DIR/sent"
}
