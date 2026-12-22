#!/usr/bin/env bash
# How a PR's checks stand, read from `gh pr view --json statusCheckRollup`.
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/check-runs.sh"
#   view=$(gh pr view "$pr" --json statusCheckRollup)
#   checks_green "$view" && ...
#   failed_check_names "$view"
#
# A rerun, or a run a newer push cancelled, leaves the earlier run in the
# rollup; only the newest says how the check stands (#414). A check is its
# workflow and name: a job named like one in another workflow is another
# check, so one workflow's rerun cannot hide another's failure.

# Guard against being sourced more than once.
[ -n "${_ARCHON_CHECK_RUNS_SH:-}" ] && return 0
_ARCHON_CHECK_RUNS_SH=1

# A run not finished yet outranks every finished one: a rerun GitHub has
# queued but not started has no startedAt (gh prints the zero time), so
# ordering by startedAt alone would let the run it replaces speak for the check.
_NEWEST_CHECK_RUNS_JQ='def newest_check_runs:
  (.statusCheckRollup // [])
  | group_by([.workflowName // "", .name // .context // ""])
  | map(max_by([(.conclusion // .state // "") == "", .startedAt // ""]));'

# checks_green <view-json> — exit 0 when there is at least one check and the
# newest run of every one concluded success, neutral or skipped; 1 when not;
# another status when the view cannot be parsed.
checks_green() {
  printf '%s' "$1" | jq -e "$_NEWEST_CHECK_RUNS_JQ"'
    [newest_check_runs[] | ((.conclusion // .state // "") | ascii_upcase)]
    | length > 0 and all(IN("SUCCESS", "NEUTRAL", "SKIPPED"))' >/dev/null 2>&1
}

# failed_check_names <view-json> — the names of the checks whose newest run
# concluded failed, one per line, as GitHub reports them. A check still running
# is neither green nor failed.
failed_check_names() {
  printf '%s' "$1" | jq -r "$_NEWEST_CHECK_RUNS_JQ"'
    newest_check_runs[]
    | select((.conclusion // .state // "") | ascii_upcase
             | IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE"))
    | (.name // .context // "")' 2>/dev/null
}

# checks_but_scope <view-json> — every check other than unsafe-change (or the
# legacy safe-change), which failed by definition on a PR that gate holds, by
# the newest run of each: green (success, neutral or skipped), failed, pending,
# or none. Only a green one can be reviewed by held-pr-review.sh, so
# pr-maintenance holds no other.
checks_but_scope() {
  printf '%s' "$1" | jq -r "$_NEWEST_CHECK_RUNS_JQ"'
    [newest_check_runs[] | select((.name // .context // "") | IN("unsafe-change", "safe-change") | not)
     | ((.conclusion // .state // "") | ascii_upcase)]
    | if length == 0 then "none"
      elif all(IN("SUCCESS", "NEUTRAL", "SKIPPED")) then "green"
      elif any(IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE")) then "failed"
      else "pending" end' 2>/dev/null
}
