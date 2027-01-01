#!/usr/bin/env bash
# pr-maintenance-cron.sh — Run from cron every 15 minutes.
# Zero AI cost when nothing to do. Processes one PR per project per run.
#
# Usage:
#   ./scripts/pr-maintenance-cron.sh                    # all projects
#   ./scripts/pr-maintenance-cron.sh cosmic-match reli  # specific projects
#
# Crontab entry:
#   */15 * * * * <repo>/ops/cron/pr-maintenance-cron.sh >> ~/.local/state/archon-cron/logs/pr-maintenance.log 2>&1

set -euo pipefail

# Cron runs with a minimal PATH (/usr/bin:/bin). archon, gh, bun, git
# often live in user-local bins; prepend them so the script works from
# both cron and an interactive shell.
export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

# --- Configuration ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
load_archon_projects DEFAULT_PROJECTS
# shellcheck source=lib/throttle.sh
source "$SCRIPT_DIR/lib/throttle.sh"
should_tick "pr-maintenance" || exit 0
runas_may_launch "pr-maintenance" || exit 0
# shellcheck source=lib/ship-breaker.sh
source "$SCRIPT_DIR/lib/ship-breaker.sh"
# shellcheck source=lib/quota-pause.sh
source "$SCRIPT_DIR/lib/quota-pause.sh"
# Merging green PRs costs no tokens and still runs while the Claude account
# is rate limited; only the archon launch below is held.
QUOTA_HELD=0
quota_may_launch "pr-maintenance" || QUOTA_HELD=1
# shellcheck source=lib/ci-skip.sh
source "$SCRIPT_DIR/lib/ci-skip.sh"
# shellcheck source=lib/check-runs.sh
source "$SCRIPT_DIR/lib/check-runs.sh"
# shellcheck source=lib/ci-refused.sh
source "$SCRIPT_DIR/lib/ci-refused.sh"
# shellcheck source=lib/superseded.sh
source "$SCRIPT_DIR/lib/superseded.sh"
# shellcheck source=lib/archon-active-runs.sh
source "$SCRIPT_DIR/lib/archon-active-runs.sh"
archon_runs_snapshot
archon_failed_runs_snapshot
# shellcheck source=lib/merged-reviews.sh
source "$SCRIPT_DIR/lib/merged-reviews.sh"
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
# shellcheck source=lib/prior-review.sh
source "$SCRIPT_DIR/lib/prior-review.sh"
# Parked items get a clock; pipeline-health escalates them (lib/deadlines.sh).
# shellcheck source=lib/deadlines.sh
source "$SCRIPT_DIR/lib/deadlines.sh"
# shellcheck source=lib/held-review.sh
source "$SCRIPT_DIR/lib/held-review.sh"
# shellcheck source=lib/merge-precondition.sh
source "$SCRIPT_DIR/lib/merge-precondition.sh"
# shellcheck source=lib/lachesis.sh
source "$SCRIPT_DIR/lib/lachesis.sh"
# shellcheck source=lib/trials.sh
source "$SCRIPT_DIR/lib/trials.sh"
BASE_DIR="${BASE_DIR:-/mnt/ext-fast}"
LOG_PREFIX="[pr-maintenance]"
# Same directory the crontab sends this script's own log to; survives a reboot
# (/tmp does not). `gh pr ready` stderr is appended here across ticks.
LOG_DIR="${ARCHON_CRON_LOG_DIR:-$HOME/.local/state/archon-cron/logs}"
mkdir -p "$LOG_DIR"
# A PR carrying this label (or $TRUST_HELD_LABEL) is left alone by every phase
# below and by pr-review-cron.sh. held-pr-review.sh reviews a fully trusted,
# green one instead, and hands it back here only at a head it approved or
# blocked; a PR that must stay open and unmerged says so in its body, and that
# review leaves it to the owner. merge_precondition_clear applies it to a PR
# whose text states a precondition to meet before it merges.
HOLD_LABEL="hold"
# One marker per project and PR holding the "<headRefOid> <mergeStateStatus>"
# Phase 2 last launched archon-pr-maintenance for, one
# (<project>-<PR>.corrected) holding the head SHA it last launched a review
# correction for (its mtime dates that launch), one
# (<project>-<PR>.correction-retries: "<sha> <n>") counting the relaunches of
# that correction at that head, one (<project>-<PR>.rebase-requested) holding the head SHA
# Phase 1b last asked dependabot to rebase, one (<project>-<PR>.review-retries) counting the
# review-stage retries of the failed run that left the PR and one
# (<project>-<PR>.review-infra-retries) its review-infra retries, one
# (<project>-<PR>.failed-run-released) holding the id of the failed run whose
# PR was released as reviewed ready at its head, one
# (<project>-<PR>.failed-run-seen: "<sha> <epoch>") dating a parked failed
# run's PR at its head, an empty one (<project>-<PR>.precondition-held)
# once merge_precondition_clear has held it, one
# (<project>-<PR>.unsafe-change-rerun) holding the "<run id> <startedAt>"
# lines of the stale unsafe-change runs unsafe_change_fresh last re-ran, and one
# (<project>-<PR>.superseded: "<sha> <report updated_at> <other|superseded|closed>
# <#N, SHA or ->") holding what the review report at that head said of main
# carrying the fix, or that the PR was closed for it.
MAINTENANCE_STATE_DIR="$HOME/.archon/state/pr-maintenance"
mkdir -p "$MAINTENANCE_STATE_DIR"
# pr-review-cron.sh's per-PR markers (read only: <project>-<pr>.pid, PID:SHA
# of an in-flight archon-review, and <project>-<pr>-reviewed.sha once reaped).
REVIEW_STATE_DIR="$HOME/.archon/state/pr-review"
# Review-stage retries: per PR in all, and per project per tick.
REVIEW_RETRY_MAX="${REVIEW_RETRY_MAX:-2}"
# The same for a review stage whose machinery broke (a review__ script node,
# lib/archon-active-runs.sh's review-infra), counted apart so a recurring
# infrastructure bug never spends the review retries (#331).
REVIEW_INFRA_RETRY_MAX="${REVIEW_INFRA_RETRY_MAX:-2}"
# How many times a review correction whose run was cancelled or failed is
# launched again at a head that did not move.
CORRECTION_RETRY_MAX="${CORRECTION_RETRY_MAX:-2}"
# A failed run's PR parked at one head this long, and not reviewed ready at it,
# is closed and its issue released for a fresh run. The grace leaves a run
# that just failed to the operator to resume first.
FAILED_RUN_CLOSE_SECONDS="${FAILED_RUN_CLOSE_SECONDS:-21600}"
# A dependabot PR whose checks have failed on one head this long gets an
# upgrade issue (Phase 1c).
DEPENDABOT_RED_SECONDS=86400

# Use arguments if provided, otherwise all projects
if [ $# -gt 0 ]; then
  PROJECTS=("$@")
else
  PROJECTS=("${DEFAULT_PROJECTS[@]}")
fi

log() { echo "$(date -Is) $LOG_PREFIX $*"; }

# ensure_hold_label <project> — create the hold label once per repo (same
# idempotent pattern as issue-pickup-cron's ensure_labels; exists => no-op).
ensure_hold_label() {
  gh label create "$HOLD_LABEL" --repo "$(project_repo "$1")" \
    --color "5319E7" --description "Do not auto-merge, auto-review or auto-maintain" 2>/dev/null || true
}

# pr_on_hold <number> <hold-flag> — true (with a log line) when the PR list
# row's hold column is "true", i.e. the PR carries $HOLD_LABEL or the trust
# gate's $TRUST_HELD_LABEL (needs-owner-review: the scope check below failed).
pr_on_hold() {
  [ "$2" = "true" ] || return 1
  log "$PROJECT: PR #$1 is on hold — skipping"
}

# maintenance_launched_for <number> <headRefOid> <mergeStateStatus> — true
# (with a log line) when Phase 2 already launched maintenance for this PR at
# this head and merge state. A run that could not move the PR leaves both
# unchanged, and relaunching it every tick only re-reports the same conflict
# (interstellarai.net#73: a CONFLICTING PR got a fresh run each tick until a
# human rebased it). A push or a base-branch change re-arms it; a PR that
# stays stuck is pipeline-health-cron's check_stuck_prs to escalate.
maintenance_launched_for() {
  local marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.launched"
  [ "$(cat "$marker" 2>/dev/null)" = "$2 $3" ] || return 1
  log "$PROJECT: PR #$1 already had maintenance launched at ${2:0:7} ($3) — waiting for a new head or merge state"
}

# correction_launched_for <number> <headRefOid> — true (with a log line) when
# Phase 2 already launched a review correction for this PR at this head. Kept
# apart from the .launched marker, which a merge-state change re-arms: a
# correction is due once per head, whatever the base does meanwhile. A
# correction whose run since that launch ended cancelled or failed did no work
# (any push moves the head), so it is due again, CORRECTION_RETRY_MAX times per
# head (#472). One that completed is never relaunched: it may have answered the
# report in a comment instead of pushing.
correction_launched_for() {
  local marker since hit n
  marker=$(archon_correction_marker "$PROJECT" "$1")
  [ "$(cat "$marker" 2>/dev/null)" = "$2" ] || return 1
  ended_runs_once
  since=$(stat -c %Y "$marker")
  if archon_ended_runs_known \
    && hit=$(archon_ended_run_since "$ARCHON_CORRECTION_WORKFLOW" "$(archon_correction_prefix "$PROJECT" "$1")" "$since"); then
    n=$(correction_retries "$1" "$2")
    if [ "$n" -lt "$CORRECTION_RETRY_MAX" ]; then
      log "$PROJECT: PR #$1's review correction at ${2:0:7} ended ${hit#* } (run ${hit%% *}) without a new head — launching it again ($((n + 1))/$CORRECTION_RETRY_MAX)"
      return 1
    fi
    log "$PROJECT: PR #$1's review correction at ${2:0:7} ended ${hit#* } (run ${hit%% *}) without a new head, out of correction retries ($n/$CORRECTION_RETRY_MAX) — waiting for a new head"
    return 0
  fi
  archon_ended_runs_known || log "$PROJECT: PR #$1 — could not list ended archon runs this tick, not retrying its review correction"
  log "$PROJECT: PR #$1 already had a review correction launched at ${2:0:7} — waiting for a new head and its review"
}

# correction_retries <number> <headRefOid> — how many times this PR's review
# correction was relaunched at this head.
correction_retries() {
  local sha n
  { read -r sha n < "$MAINTENANCE_STATE_DIR/${PROJECT}-$1.correction-retries"; } 2>/dev/null || { echo 0; return; }
  [ "$sha" = "$2" ] || { echo 0; return; }
  [[ "$n" =~ ^[0-9]+$ ]] || n="$CORRECTION_RETRY_MAX"   # unreadable: spent
  echo "$n"
}

# ended_runs_once — take the ended-run listing on the first tick's PR that
# needs it: most ticks have no correction waiting at its head.
ended_runs_once() {
  [ "$ENDED_RUNS_TAKEN" = 1 ] && return
  archon_ended_runs_snapshot
  ENDED_RUNS_TAKEN=1
}

# under_live_review <number> <headRefOid> — true (with a log line) when
# pr-review-cron's archon-review is still running, or paused, on this PR at
# this head. Its publish-review refuses to post onto a head that moved under it,
# so a push here would waste that review round (#336). A review of an older head
# is lost anyway and holds nothing back.
# A paused run has no live process and the run DB records no head, so the head
# is the one pr-review-cron last fired at: its pidfile's, or once reaped, the
# -reviewed.sha it leaves behind (it fires no new review while one is active).
# Without a run snapshot this tick a review at this head is presumed live, as
# pr_owned_by_live_run presumes a ship run is.
under_live_review() {
  local marker="$REVIEW_STATE_DIR/${PROJECT}-$1" pid="" sha
  { IFS=: read -r pid sha < "$marker.pid"; } 2>/dev/null \
    || sha=$(cat "$marker-reviewed.sha" 2>/dev/null) || return 1
  [ "$sha" = "$2" ] || return 1
  if ! { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } \
    && archon_runs_known \
    && ! archon_run_active "$REPO_DIR" "$PROJECT" "$ARCHON_REVIEW_WORKFLOWS_RE" "#$1([^0-9]|$)"; then
    return 1
  fi
  archon_runs_known || log "$PROJECT: PR #$1 — no archon run snapshot this tick, treating its review at ${2:0:7} as live"
  log "$PROJECT: PR #$1 is under a live archon-review at ${2:0:7} — waiting for it to finish"
}

# correction_prompt <number> — the prompt for a review correction.
correction_prompt() {
  printf '%s' "$(archon_correction_prefix "$PROJECT" "$1") ready: false, action: correct. \
Read that report: the newest PR comment with <!-- archon-review-report --> at the start of one of its first three lines. Check out the PR's branch and fix every blocking finding it leaves open, or answer it in a PR comment with the evidence that it is not a finding. Never resolve a finding by weakening, skipping or deleting tests or assertions. \
Run the checks that cover what you changed, commit, and push to the PR's branch. Never merge the PR, enable auto-merge, or mark it ready: pr-review-cron re-reviews the new head. Never write to, migrate or delete production data."
}

# ci_refusal_holds <number> <marker suffix> — true (with a log line) when the
# PR's checks failed only because GitHub refused to start them over billing
# (lib/ci-refused.sh, #590), or when why they failed cannot be read: neither is
# a red build to act on this tick. A refusal also drops the PR's marker of that
# suffix, so what it dates or dedups starts over once CI has really run.
ci_refusal_holds() {
  local rc=0
  ci_pr_refused "$PROJECT" "$1" || rc=$?
  case "$rc" in
    0) rm -f "$MAINTENANCE_STATE_DIR/${PROJECT}-$1.$2"
       log "$PROJECT: PR #$1's CI was refused over billing, not red — leaving it until its jobs start" ;;
    1) return 1 ;;
    *) log "$PROJECT: PR #$1 — could not read why its checks failed, retrying next tick" ;;
  esac
}

