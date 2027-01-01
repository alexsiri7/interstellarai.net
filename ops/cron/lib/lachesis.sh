#!/usr/bin/env bash
# Lachesis, the planner, from the cron scripts: its switches and one MCP call.
#
#   source "$SCRIPT_DIR/lib/lachesis.sh"
#   lachesis_pickup_enabled && json=$(lachesis_call next_issue '{}')
#
# Switches, off unless the owner turns them on, outside this repo so archon
# cannot (same shape as lib/main-account.sh's ARCHON_MAIN_ACCOUNT):
#   $LACHESIS_PICKUP_FLAG (default ~/.config/archon-cron/lachesis-pickup), one line
#   LACHESIS_PICKUP=on
# With it on, issue-pickup takes its work from Lachesis next_issue instead of
# the archon:queued label scan, and every wait for the author is a Lachesis
# question (interstellarai.net #157). Off, or under bats without
# LACHESIS_FLAG_TEST, nothing here changes what the factory does.
#
# A second switch routes every archon launch to the Claude account Lachesis
# route_run names (interstellarai.net #156; lib/quota-pause.sh):
#   $LACHESIS_ROUTE_FLAG (default ~/.config/archon-cron/lachesis-route), one line
#   LACHESIS_ROUTE=on
#
# lachesis_call runs lib/lachesis_call.py with the factory token
# (LACHESIS_FACTORY_TOKEN, read from Doppler on its own through lib/secrets.sh:
# the rest of the store never reaches the environment of the archon runs these
# scripts start). LACHESIS_CALL_CMD replaces it in tests.

[ -n "${_LACHESIS_SH:-}" ] && return 0
_LACHESIS_SH=1

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

# shellcheck source=secrets.sh
source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"

LACHESIS_PICKUP_FLAG="${LACHESIS_PICKUP_FLAG:-$HOME/.config/archon-cron/lachesis-pickup}"
LACHESIS_ROUTE_FLAG="${LACHESIS_ROUTE_FLAG:-$HOME/.config/archon-cron/lachesis-route}"
LACHESIS_STATE_DIR="${LACHESIS_STATE_DIR:-$HOME/.local/state/archon-cron/lachesis}"

# jq: account_usable — a read_fuel account that may take ordinary work now:
# current, not paused, within its pace and not down to its reserve. Shared by
# issue-pickup's second runs and the spare audit sweep.
# shellcheck disable=SC2034  # read by the sourcing scripts
LACHESIS_ACCOUNT_USABLE_JQ='def account_usable: .current == true and .paused == false
  and .within_pace == true and .only_reserve_left == false;'

# lachesis_flag_on <file> <VAR> — true when <file>'s last VAR= line says on.
# Under bats the host's files are ignored unless the test sets LACHESIS_FLAG_TEST.
lachesis_flag_on() {
  [ -n "${BATS_TEST_FILENAME:-}" ] && [ -z "${LACHESIS_FLAG_TEST:-}" ] && return 1
  [ -r "$1" ] || return 1
  [ "$(sed -nE "s/^[[:space:]]*$2=[\"']?([a-z]+)[\"']?[[:space:]]*(#.*)?\$/\\1/p" "$1" | tail -n 1)" = on ]
}

lachesis_pickup_enabled() { lachesis_flag_on "$LACHESIS_PICKUP_FLAG" LACHESIS_PICKUP; }
lachesis_route_enabled() { lachesis_flag_on "$LACHESIS_ROUTE_FLAG" LACHESIS_ROUTE; }

# lachesis_release_issue <repo> <issue> — drop archon:in-progress so the issue
# runs again (with pickup off, re-queued as archon:queued: the label scan sees
# nothing else) and set requeue_note to say how; false when GitHub refused the
# edit.
requeue_note=""
# shellcheck disable=SC2034  # requeue_note is read by the callers
lachesis_release_issue() {
  local -a relabel=(--remove-label "archon:in-progress")
  requeue_note="Lachesis next_issue decides when it runs again."
  if ! lachesis_pickup_enabled; then
    relabel+=(--add-label "archon:queued")
    requeue_note="Re-queued as archon:queued."
  fi
  gh issue edit "$2" --repo "$1" "${relabel[@]}" >/dev/null 2>&1
}

# lachesis_kind_for <workflow> — Lachesis's kind of work for an archon
# workflow, as route_run and report_usage take it (lachesis_report.py KINDS).
lachesis_kind_for() {
  case "$1" in
    archon-triage-issue) echo triage ;;
    archon-review|archon-smart-pr-review) echo review ;;
    archon-*-audit) echo audit ;;
    archon-architect|archon-architect-sweep) echo "spec work" ;;
    *) echo implementation ;;
  esac
}

