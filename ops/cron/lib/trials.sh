#!/usr/bin/env bash
# Coding runs written by an Antigravity model: kept on record until their work
# merges, or is thrown away and redone by a trusted model.
#
#   source "$SCRIPT_DIR/lib/run-as.sh"   # callers of trial_fix_run
#   source "$SCRIPT_DIR/lib/trials.sh"
#   trial_record <project> <issue> <branch> <model>   # the archon shim, at launch
#   trial_settle <project> <issue>                    # settle-ship-outcome, issue-pickup
#   trials_settle_project <project>                   # issue-pickup, every tick
#   trial_branch <project> <branch>                   # is this PR such a run's?
#   trial_left_draft <project> <branch>               # did its review pass it, as a draft?
#   trial_fix_run <project> <branch> <pr> <need>      # the run that has it fixed
#   trial_fix_started <project> <branch>              # that run is being launched
#   trial_fix_pending <project> <branch>              # a fix launch has not started yet
#   trial_fix_lost <project> <branch> <since>         # a launch never started in the DB
#   trial_failed_before <project> <issue>             # never offer it to a trial again
#
# The owner's rules (2026-12-28): Claude reviews a trial's code, the model on
# trial makes the fixes itself, and a trial that still fails is discarded and
# another model does the work, so nothing is lost. The factory's ordinary paths
# have Claude repair a red or not-ready PR and merge it, which on a trial would
# merge work the model did not finish and count it as the model's success.
#
# Inside a run the delivery rounds already are that: up to four of implement
# (the model) and review (Claude). A PR that needs its code changed after its
# run gets the same again: trial_fix_run adopts the run, whose recorded model
# bindings come with it, in an archon-deliver run on the PR, TRIAL_FIX_MAX
# times at most. The trial has failed when a run of either kind fails, gives up
# or uses up its rounds, or when the fix runs are used up. Then the outcome goes
# to Lachesis against the model (which gives the redo to a trusted one), the PR
# is closed with its branch kept, and the issue is released. A review that ends
# on a question or on a wrong plan is not the model's failure: the PR waits, as
# any PR does, and lib/deadlines.sh has it fixed after a day. Nor is a run
# whose rounds ran out after its review passed the code, on a conflict with
# main, a smaller shape or an open thread (_trial_review_passed). Nor is a
# failed run whose only failure was its branch moving under it
# (_trial_branch_moved): its own-branch PR (if any) is closed and the issue is
# released to run again without counting against the model. Resolving a
# conflict with main is no fix, and stays pr-maintenance's.
#
# One file per open trial, TRIAL_DIR/<project>--<issue>, of key=value lines: at
# (epoch), branch, model, and later fix_at (epoch of the last fix launch),
# passed (the run _trial_review_passed), discard (why) and reported; the last
# line of a key counts. Fix runs are counted from the archon-deliver rows in
# the DB rather than from launches, so a launch Archon refused does not count.
# A run whose implement step never started (triage found nothing to do, a blocker, a Claude
# limit) was no trial: its record is dropped and the ordinary paths settle it.
# TRIAL_DIR/failed lists every "<project>#<issue>" a trial failed on.

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

[ -n "${_TRIALS_SH:-}" ] && return 0
_TRIALS_SH=1

# shellcheck source=lib/lachesis.sh
source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
# shellcheck source=lib/ship-verdict.sh
source "$(dirname "${BASH_SOURCE[0]}")/ship-verdict.sh"
# shellcheck source=lib/ci-refused.sh
source "$(dirname "${BASH_SOURCE[0]}")/ci-refused.sh"

TRIAL_DIR="${TRIAL_DIR:-$HOME/.local/state/archon-cron/trials}"
# How long a failure Lachesis does not take is retried before the issue is
# released without it. Its run is reported every 15 minutes (lachesis-report.sh).
TRIAL_REPORT_SECONDS="${TRIAL_REPORT_SECONDS:-7200}"
# A launch with no run in the DB after this long never started.
TRIAL_START_SECONDS="${TRIAL_START_SECONDS:-7200}"
# Fix runs one trial gets after its own run, and how long a launched one has to
# show up in the DB before it counts as never started.
TRIAL_FIX_MAX="${TRIAL_FIX_MAX:-2}"
TRIAL_FIX_START_SECONDS="${TRIAL_FIX_START_SECONDS:-900}"
_TRIAL_FIX_WORKFLOW=archon-deliver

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

