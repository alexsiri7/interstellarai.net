#!/usr/bin/env bats
# A CI job GitHub refused to start over the account's billing is not a red build
# (#590): lib/ci-refused.sh's verdict, and what pipeline-health-cron.sh does with
# it. pr-maintenance-cron.sh's use of it is tested in its own suites.
#
# gh is a stub over fixture files, shaped like GitHub's answers on 2026-12-26.
#
# Run: bats ops/cron/tests/ci-refused.bats

BILLING="The job was not started because recent account payments have failed or your spending limit needs to be increased. Please check the 'Billing & plans' section in your settings"

setup() {
    export STATE_DIR="$BATS_TMPDIR/ci-refused-$$"
    rm -rf "$STATE_DIR"
    G="$STATE_DIR/github"
    mkdir -p "$G" "$STATE_DIR"/{ci-refused,prciretry,escalated,stuck-pr,main-ci,escalated-main,scheduled-health}
    BASE_DIR="$STATE_DIR/repos"; mkdir -p "$BASE_DIR/proj/.git" "$BASE_DIR/other/.git"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    MAX_ATTEMPTS=3 ESCALATION_RETRY_SECONDS=86400 TRUST_HELD_LABEL=needs-owner-review
    CI_REFUSED_PROBE_SECONDS=14400 DEPLOY_LAG_FLOOR_SECONDS=900
    source "$CRON_DIR/lib/ci-refused.sh"
    source "$CRON_DIR/lib/build-drift.sh"
    # shellcheck source=../lib/archon-active-runs.sh
    source "$CRON_DIR/lib/archon-active-runs.sh"
    # shellcheck disable=SC1090
    source <(grep -E '^(TRACKED_(HUMAN|ACTIVE)_LABELS=|declare -A CI_REFUSED_)' "$CRON_DIR/pipeline-health-cron.sh" | sed 's/^declare -A/declare -gA/')
    local fn
    for fn in ci_refused_add ci_refused_scan main_ci_refused ci_refused_judge_probe ci_refused_probe \
              ci_refused_recover check_ci_refused check_main_ci check_pr_ci_retry \
              check_stuck_prs check_scheduled_workflows check_prod_deploy sha_attempt_decide \
              check_progress check_deadlines find_tracked_issue open_escalations close_escalation; do
        source <(awk -v fn="^$fn\\(\\)" '$0 ~ fn {p=1} p{print} p && /^}$/{p=0}' "$CRON_DIR/pipeline-health-cron.sh")
    done

    log() { echo "$*" >> "$STATE_DIR/log"; }
    notify() { :; }
    notify_checked() { [ -z "${NTFY_DOWN:-}" ] || return 1; printf '%s: %s\n' "$1" "$2" >> "$STATE_DIR/ntfy"; }
    file_stuck_issue() { echo "stuck $*" >> "$STATE_DIR/filed"; }
    add_to_project() { :; }
    fire_ship_and_settle() { echo "ship $1 $2" >> "$STATE_DIR/launched"; }
    health_launch_gate() { :; }
    trust_filter_prs() { cat; }
    trust_comments_ok() { :; }
    archon_runs_known() { :; }
    archon_branch_running_run() { return 1; }
    deploy_lag_threshold() { echo 900; }
    nohup() { echo "$*" >> "$STATE_DIR/launched"; }
    disown() { wait; }
    : > "$STATE_DIR/ntfy"; : > "$STATE_DIR/filed"; : > "$STATE_DIR/launched"; : > "$STATE_DIR/reruns"; : > "$STATE_DIR/closed"
    echo '[]' > "$G/issues"

    gh() {
        local jqexpr="" out="" i repo="" run
        local -a a=("$@")
        for ((i = 0; i < $#; i++)); do
            case "${a[$i]}" in --jq) jqexpr="${a[$((i + 1))]}" ;; --repo) repo="${a[$((i + 1))]#*/}" ;; esac
        done
        case "$1 $2" in
            "run list")
                case "$*" in
                    *"--status failure"*) out=$(cat "$G/failed-$repo" 2>/dev/null || echo '[]') ;;
                    *"--event schedule"*) out=$(cat "$G/scheduled" 2>/dev/null || echo '[]') ;;
                    *"--event push"*) out=$(cat "$G/push" 2>/dev/null || echo '[]') ;;
                    *) out=$(cat "$G/deploys" 2>/dev/null || echo '[]') ;;
                esac ;;
            "run rerun")
                [ -z "${RERUN_ERROR:-}" ] || { echo "$RERUN_ERROR"; return 1; }
                echo "$repo $3 ${*:6}" >> "$STATE_DIR/reruns" ;;
            "run view") out='{"jobs":[]}' ;;
            "pr list") out=$(cat "$G/prs-$repo" 2>/dev/null || echo '[]') ;;
            "pr view") out=$(jq -c --argjson n "$3" '.[] | select(.number == $n)' "$G/prs-$repo") ;;
            "issue list") out=$(cat "$G/issues") ;;
            "issue view") out=$(jq -c --argjson n "$3" '.[] | select(.number == $n)' "$G/issues") ;;
            "issue close") echo "$3" >> "$STATE_DIR/closed" ;;
            "issue create") printf '%s\n' "$*" >> "$STATE_DIR/filed"; out="https://github.com/alexsiri7/$repo/issues/99" ;;
            "api "*)
                case "$2" in
                    */commits/main) out='{"sha":"head","commit":{"committer":{"date":"2026-01-01T00:00:00Z"}}}' ;;
                    */actions/runs/*/jobs*)
                        # Like GitHub, every attempt only when asked for.
                        run="${2#*/actions/runs/}"; run="${run%/jobs*}"
                        [ -f "$G/jobs-$run" ] || return 1
                        case "$2" in
                            *filter=all*) out=$(cat "$G/jobs-$run" "$G/jobs-$run"-* 2>/dev/null || true) ;;
                            *) out=$(cat "$G/jobs-$run") ;;
                        esac ;;
                    */actions/runs/*) out='{"path":".github/workflows/scheduled.yml"}' ;;
                    */contents/*)
                        [ -z "${WF_MISSING:-}" ] || { echo "gh: Not Found (HTTP 404)" >&2; return 1; }
                        out='{"path":".github/workflows/scheduled.yml"}' ;;
                    */check-runs/*/annotations)
                        run="${2#*/check-runs/}"
                        out=$(cat "$G/notes-${run%/annotations}" 2>/dev/null) || return 1 ;;
                    *) return 1 ;;
                esac ;;
        esac
        if [ -n "$jqexpr" ]; then jq -r "$jqexpr" <<< "$out"; else printf '%s\n' "$out"; fi
    }
}