# lachesis_token — LACHESIS_FACTORY_TOKEN from the environment, else the store.
lachesis_token() {
  if [ -n "${LACHESIS_FACTORY_TOKEN:-}" ]; then
    printf '%s' "$LACHESIS_FACTORY_TOKEN"
    return 0
  fi
  secret_get LACHESIS_FACTORY_TOKEN
}

# lachesis_call <tool> [json-arguments] — the tool's JSON on stdout. Exit 0 when
# it answered, 1 when it refused, 2 when Lachesis could not be reached (the
# reason on stderr either way).
lachesis_call() {
  if [ -n "${LACHESIS_CALL_CMD:-}" ]; then
    $LACHESIS_CALL_CMD "$@"
    return
  fi
  LACHESIS_FACTORY_TOKEN="$(lachesis_token)" \
    python3 -B "$(dirname "${BASH_SOURCE[0]}")/lachesis_call.py" "$@"
}

# lachesis_ask <project> <issue> <question> [context] [default] [wait_days]
#   [option...] — record a question for the author blocking
# <owner>/<project>#<issue> (ask_question, kind clarification): Lachesis
# posts it, with the context, as a comment on the issue and labels it
# needs-author, so next_issue passes over the issue until the author answers.
# A default (#237) is taken after wait_days (Lachesis's own default when
# empty) unless the author answers first; options are the answers offered.
# Each is sent only when given. True when the question was recorded.
lachesis_ask() {
  local project="$1" issue="$2" question="$3" context="${4:-}" default="${5:-}" wait_days="${6:-}" args
  shift $(( $# < 6 ? $# : 6 ))
  args=$(jq -nc --arg repo "$(project_repo "$project")" --argjson n "$issue" \
    --arg q "$question" --arg c "$context" --arg d "$default" --arg w "$wait_days" \
    '{repo: $repo, question: $q, kind: "clarification", asker: "factory",
      blocks: [$n], issue: $n, context: $c}
     + (if $d != "" then {default: $d} else {} end)
     + (if $w != "" then {wait_days: ($w | tonumber)} else {} end)
     + (if $ARGS.positional != [] then {options: $ARGS.positional} else {} end)' \
    --args "$@") || return 1
  lachesis_call ask_question "$args" >/dev/null
}

# lachesis_note <project> <issue> <text> [type] — record a note on
# <owner>/<project>#<issue> (add_note): by default a decision the factory
# took without asking. True when recorded.
lachesis_note() {
  local args
  args=$(jq -nc --arg repo "$(project_repo "$1")" --argjson n "$2" --arg t "$3" --arg ty "${4:-decision}" \
    '{repo: $repo, role: "factory", type: $ty, text: $t, issue: $n}') || return 1
  lachesis_call add_note "$args" >/dev/null
}

# lachesis_once <marker> <command...> — <command...>, unless <marker> exists;
# the marker is left (best effort) once it succeeds. True when it ran or had
# already run.
lachesis_once() {
  local marker="$1"; shift
  [ -e "$marker" ] && return 0
  "$@" || return 1
  mkdir -p "$LACHESIS_STATE_DIR" 2>/dev/null && : > "$marker"
  return 0
}

# lachesis_handoff <project> <issue> <key> <text> — record the handoff note a
# ship run leaves on its issue as it ends (#435), once per (project, issue,
# key): one run can be settled twice (its wrapper, then unstick_stale), and a
# marker in LACHESIS_STATE_DIR keeps that to one note. True when it is (or
# already was) recorded.
lachesis_handoff() {
  lachesis_once "$LACHESIS_STATE_DIR/handoff-$1-$2-$3" lachesis_note "$1" "$2" "$4" handoff
}

# lachesis_handoff_lines <project> <issue> — the first line of each of the
# newest LACHESIS_HANDOFF_MAX (default 3) handoff notes the factory left on
# <owner>/<project>#<issue> (list_notes, oldest first), one per line, with
# every "#" deleted: issue-pickup puts them on archon's command line, where the
# pgrep guards read the target as naming only its own "#N", one line per run.
# The first line is the note's pointer (lachesis_handoff's callers keep it
# free of "#"); the rest is for readers of Lachesis. False when the call fails.
# Both FastMCP list shapes are read, as in lachesis_repos.
LACHESIS_HANDOFF_MAX="${LACHESIS_HANDOFF_MAX:-3}"
lachesis_handoff_lines() {
  local out
  out=$(lachesis_call list_notes "$(jq -nc --arg repo "$(project_repo "$1")" --argjson n "$2" \
    '{repo: $repo, issue: $n}')" 2>/dev/null) || return 1
  jq -sr --argjson max "$LACHESIS_HANDOFF_MAX" \
    '[.[] | (if type == "array" then .[] else . end)
      | select(type == "object" and .type? == "handoff" and .role? == "factory")]
     | .[-$max:][] | .text // "" | tostring | split("\n")[0] | gsub("#"; "") | select(test("\\S"))' \
    <<<"$out" 2>/dev/null
}

# lachesis_repos — the <owner/repo> of every repository Lachesis list_repos
# lists, one per line, control characters replaced. False, with nothing on
# stdout, when the call fails. FastMCP returns the list either as one JSON array
# or as one JSON object per row, joined; both are read.
lachesis_repos() {
  local out
  out=$(lachesis_call list_repos '{}') || return 1
  jq -sr '.[] | (if type == "array" then .[] else . end) | .repo_name? // empty
    | select(type == "string") | gsub("[[:cntrl:]]"; "?")' <<<"$out"
}

# lachesis_registered <owner/repo> — true only when Lachesis lists the
# repository (case-insensitive). Any failure is false, so the caller asks the
# owner instead.
lachesis_registered() {
  lachesis_repos 2>/dev/null | grep -ixF -- "$1" >/dev/null
}

# lachesis_depend <project> <issue> <blocker> — record #<blocker> as blocking
# #<issue> (add_dependency, a native GitHub blocked_by link), so next_issue
# passes over #<issue> until #<blocker> closes. True when recorded.
lachesis_depend() {
  local args
  args=$(jq -nc --arg repo "$(project_repo "$1")" --argjson n "$2" --argjson b "$3" \
    '{repo: $repo, issue_number: $n, blocked_by_issue_number: $b}') || return 1
  lachesis_call add_dependency "$args" >/dev/null
}

# lachesis_wait_on <project> <issue> <question> <context> <owner/repo#N>... —
# record a question blocking <owner>/<project>#<issue> that waits on issues in
# other repositories (ask_question waits_on): Lachesis labels the issue
# needs-author and answers the question itself, releasing the issue, once every
# one of them is closed. No default: it waits on the issues, not on a person.
# True when recorded.
lachesis_wait_on() {
  local project="$1" issue="$2" question="$3" context="$4" args
  shift 4
  args=$(jq -nc --arg repo "$(project_repo "$project")" --argjson n "$issue" \
    --arg q "$question" --arg c "$context" \
    '{repo: $repo, question: $q, kind: "clarification", asker: "factory",
      blocks: [$n], issue: $n, context: $c,
      waits_on: [$ARGS.positional[] | capture("^(?<repo>.+)#(?<issue>[0-9]+)$")
                 | .issue |= tonumber]}' \
    --args "$@") || return 1
  lachesis_call ask_question "$args" >/dev/null
}

# lachesis_ask_marker <project> <issue> <key> — the marker lachesis_ask_once
# leaves once it has asked.
lachesis_ask_marker() {
  echo "$LACHESIS_STATE_DIR/asked-$1-$2-$3"
}

# lachesis_ask_once <project> <issue> <key> <question> [context] — lachesis_ask,
# once per (project, issue, key): a marker in LACHESIS_STATE_DIR keeps a
# question whose cause outlives its answer (a stranger's comment left in
# place) from being asked again every tick. True when it is (or already was)
# recorded.
lachesis_ask_once() {
  lachesis_once "$(lachesis_ask_marker "$1" "$2" "$3")" lachesis_ask "$1" "$2" "$4" "${5:-}"
}

# The factory's reads of next_issue, one per issue-pickup tick that asks
# (lachesis_next_record), so that a run of failures is a visible fault: from
# 2026-10-17 every tick's next_issue timed out and no issue was picked up for a
# day while pipeline-health and pipeline-status called the factory healthy.
#   $LACHESIS_NEXT_STATUS (default $LACHESIS_STATE_DIR/next-issue-status)
#   failures=<ticks in a row that could not read it>
#   last_ok=<epoch of the last read>   last_failed=<epoch of the last failure>
# A streak of LACHESIS_NEXT_FAIL_MAX (default 3) or more is a failure.
LACHESIS_NEXT_STATUS="${LACHESIS_NEXT_STATUS:-$LACHESIS_STATE_DIR/next-issue-status}"
LACHESIS_NEXT_FAIL_MAX="${LACHESIS_NEXT_FAIL_MAX:-3}"

# lachesis_status_get <status-file> <key> — a field of a key=value status
# file, empty if none.
lachesis_status_get() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

# lachesis_status_write <status-file> <key=value>... — replace the file with
# these fields. Best effort: a status file that cannot be written must never
# cost the tick its pickup.
lachesis_status_write() {
  local file="$1"; shift
  {
    mkdir -p "$(dirname "$file")" &&
      printf '%s\n' "$@" > "$file.tmp" &&
      mv "$file.tmp" "$file"
  } 2>/dev/null || true
}

# lachesis_next_status_get <key> — a field of the status file, empty if none.
lachesis_next_status_get() {
  lachesis_status_get "$LACHESIS_NEXT_STATUS" "$1"
}

# lachesis_next_record ok|failed — this tick's read of next_issue.
lachesis_next_record() {
  local now failures last_ok last_failed
  now=$(date +%s)
  failures=$(lachesis_next_status_get failures)
  last_ok=$(lachesis_next_status_get last_ok)
  last_failed=$(lachesis_next_status_get last_failed)
  if [ "$1" = ok ]; then
    failures=0 last_ok=$now
  else
    failures=$(( ${failures:-0} + 1 )) last_failed=$now
  fi
  lachesis_status_write "$LACHESIS_NEXT_STATUS" "failures=$failures" \
    "last_ok=${last_ok:-0}" "last_failed=${last_failed:-0}"
}

# shellcheck disable=SC2034  # LACHESIS_NEXT_PROBLEM is read by its callers
# lachesis_next_failing — true when the last LACHESIS_NEXT_FAIL_MAX or more
# ticks in a row could not read next_issue. Sets LACHESIS_NEXT_PROBLEM to say
# so, with when it last answered.
lachesis_next_failing() {
  local failures last_ok since
  failures=$(lachesis_next_status_get failures)
  LACHESIS_NEXT_PROBLEM=""
  [ "${failures:-0}" -ge "$LACHESIS_NEXT_FAIL_MAX" ] || return 1
  last_ok=$(lachesis_next_status_get last_ok)
  since="never recorded"
  [ "${last_ok:-0}" -gt 0 ] && since=$(date -d "@$last_ok" '+%F %H:%M' 2>/dev/null || echo "?")
  LACHESIS_NEXT_PROBLEM="Lachesis next_issue could not be read on $failures issue-pickup ticks in a row (last read: $since)"
  return 0
}

# Each repo's Lachesis pickup outcomes (lachesis_pickup_record), so that a repo
# whose ticks keep ending on a refused claim, or on an issue waiting for
# screening (#592), while eligible work may remain is a visible fault:
# interstellarai.net launched nothing from 2026-12-11 to 2026-12-17, every tick
# refusing the one issue next_issue offered it (#428).
#   $LACHESIS_STATE_DIR/pickup-<project>
#   refused_since=<epoch the streak began, 0 for none>
#   refusals=<ticks in the streak>   last_refused=<epoch of the last one>
#   reason=<the last refusal, one line>
# A streak of LACHESIS_PICKUP_STALL_H (default 24) hours that is still refusing
# is a stall.
LACHESIS_PICKUP_STALL_H="${LACHESIS_PICKUP_STALL_H:-24}"

# lachesis_pickup_record <project> picked|idle|refused [reason] — this tick's
# pickup on <project>: it launched, there was nothing eligible to launch, or
# the tick ended on a refused claim or a wait for screening. A launch or
# nothing to launch ends a streak. Best effort, as lachesis_next_record.
lachesis_pickup_record() {
  local file="$LACHESIS_STATE_DIR/pickup-$1" now since=0 refusals=0 last=0 reason=""
  now=$(date +%s)
  if [ "$2" = refused ]; then
    since=$(lachesis_status_get "$file" refused_since)
    [ "${since:-0}" -gt 0 ] || since=$now
    refusals=$(lachesis_status_get "$file" refusals)
    refusals=$(( ${refusals:-0} + 1 ))
    last=$now reason=$(tr '\n' ' ' <<<"${3:-}")
  fi
  lachesis_status_write "$file" "refused_since=$since" "refusals=$refusals" \
    "last_refused=$last" "reason=${reason% }"
}

# shellcheck disable=SC2034  # LACHESIS_PICKUP_PROBLEM is read by its callers
# lachesis_pickup_stalled <status-file> — true when the file's repo has had no
# launch for LACHESIS_PICKUP_STALL_H hours because every tick was refused,
# and its last tick (within 2 hours) still did. A streak left behind by a
# switch turned off or a project dropped is not one. Sets
# LACHESIS_PICKUP_PROBLEM to say so.
lachesis_pickup_stalled() {
  local project="${1##*/pickup-}" since refusals last now
  since=$(lachesis_status_get "$1" refused_since)
  last=$(lachesis_status_get "$1" last_refused)
  now=$(date +%s)
  LACHESIS_PICKUP_PROBLEM=""
  [ "${since:-0}" -gt 0 ] \
    && [ $(( now - since )) -ge $(( LACHESIS_PICKUP_STALL_H * 3600 )) ] \
    && [ $(( now - ${last:-0} )) -le 7200 ] || return 1
  refusals=$(lachesis_status_get "$1" refusals)
  LACHESIS_PICKUP_PROBLEM="$project: no issue picked up for $(( (now - since) / 3600 ))h: ${refusals:-?} ticks in a row ended on an issue it could not start (last: $(lachesis_status_get "$1" reason))"
  return 0
}
