#!/usr/bin/env bash
# Coding runs written by an Antigravity model: kept on record until their work
# merges, or is thrown away and redone by a trusted model.
#
#   source "$SCRIPT_DIR/lib/trials.sh"
#   trial_record <project> <issue> <branch> <model>   # the archon shim, at launch
#   trial_settle <project> <issue>                    # settle-ship-outcome, issue-pickup
#   trials_settle_project <project>                   # issue-pickup, every tick
#   trial_branch <project> <branch>                   # is this PR such a run's?
#   trial_discard_request <project> <branch> <why>    # it needs another model's hand
#   trial_failed_before <project> <issue>             # never offer it to a trial again
#
# The owner's rule (2026-12-28): a failed trial's result is discarded and
# another model does the work, so nothing is lost. The factory's ordinary
# paths do the opposite: Claude repairs a red or not-ready PR and merges it.
# On a trial that would merge work the model did not finish and count it as
# the model's success, and a blocked run would ask the author about an issue
# only the trial could not do. So wherever another model would have to change
# a trial's code, or its run ends without a PR its review calls ready, the
# trial is settled here instead: the outcome goes to Lachesis against the model
# (which gives the redo to a trusted one), the PR is closed with its branch
# kept, and the issue is released. Resolving a conflict with main is not a
# repair, and stays pr-maintenance's.
#
# One file per open trial, TRIAL_DIR/<project>--<issue>, of key=value lines: at
# (epoch), branch, model, and later discard (why) and reported. A run whose
# implement step never started (triage found nothing to do, a blocker, a Claude
# limit) was no trial: its record is dropped and the ordinary paths settle it.
# TRIAL_DIR/failed lists every "<project>#<issue>" a trial failed on.

[ -n "${_TRIALS_SH:-}" ] && return 0
_TRIALS_SH=1

# shellcheck source=lib/lachesis.sh
source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
# shellcheck source=lib/ship-verdict.sh
source "$(dirname "${BASH_SOURCE[0]}")/ship-verdict.sh"

TRIAL_DIR="${TRIAL_DIR:-$HOME/.local/state/archon-cron/trials}"
# How long a failure Lachesis does not take is retried before the issue is
# released without it. Its run is reported every 15 minutes (lachesis-report.sh).
TRIAL_REPORT_SECONDS="${TRIAL_REPORT_SECONDS:-7200}"
# A launch with no run in the DB after this long never started.
TRIAL_START_SECONDS="${TRIAL_START_SECONDS:-7200}"

_trial_log() { echo "$(date -Is) [trial] $*"; }
_trial_file() { printf '%s/%s--%s' "$TRIAL_DIR" "$1" "$2"; }
_trial_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1; }

trial_record() {
  local f tmp
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$2" =~ ^[0-9]+$ && "$3" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  mkdir -p "$TRIAL_DIR" 2>/dev/null || return 1
  f=$(_trial_file "$1" "$2")
  tmp=$(mktemp "$TRIAL_DIR/.new.XXXXXX" 2>/dev/null) || return 1
  printf 'at=%s\nbranch=%s\nmodel=%s\n' "$(date +%s)" "$3" "$4" > "$tmp" && mv -f "$tmp" "$f"
}

trial_failed_before() { grep -qxF "$1#$2" "$TRIAL_DIR/failed" 2>/dev/null; }