teardown() { rm -rf "$STATE_DIR"; }

# job <id> <conclusion> <runner id> [attempt] [started_at]. Its name is the id's
# last digit, so 1011 and 101 are the same job in two attempts.
job() {
    jq -nc --argjson id "$1" --arg c "$2" --argjson r "$3" --argjson a "${4:-1}" --arg s "${5:-2026-12-25T10:00:00Z}" \
        '{id: $id, name: "job \($id % 10)", status: (if $c == "" then "in_progress" else "completed" end), conclusion: (if $c == "" then null else $c end),
          runner_id: $r, run_attempt: $a, started_at: $s, steps: (if $r > 0 then [{name: "Set up job"}] else [] end)}'
}
jobs() { local f="$G/jobs-$1"; shift; jq -sc '{jobs: .}' <<< "$*" > "$f"; }           # jobs <run>[-<earlier attempt>] <job>...
note() { jq -nc --arg m "$2" '[{message: $m}]' > "$G/notes-$1"; }                       # note <job> <message>
# refused / failed / passed <run>[-<earlier attempt>] [attempt]: every job of it was; job ids are the run's digits and 1, 2.
refused() { jobs "$1" "$(job "${1/-/}1" failure 0 "${2:-1}")" "$(job "${1/-/}2" skipped 0 "${2:-1}")"; note "${1/-/}1" "$BILLING"; }
failed() { jobs "$1" "$(job "${1/-/}1" failure 7 "${2:-1}")"; }
passed() { jobs "$1" "$(job "${1/-/}1" success 7 "${2:-1}")"; }
verdict() { _CI_REFUSED=(); local rc=0; "$@" || rc=$?; echo "$rc"; }