# _trial_branch_runs_sql <branch> — SQL predicate matching this trial's ship or
# fix runs on <branch> (table alias r).
_trial_branch_runs_sql() {
  printf "substr(r.working_path, -length('/%s')) = '/%s' AND r.workflow_name IN ('archon-ship', 'archon-ship-block', '%s')" \
    "$1" "$1" "$_TRIAL_FIX_WORKFLOW"
}

# _trial_run <project> <branch> — "<id> <status> <coded 0|1> <finished epoch> <started epoch> <fixes>"
# of the newest ship or fix run on the branch, nothing when there is none; 2 when the DB
# cannot be read. <coded>: its implement step started. <fixes>: archon-deliver rows on the branch.
_trial_run() {
  local db
  db=$(ship_run_db)
  [ -r "$db" ] || return 2
  sqlite3 -readonly -separator ' ' "file:$db?mode=ro" "
    SELECT r.id, r.status,
      EXISTS (SELECT 1 FROM remote_agent_workflow_events e
              WHERE e.workflow_run_id = r.id AND e.step_name LIKE '%implement\_\_implement%' ESCAPE '\\'),
      coalesce(strftime('%s', r.completed_at), 0),
      coalesce(strftime('%s', r.started_at), 0),
      (SELECT count(*) FROM remote_agent_workflow_runs f
       WHERE substr(f.working_path, -length('/$2')) = '/$2'
         AND f.workflow_name = '$_TRIAL_FIX_WORKFLOW')
    FROM remote_agent_workflow_runs r
    WHERE $(_trial_branch_runs_sql "$2")
    ORDER BY r.started_at DESC, r.rowid DESC LIMIT 1;" 2>/dev/null || return 2
}

# trial_fix_pending <project> <branch> — 0 when an open trial's last fix launch
# is less than TRIAL_FIX_START_SECONDS old.
trial_fix_pending() {
  local f at
  f=$(_trial_of_branch "$1" "$2") || return 1
  at=$(_trial_get "$f" fix_at)
  [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -lt "$TRIAL_FIX_START_SECONDS" ]
}

# trial_fix_run — put in TRIAL_FIX_RUN the `archon workflow run` arguments that
# have the model on trial fix its own PR, reviewed by Claude in the same run.
# 1 when the branch is no open trial's. 2 when there is nothing to launch: a run
# is on it or just launched, its last run did not complete (trial_settle's),
# its fix runs are used up (the trial is then marked to be discarded), or its
# worktree could not be put back on the branch.
TRIAL_FIX_RUN=()
trial_fix_run() {
  local project="$1" branch="$2" pr="$3" need="${4//[$'\n\r']/ }" f run id status fixes out work
  TRIAL_FIX_RUN=()
  f=$(_trial_of_branch "$project" "$branch") || return 1
  [ -z "$(_trial_get "$f" discard)" ] || return 2
  run=$(_trial_run "$project" "$branch") || return 2
  read -r id status _ _ _ fixes <<<"$run"
  [ "$status" = completed ] || return 2
  if trial_fix_pending "$project" "$branch"; then return 2; fi
  if [ "${fixes:-0}" -ge "$TRIAL_FIX_MAX" ]; then
    printf 'discard=%s\n' "after $fixes fix runs it still needs work: $need" >> "$f"
    _trial_log "$project: PR #$pr — the trial's $fixes fix runs are used up ($need): to be discarded"
    return 2
  fi
  if ! out=$(runas_restore_branch "$project" "$branch" 2>&1 </dev/null); then
    _trial_log "$project: PR #$pr — no fix run: could not put its worktree back on $branch: ${out##*$'\n'}"
    return 2
  fi
  work="Finish PR #$pr of $(project_repo "$project"), which an earlier run on this branch opened. What it needs: $need. \
The contract is the issue the PR refers to and the PR's description. Before editing, bring this checkout to the PR's head: fetch the PR's branch from origin and fast-forward to it (git merge --ff-only). \
Read the newest PR comment with <!-- archon-review-report --> at the start of one of its first three lines and fix every blocking finding it leaves open, or decline it with the evidence that it is not a finding. Where it asks for a decision, settle it only if the issue, its specs or the repository decide it; otherwise leave it open and say so. Fix every failing check this PR causes at its cause. Never weaken, skip or delete a test or an assertion to do either. \
Never merge the PR or enable auto-merge. Never write to, migrate or delete production data."
  # shellcheck disable=SC2034  # read by the callers
  TRIAL_FIX_RUN=("$_TRIAL_FIX_WORKFLOW" --adopt "$id" --input "pull_request=$pr" --input "work=$work"
    "PR #$pr on $(project_repo "$project"): fix what its review or its checks left open")
}