# rebase_requested_for <number> <headRefOid> — true (with a log line) when
# Phase 1b already asked dependabot to rebase this PR at this head. A rebase
# changes the head and re-arms it; a request dependabot ignored is not repeated.
rebase_requested_for() {
  local marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.rebase-requested"
  [ "$(cat "$marker" 2>/dev/null)" = "$2" ] || return 1
  log "$PROJECT: PR #$1 already asked dependabot to rebase at ${2:0:7} — waiting for a new head"
}

# failing_check_names <number> — the names of the PR's checks that concluded
# failed, one per line, reduced to a safe character set: they go into an issue
# body. Prints nothing when none failed; exit 1 when the checks cannot be read.
# Every check counts, required or not: Phase 1 merges only CLEAN, so a bump
# that is UNSTABLE on a non-required check sits as surely as a BLOCKED one.
# Failed is the complement of pr_checks_green less the checks still running:
# NEUTRAL and SKIPPED pass, as they do for a required check.
failing_check_names() {
  local view
  view=$(gh pr view "$1" --json statusCheckRollup 2>>"$LOG_DIR/pr-maintenance-errors.log") || return 1
  failed_check_names "$view" \
    | { tr -cd 'A-Za-z0-9 ._/():\n-' | grep -v '^ *$' | sort -u || true; }
}

# Dependabot's head branch: dependabot/<ecosystem>/[<dir>/]<package>-<version>,
# "@" dropped from a scoped npm name. Strict: plain path segments only, and a
# version of dot-separated numbers.
DEPENDABOT_BRANCH_RE='^dependabot/([a-z_]+)/(([A-Za-z0-9_][A-Za-z0-9._-]*/)*[A-Za-z0-9_][A-Za-z0-9._-]*)-([0-9]+(\.[0-9]+)*)$'

# dependabot_branch_fields <headRefName> — print
# "<ecosystem>\t<path>\t<dir>\t<package>\t<version>", or exit 1 when the
# branch does not match DEPENDABOT_BRANCH_RE or a segment decodes to "..".
# <path> is everything between the ecosystem and the version. The branch does
# not mark where the directory ends and a slashed package name
# (actions/checkout, @playwright/test) begins, so <dir> is the longest leading
# part of <path> that is a directory in the checkout, "/" when none is. Dependabot writes a leading "." of a directory
# as "dot-" (.github/tools → dot-github/tools).
dependabot_branch_fields() {
  [[ "$1" =~ $DEPENDABOT_BRANCH_RE ]] || return 1
  local eco="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}" version="${BASH_REMATCH[4]}"
  local dir="" pkg="$path" prefix="" seg rest="$path"
  while [[ "$rest" == */* ]]; do
    seg="${rest%%/*}"; rest="${rest#*/}"
    if [[ "$seg" == dot-* ]] && [ -d "$REPO_DIR/${prefix:+$prefix/}.${seg#dot-}" ]; then
      seg=".${seg#dot-}"
      [ "$seg" != .. ] || return 1
    fi
    prefix="${prefix:+$prefix/}$seg"
    if [ -d "$REPO_DIR/$prefix" ]; then dir="$prefix"; pkg="$rest"; fi
  done
  if [ "$eco" = npm_and_yarn ] && [[ "$pkg" == */* ]]; then pkg="@$pkg"; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$eco" "$path" "${dir:-/}" "$pkg" "$version"
}

# dependabot_upgrade_body <ecosystem> <dir> <package> <version> <pr> <branch> <checks>
# — the factory issue for a red dependabot bump. Built only from the parsed
# branch fields and the failing check names: the PR's title and body carry
# upstream text and are never read.
dependabot_upgrade_body() {
  local checks
  checks=$(printf '%s\n' "$7" | sed 's/.*/- `&`/')
  cat <<EOF
## Upgrade \`$3\` to $4

Dependabot's bump of \`$3\` to $4 ($1, directory \`$2\`) has had failing checks for over 24h: https://github.com/$(project_repo "$PROJECT")/pull/$5

### Failing checks
$checks

### What to do
Bump \`$3\` to $4 in \`$2\` and fix the code so these checks pass on the new version. Do not pin \`$3\`, or any other dependency, to an older version to get green.

### The hold on #$5
#$5 is labelled \`hold\` (and may be a draft). That is a pause, not a block: it only keeps the automation from merging or rebasing the red bump. Do not wait for the hold to be lifted, do not remove it, and do not ask the owner about it. Deliver the upgrade on this issue's own branch and pull request. (Owner's standing rule: alexsiri7/interstellarai.net#301.)

Once the new version is on main, dependabot closes #$5 itself.

Auto-filed by \`pr-maintenance-cron.sh\` from the dependabot branch \`$6\`.
EOF
}

# pr_closing_issue <body> — the number of the first issue the PR body closes
# with a keyword, or nothing.
pr_closing_issue() {
  printf '%s' "$1" \
    | grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?) #[0-9]+' | head -1 \
    | grep -oE '[0-9]+$' || true
}

# pr_owned_by_live_run <number> <headRefName> <body>
# True when the PR's head is an archon task branch and a running or paused
# archon-ship / archon-fix-github-issue run for this project still owns it
# (matched on the run's "fix #N" message via the PR's closing keyword, or any
# such run for the project when the body has no closing keyword). Also true,
# with a log line, when this tick has no run snapshot: an archon branch whose
# run state is unknown is deferred rather than merged.
#
# Such a PR is still being worked: the run's review, corrections, CI wait and
# ready flip have not finished. Merging it here with --delete-branch deletes
# the local branch and its worktree from under the run (2026-09-08: lachesis
# PR #132 merged at 05:30 while its run was mid-review; the run died two
# minutes later with ENOENT on its cwd, reported as "'uv' executable not found",
# and its three Important review findings were never applied). Leave the flip
# and the merge until the run has exited.
pr_owned_by_live_run() {
  local pr="$1" head="$2" body="$3" wf issue
  case "$head" in
    # archon/task-archon-ship-block-* too: the branch of an archon-ship-block run.
    archon/task-archon-ship-*) wf='^archon-ship(-block)?$' ;;
    archon/task-archon-fix-github-issue-*) wf='^archon-fix-github-issue$' ;;
    *) return 1 ;;
  esac
  # Merging is the destructive branch (--delete-branch removes the run's
  # worktree), so an unreadable run DB fails closed for archon branches only;
  # human PRs are unaffected. The snapshot failure itself is already on stderr.
  if ! archon_runs_known; then
    log "$PROJECT: PR #$pr ($head) — no archon run snapshot this tick, treating as owned by a live run"
    return 0
  fi
  # A trial's fix run (lib/trials.sh) is on the branch, not a ship run.
  if trial_branch "$PROJECT" "$head" && archon_branch_active_run "$head" >/dev/null; then return 0; fi
  issue=$(pr_closing_issue "$body")
  if [ -n "$issue" ]; then
    archon_run_active "$REPO_DIR" "$PROJECT" "$wf" "#${issue}([^0-9]|$)"
  else
    archon_run_active "$REPO_DIR" "$PROJECT" "$wf"
  fi
}

# pr_left_by_failed_run <number> <headRefName>
# True, with a log line, when the PR's head is an archon task branch whose run
# failed and no later run has adopted it, or when this tick could not list
# failed runs. Such a PR never passed the run's own review, validation and
# ready flip, so CLEAN CI alone does not make it mergeable (2026-09-11:
# un-reminder #329's ship run crashed on a review verdict of ready=false before
# its validate node; this cron flipped the draft and merged it within a
# minute). Adopting the run, a release (reviewed ready at its head with green
# checks), or the owner merging by hand releases it.
pr_left_by_failed_run() {
  local pr="$1" head="$2" run
  case "$head" in archon/task-*) ;; *) return 1 ;; esac
  if ! archon_failed_runs_known; then
    log "$PROJECT: PR #$pr ($head) — no failed-run listing this tick, not promoting or merging it"
    return 0
  fi
  run=$(archon_branch_failed_run "$head") || return 1
  if failed_run_released "$pr" "$run"; then
    log "$PROJECT: PR #$pr ($head) was left by failed archon run $run, released: reviewed ready at its head"
    return 1
  fi
  log "$PROJECT: PR #$pr ($head) was left by failed archon run $run — not promoting or merging it; adopt the run or merge by hand"
}

# failed_run_released <number> <run_id> — true when this PR was released from
# that failed run as reviewed ready at its head. Sticky for the run: a
# maintenance rebase after the release moves the head, and no run will review
# the new one.
failed_run_released() {
  [ "$(cat "$MAINTENANCE_STATE_DIR/${PROJECT}-$1.failed-run-released" 2>/dev/null)" = "$2" ]
}

# retry_budget <class> — set RETRY_KIND (review or infra), RETRY_MAX and
# RETRY_MARKER (the counter's file suffix) for a failure class.
retry_budget() {
  if [ "$1" = review-infra ]; then
    RETRY_KIND=infra RETRY_MAX="$REVIEW_INFRA_RETRY_MAX" RETRY_MARKER=review-infra-retries
  else
    RETRY_KIND=review RETRY_MAX="$REVIEW_RETRY_MAX" RETRY_MARKER=review-retries
  fi
}

# review_retries <number> — how many retries of RETRY_KIND this PR has had.
review_retries() {
  local n
  n=$(cat "$MAINTENANCE_STATE_DIR/${PROJECT}-$1.$RETRY_MARKER" 2>/dev/null || echo 0)
  [[ "$n" =~ ^[0-9]+$ ]] || n="$RETRY_MAX"   # unreadable: spent
  echo "$n"
}

# review_retry_blocked <number> <headRefName> <run_id> <class> — print why the
# failed run that left this PR may not be resumed for another review pass, or
# nothing (exit 1) when it may. Every check fails closed. The caller has already
# required a readable failed-run listing and run snapshot. A reason no live
# run is working on, which this loop's retry cannot clear, starts "parked:",
# one that is the PR's untrusted thread "untrusted:"; lib/deadlines.sh puts a
# clock on both, and a parked PR may be closed.
review_retry_blocked() {
  local pr="$1" head="$2" run="$3" wt n rc=0
  wt=$(archon_failed_run_path "$run")
  # Belt and braces: the run snapshot and the failed listing are two reads.
  # First, so no reason below (a parked one closes the PR) holds under a live run.
  if archon_branch_running_run "$head" >/dev/null || archon_worktree_active "$wt"; then
    echo "a live archon run holds its worktree"; return 0
  fi
  case "$4" in
    review|review-infra) retry_budget "$4" ;;
    *) echo "parked: its failure is not review-stage only"; return 0 ;;
  esac
  n=$(review_retries "$pr")
  if [ "$n" -ge "$RETRY_MAX" ]; then
    echo "parked: out of $RETRY_KIND retries ($n/$RETRY_MAX)"; return 0
  fi
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    echo "parked: its worktree ${wt:-(unknown)} is gone"; return 0
  fi
  # Parked: nothing else pushes to a failed run's branch (Phase 2 skips it).
  pr_checks_green "$pr" || rc=$?
  if [ "$rc" = 1 ]; then echo "parked: its checks are not all green"; return 0; fi
  if [ "$rc" != 0 ]; then echo "its checks could not be read"; return 0; fi
  # The resumed review reads the PR thread.
  trust_comments_ok "$PROJECT" pr "$pr" || rc=$?
  if [ "$rc" = 1 ]; then echo "untrusted: it has untrusted comments or reviews"; return 0; fi
  if [ "$rc" != 0 ]; then echo "its comments could not be read"; return 0; fi
  return 1
}

# head_unchanged_for <number> <headRefOid> <marker> — seconds since this cron
# first saw what <marker> tracks for the PR at this head. A new head restarts
# the count from now.
head_unchanged_for() {
  local f="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.$3" now sha since
  now=$(deadline_now)
  read -r sha since 2>/dev/null < "$f" || true
  if [ "${sha:-}" != "$2" ] || ! [[ "${since:-}" =~ ^[0-9]+$ ]]; then
    since="$now"
    echo "$2 $since" > "$f" 2>/dev/null || true
  fi
  echo $((now - since))
}

# review_not_ready_action <number> [<headRefOid>] — print "<action> <updated_at>"
# (action is correct, replan, ask, ...; unknown when it names none) of the PR's
# latest_review_report when that report says not ready, with " browser-only"
# after it when report_browser_only holds. Exit 1, printing nothing, when it is
# not not-ready, there is none, or the comments cannot be read.
# Given a head, also exit 1 unless the report reviewed that head: a report on an
# earlier head is stale.
review_not_ready_action() {
  local report reviewed verdict updated action body only=""
  report=$(latest_review_report "$1") || return 1
  IFS=$'\t' read -r reviewed verdict _ <<<"$report"
  [ -z "${2:-}" ] || [ "$reviewed" = "$2" ] || return 1
  [ "$verdict" = not-ready ] || return 1
  updated=$(cut -f4 <<<"$report")
  body=$(printf '%s' "${report##*$'\t'}" | base64 -d 2>/dev/null | tr -d '*`\r' || true)
  action=$(printf '%s' "$body" | grep -oiE 'action: *[a-z_]+' | head -1 \
    | sed -E 's/^[Aa][Cc][Tt][Ii][Oo][Nn]: *//' | tr '[:upper:]' '[:lower:]' || true)
  report_browser_only "$action" "$body" && only=" browser-only"
  printf '%s %s%s\n' "${action:-unknown}" "$updated" "$only"
}

# report_browser_only <action> <body> — is a browser check the only thing this
# not-ready report leaves open? True when it asks a person, says the host has no
# browser tool, its Findings section (or that section's Blocking part) opens
# by saying there are none, and nothing else shows as open: every selected lens
# but ux completed (Review coverage), and the Verdict section names no second
# thing to do, decision or approval, or unread evidence. <body> comes without
# markdown emphasis. Findings wording it does not know is a no, and the draft
# gets its retry. So is a Review coverage section it cannot read: each of its
# tables needs Lens as the first column and a State (or Engine state) column,
# found by name. The verdict is free prose, so that test knows only the wordings
# listed here and misses any other.
report_browser_only() {
  [ "$1" = ask ] || return 1
  grep -qiE 'no ([a-z]+ )?browser tool|neither playwright-cli nor agent-browser|no playwright-cli or agent-browser' <<<"$2" || return 1
  awk '
    function end_coverage() { if (coverage && !tables) other = 1 }
    /^## / {
      end_coverage()
      h = tolower($0)
      on = (h ~ /findings *$/); verdict = (h ~ /verdict *$/); coverage = (h ~ /review coverage/)
      tables = intable = 0
      next
    }
    verdict && tolower($0) ~ /(two|three|four) things|(^|\. )also |also (needed|required|owed)|could not (be )?(read|fetched|obtained|verified)|approval of|.s approval|sign-?off|decide|decision|must (choose|approve)/ { other = 1 }
    coverage && !/^ *\|/ { intable = 0 }
    coverage && /^ *\|/ {
      n = split(tolower($0), cell, "|")
      for (i = 1; i <= n; i++) gsub(/^[ \t]+|[ \t]+$/, "", cell[i])
      if (!intable) {
        intable = 1; tables++; state = selected = 0
        for (i = 3; i <= n; i++) {
          if (cell[i] ~ /^(engine )?state$/) state = i
          if (cell[i] == "selected") selected = i
        }
        if (cell[2] != "lens" || !state) other = 1
      } else if (state && cell[2] != "ux" && cell[2] !~ /^[-: ]*$/) {
        if (!selected) {
          if (cell[state] !~ /^(completed|not selected|skipped( \(not selected\)|, not selected| by (route|selection))?)$/) other = 1
        } else if (cell[selected] !~ /^no([^a-z]|$)/) {
          if (cell[selected] !~ /^yes([^a-z]|$)/ || cell[state] != "completed") other = 1
        }
      }
    }
    !on || !NF || seen { next }
    /^### / { if (tolower($0) ~ /^### blocking/) { line = ""; in_blocking = 1 } else seen = 1; next }
    line == "" { line = tolower($0); if (in_blocking) seen = 1 }
    END { end_coverage(); exit other || line !~ /^(blocking: *)?none([^a-z]|$)|^no (open )?(blocking )?findings?([^a-z]|$)/ }
  ' <<<"$2"
}

# report_verdict <body> — ready, not-ready or unknown, for a review report
# body with its markdown emphasis stripped. The report's own "Verdict:" line
# decides ("Verdict: ready" exactly, or "Verdict: not ready ..."); only a
# report without one falls back to its "ready: true|false".
report_verdict() {
  local verdict
  verdict=$(printf '%s\n' "$1" | grep -iE -m1 '^verdict:' || true)
  if [ -n "$verdict" ]; then
    if printf '%s' "$verdict" | grep -qiE '^verdict: *ready[[:space:]]*$'; then echo ready
    elif printf '%s' "$verdict" | grep -qiE '^verdict: *not ready'; then echo not-ready
    else echo unknown; fi
  elif printf '%s\n' "$1" | grep -qiE 'ready: *false'; then echo not-ready
  elif printf '%s\n' "$1" | grep -qiE 'ready: *true'; then echo ready
  else echo unknown; fi
}

# latest_review_report <number> — print "<reviewed sha>\t<verdict>\t<url>\t
# <updated_at>\t<base64 body>" for the PR's newest_review_report
# (lib/prior-review.sh); the verdict is report_verdict's. Exit 1 when there is
# none, 2 when the comments cannot be read.
latest_review_report() {
  local report updated url b64 body reviewed
  report=$(newest_review_report "$PROJECT" "$1") || return
  IFS=$'\t' read -r updated b64 url <<<"$report"
  body=$(printf '%s' "$b64" | base64 -d 2>/dev/null | tr -d '*`') || return 2
  reviewed=$(printf '%s\n' "$body" | grep -iE -m1 '^reviewed commit:' \
    | sed -E 's/^[^:]*: *//; s/[[:space:]].*$//' || true)
  # "-" for a report naming no commit: read's tab IFS would drop an empty field.
  printf '%s\t%s\t%s\t%s\t%s\n' "${reviewed:--}" "$(report_verdict "$body")" "$url" "$updated" "$b64"
}

# draft_review_blocks <number> <headRefOid> — true, with a log line, when the
# draft may not be promoted: its latest trusted review report says not ready, or
# its comments cannot be read this tick. The report counts whichever head it
# reviewed (#597): a new head may be only a rebase, and nothing reviews a draft
# again. A newer ready report releases the draft, or someone marking it ready.
draft_review_blocks() {
  local report reviewed verdict rc=0
  report=$(latest_review_report "$1") || rc=$?
  case "$rc" in
    0) ;;
    1) return 1 ;;
    *) log "$PROJECT: draft PR #$1 — could not read its comments for a review verdict, not promoting it this tick"
       return 0 ;;
  esac
  IFS=$'\t' read -r reviewed verdict _ <<<"$report"
  [ "$verdict" = not-ready ] || return 1
  log "$PROJECT: draft PR #$1 — its latest review (of ${reviewed:0:7}, head ${2:0:7}) says not ready, not promoting it"
}

