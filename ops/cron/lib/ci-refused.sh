#!/usr/bin/env bash
# Whether a failed GitHub Actions run failed only because GitHub refused to
# start its jobs over the account's billing or spending limit (#590). No code
# ran, so such a run is not a red build.
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/ci-refused.sh"
#   rc=0; ci_pr_refused reli 12 || rc=$?
#
# Every function here answers with its exit status:
#   0  refused: every failed job never started, and its annotation says why
#      (ci_run_blocked: that much of the attempt judged, whatever ran before it)
#   1  not refused: at least one failure is a real one, or nothing failed
#   2  could not be read: wait for the next tick, it is neither red nor refused

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

# Guard against being sourced more than once.
[ -n "${_ARCHON_CI_REFUSED_SH:-}" ] && return 0
_ARCHON_CI_REFUSED_SH=1

# shellcheck source=check-runs.sh
source "$(dirname "${BASH_SOURCE[0]}")/check-runs.sh"

# "The job was not started because recent account payments have failed or your
# spending limit needs to be increased. ..."
CI_REFUSED_RE='job was not started because.*(payments have failed|spending limit|billing)'

# "<blocked> <refused>", the exit statuses of ci_run_blocked and ci_run_refused,
# per "<owner/repo>/<run id>", for the life of the process.
declare -gA _CI_REFUSED=()

_CI_JOBS_JQ='def failed: .conclusion | IN("failure", "timed_out");
def ran: ((.steps // []) | length) > 0 or (.runner_id // 0) > 0;
def attempt: .run_attempt // 1;'

# _ci_jobs <owner/repo> <run id> latest|all — the jobs array of the run's latest
# attempt, or of every attempt.
_ci_jobs() {
  gh api "repos/$1/actions/runs/$2/jobs?filter=$3&per_page=100" --paginate 2>/dev/null \
    | jq -sce '[.[].jobs | arrays] | add | arrays' 2>/dev/null
}

# _ci_jobs_refused <owner/repo> <jobs json>. A job that got a runner or ran a
# step settles it before any annotation is read.
_ci_jobs_refused() {
  local ids id messages
  ids=$(jq -r "$_CI_JOBS_JQ"'
    [.[] | select(failed)] | if any(.[]; ran) then empty else .[].id end' <<<"$2") || return 2
  [ -n "$ids" ] || return 1
  for id in $ids; do
    messages=$(gh api "repos/$1/check-runs/$id/annotations" 2>/dev/null \
      | jq -re 'arrays | map(.message // "") | join(" ")' 2>/dev/null) || return 2
    grep -qiE "$CI_REFUSED_RE" <<<"$messages" || return 1
  done
}

# _ci_run_judge <owner/repo> <run id>: fill _CI_REFUSED.
# "real" names the jobs whose newest execution, over every attempt, failed: the
# code's failure, whatever a refused re-run of it says later. A job name can
# repeat within an attempt; there a failure speaks for it.
# "judged" is the newest attempt that finished or in which a job already failed:
# until then the refusal before a re-run stands. A failure in it that a running
# re-run has since passed is left out.
_ci_run_judge() {
  local key="$1/$2" jobs facts blocked=0 refused
  [ -z "${_CI_REFUSED[$key]:-}" ] || return 0
  if jobs=$(_ci_jobs "$1" "$2" all) && facts=$(jq -c "$_CI_JOBS_JQ"'
      ([.[] | select(.conclusion == "success" or (failed and ran))]
       | group_by(.name) | map(max_by([attempt, failed]) | select(failed) | .name)) as $real
      | {real: ($real != []),
         judged: (group_by(attempt)
                  | map(select(all(.[]; .status == "completed") or any(.[]; failed))) | last // []
                  | map(select((failed and ran | not) or (.name | IN($real[])))))}' <<<"$jobs" 2>/dev/null); then
    _ci_jobs_refused "$1" "$(jq -c .judged <<<"$facts")" || blocked=$?
    refused=$blocked
    if [ "$(jq .real <<<"$facts")" = true ]; then refused=1; fi
  else
    blocked=2 refused=2
  fi
  _CI_REFUSED[$key]="$blocked $refused"
}

# ci_run_blocked <owner/repo> <run id>: whether GitHub refused the run's newest
# attempt (while one runs with no failed job yet: the one before it), so it is
# worth re-running once jobs start, whatever an earlier attempt found.
# ci_run_refused: whether that is also all that is wrong with it. Call them
# directly, not in $( ), or the cached verdict is lost.
ci_run_blocked() {
  _ci_run_judge "$1" "$2"
  return "${_CI_REFUSED["$1/$2"]% *}"
}
ci_run_refused() {
  _ci_run_judge "$1" "$2"
  return "${_CI_REFUSED["$1/$2"]#* }"
}

# ci_view_refused <owner/repo> <view-json> — the same for a PR's
# {statusCheckRollup}. Judges the failed checks other than the scope gate
# (unsafe-change, legacy safe-change); with none, the failed scope checks; with
# none, the pending ones, which may be re-runs of refused runs. One failure that
# is real, or that is no Actions run of this repo, makes it 1.
ci_view_refused() {
  local ids id rc verdict=0
  ids=$(jq -r --arg runs "https://github.com/$1/actions/runs/" "$_NEWEST_CHECK_RUNS_JQ"'
    newest_check_runs as $all
    | [$all[] | select(failed_outcome)] as $failed
    | [$failed[] | select(scope_check | not)] as $build
    | if $build != [] then $build
      elif $failed != [] then $failed
      else [$all[] | select(outcome | IN("", "PENDING", "EXPECTED"))] end
    | map((.detailsUrl // .targetUrl // "")
          | if startswith($runs) then (ltrimstr($runs) | capture("^(?<id>[0-9]+)").id) else "-" end)
    | unique | .[]' <<<"$2" 2>/dev/null) || return 2
  [ -n "$ids" ] || return 1
  for id in $ids; do
    [ "$id" != - ] || return 1
    rc=0
    ci_run_refused "$1" "$id" || rc=$?
    [ "$rc" != 1 ] || return 1
    [ "$rc" = 0 ] || verdict=2
  done
  return "$verdict"
}

# ci_pr_refused <project> <PR number>
ci_pr_refused() {
  local view
  view=$(gh pr view "$2" --repo "$(project_repo "$1")" --json statusCheckRollup 2>/dev/null) || return 2
  ci_view_refused "$(project_repo "$1")" "$view"
}
