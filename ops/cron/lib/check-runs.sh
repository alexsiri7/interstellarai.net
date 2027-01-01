#!/usr/bin/env bash
# How a PR's checks stand, read from `gh pr view --json statusCheckRollup`, and
# whether main's do (main_checks_green, which reads GitHub itself).
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/check-runs.sh"
#   view=$(gh pr view "$pr" --json statusCheckRollup)
#   checks_green "$view" && ...
#   failed_check_names "$view"
#   main_head=$(main_checks_green alexsiri7/reli) && ...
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
  | map(max_by([(.conclusion // .state // "") == "", .startedAt // ""]));
def outcome: (.conclusion // .state // "") | ascii_upcase;
def failed_outcome: outcome
  | IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE");
def scope_check: (.name // .context // "") | IN("unsafe-change", "safe-change");
def only_scope_check_failed:
  ([newest_check_runs[] | select(scope_check | not)]
    | length > 0 and all(outcome | IN("SUCCESS", "NEUTRAL", "SKIPPED")))
  and ([newest_check_runs[] | select(scope_check)] | any(failed_outcome));'

# checks_green <view-json> — exit 0 when there is at least one check and the
# newest run of every one concluded success, neutral or skipped; 1 when not;
# another status when the view cannot be parsed.
checks_green() {
  printf '%s' "$1" | jq -e "$_NEWEST_CHECK_RUNS_JQ"'
    [newest_check_runs[] | outcome]
    | length > 0 and all(IN("SUCCESS", "NEUTRAL", "SKIPPED"))' >/dev/null 2>&1
}

# failed_check_names <view-json> — the names of the checks whose newest run
# concluded failed, one per line, as GitHub reports them. A check still running
# is neither green nor failed.
failed_check_names() {
  printf '%s' "$1" | jq -r "$_NEWEST_CHECK_RUNS_JQ"'
    newest_check_runs[]
    | select(failed_outcome)
    | (.name // .context // "")' 2>/dev/null
}

# checks_but_scope <view-json> — every check other than unsafe-change (or the
# legacy safe-change), which failed by definition on a PR that gate holds, by
# the newest run of each: green (success, neutral or skipped), failed, pending,
# or none. Only a green one can be reviewed by held-pr-review.sh, so
# pr-maintenance holds no other.
checks_but_scope() {
  printf '%s' "$1" | jq -r "$_NEWEST_CHECK_RUNS_JQ"'
    [newest_check_runs[] | select(scope_check | not)]
    | if length == 0 then "none"
      elif all(outcome | IN("SUCCESS", "NEUTRAL", "SKIPPED")) then "green"
      elif any(failed_outcome) then "failed"
      else "pending" end' 2>/dev/null
}

# scope_check_failed <view-json> — exit 0 when the newest run of unsafe-change
# (or legacy safe-change) concluded failed; 1 when not; another status when the
# view cannot be parsed.
scope_check_failed() {
  printf '%s' "$1" | jq -e "$_NEWEST_CHECK_RUNS_JQ"'
    [newest_check_runs[] | select(scope_check)]
    | any(failed_outcome)' >/dev/null 2>&1
}

# main_checks_green <owner/repo> — print main's head SHA and exit 0 when every
# check main's branch protection requires is present and green there. A repo that
# requires none needs all its checks green, and at least one. Exit 1 when not, 2
# when the requirements or the checks cannot be read.
main_checks_green() {
  local required reply view rc=0
  required=$(gh api "repos/$1/branches/main" 2>/dev/null \
    | jq -ce '.protection.required_status_checks.contexts | arrays' 2>/dev/null) || return 2
  # shellcheck disable=SC2016 # GraphQL variables, not the shell's
  reply=$(gh api graphql -f owner="${1%%/*}" -f name="${1#*/}" -f query='
    query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) {
      ref(qualifiedName: "refs/heads/main") { target { ... on Commit { oid statusCheckRollup {
        contexts(first: 100) { pageInfo { hasNextPage } nodes {
          ... on CheckRun { name conclusion startedAt checkSuite { workflowRun { workflow { name } } } }
          ... on StatusContext { context state } } } } } } } } }' 2>/dev/null) || return 2
  view=$(printf '%s' "$reply" | jq -ce --argjson required "$required" '
    .data.repository.ref.target
    | select(.oid | type == "string")
    | .statusCheckRollup.contexts as $contexts
    | select($contexts.pageInfo.hasNextPage | not)
    | {oid, statusCheckRollup: [$contexts.nodes[]?
        | {workflowName: .checkSuite.workflowRun.workflow.name, name, context, conclusion, state, startedAt}
        | select($required == [] or ((.name // .context) | IN($required[])))]}
    | .missing = $required - [.statusCheckRollup[] | .name // .context]' 2>/dev/null) || return 2
  printf '%s' "$view" | jq -e '.missing == []' >/dev/null || return 1
  checks_green "$view" || rc=$?
  case "$rc" in 0) ;; 1) return 1 ;; *) return 2 ;; esac
  printf '%s' "$view" | jq -r .oid
}