trial_fix_started() {
  local f
  f=$(_trial_of_branch "$1" "$2") || return 1
  printf 'fix_at=%s\n' "$(date +%s)" >> "$f"
}

# trial_fix_lost <project> <branch> <since epoch> — 0 only when the branch is
# an open trial's, no fix launch is pending (trial_fix_pending), the DB was read
# and returned a run, and that newest run started before <since>. Anything
# unknown is 1.
trial_fix_lost() {
  local run started
  trial_branch "$1" "$2" || return 1
  if trial_fix_pending "$1" "$2"; then return 1; fi
  run=$(_trial_run "$1" "$2") || return 1
  read -r _ _ _ _ started _ <<<"$run"
  [[ "$started" =~ ^[0-9]+$ ]] && [ "$started" -gt 0 ] && [ "$started" -lt "$3" ]
}

# _trial_review_passed <project> <record> <run id> <pr> <result-json> — 0 when
# the run used up its rounds although its last review passed the code; 1 when it
# did not, 2 when the DB or GitHub cannot say yet. Its last round names why
# another was due. `ci_pr_caused` is a conflict with main or checks the change
# turned red: only the first is not the model's, and only until it is resolved,
# so the answer is kept in the record. Red checks count although main conflicts
# as well: failed ones on GitHub, or, where a project has none there, the
# validation the CI step ran. The owner's gate and a run GitHub refused to start
# over billing (lib/ci-refused.sh) are not about the code.
_trial_review_passed() {
  local round last ci view rc
  [ "$(_trial_get "$2" passed)" != "$3" ] || return 0
  jq -e '.reason == "round_cap"' <<<"${5:-null}" >/dev/null 2>&1 || return 1
  round=$(ship_run_node_output "$3" build__deliver__rounds.round deliver__rounds.round rounds.round) || return 2
  last=$(jq -er '.reason // empty' <<<"$round" 2>/dev/null) || return 2
  case "$last" in
    simplify_open|threads_open) ;;
    ci_pr_caused)
      ci=$(ship_run_node_output "$3" build__deliver__rounds.ci deliver__rounds.ci rounds.ci) || return 2
      ! jq -e '.validation.passed == false' <<<"$ci" >/dev/null 2>&1 || return 1
      view=$(gh pr view "$4" --repo "$(project_repo "$1")" --json mergeStateStatus,statusCheckRollup 2>/dev/null) || return 2
      case "$(jq -r '.mergeStateStatus // empty' <<<"$view" 2>/dev/null)" in
        DIRTY)
          if [ "$(checks_but_scope "$view")" = failed ]; then
            rc=0; ci_view_refused "$(project_repo "$1")" "$view" || rc=$?
            [ "$rc" = 0 ] || return "$rc"
          fi ;;
        UNKNOWN|"") return 2 ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
  printf 'passed=%s\n' "$3" >> "$2"
  _trial_log "$1: PR #$4 — run $3 used up its rounds ($last) but its review passed the code: not a failure"
}

