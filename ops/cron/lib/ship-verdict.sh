#!/usr/bin/env bash
# The no-PR verdict line an archon-ship run ends with, shared by
# lib/settle-ship-outcome.sh (which records it on the issue) and
# lib/ship-breaker.sh (which counts the run).
#
#   source "$SCRIPT_DIR/lib/ship-verdict.sh"
#   [[ "$line" =~ $VERDICT_RE ]]       # a no-PR verdict
#   verdict_is_placeholder "$line"     # 0 when its reason is placeholder junk
#   ship_verdict_line "$result_json" "$decision" ...  # v0.18 result -> that line
#
# 2026-10-18/20 (filmduel #814, musenmingle #348): triage__triage returned "test"
# in every structured-output field, so the run printed "Not done: blocked on
# test. test". Settle took it as a real verdict, parked the issue and filed a
# Lachesis question an author had to answer by hand, and the run DB recorded the
# run as completed, which reset the breaker. A placeholder verdict is treated as
# a crashed run instead (#209): settle leaves it alone, the breaker counts it.

[ -n "${_SHIP_VERDICT_SH:-}" ] && return 0
_SHIP_VERDICT_SH=1

# Archon v0.12 (ship tail scripts/outcome.ts) reworded the stops. "No delivery
# needed: " (triage NO_ACTION) is unchanged; "No delivery started: " is gone and
# its cases now read "Not done: " (triage BLOCKED or needing contract work, an
# inconclusive investigation, planning stopped on a person's call) or "No work
# owed in this repository: " (the investigation refuted the report). Those park
# as "No delivery started" did (only "No delivery needed" can close) instead of
# matching nothing and being re-queued by unstick_stale.
VERDICT_RE='^(No delivery (needed|started)|Not done|No work owed in this repository): '
# The stop for a run that found its issue blocked: settle defers it to the
# blocker, and pickup holds the issue an hour after one (#306).
VERDICT_BLOCKED='Not done: blocked on '
# outcome.ts's plan-level stop: planning stopped on a call it would not make.
PLAN_STOP='Not done: planning stopped on calls only a person can make'
# outcome.ts's split stop: triage routed the item `split`. Settle files its
# pieces itself (settle_route_split, #421).
SHIP_SPLIT_STOP='Not done: triage judged that the item cannot be built as one work item'

SHIP_VERDICT_STOCK_WORDS='test|tests|testing|todo|tbd|fixme|placeholder|dummy|lorem|ipsum|xxx|foo|bar|baz|null|none|undefined|n|a|na'