# close_failed_run_pr <number> <run_id> <reason> <sha> <body> <report url> —
# close a PR a failed run left parked and not reviewed ready at its head, and
# release the issue it closes for a fresh run (lachesis_release_issue, one
# comment). The branch stays. Exit 1 when the close failed.
close_failed_run_pr() {
  local pr="$1" run="$2" reason="$3" sha="$4" issue pointer released
  if [ -n "$6" ]; then
    pointer="the next run must address the blocking findings in the last review: $6"
  else
    pointer="the run left no review of this head"
  fi
  if ! gh pr close "$pr" --comment "Closing this PR: failed archon run $run left it behind ($reason), and it is not reviewed ready at its head ${sha:0:7}. A fresh run redoes the work; $pointer. The branch is kept.

<!-- lachesis:automated -->" >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
    log "$PROJECT: PR #$pr — could not close it (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
    return 1
  fi
  log "$PROJECT: closed PR #$pr, left by failed archon run $run ($reason) and not reviewed ready at ${sha:0:7}"
  issue=$(pr_closing_issue "$5")
  [ -n "$issue" ] || return 0
  if lachesis_release_issue "$(project_repo "$PROJECT")" "$issue"; then
    released="Released archon:in-progress: $requeue_note"
  else
    log "$PROJECT: #$issue — could not release it for a fresh run after closing PR #$pr"
    released="Could not release archon:in-progress: it needs re-queueing by hand."
  fi
  gh issue comment "$issue" --repo "$(project_repo "$PROJECT")" --body "PR #$pr was orphaned by failed archon run $run ($reason). Closed it so a fresh run can redo this; $pointer. $released

<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || log "$PROJECT: #$issue — could not comment on the release after closing PR #$pr"
}

# trial_fix_due <number> <headRefName> <headRefOid> <correct> — true, with the
# launch in TRIAL_FIX_RUN, when a trial's PR (lib/trials.sh) needs its code
# changed: its review asks for a correction, or its checks have failed on one
# head for TRIAL_RED_SECONDS, so that a check main broke has time to recover.
# The owner's gate is not one of them: its failure is the owner's to judge.
# The model that wrote it makes the change, never another.
TRIAL_RED_SECONDS="${TRIAL_RED_SECONDS:-3600}"
trial_fix_due() {
  local pr="$1" head="$2" sha="$3" correct="$4" checks need="its review asks for a correction"
  if [ "$correct" != 1 ]; then
    checks=$(failing_check_names "$pr") || return 1
    checks=$(grep -vxE '(un)?safe-change' <<<"$checks") || true
    if [ -z "$checks" ]; then
      rm -f "${MAINTENANCE_STATE_DIR:?}/${PROJECT:?}-${pr:?}.trial-red-seen"
      return 1
    fi
    [ "$(head_unchanged_for "$pr" "$sha" trial-red-seen)" -ge "$TRIAL_RED_SECONDS" ] || return 1
    need="its checks fail: ${checks//$'\n'/, }"
  fi
  trial_fix_run "$PROJECT" "$head" "$pr" "$need"
}

# trial_left_drafts — list_prs rows of the trial drafts whose review passed the
# code (trial_left_draft) and that GitHub does not call CLEAN. The run that
# opened one is over, so no other path finishes it.
trial_left_drafts() {
  local row head
  compgen -G "$TRIAL_DIR/$PROJECT--*" >/dev/null || return 0
  while IFS= read -r row; do
    head=$(cut -f2 <<<"$row")
    if [ -n "$head" ] && trial_left_draft "$PROJECT" "$head"; then printf '%s\n' "$row"; fi
  done < <(list_prs full '.isDraft == true and (.mergeStateStatus | IN("UNSTABLE", "BLOCKED"))')
}

# list_prs full|merge <jq select expression> — open PRs of the current repo
# whose author the trust gate admits at that level (lib/trust.sh: `full` =
# archon may work it, `merge` = may also be a merge-only bot's PR), one
# "<number>\t<headRefName>\t<hold>\t<headRefOid>\t<mergeStateStatus>\t<author>\t<body>"
# row each. Untrusted PRs are dropped here, before any phase sees them, and
# the owner is told once.
list_prs() {
  local level="$1" select="$2" json
  json=$(gh pr list --state open --json number,mergeStateStatus,isDraft,headRefName,headRefOid,labels,body,author,isCrossRepository,title,createdAt 2>/dev/null || echo "[]")
  trust_filter_prs "$PROJECT" "$level" <<<"$json" \
    | jq -r --arg held "$TRUST_HELD_LABEL" ".[] | select($select)"' | [.number, .headRefName, ((.labels // []) | map(.name) | (index("hold") or index($held))), .headRefOid, .mergeStateStatus, (.author.login // ""), ((.body // "") | gsub("[\\t\\r\\n]"; " "))] | @tsv' 2>/dev/null || true
}

# UNSAFE_CHANGE_CHECK: the repo-side check (pull_request_target, policy read
# from the base branch) that fails a PR doing anything on the repo's denylist
# (.github/unsafe-change.yml: CI/deploy/infra paths, secrets/auth paths, new
# dependencies, process/env/socket code, migrations beyond the app schema).
# Every factory PR in a repo with the policy needs a finished verdict on its
# head before merging (pr_merge_decision); one from an issue only automated
# screening vetted additionally needs a fresh pass (pr_scope_decision).
UNSAFE_CHANGE_CHECK="${UNSAFE_CHANGE_CHECK:-unsafe-change}"
UNSAFE_CHANGE_POLICY="${UNSAFE_CHANGE_POLICY:-.github/unsafe-change.yml}"

# label_change_times <issue or PR number> <label...> — each time one of those
# labels was put on or taken off it, one per line. Return 1 when its events
# cannot be read or parsed.
label_change_times() {
  local n="$1" events
  shift
  events=$(gh api --paginate "repos/$(project_repo "$PROJECT")/issues/$n/events" 2>/dev/null) || return 1
  printf '%s' "$events" | jq -r '
    select(type == "array") | .[]
    | select((.event == "labeled" or .event == "unlabeled") and (.label.name | IN($ARGS.positional[])))
    | .created_at' --args "$@" 2>/dev/null
}