# check <workflow> <run id> [conclusion] [hour]: one rollup entry of a PR
check() {
    jq -nc --arg w "$1" --arg u "https://github.com/alexsiri7/proj/actions/runs/$2/job/1" --arg c "${3-FAILURE}" --arg h "${4:-10}" \
        '{name: "build", workflowName: $w, conclusion: $c, detailsUrl: $u, startedAt: "2026-12-25T\($h):00:00Z", completedAt: "2026-12-25T\($h):00:09Z"}'
}
# pr <number> <merge state> <check>...: PROJ's one open PR
pr() {
    local n="$1" state="$2"; shift 2
    jq -sc --argjson n "$n" --arg s "$state" '[{number: $n, title: "t", headRefName: "archon/task-x", headRefOid: "sha", labels: [],
        isDraft: false, updatedAt: "2026-01-01T00:00:00Z", mergeStateStatus: $s, statusCheckRollup: .}]' <<< "$*" > "$G/prs-proj"
}
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# failed_run <id> [attempt] [updated epoch]: a listed failed run at main's head
failed_run() {
    jq -nc --argjson id "$1" --argjson a "${2:-1}" --arg u "$(iso "${3:-$(date +%s)}")" --arg c "$(iso "$(( $(date +%s) - 86400 ))")" \
        '{databaseId: $id, headSha: "head", event: "push", workflowName: "W\($id)", attempt: $a, createdAt: $c, updatedAt: $u}'
}
listed() { local f="$G/failed-$1"; shift; jq -sc . <<< "$*" > "$f"; }                   # listed <project> <failed_run>...
tick() {
    CI_REFUSED_RUNS=() CI_REFUSED_PROJECTS=() _CI_REFUSED=()
    ci_refused_scan proj; ci_refused_scan other
    check_ci_refused
}
lines() { wc -l < "$STATE_DIR/$1"; }
forget() { _CI_REFUSED=(); }   # a new tick is a new process

# ── the verdict ─────────────────────────────────────────────────────────────

@test "a run is refused only when every failed job never started and says billing" {
    refused 10
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 0 ]

    failed 11
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 1 ]

    jobs 12 "$(job 121 failure 0)"; note 121 "The runner image is not available"
    [ "$(verdict ci_run_refused alexsiri7/proj 12)" = 1 ]

    jobs 13 "$(job 131 failure 0)" "$(job 132 failure 7)"; note 131 "$BILLING"
    [ "$(verdict ci_run_refused alexsiri7/proj 13)" = 1 ]
}

@test "a run whose jobs or annotations cannot be read is neither" {
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 2 ]
    jobs 10 "$(job 101 failure 0)"
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 2 ]
}

@test "an unfinished re-run with no failed job yet is judged by the attempt before it" {
    refused 10-1
    jobs 10 "$(job 105 "" 7 2)"
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 0 ]

    failed 11-1
    jobs 11 "$(job 115 "" 7 2)"
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 1 ]

    jobs 12 "$(job 125 "" 7 1)"
    [ "$(verdict ci_run_refused alexsiri7/proj 12)" = 1 ]
}

@test "a first attempt still running is refused once a job of it is, unless another really failed" {
    jobs 10 "$(job 101 failure 0)" "$(job 102 "" 0)"; note 101 "$BILLING"
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 0 ]

    jobs 11 "$(job 111 failure 0)" "$(job 112 "" 0)" "$(job 113 failure 7)"; note 111 "$BILLING"
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 1 ]
}

