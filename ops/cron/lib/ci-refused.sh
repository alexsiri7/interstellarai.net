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
#   1  not refused: at least one failure is a real one, or nothing failed
#   2  could not be read: wait for the next tick, it is neither red nor refused

# Guard against being sourced more than once.
[ -n "${_ARCHON_CI_REFUSED_SH:-}" ] && return 0
_ARCHON_CI_REFUSED_SH=1

# shellcheck source=check-runs.sh
source "$(dirname "${BASH_SOURCE[0]}")/check-runs.sh"

# "The job was not started because recent account payments have failed or your
# spending limit needs to be increased. ..."
CI_REFUSED_RE='job was not started because.*(payments have failed|spending limit|billing)'

# Verdict per "<owner/repo>/<run id>", for the life of the process.
declare -gA _CI_REFUSED=()

# _ci_jobs <owner/repo> <run id> [<attempt>] — the jobs array of that attempt,
# the latest by default.
_ci_jobs() {
  gh api "repos/$1/actions/runs/$2/${3:+attempts/$3/}jobs?per_page=100" 2>/dev/null \
    | jq -ce '.jobs | arrays' 2>/dev/null
}

# _ci_jobs_refused <owner/repo> <jobs json>. A job that got a runner or ran a
# step settles it before any annotation is read.
_ci_jobs_refused() {
  local ids id messages
  ids=$(jq -r '[.[] | select(.conclusion | IN("failure", "timed_out"))]
    | if any(.[]; ((.steps // []) | length) > 0 or (.runner_id // 0) > 0) then empty else .[].id end' <<<"$2") || return 2
  [ -n "$ids" ] || return 1
  for id in $ids; do
    messages=$(gh api "repos/$1/check-runs/$id/annotations" 2>/dev/null \
      | jq -re 'arrays | map(.message // "") | join(" ")' 2>/dev/null) || return 2
    grep -qiE "$CI_REFUSED_RE" <<<"$messages" || return 1
  done
}

# ci_run_refused <owner/repo> <run id>. An unfinished re-run is judged by the
# attempt before it: until it finishes, the refusal still stands. Call it
# directly, not in $( ), or the cached verdict is lost.
ci_run_refused() {
  local key="$1/$2" jobs previous rc=0
  if [ -z "${_CI_REFUSED[$key]:-}" ]; then
    jobs=$(_ci_jobs "$1" "$2") || rc=2
    if [ "$rc" = 0 ]; then
      previous=$(jq -r 'if any(.[]; .status != "completed") then (map(.run_attempt // 1) | max) - 1 else 0 end' <<<"$jobs") || rc=2
    fi
    if [ "$rc" = 0 ] && [ "$previous" -gt 0 ]; then
      jobs=$(_ci_jobs "$1" "$2" "$previous") || rc=2
    fi
    if [ "$rc" = 0 ]; then
      _ci_jobs_refused "$1" "$jobs" || rc=$?
    fi
    _CI_REFUSED[$key]=$rc
  fi
  return "${_CI_REFUSED[$key]}"
}

# ci_view_refused <owner/repo> <view-json> — the same for a PR's
# {statusCheckRollup}. Judges the failed checks other than the scope gate
# (unsafe-change, legacy safe-change); with none, the failed scope checks; with
# none, the pending ones, which may be re-runs of refused runs. One failure that
# is real, or that is no Actions run of this repo, makes it 1.
ci_view_refused() {
  local ids id rc verdict=0
  ids=$(jq -r --arg runs "https://github.com/$1/actions/runs/" "$_NEWEST_CHECK_RUNS_JQ"'
    def outcome: (.conclusion // .state // "") | ascii_upcase;
    [newest_check_runs[]] as $all
    | [$all[] | select(outcome | IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE"))] as $failed
    | [$failed[] | select((.name // .context // "") | IN("unsafe-change", "safe-change") | not)] as $build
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
  view=$(gh pr view "$2" --repo "alexsiri7/$1" --json statusCheckRollup 2>/dev/null) || return 2
  ci_view_refused "alexsiri7/$1" "$view"
}