# unsafe_change_fresh <number> <view-json> <screened issues> <factory 0|1> — for
# a PR whose unsafe-change check passed, prints ok, wait or hold <why>. The check
# reads labels when it runs: the source issues', and on a factory PR the PR's own
# $TRUST_SOURCE_VETTED_LABEL, which exempts it. A pass from before one of them
# last changed judged other labels (#461): a "not applicable" before screening,
# or a pass before the owner's approval was taken off. Each such newest run is
# re-run (wait); one that cannot be, or whose re-run has not started a tick
# later, holds. While the PR still carries the exemption no pass counts: wait
# for sync_source_vetted_label to take it off.
unsafe_change_fresh() {
  local pr="$1" view="$2" screened="$3" factory="$4" n times t since="" stale marker id exempt
  if [ "$factory" = 1 ]; then
    if ! exempt=$(printf '%s' "$view" | jq -r --arg l "$TRUST_SOURCE_VETTED_LABEL" 'any(.labels[]?; .name == $l)' 2>/dev/null) \
       || ! times=$(label_change_times "$pr" "$TRUST_SOURCE_VETTED_LABEL"); then
      echo "hold could not read the labels of PR #$pr"; return
    fi
    [ "$exempt" = false ] || { echo wait; return; }
    for t in $times; do [[ "$t" > "$since" ]] && since="$t"; done
  fi
  for n in $screened; do
    if ! times=$(label_change_times "${n#\#}" "$TRUST_SCREENED_LABEL" "$TRUST_APPROVED_LABEL"); then
      echo "hold could not read the label history of linked issue $n"; return
    fi
    for t in $times; do [[ "$t" > "$since" ]] && since="$t"; done
  done
  [ -n "$since" ] || { echo ok; return; }
  if ! stale=$(printf '%s' "$view" | jq -r --arg c "$UNSAFE_CHANGE_CHECK" --arg since "$since" "$_NEWEST_CHECK_RUNS_JQ"'
        newest_check_runs[]
        | select((.name // .context) == $c)
        | select((.startedAt // "") <= $since)
        | "\(((.detailsUrl // .targetUrl // "") | capture("/actions/runs/(?<id>[0-9]+)/").id) // "-") \(.startedAt // "-")"' 2>/dev/null); then
    echo "hold could not parse the checks of PR #$pr"; return
  fi
  [ -n "$stale" ] || { echo ok; return; }
  if [[ $'\n'"$stale" == *$'\n- '* ]]; then
    echo "hold $UNSAFE_CHANGE_CHECK passed before the labels it reads last changed (screened issue${screened}) and cannot be re-run"; return
  fi
  marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$pr.unsafe-change-rerun"
  if [ "$(cat "$marker" 2>/dev/null)" = "$stale" ]; then
    echo "hold $UNSAFE_CHANGE_CHECK re-run did not start: it passed before the labels it reads last changed (screened issue${screened})"; return
  fi
  for id in $(printf '%s\n' "$stale" | cut -d' ' -f1); do
    if ! gh run rerun "$id" --repo "$(project_repo "$PROJECT")" >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
      echo "hold could not re-run the stale $UNSAFE_CHANGE_CHECK check (run $id)"; return
    fi
  done
  # A lost marker only lets the next tick re-run once more.
  printf '%s\n' "$stale" > "$marker" 2>/dev/null || true
  log "$PROJECT: PR #$pr — $UNSAFE_CHANGE_CHECK passed before the labels it reads last changed (screened issue${screened}); re-ran it" >&2
  echo wait
}

# pr_source_issue_numbers <launched issues> <linked issues> <body> — the numbers
# of the issues a PR came from, one per line: trust_launch_issues' for its run,
# those it links, and those its body closes with a keyword.
pr_source_issue_numbers() {
  printf '%s\n%s\n%s\n' "$1" "$2" \
      "$(printf '%s' "$3" | grep -oiE '(close[sd]?|fix(e[sd])?|resolve[sd]?) #[0-9]+' | grep -oE '[0-9]+$')" \
    | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -un || true
}

# pr_screened_issues <number> <view-json> <author> <headRefName> — prints "ok"
# followed by the PR's screened-only source issues (" #44 #45", or nothing), or
# hold <why> when they cannot be established. The issues are those the PR links,
# plus, for a factory PR, those trust_launch_issues prints: the run writes the
# links, so they can add an issue but never stand in for those, and a factory
# PR with no launch on record is held (#462). JSON goes to jq through printf
# pipes, never here-strings, which need a temp file on a full disk.
pr_screened_issues() {
  local pr="$1" view="$2" author="$3" head="$4"
  local refs body created factory=0 launched="" n flag screened=""
  if ! refs=$(printf '%s' "$view" | jq -er '[.closingIssuesReferences[]?.number] | map(tostring) | join(" ")' 2>/dev/null) \
     || ! body=$(printf '%s' "$view" | jq -er '.body // ""' 2>/dev/null) \
     || ! created=$(printf '%s' "$view" | jq -er '.createdAt // ""' 2>/dev/null); then
    echo "hold could not parse PR #$pr"; return
  fi
  if trust_is_factory_pr "$author" "$head"; then
    factory=1
    if ! launched=$(trust_launch_issues "$PROJECT" "$head" "$created"); then
      echo "hold factory PR #$pr has no launch record: its source issue is unknown"; return
    fi
  fi
  for n in $(pr_source_issue_numbers "$launched" "$refs" "$body"); do
    if [ "$factory" = 1 ]; then
      if ! flag=$(trust_issue_screened_only "$PROJECT" "$n"); then
        echo "hold could not read the label history of linked issue #$n"; return
      fi
    elif ! flag=$(gh issue view "$n" --json labels 2>/dev/null \
         | jq -r --arg s "$TRUST_SCREENED_LABEL" --arg o "$TRUST_APPROVED_LABEL" \
             '[.labels[].name] | (index($s) != null and index($o) == null)' 2>/dev/null); then
      echo "hold could not read linked issue #$n"; return
    fi
    case "$flag" in   # jq -e would fail on a literal false; validate here
      true) screened="$screened #$n" ;;
      false) ;;
      *) echo "hold could not read linked issue #$n"; return ;;
    esac
  done
  echo "ok$screened"
}

# unsafe_change_state <view-json> — what the head's unsafe-change check says:
# SUCCESS, FAILURE (also skipped or neutral: no pass), PENDING (also refused over
# billing, or why it failed cannot be read) or MISSING. Return 1 when it cannot
# be parsed.
unsafe_change_state() {
  local checks entry rc=0 kept=""
  checks=$(printf '%s' "$1" | jq -ce --arg c "$UNSAFE_CHANGE_CHECK" \
    '{statusCheckRollup: [.statusCheckRollup[]? | select((.name // .context) == $c)]}' 2>/dev/null) || return 1
  ci_view_refused "$(project_repo "$PROJECT")" "$checks" || rc=$?
  [ "$rc" = 1 ] || { echo PENDING; return; }
  # The newest run says something, so an older one that was refused says nothing.
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    rc=0
    ci_view_refused "$(project_repo "$PROJECT")" "{\"statusCheckRollup\":[$entry]}" || rc=$?
    case "$rc" in 0) ;; 1) kept+="$entry"$'\n' ;; *) echo PENDING; return ;; esac
  done < <(jq -c '.statusCheckRollup[]' <<<"$checks")
  # Every other rollup entry of that name must pass: another workflow can publish
  # a job called unsafe-change too.
  printf '%s' "$kept" | jq -ser "$_NEWEST_CHECK_RUNS_JQ"'
    if length == 0 then "MISSING"
    elif all(outcome == "SUCCESS") then "SUCCESS"
    elif any(failed_outcome or (outcome | IN("SKIPPED", "NEUTRAL"))) then "FAILURE"
    else "PENDING" end' 2>/dev/null
}

# unsafe_change_policy — exit 0 when the repo has an unsafe-change policy, 1 when
# it has none, 2 when that cannot be read.
unsafe_change_policy() {
  local err
  err=$(gh api "repos/$(project_repo "$PROJECT")/contents/$UNSAFE_CHANGE_POLICY" --jq .path 2>&1 >/dev/null) && return 0
  [[ "$err" != *"HTTP 404"* ]] || return 1
  err="${err%%$'\n'*}"
  log "$PROJECT: could not read $UNSAFE_CHANGE_POLICY${err:+: ${err:0:200}}" >&2
  return 2
}

# pr_scope_decision <number> <view-json> <author> <headRefName> — prints ok,
# wait or hold <why>. ok: the PR has no screened-only source issue
# (pr_screened_issues), or its unsafe-change check passed after the labels it
# reads last changed (unsafe_change_fresh). wait: the check is still
# running, was refused over billing (or why it failed cannot be read), or a
# stale pass was just re-run. hold: the check failed, or the repo
# has no unsafe-change policy, or the source issues or anything here could not
# be established. Every step fails closed: this decision is what keeps a PR
# built from a screened public issue from merging something on the denylist.
pr_scope_decision() {
  local pr="$1" view="$2" screened state factory=0
  screened=$(pr_screened_issues "$@")
  case "$screened" in ok|"hold "*) echo "$screened"; return ;; esac
  screened="${screened#ok}"
  if ! state=$(unsafe_change_state "$view"); then
    echo "hold could not parse the checks of PR #$pr"; return
  fi
  case "$state" in
    SUCCESS)
      ! trust_is_factory_pr "$3" "$4" || factory=1
      unsafe_change_fresh "$pr" "$view" "$screened" "$factory" ;;
    FAILURE) echo "hold $UNSAFE_CHANGE_CHECK check failed (screened issue${screened})" ;;
    PENDING) echo wait ;;
    *)
      if unsafe_change_policy; then
        echo wait
      else
        echo "hold no $UNSAFE_CHANGE_POLICY in this repo (screened issue${screened})"
      fi ;;
  esac
}

# pr_merge_decision <number> <view-json> <author> <headRefName> <skip scope 0|1>
# — pr_scope_decision's answer (ok when <skip scope> is 1: held-pr-review
# approved the head, or the caller checks only for a missing verdict because it
# cannot label a hold), or, for a factory PR whose head has no unsafe-change
# verdict in a repo with the policy: missing when the check left nothing on it,
# wait while it may still come (#625).
pr_merge_decision() {
  local scope=ok state rc=0
  [ "$5" = 1 ] || scope=$(pr_scope_decision "$1" "$2" "$3" "$4")
  case "$scope" in "hold "*) echo "$scope"; return ;; esac
  trust_is_factory_pr "$3" "$4" || { echo "$scope"; return; }
  state=$(unsafe_change_state "$2") || state=PENDING
  case "$state" in SUCCESS|FAILURE) echo "$scope"; return ;; esac
  unsafe_change_policy || rc=$?
  case "$rc:$state" in
    1:*) echo "$scope" ;;
    0:MISSING) echo missing ;;
    *) echo wait ;;
  esac
}

# run_not_started_reason <run url> — GitHub's reason, from the run's public page:
# the API does not carry it. Nothing when it cannot be read.
run_not_started_reason() {
  local page
  page=$(curl -fsSL --max-time 20 "$1" 2>/dev/null) || return 0
  printf '%s' "$page" | tr '\n' ' ' \
    | sed -n 's/.*data-target="annotation-message\.annotationContainer"[^>]*>\(.*\)/\1/p' \
    | sed 's/<button.*//; s/<[^>]*>//g; s/&quot;/"/g; s/&#39;/'"'"'/g; s/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g' \
    | tr -d '[:cntrl:]' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-400
}