@test "a refused job is no real failure while its re-run is still running" {
    local before
    for before in failed passed cancelled; do
        case "$before" in
            cancelled) jobs 10-1 "$(job 1011 cancelled 7)" ;;
            *) "$before" 10-1 ;;
        esac
        jobs 10 "$(job 101 success 7 2)" "$(job 102 failure 0 2)" "$(job 103 "" 7 2)"; note 102 "$BILLING"
        echo "before: $before"
        [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 0 ]
    done

    # Refused beside a real failure that the re-run has since passed.
    jobs 11-1 "$(job 1111 failure 7)" "$(job 1112 failure 0)"; note 1112 "$BILLING"
    jobs 11 "$(job 111 success 7 2)" "$(job 112 "" 0 2)"
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 0 ]

    # The real failure has not passed yet, or is the re-run's own.
    jobs 11 "$(job 111 "" 7 2)" "$(job 112 failure 0 2)"; note 112 "$BILLING"
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 1 ]
    refused 12-1; jobs 12 "$(job 121 failure 7 2)" "$(job 122 "" 7 2)"
    [ "$(verdict ci_run_refused alexsiri7/proj 12)" = 1 ]
}

@test "a real failure stands when its re-run is refused, until that job has passed" {
    failed 10-1; refused 10 2
    [ "$(verdict ci_run_refused alexsiri7/proj 10)" = 1 ]
    [ "$(verdict ci_run_blocked alexsiri7/proj 10)" = 0 ]

    # Two refusals in a row do not hide it either.
    failed 11-1; refused 11-2 2; refused 11 3
    [ "$(verdict ci_run_refused alexsiri7/proj 11)" = 1 ]

    failed 12-1; passed 12-2 2; refused 12 3
    [ "$(verdict ci_run_refused alexsiri7/proj 12)" = 0 ]

    # It passed in the very attempt whose next job was refused.
    failed 13-1; jobs 13 "$(job 131 success 7 2)" "$(job 132 failure 0 2)"; note 132 "$BILLING"
    [ "$(verdict ci_run_refused alexsiri7/proj 13)" = 0 ]

    # Another job passing, or its own re-run being cancelled, clears nothing.
    failed 14-1; jobs 14-2 "$(job 1421 cancelled 7 2)" "$(job 1422 success 7 2)"; refused 14 3
    [ "$(verdict ci_run_refused alexsiri7/proj 14)" = 1 ]
}

@test "a PR is refused only when no failing check is real" {
    refused 10; failed 11
    view() { jq -sc '{statusCheckRollup: .}' <<< "$*"; }
    local scope='{"name":"unsafe-change","workflowName":"S","conclusion":"FAILURE","detailsUrl":"https://github.com/alexsiri7/proj/actions/runs/11/job/1"}'

    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 10)")")" = 0 ]
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 10)" "$(check Lint 11)")")" = 1 ]
    # A real failure settles it even beside a run that cannot be read.
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 09)" "$(check Lint 11)")")" = 1 ]
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 10)" '{"context":"Pages","state":"FAILURE"}')")" = 1 ]
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 10 SUCCESS)")")" = 1 ]
    # The scope gate's own failure does not make the build red.
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$(check CI 10)" "$scope")")" = 0 ]
    [ "$(verdict ci_view_refused alexsiri7/proj "$(view "$scope")")" = 1 ]
}

# ── no attempt, no issue ────────────────────────────────────────────────────

@test "a PR backed off over a refusal gets its attempts back, and a later real failure fires attempt 1" {
    refused 10; pr 7 BLOCKED "$(check CI 10)"
    echo sha:3 > "$STATE_DIR/prciretry/proj-pr7"; touch "$STATE_DIR/escalated/proj-pr7-sha"

    check_pr_ci_retry proj || true   # nothing left to do is a bare return
    [ ! -s "$STATE_DIR/launched" ]
    [ ! -s "$STATE_DIR/filed" ]
    [ ! -e "$STATE_DIR/prciretry/proj-pr7" ]
    [ ! -e "$STATE_DIR/escalated/proj-pr7-sha" ]

    failed 10; forget
    check_pr_ci_retry proj
    [ "$(cat "$STATE_DIR/prciretry/proj-pr7")" = sha:1 ]
    [ "$(lines launched)" -eq 1 ]
}