# verdict_reason <verdict> — the run's own text after the verdict's fixed
# prefix ("No work owed in this repository: ", "Not done: blocked on ").
verdict_reason() {
  local reason=$1
  [[ "$1" =~ $VERDICT_RE ]] && reason=${1#"${BASH_REMATCH[0]}"}
  printf '%s' "${reason#"${VERDICT_BLOCKED#Not done: }"}"
}

# verdict_is_placeholder <verdict line> — 0 when the line is a verdict whose
# reason names no #ref and carries at most one distinct word outside
# SHIP_VERDICT_STOCK_WORDS: empty, stock words, or one value repeated in every
# field. The stripped phrases are the fixed wording of stopped() in the pack's
# ship/scripts/outcome.ts; if the pack rewords them they stay in the reason,
# which only makes this check stricter.
verdict_is_placeholder() {
  local reason words
  [[ "$1" =~ $VERDICT_RE ]] || return 1
  reason=$(verdict_reason "$1")
  reason=${reason#"$SHIP_UNSTATED_BLOCKER".}
  reason=${reason#the work item needs contract work before a run can start.}
  reason=${reason#the investigation was inconclusive.}
  reason=${reason#"${PLAN_STOP#Not done: }".}
  reason=${reason#"${SHIP_SPLIT_STOP#Not done: }, so the factory files its current pieces as sub-issues."}
  [[ "$reason" =~ \#[0-9] ]] && return 1
  words=$(tr '[:upper:]' '[:lower:]' <<<"$reason" | tr -cs 'a-z0-9' '\n' \
    | grep -vxE "$SHIP_VERDICT_STOCK_WORDS" | sort -u | grep -c .)
  [ "$words" -le 1 ]
}

# ── Archon v0.18 results (#410) ─────────────────────────────────────────────
# From Archon 0.15 the ship ending is typed and its verdict text is gone. The
# archon-ship workflow returns the archon-build block's `report` node
# (.archon/workflows/sdlc/ship/archon-ship.yaml `returns: { node: build, ... }`),
# which relays build__outcome (.archon/workflows/sdlc/build-route/scripts/
# outcome.ts) unchanged: {delivered, pr_url, reason, summary}, where a run that
# delivered nothing has a typed `reason` and the deciding node's own summary,
# with no "No delivery needed:"/"Not done:" prefix, no blocked_reason, no
# planner questions and no "Report:" path. ship_verdict_line puts the v0.14
# verdict line back together from it, so settle and the breaker keep matching
# VERDICT_RE and everything after it unchanged. It is the one place that knows
# both formats.
#
# Why no delivery ran (outcome.ts `type Stop`). `ask` is also a delivery reason
# (deliver/scripts/round.ts): the stop is the one with no pull request.
SHIP_STOP_REASONS='no_action|blocked|needs_contract|split|refuted|not_rooted|ask'
# A delivery that ran, ready or not (deliver/scripts/round.ts `Ended`,
# deliver/scripts/outcome.ts `round_cap`), or a node failure (.shared/pr.ts
# RUN_FAILED and PR_CREATE_UNRESOLVED, .shared/scripts/report.ts). These carry
# deliver's own summary, as in v0.14, so they are read exactly as before.
SHIP_DELIVERY_REASONS='delivered|implement_blocked|review_open|threads_open|simplify_open|replan|ask|ci_pr_caused|ci_other|round_cap|failed|pr_create_unresolved'
# What a blocked stop says when its triage decision could not be read.
SHIP_UNSTATED_BLOCKER='a blocker the run did not record'
# The verdict prefix for a run whose result settle cannot read. It parks the
# issue and asks the owner (lib/settle-ship-outcome.sh), never re-queues it.
SHIP_UNREAD_RESULT='Not done: settle could not read this run'\''s result'

# A production-setting reason that goes on after the form's own period.
# shellcheck disable=SC2016  # literal backticks
SHIP_SETTING_MORE_RE='^(a confirmed production setting: `[^`]+` = `[^`]+`; merged: #[0-9]+(, #[0-9]+)*)\.[[:space:]]*([^[:space:]].*)$'

# ship_verdict_line <result-json> [<triage-decision-json>] [<open-questions-json>] [<report-dir>]
# The no-PR verdict an archon-ship result stands for, printed as the v0.14
# outcome.ts line (it may run onto further lines, then "Report: <path>" when
# <report-dir> is given). The triage decision (triage__triage's
# output.decision) supplies a blocked stop's blocked_reason; the planner's
# open_questions (planned__plan's output) are listed under an `ask` stop.
#   0  a verdict: a v0.14 summary as it is, or a v0.18 stop rebuilt
#   1  no verdict: a delivery, ready or not, whose summary is no verdict line,
#      a result naming a pull request, or the v0.11 shape with no reason
#      (v0.14 read these the same way: the caller keeps its own handling)
#   2  a result it cannot read (not JSON, no boolean `delivered`, or a reason
#      neither engine emits with no pull request): prints a SHIP_UNREAD_RESULT line saying why, for
#      the caller to park on. It is never mistaken for "no verdict".
ship_verdict_line() {
  local result="$1" decision="${2:-}" questions="${3:-}" report_dir="${4:-}"
  local fields delivered reason pr_url summary line report blocked q
  if ! fields=$(jq -er 'select(type == "object" and (.delivered | type) == "boolean")
        | [(.delivered | tostring), (.reason // "" | tostring),
           (.pr_url // "" | tostring), (.summary // "" | tostring)] | @json' \
        <<<"$result" 2>/dev/null); then
    printf '%s: it is not a JSON object with a boolean "delivered".\n' "$SHIP_UNREAD_RESULT"
    return 2
  fi
  delivered=$(jq -r '.[0]' <<<"$fields")
  reason=$(jq -r '.[1]' <<<"$fields")
  pr_url=$(jq -r '.[2]' <<<"$fields")
  summary=$(jq -r '.[3]' <<<"$fields")
  [ "$delivered" = true ] && return 1
  # v0.14, and either engine's node-failure report ("Not done: a node failed").
  if [[ "$summary" =~ $VERDICT_RE ]]; then
    printf '%s\n' "$summary"
    return 0
  fi
  if [[ "$reason" =~ ^($SHIP_STOP_REASONS)$ ]] && { [ "$reason" != ask ] || [ -z "$pr_url" ]; }; then
    report=triage.md
    case "$reason" in
      no_action) line="No delivery needed: $summary" ;;
      blocked)
        blocked=$(jq -r 'if type == "object" then (.blocked_reason // "" | tostring) else "" end' \
          <<<"${decision:-null}" 2>/dev/null)
        [[ "$blocked" =~ [^[:space:]] ]] || blocked="$SHIP_UNSTATED_BLOCKER"
        # Settle reads the production-setting form (#455, FC_SETTING_RE) as the
        # whole reason when a period follows it: that period is the one added
        # below. More text after the form's own period is another blocker, so
        # join it with a semicolon, which that form does not accept.
        [[ "$blocked" =~ $SHIP_SETTING_MORE_RE ]] \
          && blocked="${BASH_REMATCH[1]}; ${BASH_REMATCH[3]}"
        line="${VERDICT_BLOCKED}${blocked}. $summary" ;;
      needs_contract) line="Not done: the work item needs contract work before a run can start. $summary" ;;
      split) line="${SHIP_SPLIT_STOP}, so the factory files its current pieces as sub-issues. $summary" ;;
      refuted) line="No work owed in this repository: $summary" report=investigation.md ;;
      not_rooted) line="Not done: the investigation was inconclusive. $summary" report=investigation.md ;;
      ask)
        q=$(jq -r 'if type == "array" then .[] | tostring | select(test("\\S")) | "- " + . else empty end' \
          <<<"${questions:-null}" 2>/dev/null)
        line="${PLAN_STOP}. $summary"$'\n'"${q:-- The planner named no question; read the plan.}"
        report=plan.md ;;
    esac
    # outcome.ts trimmed the line before it added the report path.
    line=$(sed -E 's/[[:space:]]+$//' <<<"$line")
    printf '%s\n' "$line"
    [ -n "$report_dir" ] && printf 'Report: %s/%s\n' "$report_dir" "$report"
    return 0
  fi
  [[ "$reason" =~ ^($SHIP_DELIVERY_REASONS)$ ]] && return 1
  # A pull request exists, so pr-maintenance owns the issue whatever the
  # reason (v0.12 printed `not_ready`), and a result with no reason at all is
  # the v0.11 shape, {delivered, summary}: both read as before.
  [ -n "$pr_url" ] && return 1
  [ -z "$reason" ] && return 1
  printf '%s: it delivered nothing, with reason "%s", which neither the v0.14 nor the v0.18 ship outcome emits. Its summary: %s\n' \
    "$SHIP_UNREAD_RESULT" "$reason" "${summary:-(none)}"
  return 2
}

# ship_run_db — the run DB of whichever user runs the factory (lib/run-as.sh).
# Under bats only an explicit ARCHON_DB counts: tests must never read the
# host's live DB.
ship_run_db() {
  if [ -n "${ARCHON_DB:-}" ]; then
    echo "$ARCHON_DB"
  elif [ -n "${BATS_TEST_FILENAME:-}" ]; then
    echo "/nonexistent/archon.db"
  elif [ "${ARCHON_RUN_AS:-asiri}" = archon ]; then
    echo "${ARCHON_HOME_DIR:-/mnt/ext-fast/archon-home}/.archon/archon.db"
  else
    echo "$HOME/.archon/archon.db"
  fi
}

# ship_run_transcript <run-log> — the run's transcript path, from the
# "[workflow] Transcript: <dir>/logs/<run-id>.jsonl" line both engines print
# at the start (cli workflow-run-output.ts workflowEventLine).
ship_run_transcript() {
  sed -nE 's#^\[workflow\] Transcript: (/.*/logs/[A-Za-z0-9-]+\.jsonl)[[:space:]]*$#\1#p' "$1" 2>/dev/null | tail -n 1
}

# ship_run_id <run-log> — the run's id, from its transcript path.
ship_run_id() {
  local t
  t=$(ship_run_transcript "$1")
  [ -n "$t" ] || return 1
  t=${t##*/}
  echo "${t%.jsonl}"
}

# ship_run_report_dir <run-log> — the run's artifacts directory
# (<workspace>/artifacts/runs/<run-id>, beside <workspace>/logs), when it
# exists.
ship_run_report_dir() {
  local t id dir
  t=$(ship_run_transcript "$1")
  [ -n "$t" ] || return 1
  id=${t##*/} id=${id%.jsonl}
  dir="${t%/logs/*}/artifacts/runs/$id"
  [ -d "$dir" ] || return 1
  echo "$dir"
}

# ship_run_node_output <run-id> <step>... — the newest completed output of the
# first of <step> the run DB holds for the run, as the node printed it (JSON
# for every node this file reads). Read-only; fails when the DB, the run or
# the node is not there.
ship_run_node_output() {
  local id="$1" db steps="" s out
  shift
  [[ "$id" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  for s in "$@"; do
    [[ "$s" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
    steps+="${steps:+, }'$s'"
  done
  [ -n "$steps" ] || return 1
  db=$(ship_run_db)
  [ -r "$db" ] || return 1
  out=$(sqlite3 -readonly "file:$db?mode=ro" "
    SELECT json_extract(e.data, '\$.node_output')
    FROM remote_agent_workflow_events e
    WHERE e.workflow_run_id = '$id' AND e.event_type = 'node_completed'
      AND e.step_name IN ($steps) AND json_valid(e.data)
    ORDER BY e.rowid DESC LIMIT 1;" 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# ship_log_json <run-log> <jq-filter> — the last JSON line of the run log
# that <jq-filter> (applied to each parsed line) yields a value for, as that
# value, compact. Node outputs reach the log as one JSON line each.
ship_log_json() {
  grep -E '^\{' "$1" 2>/dev/null \
    | jq -cR "fromjson? | select(type == \"object\") | $2" 2>/dev/null | tail -n 1
}

# ship_triage_decision <run-log> [<run-id>] — the run's triage decision
# (triage__triage output.decision), from the log, else the run DB.
ship_triage_decision() {
  local out
  out=$(ship_log_json "$1" 'select((.decision.contract | type) == "string") | .decision')
  if [ -z "$out" ] && [ -n "${2:-}" ]; then
    out=$(ship_run_node_output "$2" triage__triage \
      | jq -c 'select((.decision.contract | type) == "string") | .decision' 2>/dev/null)
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
}

# ship_plan_questions <run-log> [<run-id>] — the planner's open questions
# (planned__plan output.open_questions), from the log, else the run DB.
ship_plan_questions() {
  local out
  out=$(ship_log_json "$1" 'select((.open_questions | type) == "array" and (.ready | type) == "boolean") | .open_questions')
  if [ -z "$out" ] && [ -n "${2:-}" ]; then
    out=$(ship_run_node_output "$2" planned__plan \
      | jq -c 'select((.open_questions | type) == "array") | .open_questions' 2>/dev/null)
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
}