# _trial_of_branch <project> <branch> — the record of the open trial on it.
_trial_of_branch() {
  local f
  [ -n "$2" ] || return 1
  for f in "$TRIAL_DIR/$1"--*; do
    [ -f "$f" ] && [ "$(_trial_get "$f" branch)" = "$2" ] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

trial_branch() { _trial_of_branch "$1" "$2" >/dev/null; }

# trial_discard_request — true when the branch is an open trial's, which the
# next trials_settle_project then discards.
trial_discard_request() {
  local f
  f=$(_trial_of_branch "$1" "$2") || return 1
  [ -n "$(_trial_get "$f" discard)" ] || printf 'discard=%s\n' "${3//[$'\n\r']/ }" >> "$f"
}

# _trial_run <project> <branch> — "<id> <status> <coded 0|1> <finished epoch>"
# of the newest run on the branch, nothing when there is none; 2 when the DB
# cannot be read. <coded>: its implement step started.
_trial_run() {
  local db
  db=$(ship_run_db)
  [ -r "$db" ] || return 2
  sqlite3 -readonly -separator ' ' "file:$db?mode=ro" "
    SELECT r.id, r.status,
      EXISTS (SELECT 1 FROM remote_agent_workflow_events e
              WHERE e.workflow_run_id = r.id AND e.step_name LIKE '%implement\_\_implement%' ESCAPE '\\'),
      coalesce(strftime('%s', r.completed_at), 0)
    FROM remote_agent_workflow_runs r
    WHERE substr(r.working_path, -length('/$2')) = '/$2'
    ORDER BY r.started_at DESC, r.rowid DESC LIMIT 1;" 2>/dev/null || return 2
}

# trial_settle — 0 when the issue is an open or discarded trial's, so nothing
# else may settle it; 1 when it is not (or no longer) a trial.
trial_settle() {
  local project="$1" issue="$2" f branch at run rc id status coded finished result why="" pr pr_state
  f=$(_trial_file "$project" "$issue")
  [ -f "$f" ] || return 1
  branch=$(_trial_get "$f" branch); at=$(_trial_get "$f" at)
  rc=0; run=$(_trial_run "$project" "$branch") || rc=$?
  if [ "$rc" != 0 ]; then
    _trial_log "$project: #$issue — could not read its run from the archon DB, trying again next tick"
    return 0
  fi
  if [ -z "$run" ]; then
    [ $(( $(date +%s) - ${at:-0} )) -ge "$TRIAL_START_SECONDS" ] || return 0
    _trial_log "$project: #$issue — its run never started"
    rm -f "$f"; return 1
  fi
  read -r id status coded finished <<<"$run"
  case "$status" in completed|failed|cancelled) ;; *) return 0 ;; esac
  if [ "$coded" != 1 ]; then
    _trial_log "$project: #$issue — run $id ended before any code was written: not a trial"
    rm -f "$f"; return 1
  fi
  if ! pr=$(gh pr list --repo "alexsiri7/$project" --head "$branch" --state all --limit 1 \
      --json number,state --jq '.[] | "\(.number) \(.state)"' 2>/dev/null); then
    _trial_log "$project: #$issue — could not read its PR, trying again next tick"
    return 0
  fi
  read -r pr pr_state <<<"$pr"
  if [ "$pr_state" = MERGED ]; then
    _trial_log "$project: #$issue — trial by $(_trial_get "$f" model) merged (PR #$pr)"
    rm -f "$f"; return 0
  fi
  result=$(ship_run_node_output "$id" build__report build__deliver__report) || result=""
  if [ "$status" = completed ] && [ "$pr_state" = OPEN ] && [ -z "$result" ]; then
    _trial_log "$project: #$issue — run $id completed but its result is not in the DB; leaving PR #$pr alone"
    return 0
  fi
  if [ "$status" != completed ]; then why="its run $status"
  elif [ -z "$pr" ]; then why="it ended without a pull request"
  elif [ "$pr_state" = CLOSED ]; then why="its PR was closed without merging"
  elif ! jq -e '.delivered == true or .ready == true' <<<"${result:-null}" >/dev/null 2>&1; then
    why="its review did not call it ready ($(jq -r '.reason // "no reason given"' <<<"${result:-null}" 2>/dev/null))"
  else why=$(_trial_get "$f" discard)
  fi
  [ -n "$why" ] || return 0
  _trial_discard "$project" "$issue" "$f" "$why" "$pr" "$pr_state" "$finished"
  return 0
}

# _trial_discard — each step is retried next tick until it succeeds, so the
# issue is never released before its failure is on record and its PR is closed.
_trial_discard() {
  local project="$1" issue="$2" f="$3" why="$4" pr="$5" pr_state="$6" finished="$7"
  local repo="alexsiri7/$1" model outcome=retry args state
  model=$(_trial_get "$f" model)
  [ -z "$pr" ] || outcome=rework
  # First, so that no failure below can hand the redo to a model on trial.
  trial_failed_before "$project" "$issue" || printf '%s#%s\n' "$project" "$issue" >> "$TRIAL_DIR/failed" || return 0
  if [ -z "$(_trial_get "$f" reported)" ]; then
    args=$(jq -nc --arg r "$repo" --argjson i "$issue" --arg o "$outcome" --arg m "$model" \
      '{repo: $r, issue: $i, kind: "implementation", outcome: $o, model: $m}')
    if lachesis_call report_run_outcome "$args" >/dev/null 2>&1; then
      echo reported=1 >> "$f"
    elif [ $(( $(date +%s) - finished )) -lt "$TRIAL_REPORT_SECONDS" ]; then
      _trial_log "$project: #$issue — trial by $model failed ($why); Lachesis has not taken it yet, trying again next tick"
      return 0
    else
      _trial_log "$project: #$issue — WARNING: Lachesis never took the failure of $model; releasing the issue without it"
    fi
  fi
  if [ "$pr_state" = OPEN ] && ! gh pr close "$pr" --repo "$repo" --comment "Closing this PR: $model wrote it on trial, and $why. A failed trial is not repaired: a trusted model does the work again from the start. The branch is kept.

<!-- lachesis:automated -->" >/dev/null 2>&1; then
    _trial_log "$project: #$issue — could not close its PR #$pr, trying again next tick"
    return 0
  fi
  if ! state=$(gh issue view "$issue" --repo "$repo" --json state --jq .state 2>/dev/null) \
      || { [ "$state" = OPEN ] && ! lachesis_release_issue "$repo" "$issue"; }; then
    _trial_log "$project: #$issue — could not release it, trying again next tick"
    return 0
  fi
  rm -f "$f"
  _trial_log "$project: #$issue — discarded the trial by $model: $why. A trusted model redoes it"
  [ "$state" = OPEN ] || return 0
  gh issue comment "$issue" --repo "$repo" --body "$model tried this issue and $why. Its result was discarded${pr:+ (PR #$pr)}; a trusted model does the work from the start.

<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || _trial_log "$project: #$issue — could not comment that its trial was discarded"
}

trials_settle_project() {
  local f
  for f in "$TRIAL_DIR/$1"--*; do
    [ -f "$f" ] && trial_settle "$1" "${f##*--}"
  done
  return 0
}