@test "a PR with a real failure beside the refusal is fixed as before" {
    refused 10; failed 11; pr 7 BLOCKED "$(check CI 10)" "$(check Lint 11)"
    check_pr_ci_retry proj
    [ "$(lines launched)" -eq 1 ]
}

@test "a PR green in its newest run is not red over an older refused one" {
    refused 10; pr 7 BLOCKED "$(check CI 10 FAILURE 10)" "$(check CI 11 SUCCESS 12)"
    check_pr_ci_retry proj || true
    [ ! -s "$STATE_DIR/launched" ]
    [ ! -e "$STATE_DIR/prciretry/proj-pr7" ]
}

@test "a PR whose failure cannot be read launches nothing and keeps its attempts" {
    pr 7 BLOCKED "$(check CI 10)"
    echo sha:2 > "$STATE_DIR/prciretry/proj-pr7"
    check_pr_ci_retry proj
    [ ! -s "$STATE_DIR/launched" ]
    [ "$(cat "$STATE_DIR/prciretry/proj-pr7")" = sha:2 ]
}

@test "a refused UNSTABLE PR is not stuck; a DIRTY one still gets its rebase" {
    refused 10; pr 7 UNSTABLE "$(check CI 10)"
    echo sha:3 > "$STATE_DIR/stuck-pr/proj-pr7"; touch "$STATE_DIR/escalated/stuck-proj-pr7-sha"
    check_stuck_prs proj
    [ ! -s "$STATE_DIR/launched" ]
    [ ! -e "$STATE_DIR/stuck-pr/proj-pr7" ]
    [ ! -e "$STATE_DIR/escalated/stuck-proj-pr7-sha" ]

    pr 7 DIRTY "$(check CI 10)"
    check_stuck_prs proj
    [ "$(lines launched)" -eq 1 ]
}

@test "an UNSTABLE PR whose checks cannot be read launches nothing and keeps its attempts" {
    pr 7 UNSTABLE "$(check CI 10)"
    echo sha:2 > "$STATE_DIR/stuck-pr/proj-pr7"
    check_stuck_prs proj
    [ ! -s "$STATE_DIR/launched" ]
    [ "$(cat "$STATE_DIR/stuck-pr/proj-pr7")" = sha:2 ]
}

@test "a main whose failure is refused, or cannot be read, files nothing" {
    echo '[{"databaseId":10,"conclusion":"failure","headSha":"head","workflowName":"CI"}]' > "$G/push"
    echo head:2 > "$STATE_DIR/main-ci/proj"
    check_main_ci proj
    [ ! -s "$STATE_DIR/filed" ]
    [ "$(cat "$STATE_DIR/main-ci/proj")" = head:2 ]

    refused 10; forget
    check_main_ci proj
    [ ! -s "$STATE_DIR/filed" ]
    [ ! -s "$STATE_DIR/launched" ]
    [ ! -e "$STATE_DIR/main-ci/proj" ]
}

@test "a real failure on main is filed without the refused or unreadable workflow beside it" {
    refused 10; failed 11
    echo '[{"databaseId":10,"conclusion":"failure","headSha":"head","workflowName":"Alpha"},
           {"databaseId":11,"conclusion":"failure","headSha":"head","workflowName":"Beta"},
           {"databaseId":12,"conclusion":"failure","headSha":"head","workflowName":"Aleph"}]' > "$G/push"
    check_main_ci proj
    grep -q 'Failing workflows at this SHA\*\*: Beta$' "$STATE_DIR/filed"
    grep -q 'actions/runs/11$' "$STATE_DIR/filed"
    [ "$(cat "$STATE_DIR/launched")" = "ship proj 99" ]
}