# _trial_branch_moved <project> <run-id> <branch> — 0 when every standing
# node_failed event of the run's last attempt failed only because its remote
# branch moved under it (a non-fast-forward or fetch-first push refusal, or a
# stale review head), 1 when not (or when the remote is still at the last head
# a review round on this trial branch recorded, meaning the run rewrote its own
# history), 2 when the DB, the recorded head, or GitHub cannot say yet.
_trial_branch_moved() {
  local db row failed moved push ref out recorded refs head
  [[ "$2" =~ ^[A-Za-z0-9-]+$ && "$3" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  db=$(ship_run_db)
  [ -r "$db" ] || return 2
  row=$(sqlite3 -readonly -separator $'\x1f' "file:$db?mode=ro" "
    SELECT count(*), coalesce(sum(push OR err LIKE '%this round reviewed % is at %: push the commits under review%'), 0),
      coalesce(max(CASE WHEN push THEN err END), '')
    FROM (SELECT err, err LIKE '%git push % refused:%! [rejected]%(non-fast-forward)%'
                   OR err LIKE '%git push % refused:%! [rejected]%(fetch first)%' AS push
          FROM (SELECT CASE WHEN json_valid(e.data)
                            THEN replace(coalesce(json_extract(e.data, '\$.error'), ''), char(10), ' ')
                            ELSE '' END AS err
                FROM remote_agent_workflow_events e
                WHERE e.workflow_run_id = '$2' AND e.event_type = 'node_failed'
                  AND e.rowid > coalesce((SELECT max(r.rowid) FROM remote_agent_workflow_events r
                                          WHERE r.workflow_run_id = '$2' AND r.event_type = 'workflow_resumed'), 0)
                  AND NOT EXISTS (SELECT 1 FROM remote_agent_workflow_events e2
                                  WHERE e2.workflow_run_id = '$2' AND e2.step_name = e.step_name
                                    AND e2.rowid > e.rowid
                                    AND e2.event_type IN ('node_failed', 'node_completed', 'node_skipped',
                                      'node_skipped_prior_success', 'node_always_run_reset',
                                      'node_prior_cache_invalidated'))));" 2>/dev/null) || return 2
  IFS=$'\x1f' read -r failed moved push <<<"$row"
  if ! { [ "${failed:-0}" -gt 0 ] && [ "$moved" = "$failed" ]; }; then
    _trial_log "$1: run $2 failed (${moved:-0}/${failed:-0} standing node_failed matched moved-branch patterns); counting against trial"
    return 1
  fi
  [[ "$push" =~ HEAD:refs/heads/([^[:space:]]+)\ refused ]] || return 0
  ref="${BASH_REMATCH[1]}"
  out=$(sqlite3 -readonly "file:$db?mode=ro" "
    SELECT '1:' || CASE WHEN json_valid(e.data) THEN coalesce(json_extract(e.data, '\$.node_output'), '') ELSE '' END
    FROM remote_agent_workflow_events e
    JOIN remote_agent_workflow_runs r ON r.id = e.workflow_run_id
    WHERE $(_trial_branch_runs_sql "$3")
      AND e.event_type = 'node_completed'
      AND e.step_name IN ('build__deliver__rounds.review__mode', 'deliver__rounds.review__mode', 'rounds.review__mode')
    ORDER BY r.started_at DESC, r.rowid DESC, e.rowid DESC
    LIMIT 1;" 2>/dev/null) || return 2
  [ -n "$out" ] || return 0
  recorded=$(jq -er '.head | strings | select(length > 0)' <<<"${out#1:}" 2>/dev/null) || return 2
  refs=$(gh api "repos/$(project_repo "$1")/git/matching-refs/heads/$ref" 2>/dev/null) \
    && jq -e 'type == "array"' <<<"$refs" >/dev/null 2>&1 || return 2
  head=$(jq -r --arg r "refs/heads/$ref" '.[] | select(.ref == $r) | .object.sha' <<<"$refs" 2>/dev/null) || return 2
  [ "$head" != "$recorded" ]
}

# trial_left_draft <project> <branch> — 0 when the branch's newest run is one
# _trial_review_passed. It may have left the PR a draft, which no other path
# than the trial's own fix run works on once its checks are red.
trial_left_draft() {
  local f run
  f=$(_trial_of_branch "$1" "$2") || return 1
  run=$(_trial_run "$1" "$2") || return 1
  [ -n "$run" ] && [ "$(_trial_get "$f" passed)" = "${run%% *}" ]
}

# trial_settle — 0 when the issue is an open or discarded trial's, so nothing
# else may settle it; 1 when it is not (or no longer) a trial, or when its PR
# waits as any PR does: on a question, a new plan, or what was left once its
# review had passed.
trial_settle() {
  local project="$1" issue="$2" f branch at run rc id status coded finished result why="" pr pr_state fixes uncounted=0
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
  read -r id status coded finished _ fixes <<<"$run"
  case "$status" in completed|failed|cancelled) ;; *) return 0 ;; esac
  if [ "$coded" != 1 ] && [ "${fixes:-0}" = 0 ]; then
    _trial_log "$project: #$issue — run $id ended before any code was written: not a trial"
    rm -f "$f"; return 1
  fi
  if ! pr=$(gh pr list --repo "$(project_repo "$project")" --head "$branch" --state all --limit 1 \
      --json number,state --jq '.[] | "\(.number) \(.state)"' 2>/dev/null); then
    _trial_log "$project: #$issue — could not read its PR, trying again next tick"
    return 0
  fi
  read -r pr pr_state <<<"$pr"
  if [ "$pr_state" = MERGED ]; then
    _trial_log "$project: #$issue — trial by $(_trial_get "$f" model) merged (PR #$pr)"
    rm -f "$f"; return 0
  fi
  result=$(ship_run_node_output "$id" build__report build__deliver__report report) || result=""
  if [ "$status" = completed ] && [ "$pr_state" = OPEN ] && [ -z "$result" ]; then
    _trial_log "$project: #$issue — run $id completed but its result is not in the DB; leaving PR #$pr alone"
    return 0
  fi
  if [ "$status" = failed ] && ! trial_failed_before "$project" "$issue"; then
    rc=0; _trial_branch_moved "$project" "$id" "$branch" || rc=$?
    case "$rc" in
      0) why="the branch it worked on moved under it"; uncounted=1 ;;
      2) _trial_log "$project: #$issue — could not tell whether its branch moved, trying again next tick"
         return 0 ;;
    esac
  fi
  if [ -n "$why" ]; then :
  elif [ "$status" != completed ]; then why="its run $status"
  elif [ -z "$pr" ]; then why="it ended without a pull request"
  elif [ "$pr_state" = CLOSED ]; then why="its PR was closed without merging"
  elif why=$(_trial_get "$f" discard); [ -n "$why" ]; then :
  elif jq -e '.reason == "ask" or .reason == "replan"' <<<"${result:-null}" >/dev/null 2>&1; then
    return 1
  elif ! jq -e '.delivered == true or .ready == true' <<<"${result:-null}" >/dev/null 2>&1; then
    rc=0; _trial_review_passed "$project" "$f" "$id" "$pr" "$result" || rc=$?
    case "$rc" in
      0) return 1 ;;
      2) _trial_log "$project: #$issue — could not read how its last round ended, or how PR #$pr stands, trying again next tick"
         return 0 ;;
    esac
    why="its review did not call it ready ($(jq -r '.reason // "no reason given"' <<<"${result:-null}" 2>/dev/null))"
  fi
  [ -n "$why" ] || return 0
  _trial_discard "$project" "$issue" "$f" "$why" "$pr" "$pr_state" "$finished" "$uncounted"
  return 0
}