# report_missing_verdict <number> <headRefOid> <headRefName> — a PR
# pr_merge_decision called missing.
report_missing_verdict() {
  local pr="$1" repo="$(project_repo "$PROJECT")" json err run url wf at last last_at reason
  log "$PROJECT: PR #$pr — waiting for the $UNSAFE_CHANGE_CHECK check before merging: it left no verdict on ${2:0:7}"
  if ! json=$(gh api "repos/$repo/actions/runs?head_sha=$2&per_page=100" 2>&1) \
     || ! run=$(printf '%s' "$json" | jq -er --arg c "$UNSAFE_CHANGE_CHECK" '.workflow_runs | arrays
           | map(select(.name == $c or ((.path // "") | test("/" + $c + "\\.ya?ml$"))))
           | max_by(.created_at) // {}
           | if .conclusion == "startup_failure" then "\(.workflow_id) \(.created_at) \(.html_url)" else "-" end' 2>/dev/null); then
    err="${json%%$'\n'*}"
    log "$PROJECT: PR #$pr — could not read workflow runs${err:+: ${err:0:200}}; retrying next tick"
    deadline_mark no-verdict "$PROJECT" "$pr" "$2" "$3" "no $UNSAFE_CHANGE_CHECK check on its head; could not read workflow runs"
    return 0
  fi
  if [ "$run" != - ]; then
    read -r wf at url <<<"$run"
    if ! json=$(gh api "repos/$repo/actions/workflows/$wf/runs?status=success&per_page=1" 2>&1) \
       || ! last=$(printf '%s' "$json" | jq -er '.workflow_runs | arrays | .[0] // {} | "\(.id // 0) \(.created_at // "")"' 2>/dev/null); then
      err="${json%%$'\n'*}"
      log "$PROJECT: PR #$pr — could not read workflow history${err:+: ${err:0:200}}; retrying next tick"
      deadline_mark no-verdict "$PROJECT" "$pr" "$2" "$3" "no $UNSAFE_CHANGE_CHECK check on its head; could not read workflow history"
      return 0
    fi
    read -r last last_at <<<"$last"
    if [[ ! "$last_at" > "$at" ]]; then
      if ! trust_notified "$PROJECT" unsafe-change-not-started "$last"; then
        reason=$(run_not_started_reason "$url")
        trust_notify_once "$PROJECT" unsafe-change-not-started "$last" \
          "The $UNSAFE_CHANGE_CHECK check on $PROJECT does not start, so its factory PRs wait unmerged (first: #$pr). Once it starts again, push to each waiting PR or edit its description to run it. GitHub: ${reason:-the reason is on the run page.} $url" \
          "$UNSAFE_CHANGE_CHECK check not starting on $PROJECT"
      fi
      deadline_mark check-not-started "$PROJECT" "$pr" "$2" "$3" "$UNSAFE_CHANGE_CHECK workflow did not start ($url)"
      return 0
    fi
  fi
  deadline_mark no-verdict "$PROJECT" "$pr" "$2" "$3" "no $UNSAFE_CHANGE_CHECK check on its head; edit its description to start it"
}

# sync_source_vetted_label <number> <author> <headRefName> — make a factory PR
# carry $TRUST_SOURCE_VETTED_LABEL exactly when pr_screened_issues finds nothing
# that needs the unsafe-change check, so a project's check.py and the merge gate
# judge the same issues. A failed read or edit is retried next tick.
sync_source_vetted_label() {
  local pr="$1" view labelled screened flag
  if ! view=$(gh pr view "$pr" --json body,createdAt,closingIssuesReferences,labels 2>/dev/null) \
     || ! labelled=$(printf '%s' "$view" | jq -r --arg l "$TRUST_SOURCE_VETTED_LABEL" 'any(.labels[]?; .name == $l)' 2>/dev/null); then
    log "$PROJECT: PR #$pr — could not read it to decide $TRUST_SOURCE_VETTED_LABEL, retrying next tick"
    return 0
  fi
  screened=$(pr_screened_issues "$pr" "$view" "$2" "$3")
  case "$screened:$labelled" in
    ok:true) return 0 ;;
    ok:*) flag=--add-label ;;
    *:true) flag=--remove-label ;;
    *) return 0 ;;
  esac
  if gh pr edit "$pr" "$flag" "$TRUST_SOURCE_VETTED_LABEL" >/dev/null 2>&1; then
    log "$PROJECT: PR #$pr — $flag $TRUST_SOURCE_VETTED_LABEL (screening: $screened)"
  else
    log "$PROJECT: PR #$pr — $flag $TRUST_SOURCE_VETTED_LABEL failed, retrying next tick"
  fi
}

# release_finished_run_branch <headRefName> — let a later run check out the PR
# branch of a ship run that has completed. The engine keeps the worktree of a run
# launched with --branch, and git refuses a branch another worktree holds. A
# running, paused or failed run keeps its branch, and so does a trial whose fix
# launch is still pending (pipeline-health's run snapshot can predate it): it
# may still work, be resumed, or be adopted there (recorded in TRIAL_FIX_HELD
# so Phase 2 honours the same answer this tick even if the window ends before
# Phase 2 runs). Not when this tick cannot tell.
release_finished_run_branch() {
  local out
  case "$1" in archon/task-archon-ship-*) ;; *) return 0 ;; esac
  archon_runs_known && archon_failed_runs_known || return 0
  if archon_branch_active_run "$1" >/dev/null || archon_branch_failed_run "$1" >/dev/null; then return 0; fi
  if trial_fix_pending "$PROJECT" "$1"; then
    TRIAL_FIX_HELD+="$1"$'\n'
    return 0
  fi
  if ! out=$(runas_release_branch "$PROJECT" "$1" 2>&1 </dev/null); then
    log "$PROJECT: could not release $1 from its finished run's worktree: ${out##*$'\n'}"
  elif [ -n "$out" ]; then
    log "$PROJECT: $out"
  fi
}

# merge_precondition_clear <number> <author> [<view-json>] — whether the PR
# may be promoted or merged this tick as far as a merge precondition goes
# (lib/merge-precondition.sh, #325): exit 0 when its description and up to 3
# linked issues state none. Exit 1, with a log line, when one does: only the
# owner can confirm it is met, so the PR gets $HOLD_LABEL, one comment naming
# the precondition (a linked issue by number only: its text may be a bridge
# issue's) and one ntfy. The owner confirms by removing the label: the
# <project>-<PR>.precondition-held marker then lets it through, as does
# held-pr-review having left it to the owner. Exit 2, with a log line, when
# the PR or a linked issue cannot be read: it is held this tick, unlabelled.
# A merge-only bot's PR is never read, its body carries upstream text.
# <view-json> is the PR's `gh pr view --json body,closingIssuesReferences`,
# read here when not given.
merge_precondition_clear() {
  local pr="$1" view="${3:-}" marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.precondition-held"
  local found rc=0 source quote=""
  [ "$(trust_pr_level "$2" false)" = full ] || return 0
  [ ! -f "$marker" ] || return 0
  case "$(held_review_get "$PROJECT" "$pr")" in *" owner "*) return 0 ;; esac
  [ -n "$view" ] || view=$(gh pr view "$pr" --json body,closingIssuesReferences 2>/dev/null) || view=""
  found=$(merge_precondition_find "$(project_repo "$PROJECT")" "$view") || rc=$?
  case "$rc" in
    1) return 0 ;;
    2) log "$PROJECT: PR #$pr — could not read $found for a merge precondition, not promoting or merging it this tick"
       return 2 ;;
  esac
  source="${found%%$'\n'*}"
  if ! gh pr edit "$pr" --add-label "$HOLD_LABEL" >/dev/null 2>&1; then
    log "$PROJECT: PR #$pr — $source states a merge precondition, but could not add $HOLD_LABEL; retrying next tick"
    return 1
  fi
  touch "$marker" 2>/dev/null || true
  [ "$found" = "$source" ] || quote=$'\n\n'$(printf '%s\n' "${found#*$'\n'}" | sed 's/^/> /')
  gh pr comment "$pr" --body "Holding this PR for the owner: $source states a precondition to meet before it merges.$quote