@test "a refused scheduled workflow is no ntfy, and is re-run with the rest" {
    jq -c '[. + {status: "completed", conclusion: "failure", url: "u"}]' <<< "$(failed_run 10)" > "$G/scheduled"
    check_scheduled_workflows proj   # its jobs cannot be read
    [ ! -s "$STATE_DIR/ntfy" ]

    refused 10; forget
    check_scheduled_workflows proj
    [ ! -s "$STATE_DIR/ntfy" ]
    [ -n "${CI_REFUSED_RUNS[proj/10]:-}" ]

    CI_REFUSED_RUNS=(); forget
    touch "$STATE_DIR/scheduled-health/proj-W10"
    WF_MISSING=1 check_scheduled_workflows proj
    [ -z "${CI_REFUSED_RUNS[proj/10]:-}" ]
    [ ! -f "$STATE_DIR/scheduled-health/proj-W10" ]
    [ ! -s "$STATE_DIR/ntfy" ]
}

@test "prod is neither failed nor lagging when its deploy or main's CI was refused or cannot be read" {
    echo '[{"name":"Production","headSha":"head","conclusion":"failure","createdAt":"2026-12-25T10:00:00Z","updatedAt":"2026-12-25T10:00:09Z","url":"https://github.com/alexsiri7/proj/actions/runs/10"}]' > "$G/deploys"
    check_prod_deploy proj   # its jobs cannot be read
    [ ! -s "$STATE_DIR/filed" ]
    refused 10; forget
    check_prod_deploy proj
    [ ! -s "$STATE_DIR/filed" ]

    # Nothing deployed the head: the deploy waits on a CI that never ran, or
    # whose re-run is still in flight.
    eval "$(declare -f gh | sed '1s/^gh /gh_stub /')"
    gh() { case "$*" in "run list"*"--event push"*) gh_stub "$@" ;; "run list"*"--commit"*) echo '[]' ;; *) gh_stub "$@" ;; esac; }
    echo '[{"databaseId":10,"conclusion":"","headSha":"head"}]' > "$G/push"
    check_prod_deploy proj
    [ ! -s "$STATE_DIR/filed" ]

    rm "$G/jobs-10"; forget
    check_prod_deploy proj
    [ ! -s "$STATE_DIR/filed" ]

    failed 10; forget
    check_prod_deploy proj
    grep -q 'Prod deploy lagging main' "$STATE_DIR/filed"
}

@test "a refused project is not judged stalled, by either check" {
    stall_check() { echo "$1" >> "$STATE_DIR/stall-checked"; }
    deadline_escalate() { :; }
    trust_filter_issues() { cat; }
    deadline_parked() { return 1; }
    token_limit_error() { return 1; }
    runas_archon() { return 1; }
    REPOS=(proj other) STALL_IGNORE_LABELS="" LOG_DIR="$STATE_DIR"
    mkdir -p "$BASE_DIR/archon"
    refused 10; listed proj "$(failed_run 10)"
    ci_refused_scan proj; ci_refused_scan other

    check_deadlines
    [ "$(cat "$STATE_DIR/stall-checked")" = other ]

    pr 7 CLEAN "$(check CI 10)"
    echo $(( $(date +%s) - 1800 )) > "$STATE_DIR/last-progress-ts"
    check_progress
    [ ! -s "$STATE_DIR/launched" ]

    # The same PR counts once the project's CI is not refused.
    CI_REFUSED_PROJECTS=()
    check_progress
    [ "$(lines launched)" -eq 1 ]
}

# ── one alert, a probe, the recovery ────────────────────────────────────────

@test "the owner gets one alert naming every affected repository" {
    refused 10; refused 20
    listed proj "$(failed_run 10)"; listed other "$(failed_run 20)"
    NTFY_DOWN=1 tick
    [ ! -e "$STATE_DIR/ci-refused/alerted" ]
    tick; tick
    [ "$(lines ntfy)" -eq 1 ]
    grep -q 'Affected: other, proj\.' "$STATE_DIR/ntfy"
}