# _trial_discard — each step is retried next tick until it succeeds, so the
# issue is never released before its failure is on record and its PR is closed.
# With uncounted=1 (a branch moved under the run), the PR on the trial's own
# branch is still closed and the issue released, without recording a failure.
_trial_discard() {
  local project="$1" issue="$2" f="$3" why="$4" pr="$5" pr_state="$6" finished="$7" uncounted="${8:-0}"
  local repo="$(project_repo "$1")" model outcome=retry args state pr_msg issue_msg log_msg
  model=$(_trial_get "$f" model)
  [ -z "$pr" ] || outcome=rework
  if [ "$uncounted" != 1 ]; then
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
    pr_msg="Closing this PR: $model wrote it on trial, and $why. No other model repairs a failed trial: a trusted model does the work again from the start. The branch is kept."
    issue_msg="$model tried this issue and $why. Its result was discarded${pr:+ (PR #$pr)}; a trusted model does the work from the start."
    log_msg="discarded the trial by $model: $why. A trusted model redoes it"
  else
    pr_msg="Closing this PR: $model wrote it on trial, and $why. This is not held against the model; the work runs again from the start. The branch is kept."
    issue_msg="$model tried this issue, but $why. This is not held against the model; its result was discarded${pr:+ (PR #$pr)} and the work runs again from the start."
    log_msg="discarded the trial by $model without counting it: $why. The work runs again from the start"
  fi
  if [ "$pr_state" = OPEN ] && ! gh pr close "$pr" --repo "$repo" --comment "$pr_msg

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
  _trial_log "$project: #$issue — $log_msg"
  [ "$state" = OPEN ] || return 0
  gh issue comment "$issue" --repo "$repo" --body "$issue_msg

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