The factory cannot confirm it is met. Remove the \`$HOLD_LABEL\` label once it is, and pr-maintenance merges the PR as usual (alexsiri7/interstellarai.net#325).

<!-- lachesis:automated -->" >/dev/null 2>&1 || log "$PROJECT: PR #$pr — could not post the merge-precondition comment"
  ntfy_alert -u "PR held for an owner precondition" \
    "PR #$pr is held for the owner: $source states a precondition to meet before it merges. Remove $HOLD_LABEL once it is met. https://github.com/$(project_repo "$PROJECT")/pull/$pr" \
    default shield || true
  log "$PROJECT: PR #$pr — $source states a precondition to meet before it merges; labelled $HOLD_LABEL for the owner"
  return 1
}

# held_review_merge_gate <number> <headRefOid> <view-json> — what
# held-pr-review.sh's record (lib/held-review.sh) lets Phase 1 do with an
# unlabelled PR it lists. Sets HELD_APPROVED=1 when the review approved this
# very head: the merge skips pr_scope_decision and is pinned to that head (a
# factory PR in a repo with the policy still needs a finished unsafe-change
# verdict on its head, which may be a failed one). Exit
# 1, with a log line, when the PR must not merge this tick: the review blocked
# this head (Phase 2 corrects it), or the head moved since the review. A moved
# head is held again for another review, except a $TRUST_HELD_LABEL record
# whose checks other than unsafe-change failed or are absent: held-pr-review.sh
# cannot review that head and would drop $TRUST_HELD_LABEL again, while the
# label keeps Phase 2 and pipeline-health from fixing it (`hold` records are
# always re-held, since held-pr-review.sh skips them). No record, or the owner
# handed back a PR the review left to them: exit 0, and Phase 1 goes on as for
# any PR.
held_review_merge_gate() {
  local rec sha verdict label checks=""
  local -a edit=()
  HELD_APPROVED=0
  rec=$(held_review_get "$PROJECT" "$1") || return 0
  read -r sha verdict label <<<"$rec"
  if [ "$sha" != "$2" ]; then
    [ "$label" != "$TRUST_HELD_LABEL" ] || checks=$(checks_but_scope "$3") || checks=""
    case "$checks" in
      failed|none)
        log "$PROJECT: PR #$1 moved since held-pr-review's $verdict at ${sha:0:7}, checks $checks — leaving it unheld, not merging" ;;
      *)
        log "$PROJECT: PR #$1 moved since held-pr-review's $verdict at ${sha:0:7} — holding it ($label) for another review"
        edit=(--add-label "$label") ;;
    esac
    [ "$verdict" != approve ] || edit+=(--remove-label "$TRUST_APPROVED_LABEL")
    [ "${#edit[@]}" = 0 ] || gh pr edit "$1" "${edit[@]}" >/dev/null 2>&1 \
      || log "$PROJECT: PR #$1 — could not edit its labels, retrying next tick"
    return 1
  fi
  case "$verdict" in
    approve) HELD_APPROVED=1 ;;
    block)
      log "$PROJECT: PR #$1 — held-pr-review returned it for correction at ${sha:0:7}, not merging"
      return 1 ;;
    owner)
      log "$PROJECT: PR #$1 — the owner took it off $label after held-pr-review left it to them"
      held_review_forget "$PROJECT" "$1" ;;
  esac
}

# merge_landed <number> — exit 0, with a log line, when GitHub reads the PR as
# merged although `gh pr merge` failed: gh deletes the branch after merging, and
# an error there fails the whole command. An unreadable state is not merged.
merge_landed() {
  [ "$(gh_pr_state "$PROJECT" "$1")" = MERGED ] || return 1
  log "$PROJECT: PR #$1 — is merged, although gh pr merge failed"
}

# pr_checks_green <number> — exit 0 when the PR has at least one check and
# the newest run of every one concluded success, neutral or skipped: the rule
# the deliver tail's check-ci applies, so a run resumed on it concludes instead
# of re-pausing. Not mergeStateStatus CLEAN, which looks only at required
# checks. Exit 1 when they are not all green, 2 when they could not be read or
# parsed: not green either, but nothing is known about them.
pr_checks_green() {
  local view rc=0
  view=$(gh pr view "$1" --json statusCheckRollup 2>/dev/null) || return 2
  checks_green "$view" || rc=$?
  case "$rc" in 0|1) return "$rc" ;; *) return 2 ;; esac
}

# superseded_blocked <number> <reviewed sha> — exit 0, with why in
# SUPERSEDED_WHY, when the PR may not be closed as superseded; exit 1 when it
# may: the factory opened it from this repo, it is not held, its head is the
# reviewed one, every issue it came from is closed as completed, and main is
# green. The issue its run was launched for is one of them; only a PR whose
# branch has no launch on record is judged without it. Everything is read
# afresh, never from the tick's listing or the review, and what cannot be read
# blocks. Sets SUPERSEDED_ISSUES and SUPERSEDED_MAIN for the close comment, so
# never call it in a subshell.
superseded_blocked() {
  local pr="$1" repo view fields state base author head oid cross created held
  local refs body launched n issue rc=0
  repo=$(project_repo "$PROJECT")
  SUPERSEDED_WHY="it could not be read" SUPERSEDED_ISSUES="" SUPERSEDED_MAIN=""
  view=$(gh pr view "$pr" --json state,author,headRefName,headRefOid,baseRefName,isCrossRepository,labels,body,createdAt,closingIssuesReferences 2>/dev/null) || return 0
  fields=$(printf '%s' "$view" | jq -er --arg hold "$HOLD_LABEL" --arg held "$TRUST_HELD_LABEL" '
    [.state, .baseRefName, .author.login, .headRefName, .headRefOid, (.isCrossRepository | tostring), .createdAt,
     (.labels | any(.name == $hold or .name == $held) | tostring)]
    | select(all(type == "string" and . != "")) | @tsv' 2>/dev/null) || return 0
  IFS=$'\t' read -r state base author head oid cross created held <<<"$fields"
  # An issue of this repo by number, one of another by its URL.
  refs=$(printf '%s' "$view" | jq -er --arg here "https://github.com/$repo/issues/" \
    '[.closingIssuesReferences[].url | ltrimstr($here)] | join(" ")' 2>/dev/null) || return 0
  body=$(printf '%s' "$view" | jq -r '.body // ""' 2>/dev/null) || return 0
  if [ "$state" != OPEN ] || [ "$base" != main ]; then
    SUPERSEDED_WHY="it is not an open PR into main"; return 0
  fi
  if [ "$(trust_pr_level "$author" "$cross")" != full ] || ! trust_is_factory_pr "$author" "$head"; then
    SUPERSEDED_WHY="the factory did not open it from this repo"; return 0
  fi
  [ "$held" = false ] || { SUPERSEDED_WHY="it is on hold"; return 0; }
  [ "$oid" = "$2" ] || { SUPERSEDED_WHY="its head moved since the review"; return 0; }

  launched=$(trust_launch_issues "$PROJECT" "$head" "$created") || [ "$?" = 3 ] || {
    SUPERSEDED_WHY="the issue its run was launched for could not be established"; return 0
  }
  for n in $(pr_source_issue_numbers "$launched" "$refs" "$body") \
           $(printf '%s' "$refs" | tr ' ' '\n' | grep -vE '^[0-9]+$'); do
    issue="$n"
    [[ "$n" == *[!0-9]* ]] || issue="#$n"
    state=$(gh issue view "$n" --repo "$repo" --json state,stateReason 2>/dev/null \
      | jq -er '"\(.state) \(.stateReason)"' 2>/dev/null) || state=unreadable
    if [ "$state" != "CLOSED COMPLETED" ]; then
      SUPERSEDED_WHY="its issue $issue is not closed as completed ($state)"; return 0
    fi
    SUPERSEDED_ISSUES="${SUPERSEDED_ISSUES:+$SUPERSEDED_ISSUES, }$issue"
  done
  [ -n "$SUPERSEDED_ISSUES" ] || { SUPERSEDED_WHY="no issue it closes is known"; return 0; }

  SUPERSEDED_MAIN=$(main_checks_green "$repo") || rc=$?
  case "$rc" in
    0) return 1 ;;
    1) SUPERSEDED_WHY="main's required checks are not green" ;;
    *) SUPERSEDED_WHY="main's checks could not be read" ;;
  esac
}

# close_superseded_pr <number> <sha> <report updated_at> <ref> <carrier sha>
# <report url> — close a PR whose fix main already carries; the branch stays.
# The close is recorded first and once per head: a PR the owner reopens there is
# theirs. A failed close puts the outcome back, so the next tick retries it.
close_superseded_pr() {
  local pr="$1" sha="$2" marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.superseded" carrier="$4"
  [[ "$carrier" != "#"* ]] || carrier="$carrier ($5)"
  if ! echo "$sha $3 closed $4" > "$marker"; then
    log "$PROJECT: PR #$pr — could not record its close as superseded, not closing it"
    return 0
  fi
  if ! gh pr close "$pr" --comment "Closing this PR as superseded: main already carries its fix, in $carrier. The review of ${sha:0:7} found it: $6

Checked before closing: closed as completed: $SUPERSEDED_ISSUES; main's required checks pass at ${SUPERSEDED_MAIN:0:7}. The branch is kept: reopen this PR if it is still needed, and it will not be closed for this again at this head.

<!-- lachesis:automated -->" >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
    echo "$sha $3 superseded $4" > "$marker" || true
    log "$PROJECT: PR #$pr — could not close it as superseded (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
    return 0
  fi
  log "$PROJECT: closed PR #$pr as superseded by $carrier: its review at ${sha:0:7} found the fix on main"
}

# settle_superseded_pr <number> <headRefName> <headRefOid> <body> — close the PR
# when its review report at this head says main already carries its fix and
# superseded_blocked finds nothing against it (#575). Otherwise do nothing: the
# phases below treat it as any other PR. The report is read once per version,
# and only for a PR that may be closed, so most ticks make no Claude call.
settle_superseded_pr() {
  local pr="$1" sha="$3" marker="$MAINTENANCE_STATE_DIR/${PROJECT}-$1.superseded"
  local report reviewed verdict url updated b64 seen_sha="" seen_updated="" outcome="" ref="" carrier rc=0
  report=$(latest_review_report "$pr") || rc=$?
  if [ "$rc" != 0 ]; then
    [ "$rc" = 1 ] || log "$PROJECT: PR #$pr — could not read its comments for a review saying main already carries its fix, retrying next tick"
    return 0
  fi
  IFS=$'\t' read -r reviewed verdict url updated b64 <<<"$report"
  [ "$reviewed" = "$sha" ] && [ "$verdict" = not-ready ] || return 0
  { read -r seen_sha seen_updated outcome ref < "$marker"; } 2>/dev/null || true
  if [ "$seen_sha" != "$sha" ]; then outcome=""; fi
  if [ "$outcome" = closed ]; then return 0; fi
  if [ "$seen_updated" != "$updated" ]; then outcome=""; fi
  if [ "$outcome" = other ]; then return 0; fi
  # A live run may still fix the PR.
  if under_live_review "$pr" "$sha" || archon_branch_active_run "$2" >/dev/null \
     || pr_owned_by_live_run "$pr" "$2" "$4"; then
    return 0
  fi
  if superseded_blocked "$pr" "$sha"; then
    log "$PROJECT: PR #$pr — not checking whether main already carries its fix: $SUPERSEDED_WHY"
    return 0
  fi
  if [ -z "$outcome" ]; then
    if [ "$QUOTA_HELD" = 1 ]; then
      log "$PROJECT: PR #$pr — its review may say main already carries its fix, not read: Claude rate limit in effect"
      return 0
    fi
    if ! outcome=$(printf '%s' "$b64" | base64 -d | superseded_read); then
      log "$PROJECT: PR #$pr — could not read whether its review says main already carries its fix, retrying next tick"
      return 0
    fi
    read -r outcome ref <<<"$outcome"
    echo "$sha $updated $outcome $ref" > "$marker" || true
    log "$PROJECT: PR #$pr — its review at ${sha:0:7} reads as: $outcome $ref"
    if [ "$outcome" != superseded ]; then return 0; fi
    # The read can take minutes.
    if superseded_blocked "$pr" "$sha"; then
      log "$PROJECT: PR #$pr — not closing it as superseded by $ref: $SUPERSEDED_WHY"
      return 0
    fi
  fi
  if ! carrier=$(superseded_on_main "$PROJECT" "$ref"); then
    log "$PROJECT: PR #$pr — not closing it as superseded: could not confirm that $ref is on main"
    return 0
  fi
  close_superseded_pr "$pr" "$sha" "$updated" "$ref" "$carrier" "$url"
}

ENDED_RUNS_TAKEN=0
for PROJECT in "${PROJECTS[@]}"; do
  REPO_DIR="$BASE_DIR/$PROJECT"

  if [ ! -d "$REPO_DIR/.git" ]; then
    log "$PROJECT: not a git repo, skipping"
    continue
  fi

  cd "$REPO_DIR"
  ensure_hold_label "$PROJECT"
  gh label create "$TRUST_HELD_LABEL" --repo "$(project_repo "$PROJECT")" \
    --color "d93f0b" --description "Held by the factory for the owner" 2>/dev/null || true
  gh label create "$TRUST_SOURCE_VETTED_LABEL" --repo "$(project_repo "$PROJECT")" \
    --color "0e8a16" --description "Every source issue of this factory PR is owner-vetted" 2>/dev/null || true

  # --- Tell each repo's unsafe-change check which factory PRs are exempt ---
  # Before Phase 1, so a check it re-runs already reads the right label. And
  # free the branches Phase 2 may hand to another run.
  TRIAL_FIX_HELD=$'\n'
  FACTORY_PRS=$(list_prs full 'true')
  while IFS=$'\t' read -r PR HEAD _ _ _ AUTHOR _; do
    [ -n "$PR" ] || continue
    trust_is_factory_pr "$AUTHOR" "$HEAD" || continue
    sync_source_vetted_label "$PR" "$AUTHOR" "$HEAD"
    release_finished_run_branch "$HEAD"
  done <<< "$FACTORY_PRS"

  # --- Resume runs parked on CI attention whose PR is now green ---
  # A ship run that saw late red it did not introduce pauses at the CI
  # attention step, waiting for someone to re-run the check and resume it, and
  # pr_owned_by_live_run keeps every phase below off its PR meanwhile (#174).
  # Green CI is that someone: resume the run so it flips its own draft ready
  # and exits, and a later tick merges it. Never merge under the paused run —
  # --delete-branch would take its worktree. Every node after the pause is a
  # script, so this runs while QUOTA_HELD too.
  if archon_runs_known; then
    ARCHON_PRS=$(list_prs merge '.headRefName | startswith("archon/task-")')
    while IFS=$'\t' read -r PR HEAD HOLD _; do
      [ -n "$PR" ] || continue
      RUN=$(archon_branch_ci_attention_run "$HEAD") || continue
      pr_on_hold "$PR" "$HOLD" && continue
      if ! pr_checks_green "$PR"; then
        log "$PROJECT: PR #$PR — run $RUN is parked on CI attention and the checks are not all green yet"
        continue
      fi
      log "$PROJECT: PR #$PR is green — resuming run $RUN parked on CI attention"
      RESUME_FAILED="$ARCHON_PARKED_MARKER_DIR/ci-resume-failed-$RUN"
      if ACK=$(CLAUDECODE=0 ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1 \
          archon workflow resume "$RUN" --detach --json --cwd "$ARCHON_RUNS_CWD" 2>&1 | tail -1); then
        rm -f "$RESUME_FAILED"
      else
        mkdir -p "$ARCHON_PARKED_MARKER_DIR"
        printf 'PR #%s is green; archon workflow resume %s failed: %s\n' "$PR" "$RUN" "$ACK" > "$RESUME_FAILED"
      fi
      log "$PROJECT: resume $RUN — $ACK"
    done <<< "$ARCHON_PRS"
  fi

  # --- Close factory PRs whose review found the fix already on main ---
  # Before every phase that would spend an attempt on one (#575: #539 went
  # through three and an escalation). pipeline-health-cron.sh closes any open
  # escalation about a PR once it is closed.
  if archon_runs_known; then
    while IFS=$'\t' read -r PR HEAD HOLD SHA _ AUTHOR BODY; do
      [ -n "$PR" ] || continue
      trust_is_factory_pr "$AUTHOR" "$HEAD" || continue
      pr_on_hold "$PR" "$HOLD" && continue
      settle_superseded_pr "$PR" "$HEAD" "$SHA" "$BODY"
    done <<< "$FACTORY_PRS"
  fi

  # --- Retry runs that failed in the review stage, once CI is green ---
  # An archon-ship-block run whose only failure is its review stage (the
  # review model replied with prose instead of its JSON verdict, a review node
  # touched the checkout, a review script such as publish broke) left a
  # finished, CI-green PR that the failed-run guard below then keeps from
  # merging forever (2026-10-26: 15 PRs parked 3-6 days).
  # Resume the run, so it re-runs its own review and either flips the PR ready
  # itself or fails again. Never --adopt (an adopted run leaves the open-work
  # inbox and unparks the PR whatever the new verdict), and never merge here:
  # the guard stays in front of Phase 0/1. At most one resume per project per
  # tick, and per PR REVIEW_RETRY_MAX for a review failure and
  # REVIEW_INFRA_RETRY_MAX for a review-infra one, each counted apart before the
  # launch (#331: a recurring publish bug spent every review retry). The resume
  # re-runs AI nodes, which the shim does not quota-gate, so QUOTA_HELD holds
  # it. Full trust only: the review reads the PR.
  # A failed run's PR whose newest trusted review report says ready at its very
  # head, with every check green, met the bar the run itself merges on: it is
  # released (failed_run_released) and every phase below treats it like any
  # other PR. One that stays parked, not reviewed ready at a head unchanged for
  # FAILED_RUN_CLOSE_SECONDS, is closed and its issue released for a fresh
  # run; any other parked PR is marked for lib/deadlines.sh, so the loop
  # visits them all even after this tick's one retry.
  if archon_failed_runs_known && archon_runs_known; then
    RETRY_PRS=$(list_prs full '.headRefName | startswith("archon/task-")')
    RETRIED=0
    while IFS=$'\t' read -r PR HEAD HOLD SHA _ _ BODY; do
      [ -n "$PR" ] || continue
      RUN=$(archon_branch_failed_run "$HEAD") || continue
      # issue-pickup discards a failed trial (lib/trials.sh).
      trial_branch "$PROJECT" "$HEAD" && continue
      pr_on_hold "$PR" "$HOLD" && continue
      failed_run_released "$PR" "$RUN" && continue
      REPORT_RC=0
      REPORT=$(latest_review_report "$PR") || REPORT_RC=$?
      IFS=$'\t' read -r REPORT_SHA REPORT_VERDICT REPORT_URL _ <<<"$REPORT"
      READY_AT_HEAD=0
      if [ "$REPORT_RC" = 0 ] && [ "$REPORT_SHA" = "$SHA" ] && [ "$REPORT_VERDICT" = ready ]; then
        READY_AT_HEAD=1
      fi
      if [ "$READY_AT_HEAD" = 1 ] && pr_checks_green "$PR"; then
        if echo "$RUN" > "$MAINTENANCE_STATE_DIR/${PROJECT}-${PR}.failed-run-released"; then
          log "$PROJECT: PR #$PR — left by failed run $RUN, but reviewed ready at ${SHA:0:7} with green checks — releasing it to merge like any other PR"
          continue
        fi
        log "$PROJECT: PR #$PR — reviewed ready at ${SHA:0:7}, but could not record its release from failed run $RUN"
      fi
      CLASS=$(archon_failed_run_class "$RUN")
      if WHY=$(review_retry_blocked "$PR" "$HEAD" "$RUN" "$CLASS"); then
        log "$PROJECT: PR #$PR — not retrying failed run $RUN: ${WHY#*: }"
        case "$WHY" in
          parked:*)
            ci_refusal_holds "$PR" failed-run-seen && continue
            PARKED_FOR=$(head_unchanged_for "$PR" "$SHA" failed-run-seen)
            if [ "$REPORT_RC" != 2 ] && [ "$READY_AT_HEAD" = 0 ] && [ "$PARKED_FOR" -ge "$FAILED_RUN_CLOSE_SECONDS" ] \
               && close_failed_run_pr "$PR" "$RUN" "${WHY#parked: }" "$SHA" "$BODY" "$REPORT_URL"; then
              continue
            fi
            deadline_mark failed-run "$PROJECT" "$PR" "$SHA" "$HEAD" "left by failed archon run $RUN, ${WHY#parked: }" ;;
          untrusted:*) deadline_mark untrusted "$PROJECT" "$PR" "$SHA" "$HEAD" "left by failed archon run $RUN; untrusted comments or reviews" ;;
        esac
        continue
      fi
      [ "$RETRIED" = 0 ] || continue
      if [ "$QUOTA_HELD" = 1 ]; then
        log "$PROJECT: PR #$PR — failed run $RUN may retry its review, held: Claude rate limit in effect"
        RETRIED=1
        continue
      fi
      RETRIED=1
      retry_budget "$CLASS"
      N=$(( $(review_retries "$PR") + 1 ))
      if ! echo "$N" > "$MAINTENANCE_STATE_DIR/${PROJECT}-${PR}.$RETRY_MARKER"; then
        log "$PROJECT: PR #$PR — could not record the $RETRY_KIND retry, not resuming run $RUN"
        continue
      fi
      log "$PROJECT: PR #$PR is green and run $RUN failed only in review — resuming it ($RETRY_KIND retry $N/$RETRY_MAX)"
      ACK=$(CLAUDECODE=0 ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1 \
          archon workflow resume "$RUN" --detach --json --cwd "$ARCHON_RUNS_CWD" 2>&1 | tail -1) || true
      log "$PROJECT: resume $RUN — $ACK"
    done <<< "$RETRY_PRS"
  fi

  # --- Mark finished drafts their review left not ready ---
  # An archon-ship-block run can complete (not fail) with its last review
  # saying ready: false, whatever the action. The PR stays a draft nothing will
  # correct, and its issue keeps archon:in-progress, so issue pickup starts
  # nothing else on the repo (2026-10-26: punland #50, #51). Mark it
  # review-not-ready for lib/deadlines.sh, anchored to the review's own
  # updated_at so a maintenance rebase or a skip while a run holds the branch
  # does not reset the clock: ntfy 12h after the review, an archon-assist
  # salvage 24h after it. Marking only, so it runs under QUOTA_HELD too. Every
  # check fails closed: no snapshot, no mark.
  if archon_runs_known && archon_failed_runs_known; then
    DRAFT_PRS=$(list_prs full '.isDraft == true and (.headRefName | startswith("archon/task-"))')
    while IFS=$'\t' read -r PR HEAD HOLD SHA _; do
      [ -n "$PR" ] || continue
      pr_on_hold "$PR" "$HOLD" && continue
      # A failed run's PR is the failed-run kind's.
      archon_branch_failed_run "$HEAD" >/dev/null && continue
      archon_branch_active_run "$HEAD" >/dev/null && continue
      INFO=$(review_not_ready_action "$PR") || continue
      read -r ACTION REVIEW_UPDATED ONLY <<<"$INFO"
      TRUST_RC=0
      trust_comments_ok "$PROJECT" pr "$PR" || TRUST_RC=$?
      if [ "$TRUST_RC" = 1 ]; then
        deadline_mark untrusted "$PROJECT" "$PR" "$SHA" "$HEAD" "draft left not ready by its review; untrusted comments or reviews"
        continue
      fi
      [ "$TRUST_RC" = 0 ] || continue
      [ -n "$REVIEW_UPDATED" ] && REVIEW_AT=$(date -d "$REVIEW_UPDATED" +%s 2>/dev/null) || continue
      log "$PROJECT: draft PR #$PR — its run finished, its review says not ready (action: $ACTION)"
      deadline_mark review-not-ready "$PROJECT" "$PR" "$SHA" "$HEAD" \
        "draft left not ready by its review (action: $ACTION)${ONLY:+$DEADLINE_BROWSER_ONLY}" "$REVIEW_AT"
    done <<< "$DRAFT_PRS"
  fi

  # --- Phase 0: Promote CLEAN draft PRs to ready-for-review ---
  # Archon workflows create PRs as drafts by default. When CI is green the
  # draft has nothing left to gate on, but the Phase 1 merge filter skips
  # drafts — so left alone a green draft sits forever. Flip it to ready so
  # Phase 1 can merge it on this same tick. One its review left not ready stays
  # a draft.
  # A trial's left draft with only the owner's gate red is flipped too: Phase 1
  # labels it for the owner, and takes no drafts.
  GREEN_DRAFTS=$(list_prs merge '.isDraft == true and .mergeStateStatus == "CLEAN"')
  while IFS= read -r ROW; do
    [ -n "$ROW" ] || continue
    VIEW=$(gh pr view "${ROW%%$'\t'*}" --json statusCheckRollup 2>/dev/null) || continue
    [ "$(checks_but_scope "$VIEW")" = green ] && GREEN_DRAFTS+=$'\n'"$ROW"
  done < <(trial_left_drafts)

  while IFS=$'\t' read -r PR HEAD HOLD SHA STATE AUTHOR BODY; do
    [ -n "$PR" ] || continue
    pr_on_hold "$PR" "$HOLD" && continue
    if pr_owned_by_live_run "$PR" "$HEAD" "$BODY"; then
      log "$PROJECT: draft PR #$PR ($HEAD) is owned by a live archon run — leaving the ready flip to it"
      continue
    fi
    pr_left_by_failed_run "$PR" "$HEAD" && continue
    # Before the flip: a draft that names a merge precondition stays a draft.
    merge_precondition_clear "$PR" "$AUTHOR" || continue
    draft_review_blocks "$PR" "$SHA" && continue
    log "$PROJECT: promoting draft PR #$PR to ready (CI $STATE)"
    if ! gh pr ready "$PR" 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
      log "$PROJECT: PR #$PR — could not mark ready (see $LOG_DIR/pr-maintenance-errors.log)"
    fi
  done <<< "$GREEN_DRAFTS"

  # --- Phase 1: Merge CLEAN PRs directly (bash only, zero AI cost) ---
  # Also an UNSTABLE or BLOCKED one held-pr-review handed back: GitHub never
  # reports CLEAN for a PR whose unsafe-change check failed. Only a record at
  # its very head merges it (held_review_merge_gate). One with no such record
  # yet gets the scope check below instead, so it is labelled for
  # held-pr-review.sh rather than silently never merged and never reviewed.
  CLEAN_PRS=$(list_prs merge '.isDraft == false and (.mergeStateStatus | IN("CLEAN", "UNSTABLE", "BLOCKED"))')

  while IFS=$'\t' read -r PR HEAD HOLD SHA STATE AUTHOR BODY; do
    [ -n "$PR" ] || continue
    if [ "$STATE" != CLEAN ] && ! held_review_get "$PROJECT" "$PR" >/dev/null; then
      # Not CLEAN with no held-review record: this got here only because a
      # required check (usually unsafe-change) failed or never started, so it
      # will never reach the merge attempt below — but a PR built from a
      # screened issue still needs the label that routes it to
      # held-pr-review.sh, or it never gets reviewed at all (#267 R1), and a
      # missing unsafe-change verdict still needs to be reported (#625). Only
      # once its other checks are green: until then held-pr-review.sh cannot
      # review it and would take the label off again, while the label keeps
      # Phase 2 and pipeline-health from fixing it.
      pr_on_hold "$PR" "$HOLD" && continue
      if SCOPE_JSON=$(gh pr view "$PR" --json title,body,createdAt,labels,closingIssuesReferences,statusCheckRollup 2>/dev/null) \
         && OTHER_CHECKS=$(checks_but_scope "$SCOPE_JSON"); then
        case "$OTHER_CHECKS" in
          green)
            SCOPE=$(pr_merge_decision "$PR" "$SCOPE_JSON" "$AUTHOR" "$HEAD" 0)
            case "$SCOPE" in
              ok|wait) ;;
              missing) report_missing_verdict "$PR" "$SHA" "$HEAD" ;;
              *)
                log "$PROJECT: PR #$PR is $STATE — not auto-merged: ${SCOPE#hold }"
                gh pr edit "$PR" --add-label "$TRUST_HELD_LABEL" >/dev/null 2>&1 || true ;;
            esac ;;
          none)
            if [ "$(pr_merge_decision "$PR" "$SCOPE_JSON" "$AUTHOR" "$HEAD" 1)" = missing ]; then
              report_missing_verdict "$PR" "$SHA" "$HEAD"
            fi ;;
        esac
      fi
      continue
    fi
    pr_on_hold "$PR" "$HOLD" && continue
    if pr_owned_by_live_run "$PR" "$HEAD" "$BODY"; then
      log "$PROJECT: PR #$PR ($HEAD) is owned by a live archon run — merging after it exits"
      continue
    fi
    pr_left_by_failed_run "$PR" "$HEAD" && continue
    # Left to itself GitHub builds the squash message out of the branch's commit
    # subjects, so a CI-authored "update snapshots" commit carrying a skip-ci
    # token lands on main and GitHub then creates no workflow run at all for the
    # push — no CI, no release, no deploy, silently (2026-09-10 reli 553e3f0,
    # 2026-09-11 un-reminder 7379c28). Compose the message from the PR's own
    # title and body instead, with every such token removed. Reading them fails
    # closed: a bare merge would reintroduce exactly this bug, and the PR is
    # still CLEAN on the next tick 15 minutes later.
    MERGE_JSON=$(gh pr view "$PR" --json title,body,createdAt,labels,closingIssuesReferences,statusCheckRollup 2>/dev/null || echo "")
    [ -n "$MERGE_JSON" ] \
      || log "$PROJECT: PR #$PR — could not read title/body for the merge message, retrying next tick"
    PRECONDITION=0
    merge_precondition_clear "$PR" "$AUTHOR" "$MERGE_JSON" || PRECONDITION=$?
    [ "$PRECONDITION" != 1 ] || continue
    if MERGE_HOLD=$(runas_merge_blocked "$PROJECT" "$PR"); then
      log "$PROJECT: PR #$PR is CLEAN but not auto-merged: $MERGE_HOLD"
      # ops-pr-review.sh merges what is marked, so a PR the precondition check
      # could not read only keeps the clock it was given at this head.
      if [ "$PRECONDITION" = 0 ] \
         || [ "$(deadline_get "$DEADLINE_STATE_DIR/ops-merge--$PROJECT--$PR" sha)" = "$SHA" ]; then
        deadline_mark ops-merge "$PROJECT" "$PR" "$SHA" "$HEAD" "$MERGE_HOLD"
      fi
      continue
    fi
    { [ -n "$MERGE_JSON" ] && [ "$PRECONDITION" = 0 ]; } || continue
    # GitHub reports CLEAN for a PR with no checks at all (a repo with no CI
    # yet, or workflows that never triggered): nothing has tested it, so it
    # never merges unattended (impackto-ops, 2026-11-22: onboarded before CI).
    if ! jq -e '(.statusCheckRollup // []) | length > 0' <<<"$MERGE_JSON" >/dev/null 2>&1; then
      log "$PROJECT: PR #$PR is $STATE but reports no CI checks — not merging a PR nothing has tested"
      if [ "$(pr_merge_decision "$PR" "$MERGE_JSON" "$AUTHOR" "$HEAD" 1)" = missing ]; then
        report_missing_verdict "$PR" "$SHA" "$HEAD"
      fi
      continue
    fi
    held_review_merge_gate "$PR" "$SHA" "$MERGE_JSON" || continue
    [ "$STATE" = CLEAN ] || [ "$HELD_APPROVED" = 1 ] || continue
    log "$PROJECT: PR #$PR is $STATE — merging directly"
    # Every factory PR in a repo with the policy needs a finished unsafe-change
    # verdict on its head (even when held-pr-review approved it); a PR from an
    # issue only automated screening vetted also needs a fresh pass unless
    # held-pr-review approved this head.
    SCOPE=$(pr_merge_decision "$PR" "$MERGE_JSON" "$AUTHOR" "$HEAD" "$HELD_APPROVED")
    case "$SCOPE" in
      ok) ;;
      missing) report_missing_verdict "$PR" "$SHA" "$HEAD"; continue ;;
      wait)
        log "$PROJECT: PR #$PR — waiting for the $UNSAFE_CHANGE_CHECK check before merging"
        continue ;;
      *)
        log "$PROJECT: PR #$PR — not merging: ${SCOPE#hold }"
        gh pr edit "$PR" --add-label "$TRUST_HELD_LABEL" >/dev/null 2>&1 || true
        continue ;;
    esac
    MERGE_TITLE=$(ci_skip_clean_line "$(jq -r '.title // ""' <<<"$MERGE_JSON" || echo "")")
    if [ -n "$MERGE_TITLE" ]; then
      MERGE_SUBJECT="$MERGE_TITLE (#$PR)"
    else
      MERGE_SUBJECT="Merge pull request #$PR"
    fi
    MERGE_BODY=$(strip_ci_skip_tokens "$(jq -r '.body // ""' <<<"$MERGE_JSON" || echo "")")
    # Surface stderr to the cron log so actual failures (permissions, branch
    # protection, etc.) are diagnosable on the next tick instead of vanishing.
    # Never --auto: GitHub checks the pinned head only when auto-merge is
    # enabled, so a queued merge would take whatever is pushed later (#503).
    if gh pr merge "$PR" --squash --delete-branch --match-head-commit "$SHA" \
         --subject "$MERGE_SUBJECT" --body "$MERGE_BODY" 2>&1 || merge_landed "$PR"; then
      [ "$HELD_APPROVED" = 0 ] || held_review_forget "$PROJECT" "$PR"
      abandon_reviews "$REPO_DIR" "$PROJECT" "$PR" || :
    else
      log "$PROJECT: PR #$PR — could not merge, skipping"
      [ "$HELD_APPROVED" = 0 ] || trust_notify_once "$PROJECT" held-merge-failed "$PR" \
        "held-pr-review approved PR #$PR on $PROJECT at ${SHA:0:10}, but it could not be merged ($STATE; see pr-maintenance.log). https://github.com/$(project_repo "$PROJECT")/pull/$PR" \
        "Approved held PR not merging"
    fi
  done <<< "$CLEAN_PRS"

  # --- Phase 1b: Ask dependabot to rebase its BEHIND/DIRTY PRs (zero AI) ---
  # Phase 2 never sees a merge-only bot's PR, so on a repo whose main requires
  # up-to-date branches a dependabot PR that fell behind sat until a human
  # rebased it (#210). `merge` trust already admits only aged, same-major
  # dependabot bumps (lib/trust.sh), so majors keep waiting for the owner.
  # The body is never read: the comment is a constant. Phase 1 merges the PR
  # once it comes back CLEAN.
  REBASE_PRS=$(list_prs merge '.mergeStateStatus == "BEHIND" or .mergeStateStatus == "DIRTY"')

  while IFS=$'\t' read -r PR _ HOLD SHA STATE AUTHOR _; do
    [ -n "$PR" ] || continue
    trust_is_dependabot "$AUTHOR" || continue
    pr_on_hold "$PR" "$HOLD" && continue
    rebase_requested_for "$PR" "$SHA" && continue
    if ! pr_checks_green "$PR"; then
      log "$PROJECT: dependabot PR #$PR is $STATE but its checks are not all green — not asking for a rebase"
      continue
    fi
    log "$PROJECT: dependabot PR #$PR is $STATE — asking dependabot to rebase"
    if gh pr comment "$PR" --body "@dependabot rebase" >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
      echo "$SHA" > "$MAINTENANCE_STATE_DIR/${PROJECT}-${PR}.rebase-requested"
    else
      log "$PROJECT: PR #$PR — could not comment (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
    fi
  done <<< "$REBASE_PRS"

  # --- Phase 1c: File a factory issue for a red dependabot bump (zero AI) ---
  # A same-major dependabot PR whose checks fail sat forever: nothing above
  # merges or rebases it, archon never reads it, and lib/deadlines.sh counted it
  # toward STALLED (#247). Once its checks have failed on one head for
  # DEPENDABOT_RED_SECONDS, file one issue per (package, version) for the
  # factory to upgrade and fix forward, link it on the PR and hold the PR.
  # `merge` trust already keeps majors and grouped bumps for the owner.
  # A `hold` on a dependabot bump is a pause, not a block (#301): an
  # owner-held red bump still gets its issue, whose body tells the run to go
  # ahead. $TRUST_HELD_LABEL still parks the PR, so the select drops it and
  # HOLD below means the literal `hold` label.
  RED_PRS=$(list_prs merge '((.labels // []) | map(.name) | index($held)) | not')

  while IFS=$'\t' read -r PR HEAD HOLD SHA _ AUTHOR _; do
    [ -n "$PR" ] || continue
    trust_is_dependabot "$AUTHOR" || continue
    if ! CHECKS=$(failing_check_names "$PR"); then
      log "$PROJECT: dependabot PR #$PR — could not read its checks (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
      continue
    fi
    if [ -z "$CHECKS" ]; then
      rm -f "$MAINTENANCE_STATE_DIR/${PROJECT}-${PR}.red-seen"
      continue
    fi
    ci_refusal_holds "$PR" red-seen && continue
    RED_FOR=$(head_unchanged_for "$PR" "$SHA" red-seen)
    [ "$RED_FOR" -ge "$DEPENDABOT_RED_SECONDS" ] || continue
    if ! FIELDS=$(dependabot_branch_fields "$HEAD"); then
      log "$PROJECT: dependabot PR #$PR is red but its branch '$HEAD' is not a dependabot/<ecosystem>/<dir>/<package>-<version> name — filing nothing"
      continue
    fi
    IFS=$'\t' read -r ECO DEP_PATH DIR PKG VERSION <<<"$FIELDS"
    FILED="$MAINTENANCE_STATE_DIR/${PROJECT}-dependabot-${ECO}-${DEP_PATH//\//+}-${VERSION}.filed"
    # An issue already filed means holding the PR failed last tick, or this is
    # a reopened PR of a filed version: link and hold it, never file twice.
    ISSUE_URL=$(cat "$FILED" 2>/dev/null || true)
    [ -n "$ISSUE_URL" ] && pr_on_hold "$PR" "$HOLD" && continue
    if [ -z "$ISSUE_URL" ]; then
      log "$PROJECT: dependabot PR #$PR ($PKG $VERSION) red for $((RED_FOR / 3600))h — filing an upgrade issue"
      ISSUE_URL=$(gh issue create --repo "$(project_repo "$PROJECT")" \
          --title "Upgrade $PKG to $VERSION in $DIR and fix what breaks" \
          --label "bug,archon:queued" \
          --body "$(dependabot_upgrade_body "$ECO" "$DIR" "$PKG" "$VERSION" "$PR" "$HEAD" "$CHECKS")" \
          2>>"$LOG_DIR/pr-maintenance-errors.log" | tail -1) || true
      if ! [[ "$ISSUE_URL" =~ ^https://github\.com/([^/]+/[^/]+)/issues/[0-9]+$ ]] \
          || ! is_project_repo "$PROJECT" "${BASH_REMATCH[1]}"; then
        log "$PROJECT: PR #$PR — could not file the upgrade issue (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
        continue
      fi
      echo "$ISSUE_URL" > "$FILED"
    fi
    gh pr comment "$PR" --body "Checks have failed on this bump for over 24h. Filed $ISSUE_URL to upgrade $PKG to $VERSION and fix what breaks; holding this PR meanwhile." \
        >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log" \
      || log "$PROJECT: PR #$PR — could not comment the issue link (see $LOG_DIR/pr-maintenance-errors.log)"
    if [ "$HOLD" != true ] && ! gh pr edit "$PR" --add-label "$HOLD_LABEL" >/dev/null 2>>"$LOG_DIR/pr-maintenance-errors.log"; then
      log "$PROJECT: PR #$PR — could not add $HOLD_LABEL (see $LOG_DIR/pr-maintenance-errors.log), retrying next tick"
    fi
  done <<< "$RED_PRS"

  # --- Phase 2: Check for one PR needing AI attention ---
  # Drafts count only when DIRTY. GitHub runs no pull_request workflow on a
  # conflicting PR, so a draft that goes DIRTY has no CI for the health cron's
  # PR-CI retry to see, never becomes CLEAN for Phase 0, and its issue stays
  # archon:in-progress behind a linked PR nobody touches (2026-09-09:
  # word-coach-annie #1121 sat conflicted for 2.5h after #1122 merged the same
  # file). Other draft states are still the opening run's to finish.
  # Only `full` trust: archon-pr-maintenance reads the PR, so a merge-only
  # bot's PR (dependabot: upstream release notes in the body) never gets here;
  # Phase 1b asks dependabot to rebase its own instead.
  # A CLEAN PR still open here is one Phase 1 would not merge (an ops/ PR
  # waiting for the owner, a failed run's PR, one held-pr-review blocked). It
  # counts only when its review report on this very head says ready: false,
  # action: correct (#173): it gets one archon-assist correction per head, and
  # the push it makes is pr-review-cron's to review again. Until that review
  # lands, the latest report is on the old head and nothing relaunches.
  # A PR held-pr-review blocked at its head is corrected the same way in any
  # state: its failed unsafe-change check leaves it UNSTABLE or BLOCKED.
  CANDIDATES=$(list_prs full '(.isDraft == false and (.mergeStateStatus == "BEHIND" or .mergeStateStatus == "DIRTY" or .mergeStateStatus == "UNSTABLE" or .mergeStateStatus == "UNKNOWN" or .mergeStateStatus == "CLEAN" or .mergeStateStatus == "BLOCKED")) or (.isDraft == true and .mergeStateStatus == "DIRTY")')
  # Once the checks of a trial's left draft are red, the model on trial fixes them.
  CANDIDATES+=$'\n'$(trial_left_drafts)

  ACTIONABLE="" ACTIONABLE_TRIAL=""
  while IFS=$'\t' read -r PR HEAD HOLD SHA STATE _ BODY; do
    [ -n "$PR" ] || continue
    pr_on_hold "$PR" "$HOLD" && continue
    CORRECT=0
    if [ "$STATE" = CLEAN ] || [[ "$(held_review_get "$PROJECT" "$PR")" == "$SHA block "* ]]; then
      CORRECT=1
    elif [ "$STATE" = BLOCKED ] && ! trial_branch "$PROJECT" "$HEAD"; then
      # The health cron's PR-CI retry has a failed one fixed, but no trial's.
      continue
    fi
    if [ "$CORRECT" = 1 ]; then
      correction_launched_for "$PR" "$SHA" && continue
    else
      # BEHIND and DIRTY need a rebase whatever CI says.
      case "$STATE" in UNSTABLE|UNKNOWN|BLOCKED) ci_refusal_holds "$PR" launched && continue ;; esac
      maintenance_launched_for "$PR" "$SHA" "$STATE" && continue
    fi
    under_live_review "$PR" "$SHA" && continue
    if pr_owned_by_live_run "$PR" "$HEAD" "$BODY"; then
      log "$PROJECT: PR #$PR ($HEAD) needs maintenance but is owned by a live archon run — leaving it to the run"
      continue
    fi
    if [[ "${TRIAL_FIX_HELD:-}" == *$'\n'"$HEAD"$'\n'* ]] || trial_fix_pending "$PROJECT" "$HEAD"; then
      log "$PROJECT: PR #$PR ($HEAD) has a trial fix launch pending — leaving it to the run"
      continue
    fi
    # A failed run's PR is the retry phase's: a rebase here moves the branch
    # under the run, and its resume can no longer push.
    pr_left_by_failed_run "$PR" "$HEAD" && continue
    if [ "$CORRECT" = 1 ]; then
      [[ "$(review_not_ready_action "$PR" "$SHA")" == "correct "* ]] || continue
    fi
    TRUST_RC=0
    trust_comments_ok "$PROJECT" pr "$PR" || TRUST_RC=$?
    if [ "$TRUST_RC" != 0 ]; then
      log "$PROJECT: PR #$PR has untrusted comments or reviews — not handing it to archon"
      # 2 is a listing that could not be read this tick, not a stranger.
      [ "$TRUST_RC" = 1 ] && deadline_mark untrusted "$PROJECT" "$PR" "$SHA" "$HEAD" "untrusted comments or reviews"
      continue
    fi
    if trial_branch "$PROJECT" "$HEAD" \
        && { [ "$CORRECT" = 1 ] || { [ "$STATE" != BEHIND ] && [ "$STATE" != DIRTY ]; }; }; then
      trial_fix_due "$PR" "$HEAD" "$SHA" "$CORRECT" || continue
      ACTIONABLE="$PR" ACTIONABLE_TRIAL="$HEAD"
      ACTIONABLE_NEED="a fix by the model on trial"
      ACTIONABLE_RUN=("${TRIAL_FIX_RUN[@]}")
      break
    fi
    ACTIONABLE="$PR"
    if [ "$CORRECT" = 1 ]; then
      ACTIONABLE_NEED="a review correction"
      ACTIONABLE_MARKER=$(archon_correction_marker "$PROJECT" "$PR")
      ACTIONABLE_KEY="$SHA"
      ACTIONABLE_RUN=("$ARCHON_CORRECTION_WORKFLOW" "$(correction_prompt "$PR")")
    else
      ACTIONABLE_NEED="maintenance"
      ACTIONABLE_MARKER="$MAINTENANCE_STATE_DIR/${PROJECT}-$PR.launched"
      ACTIONABLE_KEY="$SHA $STATE"
      ACTIONABLE_RUN=(archon-pr-maintenance "PR #$PR")
    fi
    break
  done <<< "$CANDIDATES"

  if [ -z "$ACTIONABLE" ]; then
    log "$PROJECT: no PRs need AI maintenance"
    continue
  fi

  if [ "$QUOTA_HELD" = 1 ]; then
    log "$PROJECT: PR #$ACTIONABLE needs $ACTIONABLE_NEED — held, Claude rate limit in effect"
    continue
  fi
  log "$PROJECT: PR #$ACTIONABLE needs $ACTIONABLE_NEED — launching ${ACTIONABLE_RUN[0]}"
  if [ -n "$ACTIONABLE_TRIAL" ]; then
    if trial_fix_started "$PROJECT" "$ACTIONABLE_TRIAL"; then
      archon workflow run "${ACTIONABLE_RUN[0]}" --cwd "$REPO_DIR" "${ACTIONABLE_RUN[@]:1}" &
    fi
    continue
  fi
  if [ "$CORRECT" = 1 ] && [ "$(cat "$ACTIONABLE_MARKER" 2>/dev/null)" = "$ACTIONABLE_KEY" ]; then
    echo "$ACTIONABLE_KEY $(( $(correction_retries "$ACTIONABLE" "$ACTIONABLE_KEY") + 1 ))" \
      > "$MAINTENANCE_STATE_DIR/${PROJECT}-${ACTIONABLE}.correction-retries"
  fi
  echo "$ACTIONABLE_KEY" > "$ACTIONABLE_MARKER"
  archon workflow run "${ACTIONABLE_RUN[0]}" --cwd "$REPO_DIR" "${ACTIONABLE_RUN[1]}" &

done

# Wait for any background archon runs to complete
wait
log "Done"