@test "a day without a refused run re-arms the alert; less does not" {
    touch -d '23 hours ago' "$STATE_DIR/ci-refused/alerted"
    tick
    [ -e "$STATE_DIR/ci-refused/alerted" ]
    touch -d '25 hours ago' "$STATE_DIR/ci-refused/alerted"
    tick
    [ ! -e "$STATE_DIR/ci-refused/alerted" ]
}

@test "a refused re-run of a real failure is re-run with the rest" {
    failed 10-1; refused 10 2; listed proj "$(failed_run 10 2)"
    tick
    [ "$(cat "$STATE_DIR/reruns")" = "proj 10 --failed" ]
}

@test "real failures alert nobody and are not re-run" {
    failed 10; listed proj "$(failed_run 10)"
    tick
    [ ! -s "$STATE_DIR/ntfy" ]
    [ ! -s "$STATE_DIR/reruns" ]
}

@test "only runs at main's head or an open PR's count" {
    refused 10; refused 11
    listed proj "$(failed_run 10 | jq -c '.headSha = "old"')" "$(failed_run 11 | jq -c '.headSha = "sha"')"
    pr 7 BLOCKED "$(check CI 11)"
    tick
    [ "${!CI_REFUSED_RUNS[*]}" = "proj/11" ]
}

@test "one run is probed per interval, the least re-run one; a refused probe re-runs nothing else" {
    refused 10; refused 11
    listed proj "$(failed_run 10 3)" "$(failed_run 11 2)"
    tick
    [ "$(cat "$STATE_DIR/reruns")" = "proj 11 --failed" ]
    tick; tick
    [ "$(lines reruns)" -eq 1 ]
    [[ "$(cat "$STATE_DIR/ci-refused/probe")" == *" done" ]]

    echo "proj 11 $(( $(date +%s) - 14401 )) done" > "$STATE_DIR/ci-refused/probe"
    tick
    [ "$(lines reruns)" -eq 2 ]
}

@test "once a probed job gets a runner the rest are re-run, without another alert" {
    local now; now=$(date +%s)
    refused 10; refused 20
    listed proj "$(failed_run 10 1 $((now - 60)))"; listed other "$(failed_run 20 1 $((now - 60)))"
    tick
    [ "$(cat "$STATE_DIR/reruns")" = "other 20 --failed" ]

    jobs 20 "$(job 205 "" 7 2 "$(iso $((now + 5)))")"
    listed other
    tick
    [ "$(tail -n +2 "$STATE_DIR/reruns")" = "proj 10 --failed" ]
    [ "$(lines ntfy)" -eq 1 ]
    [ ! -e "$STATE_DIR/ci-refused/alerted" ]

    # Refused again after the recovery: a new episode.
    listed proj "$(failed_run 10 2 $((now + 3600)))"
    tick
    [ "$(lines ntfy)" -eq 2 ]
}

@test "a job that ran before the probe is no sign that jobs start again" {
    refused 10; listed proj "$(failed_run 10)"
    echo "proj 10 $(date +%s) pending" > "$STATE_DIR/ci-refused/probe"
    jobs 10 "$(job 100 success 7 1 2026-12-25T09:00:00Z)" "$(job 101 failure 0)"
    tick
    [ ! -e "$STATE_DIR/ci-refused/started" ]
}

@test "a run GitHub will not re-run is reported once; a rate limit is retried" {
    refused 10; listed proj "$(failed_run 10 1 $(( $(date +%s) - 60 )))"
    date +%s > "$STATE_DIR/ci-refused/started"
    RERUN_ERROR="run 10 cannot be rerun; API rate limit exceeded" tick
    [ ! -s "$STATE_DIR/ntfy" ]
    RERUN_ERROR="run 10 cannot be rerun; created over a month ago" tick
    [ "$(grep -c 'need a new commit' "$STATE_DIR/ntfy")" -eq 1 ]
    RERUN_ERROR="run 10 cannot be rerun; created over a month ago" tick
    [ "$(grep -c 'need a new commit' "$STATE_DIR/ntfy")" -eq 1 ]
    # It no longer mutes the project's stall alerts.
    [ -z "${CI_REFUSED_PROJECTS[proj]:-}" ]
}
