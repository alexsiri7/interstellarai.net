#!/usr/bin/env bash
# settle-ship-outcome.sh [--recheck] <project> <issue> <run-log|verdict-file>
#
# Records a "nothing to deliver" verdict from an archon-ship run on its issue.
#
# archon-ship can end legitimately without a PR: triage routes to no_action
# (already delivered, false positive, not a code change) or investigate finds
# no safe fix boundary. Its terminal report is the run's only channel for that
# verdict; the issue itself stays archon:in-progress with no PR, which is exactly
# the shape unstick_stale treats as a crashed run. Left alone the pipeline
# re-queues the issue every STUCK_AGE_SECONDS and pays for the same triage again
# (2026-09-08: word-coach-annie #1088 three times in one night, #1105 twice,
# reli #1402 as the 26th identical false-positive alert).
#
# A "No delivery needed" verdict closes the issue as archon:done, but only when
# GitHub confirms it (#103): every sub-issue is closed, or the verdict names a
# merged PR, or else exactly one same-repo issue that is still open (closed as
# its duplicate, #212) while every other ref it names was looked up.
# Beyond those, any decided verdict closes when it gives a reason GitHub backs
# (#259, lib/factory-close.sh): a self-resolved pipeline-health alert, the
# owner's decision in the thread, a closed precedent for a false positive or
# duplicate (never a ref itself closed as a duplicate, nor when the verdict
# says the error still recurs, #305), a spec that already decides it, or
# feedback with no defect. A
# named closed issue the verdict gives no such reason for parks, as a
# maintainer's call (with pickup on, a question whose default is to close it;
# see the tiers below). Every close here gets the factory-closed label.
# It never closes on the model's prose alone, and "No delivery started" (an
# undecided investigate/plan stop) never closes. Anything else, or any gh
# failure on the way, parks the issue as archon:skipped with the verdict as a
# comment, so a human decides and bug-bankruptcy ages it out.
#
# A verdict that defers to a PR ("No delivery needed", "Not done: blocked on")
# is not parked behind one that cannot merge (#211): when every PR it names
# answers 404 (hidden, as every PR of the flagged factory account was from
# 2026-10-13, or deleted), is closed (or merged, when blocked on it), or is by
# an author the factory cannot act for, the issue is released to run again,
# once per PR. Any lookup failure, or a named open issue or trusted open PR,
# parks.
#
# Issues pipeline-health-cron.sh files (Main CI red, Prod deploy failed/lagging)
# are never closed on the refs their verdict names (#107): they track live
# CI/deploy state, and a PR their verdict names is usually what broke it, not
# a fix (un-reminder #450 cites merged PR #449, the cause of the red). They
# close only when the alert's condition is false now, when they duplicate the
# open alert with the same title, or when the owner decided (#259); otherwise
# they are parked for a human.
#
# With Lachesis pickup on, what none of that settles is sorted by severity tier
# (lib/severity.sh, #237): the verdict's suggested action (close, record its
# blocker as a dependency, run it again) is taken at once on tier 1, offered as
# a question's default taken after two days on tier 2, and dropped on tier 3,
# where the question waits. A tier comes from the outcome JSON's "tier" (none
# today, so tier 2) raised by a keyword floor; a pipeline-health issue is tier
# 3. A blocked or plan-level stop whose blocker only the owner can clear
# (owner_only_blocker, lib/severity.sh) gets no default either, is not
# released by a stale ref, and is not closed by the judgment-close path below
# either (#320). Each action is taken or offered once per issue (a comment
# marker). With pickup off nothing here changes but the judgment-close veto,
# which runs pickup on or off.
#
# A parked "Not done: blocked on" verdict also records the owner-only setup
# steps it names that GitHub can show the factory (a secret in an environment,
# a repository secret deleted, an environment's deployment branch rule) and
# that do not hold yet, as markers on its park comment and in words in the
# question (lib/owner-conditions.sh, #356). Issue-pickup's
# recheck_owner_conditions tests them every tick and releases the issue once
# all of them hold; nothing here changes how it is settled.
#
# Before release_if_stale and the tiers, four scope and ownership calls are
# the factory's own (#270), pickup on or off: a triage split verdict (the
# grammar in this project's triage policy) files the part that waits as a new
# issue blocked on its open blocker and runs the issue again for the part it
# keeps; a stop on where to land the change is answered "land it here" and
# run again; a plan-level stop naming a part that waits on another open issue
# is released to run again so its triage splits it off in turn. Each is
# commented on the issue, asks nothing, is taken once per issue, and never on
# tier 3 or a pipeline-health issue. Under the same tier-3/pipeline-health
# gates, but taken once per run rather than once per issue (so a released
# PRD or epic can split again on a later phase), a triage `split` route
# (#421) has its current pieces sliced by a no-tools model call and
# filed as sub-issues of the issue; a bundle then closes, and a PRD or epic
# runs again once they close. It asks nothing; any failure on the way asks
# the owner as before. A fifth follows them (#370), pickup on or
# off and on tier 3 too: a blocked or plan-level stop saying the fix belongs in
# one other repository of the same owner that Lachesis has registered files
# the fix there (or links the open issue there that already tracks it) and
# closes this issue as tracked there. Never on a stop whose own work waits on
# a change there (a dependency, not a fix that lives there), an owner-only
# blocker, an owner-held secret, a same-repo issue or PR still open, a
# pipeline-health issue or under --recheck, and once per issue; an
# unregistered target, or any failure on the way, asks the owner as before.
#
# With pickup on, a question on a security finding (label `security` or a
# `[Security]` title) is asked only when the verdict, or else the Handoff /
# Open questions section of the run's report, carries `Impact:` (saying
# whether data is exposed), `Likelihood:` and `Options:` with one
# `(recommended)` (lib/severity.sh risk_framing_missing), and it opens with
# them (#357). A stop that is no choice for the owner (an owner- or
# operator-only step, an owner-held secret, a fix or dependency in another
# repository) is asked as usual, never held back for it (#426). Otherwise it
# is not asked: the issue runs again once with that direction, and after that
# the owner is asked with the run's verdict and the options its report gives,
# with no default. An issue it cannot read carries no label or title to check, so
# this never applies to it; it keeps the ordinary "any gh failure parks"
# fallback above.
#
# Under the same gates, another call is the factory's own too (#377): a
# MEDIUM or LOW security finding stopped only on a trade-off a requirement
# already made is accepted, not asked about — but only when triage says so in
# the fixed grammar ACCEPT_RISK_RE matches below (triage.md), the same shape
# as the split grammar above. Four review rounds (R1-R4) of regex heuristics
# over the model's free prose still missed cases in both directions — a
# change claim worded unusually slipped through, a genuine accept worded
# unusually was vetoed — and either miss is wrong in a different way: one
# skips the owner on a security decision, the other keeps the very owner
# question #377 wanted gone. A fixed phrase the model commits to removes the
# parsing question entirely. The issue runs again with direction to record it
# as a documented, accepted risk and close it; the next morning pass lists the
# decision from this script's log line (morning-pass.sh snap_accepted_risks)
# so the owner can reverse it, and a Lachesis note records it too. CRITICAL
# and HIGH findings, and any verdict not in that exact form (including one
# that says the requirement must change), still go to the owner, and it is
# never closed on the spec it cites, which would skip the record.
#
# A LOW finding whose main fix already merged is accepted the same way
# (#427), with no requirement to cite: triage says so in a second fixed
# grammar, RESIDUAL_RISK_RE, naming the merged pull request, the existing
# limit that bounds the rest, and that no data is exposed. The LOW comes from
# the body's first **Severity:** line and the merge is checked on GitHub, not
# taken from the verdict. It shares the decision and its once-per-issue
# marker with #377; MEDIUM and above, or any verdict not in the form, still
# ask.
#
# A security finding that waits only on a production setting's value is one
# of the closes with a reason, pickup on or off and on any tier (#455): it
# closes when triage says so, exactly and with nothing else owed, in the
# fixed grammar FC_SETTING_RE (lib/factory-close.sh), the finding is stated
# MEDIUM or LOW severity, the setting is no secret, every PR it names is
# merged, and the morning pass's latest record of that setting on the issue,
# posted from the owner's own account in its fixed form, shows the value the
# finding needs at every startup it covers. A record from anyone else,
# startups that disagree, another value, a CRITICAL/HIGH or unstated
# severity, or a blocked_reason that tacks on more than the fixed grammar
# asks the owner as before.
#
# With Lachesis pickup on, a run that ends on a verdict, a pull request (or a
# delivery that did not finish) or a result settle cannot read also leaves one
# Lachesis handoff note on its issue (#435), once per run however often it is
# settled, and never under --recheck: its first line says how the run ended and
# where its findings are (the report, the PR, the run log), and issue-pickup's
# fire_ship hands those first lines to the next run on the issue. A crash or a
# placeholder verdict leaves none. A note that cannot be recorded is logged and
# changes nothing else here.
#
# Exit 0 when a verdict was found and recorded, 1 when the log carries none
# (crash, rate limit, delivered PR) so the caller keeps its existing handling.
# A verdict whose reason is a placeholder (lib/ship-verdict.sh, #209) counts as
# none: it is the shape of a degenerate triage, not a decision to record. A
# completed run whose result cannot be read (an Archon v0.18 ending neither
# engine's outcome emits, or no result in the log or the run DB, #410) is not
# "none": it parks and asks the owner, exit 0, so unstick_stale never
# re-queues it.
#
# --recheck: issue-pickup's settle_parked passes the verdict parked on an
# archon:skipped issue, so one GitHub could not confirm at run time (or parked
# before #104) still closes once it can. It closes on the same confirmation and
# removes archon:skipped; when nothing confirms it exits 1 without touching the
# issue, because it runs every tick.
set -uo pipefail

recheck=0
[ "${1:-}" = "--recheck" ] && { recheck=1; shift; }
project="$1"; issue="$2"; run_log="$3"
if [ "$recheck" = 1 ]; then
  from_label="archon:skipped"
  close_note="Re-checked by issue-pickup from the verdict parked on this issue."
else
  from_label="archon:in-progress"
  close_note="Run log: \`${run_log}\`"
fi
# Coding work by an Antigravity model is settled by lib/trials.sh: a run that
# did not finish is discarded and redone by a trusted model, never parked.
if [ "$recheck" = 0 ]; then
  # shellcheck source=lib/trials.sh
  source "$(dirname "${BASH_SOURCE[0]}")/trials.sh"
  trial_settle "$project" "$issue" && exit 0
fi
[ -r "$run_log" ] || exit 1

# The two ship outcome reports that end without a PR (see the ship workflow's
# outcome script): the verdict line, whose triage summary may run onto further
# lines, then "Report: <path>". Archon before 0.11 printed the report verbatim.
# Since the 0.11.1 sync (2026-10-09) the outcome node prints it as one JSON line,
#   {"delivered":false,"summary":"No delivery needed: ...\nReport: <path>"}
# and grepping for the plain line found nothing: every such run fell through to
# unstick_stale, which released the issue to be triaged again (101 runs by
# 2026-10-11). When the log carries that JSON line it is the authority: its
# decoded summary is the report, and delivered:true (a PR) settles nothing.
# Otherwise the plain report is read, as from --recheck's parked verdict.
#
# VERDICT_RE, the no-PR verdict line, lives in lib/ship-verdict.sh.
# shellcheck source=lib/ship-verdict.sh
source "$(dirname "${BASH_SOURCE[0]}")/ship-verdict.sh"
# shellcheck source=lib/severity.sh
source "$(dirname "${BASH_SOURCE[0]}")/severity.sh"
# shellcheck source=lib/factory-close.sh
source "$(dirname "${BASH_SOURCE[0]}")/factory-close.sh"
# shellcheck source=lib/owner-conditions.sh
source "$(dirname "${BASH_SOURCE[0]}")/owner-conditions.sh"
# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"
# Archon v0.18 (#410): archon-ship's result is typed, {delivered, pr_url,
# reason, summary}, and a stop's summary is the deciding node's own words with
# no verdict prefix. ship_verdict_line (lib/ship-verdict.sh) rebuilds the v0.14
# verdict line from the reason, the triage decision (a blocked stop's
# blocked_reason) and the planner's open questions (an `ask` stop), read from
# the log's node output lines or else the run DB, so everything below matches
# it unchanged. A run the log shows completed but whose result line is
# missing is read from the run DB (its build__report / report node). What
# neither engine's result can mean, or a completed run whose result is found
# nowhere, is never left to unstick_stale (which would release it to be
# triaged again, the 2026-10-09/11 loop): it parks and asks the owner
# (park_unread_result below).
outcome_text="$run_log"
outcome_json=$(grep -E '^\{.*"delivered" *:' "$run_log" \
  | jq -cR 'fromjson? | select(type == "object" and (.delivered | type) == "boolean")' 2>/dev/null \
  | tail -n 1)
result_unread=""
run_id=""
if [ "$recheck" = 0 ]; then
  run_id=$(ship_run_id "$run_log") || run_id=""
  # The run completed (both engines print this once a run ends without
  # failing or pausing; cli workflow-run-output.ts presentRunResult), so it
  # returned a result, whether or not the log carries it.
  if [ -z "$outcome_json" ] \
      && grep -qE '^Workflow (finished|completed successfully)\.[[:space:]]*$' "$run_log"; then
    [ -n "$run_id" ] && outcome_json=$(ship_run_node_output "$run_id" build__report report \
      | jq -c 'select(type == "object" and (.delivered | type) == "boolean")' 2>/dev/null)
    [ -n "$outcome_json" ] \
      || result_unread="${SHIP_UNREAD_RESULT}: the run completed, but its log carries no result line and the run DB has none for run ${run_id:-(no run id in the log)}."
  fi
fi

run_key=${run_id:-${run_log##*/}}
run_log_path=$(realpath -- "$run_log" 2>/dev/null) || run_log_path=$run_log

# settle_handoff <text> — the run's handoff note (#435, lachesis_handoff),
# keyed on run_key. Always true: a note Lachesis does not record must never
# change how the run is settled.
settle_handoff() {
  [ "$recheck" = 1 ] && return 0
  # shellcheck source=lib/lachesis.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
  lachesis_pickup_enabled || return 0
  lachesis_handoff "$project" "$issue" "$run_key" "$1" \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the handoff note in Lachesis"
  return 0
}

# delivery_handoff — the handoff note for a result that is a pull request, or
# a delivery that did not finish: the PR is where its findings are (the v0.11
# shape names it only in the summary), else the run's artifacts, else its log.
delivery_handoff() {
  local delivered reason findings
  delivered=$(jq -r '.delivered' <<<"$outcome_json")
  reason=$(jq -r '.reason // "" | tostring' <<<"$outcome_json")
  findings=$(jq -r '(.pr_url // "" | tostring) as $u
    | if $u != "" then $u
      else [(.summary // "" | tostring) | match("https://github\\.com/[^/\\s]+/[^/\\s]+/pull/[0-9]+").string][0] // ""
      end' <<<"$outcome_json")
  [ -n "$findings" ] || findings=$(ship_run_report_dir "$run_log") || findings="run log $run_log_path"
  if [ "$delivered" = true ]; then
    settle_handoff "archon-ship run $run_key ended: it delivered a pull request. Findings: $findings."
  else
    settle_handoff "archon-ship run $run_key ended: a delivery that did not finish (reason: ${reason:-none given}). Findings: $findings."
  fi
}

if [ -n "$outcome_json" ]; then
  outcome_text=$(mktemp) || exit 1
  trap 'rm -f "$outcome_text"' EXIT
  ship_decision="" ship_questions=""
  case "$(jq -r '.reason // empty' <<<"$outcome_json" 2>/dev/null)" in
    blocked) ship_decision=$(ship_triage_decision "$run_log" "$run_id") ;;
    ask) ship_questions=$(ship_plan_questions "$run_log" "$run_id") ;;
  esac
  ship_verdict_line "$outcome_json" "$ship_decision" "$ship_questions" \
    "$(ship_run_report_dir "$run_log")" > "$outcome_text"
  case $? in
    1) delivery_handoff; exit 1 ;;
    2) result_unread=$(cat "$outcome_text") ;;
  esac
fi
declared_tier=""
[ -n "$outcome_json" ] && declared_tier=$(jq -r '.tier // empty' <<<"$outcome_json" 2>/dev/null)
repo="$(project_repo "$project")"

# park_unread_result — the fail-safe for a result settle cannot read (#410):
# parks the issue as archon:skipped and, with Lachesis pickup on, asks the
# owner with no default, then exits 0. Never exits 1: that hands the issue to
# unstick_stale, which releases it to be triaged again, every tick, at the
# price of a full run each time (101 runs, 2026-10-09/11). The question comes
# first, as in the ordinary park below; if it or the park fails the issue
# stays archon:in-progress and the next settle tries again. The comment keeps
# the ordinary park's "Parked as archon:skipped." wording, which is how
# issue-pickup's claim_factory_park knows an answered question may release it.
park_unread_result() {
  local why="$1" rerun="Read the run log, then close the issue, or remove the label and add archon:queued to run it again."
  # shellcheck source=lib/lachesis.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
  settle_handoff "archon-ship run $run_key ended with a result settle could not read. Findings: run log $run_log_path."$'\n'"${why:0:600}"
  if lachesis_pickup_enabled; then
    if ! lachesis_ask "$project" "$issue" \
        "archon-ship finished on #$issue, but the factory could not read the run's result, so it does not know whether anything is owed. Read the run log, then close the issue or answer this question to let the factory run it again." \
        "${why:0:600} Run log: ${run_log}"; then
      echo "$(date -Is) [issue-pickup] $project: #$issue — unreadable run result; could not record a question in Lachesis; left archon:in-progress, settled again later"
      exit 0
    fi
    rerun="Waiting on the author's answer to the question above (Lachesis)."
  fi
  if ! gh issue edit "$issue" --repo "$repo" \
      --remove-label "archon:in-progress" --add-label "archon:skipped" >/dev/null 2>&1; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — unreadable run result; could not park as archon:skipped; left archon:in-progress, settled again later"
    exit 0
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${why}

Parked as archon:skipped. The factory reads every ending archon-ship is known to have, and this is not one of them, so it does not run the issue again on its own. ${rerun} Run log: \`${run_log}\`

<!-- archon-settle-unread-result -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — parked, but could not post the park comment"
  echo "$(date -Is) [issue-pickup] $project: #$issue settled as archon:skipped (unreadable run result: ${why:0:160})"
  exit 0
}
[ -n "$result_unread" ] && park_unread_result "$result_unread"

verdict=$(grep -m1 -E "$VERDICT_RE" "$outcome_text" || true)
[ -n "$verdict" ] || exit 1
if verdict_is_placeholder "$verdict"; then
  [ "$recheck" = 1 ] \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — placeholder verdict (${verdict:0:120}), not settled: left archon:in-progress for unstick_stale (#209). Run log: ${run_log}"
  exit 1
fi
# The verdict, past its first line but not past the report path or the park.
verdict_block=$(awk -v re="$VERDICT_RE" '$0 ~ re {p=1} p && /^(Report: |Parked as archon:skipped)/{exit} p' "$outcome_text")
# The run's report, the "Report: " line after the verdict.
verdict_report=$(awk -v re="$VERDICT_RE" '$0 ~ re {p=1} p && sub(/^Report: /, "") {print; exit}' "$outcome_text")
[[ "$verdict" =~ $VERDICT_RE ]]
settle_handoff "archon-ship run $run_key ended without a pull request: ${BASH_REMATCH[1]}. Findings: ${verdict_report:-run log $run_log_path}."$'\n'"Verdict: ${verdict_block:0:600}"

# Closes the issue as archon:done and exits; returns 1 if the close failed.
# A tier-1 close (settle_act) sets act_marker, carried in the close comment,
# and act_note, recorded in Lachesis once the close holds.
# Every close here is the factory's own call, so each also gets
# FACTORY_CLOSED_LABEL (lib/factory-close.sh, #259), added in an edit of its
# own after the label is ensured: a label the repo lacks would fail the whole
# archon:done edit. close_detail, when set, is the evidence paragraph a
# reason close (#259) adds to the comment.
act_marker="" act_note="" close_detail=""
# Set by settle_tracked_elsewhere when it filed the fix elsewhere but the
# close that marks the original as tracked there failed, so the owner
# question below can name what was already filed (R4).
tracked_elsewhere_close_failed=""
close_as_done() {
  local evidence="$1"; shift
  fc_ensure_label "$repo"
  gh issue close "$issue" --repo "$repo" "$@" --comment "archon-ship finished without a PR: ${verdict}

Closed as archon:done: ${evidence}.${close_detail:+

$close_detail}

Closed by the factory without asking the owner (label \`$FACTORY_CLOSED_LABEL\`). Reopen and add archon:queued to run it again. ${close_note}
${act_marker:+
$act_marker}
<!-- lachesis:automated -->" >/dev/null 2>&1 || {
    [ "$recheck" = 1 ] \
      && echo "$(date -Is) [issue-pickup] $project: #$issue — GitHub confirms ${evidence}, but the close failed"
    return 1
  }
  gh issue edit "$issue" --repo "$repo" \
    --remove-label "$from_label" --add-label "archon:done" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — closed, but could not relabel archon:done"
  gh issue edit "$issue" --repo "$repo" --add-label "$FACTORY_CLOSED_LABEL" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — closed, but could not add $FACTORY_CLOSED_LABEL"
  [ -n "$act_note" ] && ! lachesis_note "$project" "$issue" "$act_note" \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — closed, but could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue settled as archon:done (${evidence})"
  exit 0
}

# ref_hold_state <ref> — what a ref a deferring verdict names means for
# parking behind it: hold (an open issue, or an open PR the factory can merge),
# neutral (a closed issue), merged (a merged PR), unknown (a lookup failed), or
# "stale<TAB><why>" (nothing there can merge). issues/N comes first: pulls/N answers 404 for an
# ordinary issue too, while issues/N answers 404 only when nothing visible to
# this account exists at that number.
ref_hold_state() {
  local ref="$1" out kind state merged cross login
  if ! out=$(gh api "repos/$repo/issues/$ref" \
      --jq '[(if .pull_request then "pr" else "issue" end), .state] | @tsv' 2>&1); then
    if [[ "$out" == *"HTTP 404"* ]]; then
      printf 'stale\tdoes not resolve (GitHub answers 404: hidden or deleted)\n'
    else
      echo unknown
    fi
    return
  fi
  IFS=$'\t' read -r kind state <<<"$out"
  case "$kind/$state" in
    issue/open) echo hold; return ;;
    issue/closed) echo neutral; return ;;
    pr/open|pr/closed) ;;
    *) echo unknown; return ;;
  esac
  # login last: an empty one must not shift the other fields.
  out=$(gh api "repos/$repo/pulls/$ref" \
    --jq '[.state, (.merged_at != null), ((.head.repo.full_name // "") != .base.repo.full_name), (.user.login // "")] | @tsv' \
    2>/dev/null) || { echo unknown; return; }
  IFS=$'\t' read -r state merged cross login <<<"$out"
  case "$state/$merged" in
    closed/true) echo merged ;;
    closed/false) printf 'stale\tis closed without merging\n' ;;
    open/false)
      # shellcheck source=lib/trust.sh
      source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
      case "$(trust_pr_level "$login" "$cross")" in
        full|merge) echo hold ;;
        *) if [ "$cross" = true ]; then printf 'stale\tcomes from a fork\n'
           else printf 'stale\tis by %s, not an account the factory can act for\n' "$login"; fi ;;
      esac ;;
    *) echo unknown ;;
  esac
}

# trusted_comments — the issue's comments by a TRUSTED_AUTHORS account, one
# @json body per line; fails when they cannot be read. Every settle marker is
# posted under the owner's or the factory's login, and anyone can comment one
# (SEC-25, #493), so a marker counts only from these.
trusted_comments() {
  local rows login body
  rows=$(gh api --paginate "repos/$repo/issues/$issue/comments" \
    --jq '.[] | "\(.user.login // "")\u001f\(.body | @json)"' 2>/dev/null) || return
  # shellcheck source=lib/trust.sh
  source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
  while IFS=$'\x1f' read -r login body; do
    _trust_in_list "$login" "$TRUSTED_AUTHORS" && printf '%s\n' "$body"
  done <<<"$rows"
  return 0
}

# comments_carry <ERE> — true when a trusted comment on the issue matches, or
# when its comments cannot be read.
comments_carry() {
  local bodies
  bodies=$(trusted_comments) || return 0
  grep -qE "$1" <<<"$bodies"
}

# this_runs_comments <bodies> — of the comments, one @json body per line, those
# that name this run's log. Matched on its file name, which unstick_stale
# passes as an absolute path and the ship wrapper as a relative one.
this_runs_comments() {
  grep -F "${run_log##*/}\`" <<<"$1"
}

# release_if_stale — exits 0 having released the issue to run again when every
# ref the deferring verdict names is stale or neutral and at least one is
# stale (#211). The release comment's marker bounds this to once per PR: a run
# that defers to an already-released PR again sets stale_note and parks, as
# does any hold, unknown, or a comment listing that cannot be read.
release_if_stale() {
  local ref state stale_lines="" prior
  local -a stale=() again=()
  for ref in "${refs[@]}"; do
    state=$(ref_hold_state "$ref")
    case "$state" in
      stale$'\t'*) stale+=("$ref"); stale_lines+=$'\n'"- #$ref ${state#stale$'\t'}" ;;
      neutral) ;;
      # What "No delivery needed" claims, so only a failed close got here.
      merged) [[ "$verdict" == "No delivery needed: "* ]] && return
              stale+=("$ref"); stale_lines+=$'\n'"- #$ref is already merged" ;;
      *) return ;;
    esac
  done
  [ "${#stale[@]}" -gt 0 ] || return
  prior=$(trusted_comments) || return
  for ref in "${stale[@]}"; do
    grep -qE "<!-- archon-settle-stale-refs:( [0-9]+)* $ref( [0-9]+)* -->" <<<"$prior" && again+=("#$ref")
  done
  if [ "${#again[@]}" -gt 0 ]; then
    stale_note=" Not released again: the run deferred again to ${again[*]}, which an earlier settle already released once."
    return
  fi

  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not release to run again"
    exit 1
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

Not parked: the verdict defers to work that cannot merge as GitHub shows it to the factory:${stale_lines}
Released to run again; the next run must not defer to these. ${requeue_note} Run log: \`${run_log}\`

<!-- archon-settle-stale-refs: ${stale[*]} -->" >/dev/null 2>&1 || true
  echo "$(date -Is) [issue-pickup] $project: #$issue released to run again (stale PR refs: ${stale[*]/#/#})"
  exit 0
}

defers=0
[[ "$verdict" == "No delivery needed: "* || "$verdict" == "$VERDICT_BLOCKED"* ]] && defers=1

# Keyed on the marker every pipeline-health issue body carries. A failed
# lookup counts as health-filed, since any gh failure parks (and releases or
# closes nothing); health_filed=1 also keeps the #357 gate below from firing
# (it needs the title/labels a failed lookup never returns), so the question
# still goes out, just without risk framing — the ordinary ask-with-no-default
# fallback, not withheld.
health_filed=1
title="" body="" issue_labels="" view_ok=0
security_label=0
if view=$(gh issue view "$issue" --repo "$repo" --json title,body,labels,author 2>/dev/null) \
    && body=$(jq -r '.body // ""' <<<"$view" 2>/dev/null); then
  view_ok=1
  title=$(jq -r '.title // ""' <<<"$view")
  issue_labels=$(jq -r '[.labels[]?.name] | join("\n")' <<<"$view")
  jq -e 'any(.labels[]?; .name == "security")' <<<"$view" >/dev/null 2>&1 && security_label=1
  # shellcheck disable=SC2016  # the backticks are issue markdown, not shell
  [[ "$body" == *'Auto-filed by `pipeline-health-cron.sh`'* ]] || health_filed=0
fi
closed_refs=""
sub_open=""
# A character not valid in a repo slug: what excludes "owner/repo#N" from
# counting as a bare, same-repo "#N" below and in qualify_bare_refs (#370),
# so the two can never drift apart on where that boundary falls.
BARE_REF_BOUNDARY_RE='[^A-Za-z0-9/_.-]'
# Bare same-repo refs only ("owner/repo#N" is excluded), self dropped, the
# first five checked to bound the API calls; a sixth marks the rest unchecked.
mapfile -t refs < <(
  printf '%s\n' "$verdict_block" \
    | grep -oE "(^|${BARE_REF_BOUNDARY_RE})#[0-9]+" | grep -oE '[0-9]+$' \
    | awk -v self="$issue" '$0 != self && !seen[$0]++' | head -6)
all_refs_known=1
[ "${#refs[@]}" -gt 5 ] && { all_refs_known=0; refs=("${refs[@]:0:5}"); }

declare -A kind=()
kinds_looked_up=0
# lookup_ref_kinds — what each ref is on GitHub (merged-pr, pr, open-issue,
# closed-issue, closed-duplicate; empty when the lookup failed), once per
# settle. A closed-duplicate is no precedent: its original carries the verdict
# on the merits, and may be the issue being settled (un-reminder #490/#491).
lookup_ref_kinds() {
  [ "$kinds_looked_up" = 1 ] && return
  kinds_looked_up=1
  local ref
  for ref in "${refs[@]}"; do
    kind[$ref]=$(gh api "repos/$repo/issues/$ref" --jq '
      if .pull_request then (if .pull_request.merged_at then "merged-pr" else "pr" end)
      elif .state == "open" then "open-issue"
      elif .state_reason == "duplicate" then "closed-duplicate"
      else "closed-issue" end' 2>/dev/null)
    [ -n "${kind[$ref]}" ] || all_refs_known=0
    [ "${kind[$ref]}" = "closed-issue" ] && closed_refs+="${closed_refs:+, }#$ref"
  done
}

# The verdicts of the scope and ownership calls the factory makes itself (#270,
# below). The blocked_reason grammar this project's triage policy
# (.archon/sdlc/policy/triage.md) gives a split, as outcome.ts prints it:
SPLIT_RE="^${VERDICT_BLOCKED}"'a split: this issue keeps "([^"]+)"; "([^"]+)" waits on #([0-9]+)'
# A stop on where the change should land: here or in a shared repository.
LAND_HERE_RE='(whether|where) to land|land(ing)? it (there|here|locally|upstream)'
# A ref to another repository's issue: a real dependency on its work, unless
# the verdict says the fix belongs there (#370, settle_tracked_elsewhere).
CROSS_REPO_REF_RE='[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+'
# The verbs FIX_ELSEWHERE_GENERIC_RE and FIX_ELSEWHERE_NEG_RE both check,
# shared so the two can never drift apart on what counts as "the fix is
# elsewhere".
FIX_ELSEWHERE_VERBS='lives?|belongs?|sits?|implemented|fixed|made|change'
# A verdict saying the fix lives in another repository, as the real ones put
# it: "lives entirely in a different repository, alexsiri7/interstellarai.net"
# (cosmic-match#477), "a code change in the separate alexsiri7/lachesis
# repository" (#315). This generic shape already says "a different/separate/
# another/other repository", so it can never name this repository itself.
FIX_ELSEWHERE_GENERIC_RE='('"$FIX_ELSEWHERE_VERBS"') (entirely |only |wholly )?in (a |the )?(different|separate|another|other) ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+ )?repositor(y|ies)'
# The same shape, negated ("the fix does not live in a different repository",
# "the fix doesn't belong in a different repository") — a denial that the fix
# is elsewhere, not a confirmation. Mirrors FC_PRECEDENT_NEG_RE's veto
# (factory-close.sh) for the same reason. "n.t" has no leading \b: a
# contraction's "n" follows the word character "s" directly ("doesn't",
# "isn't"), so no word boundary ever sits in front of it (R2).
FIX_ELSEWHERE_NEG_RE='(\b(not|never|no)|n.t)\b( [a-z]+){0,2} ('"$FIX_ELSEWHERE_VERBS"') (entirely |only |wholly )?in (a |the )?(different|separate|another|other)'
# This project's triage policy's own "belongs in owner/repo", anchored to this
# repository's own owner, the same shape other_repos() requires: unanchored,
# it also matched a local file path ("belongs in src/client.ts"). Unlike the
# generic shape above, this one does not itself say "a different repository",
# so it can name this repository's own slug too ("belongs in
# alexsiri7/testproj"); fix_elsewhere_target checks the named repo against
# $repo separately, since POSIX ERE cannot exclude one specific string from a
# character class.
FIX_ELSEWHERE_NAMED_RE='belongs? in `?('"${repo%%/*}"'/[A-Za-z0-9_.-]+)'
# FIX_ELSEWHERE_NAMED_RE's own "belongs in owner/repo" has no "a different/
# separate/another/other repository" wording to negate the way
# FIX_ELSEWHERE_GENERIC_RE does, so FIX_ELSEWHERE_NEG_RE's own shape cannot
# match it; this is the same negation idea, anchored to "belongs in" instead
# ("the fix does not belong in owner/repo", "doesn't belong in owner/repo" —
# a denial, not a confirmation, matching R1's reproduced verdict).
FIX_ELSEWHERE_NAMED_NEG_RE='(\b(not|never|no)|n.t)\b( [a-z]+){0,2} belongs? in'
# A verdict whose own work waits on another repository's change: "blocked on
# owner/repo#N", "depends on owner/repo#N", "a change there must land first"
# (or merge/ship/deploy/release first), "this part cannot start until it
# ships", "before this part can proceed", "this item cannot proceed until it
# ships" (triage.md's own "this item"), "it must ship before this can
# proceed", "a change there must land before this ships" or "...until this
# ships", "once it ships, this issue can proceed", "after it merges this
# issue can continue", "must merge first; then this repo can continue",
# "pending their release". This issue still owes work, so it is a dependency,
# not tracked there. "Until" and "before" count when a subject this issue's
# own prose uses for itself — "part", "item", "issue", "work" — governs them
# as the subject of a modal verb ("cannot", "needs", "must", "waits"...), not
# merely shares a clause with them (so "checks this part of the input before
# accepting it" does not count): the rest of the reason can describe the fix,
# in the same words. The same subject-governs-a-modal-verb shape also counts
# when the modal is "is"/"stays"/"remains" reaching "blocked until" ("this
# issue is blocked until it ships", "this issue stays blocked until it
# ships") or when the verb reaches "after"/"once"/"when" instead of
# "until"/"before" ("this issue can only proceed after it ships", "this
# issue can resume only when it ships"), and when the completion verb is
# "owes" with one extra word allowed before it ("this item still owes work
# after it", triage.md's own phrasing) — the same one-word allowance the
# reversed, connector-first shape below already gives the resuming subject.
# A bare "this"/"our"/"the remaining" right after
# "until"/"before"/"then" counts too, whatever one of a handful of completion
# verbs follows ("before this ships", "until this lands", "before this can
# proceed", "then this repo can continue"), still with at most one word in
# between, so that "merged before this repo's own release process ran" (a
# noun phrase, not this issue's completion) does not count, nor does a bare
# "it" ("before it can be stored" is the fix's own description, not this
# issue's). The same "once"/"after" the elsewhere change completes, this
# issue's own bare subject resumes, counts too ("once it ships, this issue
# can proceed"), within the same sentence; the resuming subject is also read
# as any bare "the <noun>" there ("once it ships, the dashboard can call
# it") — unlike the "until"/"before"/"then" shape above, this one only ever
# follows a completion verb already named earlier in the same clause, so it
# cannot also catch the fix's own completion elsewhere ("records a fault
# until the merge fallback runs" has no leading "once"/"after" to anchor on).
# A verdict's own prose can also name itself by the possessive "this
# repository's <noun>" instead of "this"/"our"/"the remaining" ("this
# repository's dashboard needs it before it can show the queue"), the same
# modal-reaching-until/before shape as the enumerated nouns above. And a
# subject tagged "in this repo" (instead of "here") can wait on the fix with
# no until/before/once/after connector at all, just "wait(s) for" directly
# ("the UI change in this repo has to wait for that release"). "Pending"
# alone, without "until"/"before", is weaker (FIX_DEPENDENCY_PENDING_RE
# below): it also matches the fix's own state ("a fix pending their next
# release"), so it defers to FIX_PENDING_DESCRIBES_RE instead of counting
# outright. The subject-modal shape's modal also reaches "has to"/"have to"
# ("this issue has to wait until that change ships"), and a bare "first"
# right after it counts the same as "until"/"before"/"after"/"once"/"when"
# ("this issue still needs that endpoint to exist first") — the same cue
# the "(land|merge|ship|deploy|release)(s|ed)? first" shape already gives a
# named completion verb, generalized to the subject-modal shape's own reach
# group (R3).
FIX_DEPENDENCY_RE='(depends? on|blocked (by|on)|waits? (on|for)|waiting (on|for)) `?'"$CROSS_REPO_REF_RE"'|(land|merge|ship|deploy|release)(s|ed)? first|\b(this|our|the remaining) (part|item|issue|work)\b( [a-z]+)?[ ]*(cannot|can|needs?|must|waits?|is|stays|remains|owes|has to|have to)\b([^.;]|\.[^ ])*\b(until|before|after|once|when|first)\b|\bthis repository'\''s [a-z]+\b[ ]*(cannot|can|needs?|must|waits?)\b([^.;]|\.[^ ])*\b(until|before)\b|\b(until|before) (this|our|the remaining) (part|item|issue|work)\b|\b(until|before|then) (this|our|the remaining)( [a-z]+)? (can|ships?|lands?|merges?|proceeds?|runs?|starts?)\b|\b(once|after) (it|that|the [a-z]+)( [a-z]+)? (ships?|lands?|merges?|is (merged|released|deployed))\b([^.;]|\.[^ ])*\b(this|our|the remaining|the [a-z]+)( [a-z]+)? (can|ships?|lands?|merges?|proceeds?|runs?|starts?)\b|\bin this repo(sitory)?\b([^.;]|\.[^ ])*\bwaits? for\b'
# FIX_DEPENDENCY_RE's own subject is one of four enumerated nouns ("part",
# "item", "issue", "work"); that list cannot enumerate every noun a verdict
# might use for this issue's own local work ("the dashboard here needs an API
# change in another repository ... before the dashboard here can use it").
# A bare "here" right after a "the "-prefixed noun (one or two words, "the
# settle script here") is this issue's own local-work cue regardless of which
# noun it names, so it stands in for the enumerated list in the same four
# shapes FIX_DEPENDENCY_RE checks: the subject governing a modal verb that
# reaches "until"/"before"/"after"/"once"/"when" or reaches "owes" with one
# extra word allowed before it ("the settle script here still owes work
# after it merges"), "until"/"before" followed by the subject,
# "until"/"before"/"then" followed by the subject and a completion verb, and
# — since "here" is as unambiguous an anchor as the enumerated nouns, this
# one also allows the once/after shape FIX_DEPENDENCY_RE's own version
# requires "it"/"that"/"the <word>" to open on — "once alexsiri7/lachesis#445
# merges, the settle script here can call it".
FIX_DEPENDENCY_HERE_RE='\bthe [a-z]+( [a-z]+)? here\b( [a-z]+)?[ ]*(cannot|can|needs?|must|waits?|is|stays|remains|owes)\b([^.;]|\.[^ ])*\b(until|before|after|once|when)\b|\b(until|before) the [a-z]+( [a-z]+)? here\b|\b(until|before|then) the [a-z]+( [a-z]+)? here( [a-z]+)? (can|ships?|lands?|merges?|proceeds?|runs?|starts?)\b|\b(once|after) (it|that|the [a-z]+|'"$CROSS_REPO_REF_RE"')( [a-z]+)? (ships?|lands?|merges?|is (merged|released|deployed))\b([^.;]|\.[^ ])*\bthe [a-z]+( [a-z]+)? here( [a-z]+)? (can|ships?|lands?|merges?|proceeds?|runs?|starts?)\b'
# The weaker "pending" cues: a subject this issue's own prose uses for itself
# governing a modal verb that eventually reaches "pending" ("this part needs
# the other fix, pending its release"), or the fix described as pending a
# release/merge/fix/change. Checked only when FIX_DEPENDENCY_RE did not
# already match, since a verdict naming a real dependency elsewhere should
# count regardless of any "fix pending" phrasing sharing the same reason.
FIX_DEPENDENCY_PENDING_RE='\b(this|our|the remaining) (part|item|issue|work)\b[ ]*(cannot|can|needs?|must|waits?)\b([^.;]|\.[^ ])*\bpending\b|\bpending (its|their|a|the)( [a-z]+)? (release|merge|fix|change)\b'
# A verdict describing the fix itself as pending ("a fix pending their next
# release") shares FIX_DEPENDENCY_PENDING_RE's bare "pending" cue, but names
# the fix's own state, not this issue's remaining work — exclude it from
# elsewhere_dependency so it falls through to being tracked there.
FIX_PENDING_DESCRIBES_RE='\bfix pending\b'
# A plan-level stop naming a part that waits on another issue and should be
# split off — the same scope call triage's own SPLIT_RE grammar answers, said
# in plan's free prose instead of triage's fixed text.
PLAN_SPLIT_RE='split off|should be split'

# settle_route_split's slice call (#421): a no-tools claude -p on the owner's
# account, as held-pr-review.sh's review. The schema is the pack's
# split/slice node's, without its `whole` hand-back and `existing` adoption.
ROUTE_SPLIT_CLAUDE_DIR="${ROUTE_SPLIT_CLAUDE_DIR:-$HOME/.claude}"
ROUTE_SPLIT_MODEL="${ROUTE_SPLIT_MODEL:-opus}"
ROUTE_SPLIT_TIMEOUT="${ROUTE_SPLIT_TIMEOUT:-900}"
ROUTE_SPLIT_LOCK_DIR="${ROUTE_SPLIT_LOCK_DIR:-$HOME/.archon/state/route-split}"
ROUTE_SPLIT_KEY='[a-z0-9]+(-[a-z0-9]+)*'
ROUTE_SPLIT_KEY_RE="^${ROUTE_SPLIT_KEY}\$"
ROUTE_SPLIT_SCHEMA='{"type":"object","additionalProperties":false,
"required":["kind","issues","comment"],
"properties":{
"kind":{"type":"string","enum":["prd","epic","bundle"]},
"issues":{"type":"array","maxItems":12,"items":{"type":"object","additionalProperties":false,
"required":["key","title","body"],
"properties":{"key":{"type":"string","pattern":"'"$ROUTE_SPLIT_KEY_RE"'"},
"title":{"type":"string","pattern":"\\S"},"body":{"type":"string","pattern":"\\S"}}}},
"comment":{"type":"string","pattern":"\\S"}}}'

# PLAN_STOP, outcome.ts's plan-level stop, lives in lib/ship-verdict.sh.

# scope_stop — true when the verdict is a blocked or plan-level stop, the two
# a scope call (land it here, fix elsewhere) can answer.
scope_stop() {
  [[ "$verdict" == "$VERDICT_BLOCKED"* || "$verdict" == "$PLAN_STOP"* ]]
}

# A fixed-grammar BLOCKED reason (#377 review R1-R4): triage.md tells the
# model to use this exact form only once it has itself decided the fix would
# not need to change the cited requirement, so matching it needs no parsing
# of free prose — the same move SPLIT_RE above already makes for a scope
# call. Four rounds of regex heuristics over free-form prose still missed
# cases in both directions; a fixed phrase the model commits to has none left
# to miss. The requirement/spec, the trade-off and the bound are the model's
# own words; only the three labels and "requirement change: none" are literal.
ACCEPT_RISK_RE='an accepted risk:[^;]+; bound:[^;]+; requirement change: none\b'

# cited_requirements — the requirement or spec files the verdict cites that
# exist on the default branch: a spec path (fc_spec_paths), or a requirement
# named by number ("requirement 020", "requirements 019/020") found as
# requirements/<number>-*.md, the layout every project's requirements use.
cited_requirements() {
  local found nums n name names
  found=$(fc_spec_paths "$repo" "$verdict_block") || found=""
  nums=$(grep -oiE '\b(requirements?|reqs?)\.? [0-9]{1,4}((,| and|,? or| ?/) ?[0-9]{1,4})*' <<<"$verdict_block" \
    | grep -oE '[0-9]+' | awk '!seen[$0+0]++' | head -3)
  if [ -n "$nums" ] && names=$(gh api "repos/$repo/contents/requirements" --jq '.[].name' 2>/dev/null); then
    for n in $nums; do
      name=$(grep -m1 -E "^0*$((10#$n))-.*\.md$" <<<"$names") || continue
      [[ "$found" == *"requirements/$name"* ]] || found+="${found:+, }\`requirements/$name\`"
    done
  fi
  [ -n "$found" ] || return 1
  echo "$found"
}

# accept_risk_stop — true when a "Not done: blocked on" verdict stops a
# security finding filed as MEDIUM or LOW (the security label and the
# **Severity:** line the security audit workflow files it with) with a
# blocked_reason in the ACCEPT_RISK_RE fixed grammar (#377). Sets
# accept_severity and accept_cites. Anything not in that exact form —
# including a verdict that says the fix would change the requirement, or
# that it does not cover the case — does not match and still asks the owner.
accept_severity="" accept_cites=""
accept_risk_stop() {
  [ "$security_label" = 1 ] && [ "$owner_blocked" = 0 ] && [[ "$verdict" == "$VERDICT_BLOCKED"* ]] || return 1
  accept_severity=$(grep -m1 -oiE '^\*\*Severity:\*\* *(MEDIUM|LOW)\b' <<<"$body" | grep -oiE '(MEDIUM|LOW)$') || return 1
  grep -qiE "$ACCEPT_RISK_RE" <<<"$verdict_block" && accept_cites=$(cited_requirements)
}

# The #427 fixed grammar (triage.md): the bounded rest of a LOW finding whose
# main fix merged. The merged pull request is a ref (owner/repo#N when it
# merged elsewhere); the risk and the bound are the model's own words, and
# "data exposed: none" is its literal commitment, as "requirement change:
# none" is for ACCEPT_RISK_RE.
RESIDUAL_RISK_RE='a residual risk:[^;]*\S[^;]*; main fix: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+ merged; bound:[^;]*\S[^;]*; data exposed: none(\.|$)'

# residual_risk_stop — true when a "Not done: blocked on" verdict stops a
# security finding whose body's first **Severity:** line says LOW with a
# blocked_reason in the RESIDUAL_RISK_RE fixed grammar, and GitHub shows the
# main fix it names as a merged pull request (#427). Sets accept_severity and
# accept_fix. Anything else — MEDIUM or above, a ref that is an issue or an
# unmerged PR, a failed lookup — falls through to the owner's question.
accept_fix=""
residual_risk_stop() {
  local severity m ref fix_repo merged_at
  [ "$security_label" = 1 ] && [ "$owner_blocked" = 0 ] && [[ "$verdict" == "$VERDICT_BLOCKED"* ]] || return 1
  severity=$(grep -m1 -oiE '^\*\*Severity:\*\* *[A-Za-z]+' <<<"$body" | grep -oE '[A-Za-z]+$')
  [ "${severity^^}" = LOW ] || return 1
  m=$(grep -m1 -oiE "$RESIDUAL_RISK_RE" <<<"$verdict_block") || return 1
  ref=$(grep -oiE 'main fix: [^ ]+ merged' <<<"$m" | sed -E 's/^main fix: //I; s/ merged$//I')
  fix_repo=$repo
  [[ "$ref" == */* ]] && fix_repo=${ref%#*}
  merged_at=$(gh api "repos/$fix_repo/issues/${ref##*#}" --jq '.pull_request.merged_at // empty' 2>/dev/null) || return 1
  [[ "$merged_at" =~ ^[0-9]{4}- ]] || return 1
  accept_severity=LOW accept_fix=$ref
}

# land_here_stop — true when the verdict stops on where to land the change.
land_here_stop() {
  scope_stop || return 1
  grep -qiE "$LAND_HERE_RE" <<<"$verdict_block" && ! grep -qE "$CROSS_REPO_REF_RE" <<<"$verdict_block"
}

# other_repos — prints each other repository of this repository's owner named
# in $1 (default: the whole verdict_block), lowercased, once.
other_repos() {
  local scope="${1:-$verdict_block}"
  grep -oiE "(^|[^A-Za-z0-9_.-])${repo%%/*}/[A-Za-z0-9_.-]+" <<<"$scope" \
    | sed -E 's#^[^A-Za-z0-9]*##; s#[.]+$##' | tr '[:upper:]' '[:lower:]' \
    | grep -vxF "${repo,,}" | awk '!seen[$0]++'
}

# elsewhere_dependency — true when a blocked or plan-level stop names another
# repository of this owner and says this issue's own work waits on a change
# there. The blocked template's own "blocked on " is no cue: the reason after
# it may open with the ref that already tracks the fix. FIX_DEPENDENCY_RE and
# FIX_DEPENDENCY_HERE_RE's cues count outright, even alongside a "fix
# pending" phrase describing the fix elsewhere in the same reason (an
# explicit "depends on owner/repo#N" is a real dependency regardless). Only
# the weaker FIX_DEPENDENCY_PENDING_RE cues, checked second, defer to
# FIX_PENDING_DESCRIBES_RE: a verdict that describes the fix itself as
# pending (FIX_PENDING_DESCRIBES_RE) is not this issue's own dependency even
# when it trips FIX_DEPENDENCY_PENDING_RE's bare "pending" cue.
elsewhere_dependency() {
  scope_stop || return 1
  [ -n "$(other_repos)" ] || return 1
  local reason="${verdict_block#"$VERDICT_BLOCKED"}"
  grep -qiE "$FIX_DEPENDENCY_RE" <<<"$reason" && return 0
  grep -qiE "$FIX_DEPENDENCY_HERE_RE" <<<"$reason" && return 0
  grep -qiE "$FIX_DEPENDENCY_PENDING_RE" <<<"$reason" || return 1
  ! grep -qiE "$FIX_PENDING_DESCRIBES_RE" <<<"$reason"
}

# fix_elsewhere_target — prints the repository a blocked or plan-level stop
# says the fix belongs in, and is true, when its prose says so and names
# exactly one other repository of this repository's owner, and is not a
# dependency on a change there. FIX_ELSEWHERE_NAMED_RE's "belongs in
# owner/repo" can name this repository's own slug too ("the fix belongs in
# alexsiri7/testproj"), which is not an elsewhere signal at all; the repo it
# names must differ from $repo once a trailing sentence-ending period is
# stripped the same way other_repos() strips one (R1) — without that strip,
# "belongs in alexsiri7/testproj." (period) is not string-equal to
# "alexsiri7/testproj" and the guard would wrongly let a same-owner repo
# mentioned anywhere else in the block stand in as the target instead of
# vetoing the self-reference. Because FIX_ELSEWHERE_NAMED_RE already names the
# target directly, that name alone is the target — never a different repo
# found by scanning the rest of the block (other_repos), which could be an
# unrelated same-owner mention (R1).
#
# FIX_ELSEWHERE_GENERIC_RE's own phrase never names a repository (it only
# ever says "a different/separate/another/other repository"), so the repo it
# means has to be read from elsewhere in the verdict — but a same-owner repo
# mention anywhere in the block (a stale precedent citation, an unrelated
# cross-repo ref) is not necessarily the one the phrase is about (R1), and the
# phrase itself can be negated ("the fix does not live in a different
# repository" — R2, FIX_ELSEWHERE_NEG_RE). Both are checked against the same
# bounded span the phrase matched in — the sentence containing it, using
# FIX_DEPENDENCY_RE's own ([^.;]|\.[^ ])* idiom so the span does not cross a
# sentence boundary — rather than the whole verdict_block.
fix_elsewhere_target() {
  scope_stop || return 1
  if grep -qiE "$FIX_ELSEWHERE_GENERIC_RE" <<<"$verdict_block"; then
    local scope
    scope=$(grep -oiE "([^.;]|\\.[^ ])*${FIX_ELSEWHERE_GENERIC_RE}([^.;]|\\.[^ ])*" \
      <<<"$verdict_block" | head -1)
    grep -qiE "$FIX_ELSEWHERE_NEG_RE" <<<"$scope" && return 1
    elsewhere_dependency && return 1
    local -a named
    mapfile -t named < <(other_repos "$scope")
    [ "${#named[@]}" -eq 1 ] || return 1
    echo "${named[0]}"
    return 0
  fi
  local scope named_elsewhere
  scope=$(grep -oiE "([^.;]|\\.[^ ])*${FIX_ELSEWHERE_NAMED_RE}([^.;]|\\.[^ ])*" \
    <<<"$verdict_block" | head -1)
  [ -n "$scope" ] || return 1
  grep -qiE "$FIX_ELSEWHERE_NAMED_NEG_RE" <<<"$scope" && return 1
  named_elsewhere=$(grep -oiE "$FIX_ELSEWHERE_NAMED_RE" <<<"$scope" \
    | grep -oiE "${repo%%/*}"'/[A-Za-z0-9_.-]+' | head -1 | sed -E 's#[.]+$##')
  [ -n "$named_elsewhere" ] || return 1
  [[ "${named_elsewhere,,}" != "${repo,,}" ]] || return 1
  elsewhere_dependency && return 1
  echo "${named_elsewhere,,}"
}

# plan_split_stop — true when a plan-level stop (outcome.ts's catch-all, not
# triage's own SPLIT_RE grammar) names a part waiting on an open issue in this
# repo and says to split it off. refs is already same-repo-only (cross-repo
# "owner/repo#N" mentions are excluded when it is built), so this never fires
# on a real dependency in another repository.
plan_split_stop() {
  [[ "$verdict" == "$PLAN_STOP"* ]] || return 1
  grep -qiE "$PLAN_SPLIT_RE" <<<"$verdict_block" || return 1
  lookup_ref_kinds
  local ref
  for ref in "${refs[@]}"; do
    [ "${kind[$ref]:-}" = "open-issue" ] && return 0
  done
  return 1
}

# sub_issue_counts — sets sub_total and sub_open to the issue's sub-issue
# counts; fails when GitHub's answer is not two numbers.
sub_issue_counts() {
  read -r sub_total sub_open < <(gh api "repos/$repo/issues/$issue/sub_issues?per_page=100" \
    --jq '[length, ([.[] | select(.state == "open")] | length)] | @tsv' 2>/dev/null)
  [[ "${sub_total:-}" =~ ^[0-9]+$ && "${sub_open:-}" =~ ^[0-9]+$ ]]
}

if [ "$health_filed" = 0 ] && [[ "$verdict" == "No delivery needed: "* ]]; then
  if sub_issue_counts && [ "$sub_total" -ge 1 ] && [ "$sub_open" -eq 0 ]; then
    close_as_done "all $sub_total sub-issues are closed" --reason completed
  fi

  lookup_ref_kinds
  # The triage policy's two closes without a person: an outcome a merged change
  # already delivered, and a duplicate of an issue that is still open. The
  # verdict's refs are free prose, so a lone open issue is read as the original
  # and several are a maintainer's call, as is a ref left unchecked or whose
  # lookup failed, since it may be a second open issue. A duplicate of a closed
  # issue is too, so it is parked with that issue named (below).
  open_refs=()
  for ref in "${refs[@]}"; do
    [ "${kind[$ref]}" = "merged-pr" ] \
      && close_as_done "already fixed by merged PR #$ref" --reason completed
    [ "${kind[$ref]}" = "open-issue" ] && open_refs+=("$ref")
  done
  [ "${#open_refs[@]}" -eq 1 ] && [ "$all_refs_known" = 1 ] \
    && close_as_done "duplicate of #${open_refs[0]}, which is still open" --duplicate-of "${open_refs[0]}"
fi

# ── Closes with a reason (#259) ─────────────────────────────────────────────
# The owner's rule of 2026-11-08: close any issue the run can give a reason
# for, citing the evidence, and ask only for a spec decision or when there is
# no reason. The pack's default triage policy still makes the run call these
# closes a maintainer's ("Not done: blocked on …"), so the verdict's prose is
# read for the reason and the evidence is looked up here (lib/factory-close.sh).
# Only a decided verdict qualifies: No delivery needed, Not done: blocked on,
# No work owed. Runs at settle time and under --recheck, pickup on or off,
# before any release, tier action or question.
tier=$(severity_tier "$declared_tier" "$verdict_block"$'\n'"$title")
[ "$health_filed" = 1 ] && tier=3
owner_blocked=0
# PLAN_STOP's own fixed wording ("calls only a person can make") trips the
# owner-blocker keyword floor by itself; check the free prose after it, not
# the template.
blocker_text="$verdict_block"
[[ "$verdict" == "$PLAN_STOP"* ]] && blocker_text="${verdict_block#"$PLAN_STOP".}"
scope_stop && owner_only_blocker "$blocker_text" && owner_blocked=1
# A "Not done: blocked on" verdict naming a credential cue word beside an
# UPPER_SNAKE variable or a third-party account is an owner-held secret even
# when its wording misses the keyword floor above (#305 R2); the verdict
# already declares BLOCKED, so treating it as tier 3 costs only a question.
[[ "$verdict" == "$VERDICT_BLOCKED"* ]] \
  && severity_owner_secret_sentence "$verdict_block" && tier=3
accept_risk=0
[ "$health_filed" = 0 ] && [ "$tier" != 3 ] && { accept_risk_stop || residual_risk_stop; } && accept_risk=1

# settle_setting_read <setting> <value> <#PR, #PR> — closes the issue when the
# setting is no secret, every PR named is merged, and the morning pass's
# record shows the value (fc_setting_reading). Otherwise logs why (not under
# --recheck, which runs every tick) and returns.
settle_setting_read() {
  local setting="$1" want="$2" prs="$3" pr merged_at merged=() why
  if grep -qiE "$FC_SECRET_SETTING_RE" <<<"$setting"; then
    why="\`$setting\` names a secret"
  else
    while read -r pr; do
      # gh api prints an HTTP error's body to stdout, past --jq: only a success
      # whose output is a date is a merge.
      merged_at=$(gh api "repos/$repo/issues/$pr" --jq '.pull_request.merged_at // empty' 2>/dev/null) \
        || merged_at=""
      if [[ ! "$merged_at" =~ ^[0-9]{4}- ]]; then
        why="#$pr is not a merged pull request"
        break
      fi
      merged+=("#$pr")
    done < <(grep -oE '[0-9]+' <<<"$prs")
    if [ -z "${why:-}" ] && why=$(fc_setting_reading "$repo" "$issue" "$setting" "$want"); then
      close_detail="Reason: a production setting the morning pass read in the app's own startup logs is the value this finding needs, and its changes are merged (${merged[*]}) (#455). Evidence: ${why}"
      close_as_done "the production setting $setting is confirmed as $want" --reason completed
      close_detail=""
      why="the close failed"
    fi
  fi
  [ "$recheck" = 1 ] \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — production setting $setting not taken as confirmed: ${why}; left to the owner"
}
fc_decided=0
case "$verdict" in
  "No delivery needed: "*|"$VERDICT_BLOCKED"*|"No work owed in this repository: "*) fc_decided=1 ;;
esac
if [ "$fc_decided" = 1 ] && [ "$view_ok" = 1 ]; then
  # A judgment close (precedent, spec, feedback) is vetoed on tier 3, on a
  # verdict that leaves what the project should be to the owner, on a scope
  # call (#270, #370), on a dependency on another repository's change (#370),
  # and on an owner-only blocker (#320): closing it is itself a
  # judgment call the factory would take with no question asked, exactly what
  # asking with no default (below) exists to avoid. The #259 stop cites
  # "precedent issue #212" for where its fix once landed, and closed #212
  # would close it as matching that precedent.
  fc_judge=1
  [ "$tier" = 3 ] && fc_judge=0
  [ "$owner_blocked" = 1 ] && fc_judge=0
  grep -qiE "$FC_SPEC_DECISION_RE" <<<"$verdict_block" && fc_judge=0
  { [[ "$verdict" =~ $SPLIT_RE ]] || land_here_stop || fix_elsewhere_target >/dev/null || elsewhere_dependency; } \
    && fc_judge=0
  [ "$accept_risk" = 1 ] && fc_judge=0

  # self-resolved: an alert pipeline-health filed whose condition is false now
  # (the one close a health-filed issue gets, #107: its verdict's refs are
  # never read as fixes).
  if [ "$health_filed" = 1 ] && fc_ev=$(fc_alert_resolved "$repo" "$title" "$body"); then
    close_detail="Reason: the alert resolved itself. Evidence: ${fc_ev}, checked by settle-ship-outcome when the run ended."
    close_as_done "the alert's condition is false now (${fc_ev})" --reason completed
    close_detail=""
  fi

  # owner-decided: the owner already said to close it in the thread.
  if grep -qiE "$FC_OWNER_CUE_RE" <<<"$verdict_block" \
      && fc_dec=$(fc_owner_decision "$repo" "$issue"); then
    close_detail="Reason: the owner already decided in this thread. Evidence: ${fc_dec%%$'\t'*}
> ${fc_dec#*$'\t'}"
    close_as_done "the owner already decided to close it" --reason "not planned"
    close_detail=""
  fi

  # setting-read: a security finding that waits only on a production setting's
  # value the morning pass recorded from the app's startup logs (#455). It
  # stands in for the owner's answer, so like owner-decided it is taken on
  # any tier; anything short of the whole rule asks the owner as before.
  #
  # Gated to a stated MEDIUM or LOW severity (owner review of 2026-12-19,
  # the same **Severity:** line accept_risk_stop already trusts): a record
  # counts only from the owner's own login with OWNER association, but that
  # account is the one the factory's own gh also runs as, so a run a bad
  # prompt or a compromised dependency misled could post a convincing-looking
  # record itself and close its own finding. Restricting this path to the
  # severities the factory is already trusted to decide alone bounds what a
  # forged record can do; a CRITICAL or HIGH finding, or one with no stated
  # severity, still asks the owner no matter what any record on it says.
  setting_severity=$(grep -m1 -oiE '^\*\*Severity:\*\* *(MEDIUM|LOW)\b' <<<"$body" | grep -oiE '(MEDIUM|LOW)$')
  if [ "$health_filed" = 0 ] && security_finding "$issue_labels" "$title" \
      && [ -n "$setting_severity" ] \
      && [[ "$verdict_block" =~ $FC_SETTING_RE ]]; then
    settle_setting_read "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
  fi

  fc_cue_precedent=0
  grep -qiE "$FC_PRECEDENT_RE" <<<"$verdict_block" \
    && ! grep -qiE "$FC_PRECEDENT_NEG_RE" <<<"$verdict_block" && fc_cue_precedent=1
  fc_cue_spec=0
  grep -qiE "$FC_SPEC_CUE_RE" <<<"$verdict_block" && fc_cue_spec=1
  if [ "$health_filed" = 0 ] && [ "$fc_judge" = 1 ] && [ "${#refs[@]}" -gt 0 ] \
      && { [ "$fc_cue_precedent" = 1 ] || [ "$fc_cue_spec" = 1 ]; }; then
    lookup_ref_kinds
  fi
  # What the refs leave open: an open issue may be what the run waits on or
  # the original, an open PR may still land, and a failed or skipped lookup
  # may be either. Any of them keeps the judgment closes off.
  fc_refs_settled=1
  [ "$all_refs_known" = 1 ] || fc_refs_settled=0
  for ref in "${refs[@]}"; do
    case "${kind[$ref]:-}" in open-issue|pr) fc_refs_settled=0 ;; esac
  done

  # health duplicate: a health alert the verdict calls a duplicate of exactly
  # one open alert pipeline-health filed with the same title (kith #60 → #59).
  if [ "$health_filed" = 1 ] && [ "$fc_cue_precedent" = 1 ] && [ "${#refs[@]}" -gt 0 ]; then
    lookup_ref_kinds
    fc_open=()
    for ref in "${refs[@]}"; do [ "${kind[$ref]}" = open-issue ] && fc_open+=("$ref"); done
    if [ "$all_refs_known" = 1 ] && [ "${#fc_open[@]}" -eq 1 ] \
        && fc_orig=$(gh issue view "${fc_open[0]}" --repo "$repo" --json title,body 2>/dev/null) \
        && [ "$(jq -r '.title // ""' <<<"$fc_orig")" = "$title" ] \
        && jq -e '(.body // "") | contains("Auto-filed by `pipeline-health-cron.sh`")' <<<"$fc_orig" >/dev/null 2>&1; then
      close_detail="Reason: a duplicate alert. Evidence: #${fc_open[0]} is the open alert pipeline-health filed with the same title, \"${title}\"."
      close_as_done "duplicate of open alert #${fc_open[0]}" --duplicate-of "${fc_open[0]}"
      close_detail=""
    fi
  fi

  if [ "$health_filed" = 0 ] && [ "$fc_judge" = 1 ]; then
    # precedent: a false positive, duplicate or superseded item whose
    # precedent is a closed same-repo issue the verdict names, unless the
    # verdict says the error still recurs.
    if [ "$fc_cue_precedent" = 1 ] && [ "$fc_refs_settled" = 1 ] && [ -n "$closed_refs" ] \
        && ! fc_still_recurring "$verdict_block"; then
      close_detail="Reason: it matches closed precedent ${closed_refs} (a false positive, duplicate or superseded report). Evidence: GitHub shows ${closed_refs} closed; the verdict above says how this issue matches it."
      close_as_done "matches closed precedent ${closed_refs}" --reason "not planned"
      close_detail=""
    fi
    # spec: the spec already decides it.
    if [ "$fc_cue_spec" = 1 ] && [ "$fc_refs_settled" = 1 ] \
        && fc_spec=$(fc_spec_paths "$repo" "$verdict_block"); then
      close_detail="Reason: the spec already decides it. Evidence: ${fc_spec} on the default branch, as the verdict above cites."
      close_as_done "the spec already decides it (${fc_spec})" --reason "not planned"
      close_detail=""
    fi
    # feedback: a note that describes no defect.
    if grep -qiE "$FC_FEEDBACK_CUE_RE" <<<"$verdict_block" \
        && fc_note=$(fc_feedback_text "$title" "$body"); then
      close_detail="Reason: feedback with no defect described. Evidence: the note reads \"${fc_note}\". Thank you for the feedback!"
      close_as_done "feedback with no defect described" --reason "not planned"
      close_detail=""
    fi
  fi
fi
[ "$recheck" = 1 ] && exit 1

# shellcheck source=lib/lachesis.sh
source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"

# ── Scope and ownership calls the factory makes itself (#270) ───────────────
# Splitting off a part that waits on another issue, and landing a change in
# this repository rather than a shared one, are not the owner's calls: each is
# taken here, recorded in a comment, and the issue runs again, pickup on or
# off, asking nothing. Never under --recheck, on tier 3 or a pipeline-health
# issue, and each at most once per issue (its comment marker); anything that
# does not hold falls through to the handling below.

# split_child_of <issue list json> — the first listed issue carrying this
# issue's archon-split-from marker that the factory itself filed: a trusted
# author's, and no bridge's (a bridge files a stranger's text under a trusted
# login). Anyone can open an issue with the marker in its body. The split's
# title is model text that may start like a bridge's ("Bug: …"), so an issue
# whose body opens with the split's own preamble is judged without its title;
# no bridge's body opens with that preamble.
split_preamble() { printf 'Split from #%s by the factory (#270): ' "$1"; }

split_child_of() {
  local num author _cross source _rest
  # shellcheck source=lib/trust.sh
  source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
  while IFS=$'\x1f' read -r num author _cross source _rest; do
    _trust_in_list "$author" "$TRUSTED_AUTHORS" && [ -z "$source" ] && { echo "$num"; return; }
  done < <(_trust_rows "$(jq -c --arg m "<!-- archon-split-from: $issue -->" \
             --arg pre "$(split_preamble "$issue")" \
             '[.[] | select((.body // "") | contains($m))
                   | if (.body | startswith($pre)) then .title = "" else . end]' <<<"$1" 2>/dev/null)")
}

# settle_split — files the waiting part as a new issue blocked on its blocker,
# comments the split here and releases this issue for the part it keeps, then
# exits 0. Returns when the verdict is no split it can confirm, the issue was
# split before, or the new issue could not be filed. The comment lands before
# the release, so a release that fails leaves the marker, and the next settle
# of this run finishes the release. A comment that fails releases nothing and
# exits 1; the issue it filed carries archon-split-from, so the next settle
# reuses it instead of filing the part again, and records its dependency again.
settle_split() {
  [[ "$verdict" =~ $SPLIT_RE ]] || return 0
  local keeps="${BASH_REMATCH[1]}" waits="${BASH_REMATCH[2]}" blocker="${BASH_REMATCH[3]}"
  local bodies state id state_id listed new_title url new dep_note="" today
  [ "$blocker" != "$issue" ] || return 0
  if ! bodies=$(trusted_comments); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not read its comments to check for a split already taken; not split"
    return 0
  fi
  if grep -qF '<!-- archon-settle-split: ' <<<"$bodies"; then
    this_runs_comments "$bodies" | grep -qF '<!-- archon-settle-split: ' || return 0
    if ! lachesis_release_issue "$repo" "$issue"; then
      echo "$(date -Is) [issue-pickup] $project: #$issue — split by this run, but could not release to run again"
      exit 1
    fi
    echo "$(date -Is) [issue-pickup] $project: #$issue — split already taken by this run; released to run again"
    exit 0
  fi
  if ! state_id=$(gh api "repos/$repo/issues/$blocker" \
      --jq 'if .pull_request then "pr" else "\(.state) \(.id)" end' 2>/dev/null); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not look up blocker #$blocker; not split"
    return 0
  fi
  read -r state id <<<"$state_id"
  [ "${state:-}" = open ] || return 0

  if ! listed=$(gh issue list --repo "$repo" --state all --limit 100 --json number,author,labels,title,body 2>/dev/null); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not list issues to check for one already split from #$issue; not split"
    return 0
  fi
  new=$(split_child_of "$listed")
  if [ -z "$new" ]; then
    new_title=$waits
    [ "${#new_title}" -gt 100 ] && new_title="${new_title:0:99}…"
    if ! url=$(gh issue create --repo "$repo" --title "$new_title" --body "$(split_preamble "$issue")${waits}

**Blocked on:** #$blocker. It runs once #$blocker closes.

#$issue keeps the rest of its outcome: ${keeps}. Its body holds the why, invariants and acceptance this part shares.

<!-- archon-split-from: $issue -->
<!-- lachesis:automated -->" 2>/dev/null); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not create the split-off issue for \"${waits}\"; not split"
      return 0
    fi
    new=${url##*/}
    [[ "$new" =~ ^[0-9]+$ ]] || return 0
  fi

  # Each pickup reads its own record: Lachesis next_issue its dependencies,
  # the label queue GitHub's native blocked_by links.
  if lachesis_pickup_enabled; then
    lachesis_depend "$project" "$new" "$blocker"
  else
    [[ "${id:-}" =~ ^[0-9]+$ ]] && {
      gh api "repos/$repo/issues/$new/dependencies/blocked_by" --jq '.[].id' 2>/dev/null | grep -qx "$id" \
        || gh api --method POST "repos/$repo/issues/$new/dependencies/blocked_by" -F issue_id="$id" >/dev/null 2>&1
    }
  fi || dep_note=" The dependency of #$new on #$blocker could not be recorded; its body names it."

  today=$(date +%F)
  if ! gh issue comment "$issue" --repo "$repo" --body "**Scope (factory split, ${today}):** #$issue now covers only: ${keeps}. The part that waits on #$blocker — ${waits} — moved to #$new, blocked on #$blocker.

Decided by the factory without asking (#270): it splits off a part blocked on another issue instead of asking the owner.${dep_note} Released to run again for the part it keeps. Run log: \`${run_log}\`

<!-- archon-settle-split: $new -->
<!-- lachesis:automated -->" >/dev/null 2>&1; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — split off #$new, but could not comment the split; not released"
    exit 1
  fi
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — split off #$new, but could not release to run again"
    exit 1
  fi
  lachesis_pickup_enabled && ! lachesis_note "$project" "$issue" \
      "Split \"${waits}\" off #$issue into #$new, blocked on #$blocker; #$issue runs again for \"${keeps}\". Taken without asking (#270)." \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue split: \"${waits}\" moved to #$new (waits on #$blocker)"
  exit 0
}

# settle_land_here — answers a stop on where to land the change with "land it
# here", releases the issue to run again with that as direction and exits 0.
# Returns when the verdict is not such a stop or it was answered before. The
# release comes first, so one that fails posts nothing and a re-settle retries.
settle_land_here() {
  land_here_stop || return 0
  comments_carry '<!-- archon-settle-land-here -->' && return 0
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not release to run again"
    exit 1
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

**Decision (factory, $(date +%F)): land it here.** The change lands in $repo, the repository this run works in (as a project-local override or change), and the shared repository the verdict names stays unchanged. Decided without asking (#270, the owner's #259 precedent).
Released to run again with this as direction. ${requeue_note} Run log: \`${run_log}\`

<!-- archon-settle-land-here -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — released, but could not comment the land-here decision"
  lachesis_pickup_enabled && ! lachesis_note "$project" "$issue" \
      "Land #$issue in $repo, not in a shared repository; released to run again. Taken without asking (#270). The run's verdict: ${verdict:0:300}" \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue — decided to land it here; released to run again"
  exit 0
}

# settle_plan_split — answers a plan-level stop on a part blocked on another
# open issue by releasing the issue to run again, so its triage reconsiders
# and splits the part off with its own SPLIT_RE grammar (settle_split then
# finishes the split on that later run). Returns when the verdict is not such
# a stop or it was answered before. This node does not file the new issue
# itself: plan's free prose does not carry the "keeps"/"waits" text split off
# into a new issue needs reliably, unlike triage's own fixed grammar.
settle_plan_split() {
  plan_split_stop || return 0
  comments_carry '<!-- archon-settle-plan-split -->' && return 0
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not release to run again"
    exit 1
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

**Decision (factory, $(date +%F)):** a part of this issue waits on another open issue; it is split off, not a person's call (#270). Released to run again; its triage splits off the blocked part.
${requeue_note} Run log: \`${run_log}\`

<!-- archon-settle-plan-split -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — released, but could not comment the plan-split decision"
  lachesis_pickup_enabled && ! lachesis_note "$project" "$issue" \
      "A part of #$issue waits on another open issue; released to run again so its triage splits it off. Taken without asking (#270). The run's verdict: ${verdict:0:300}" \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue — a part waits on another issue; released to run again for triage to split it"
  exit 0
}

# route_split_answer <prompt-file> — the slice the model proposes for the
# prompt (#421), as JSON checked against ROUTE_SPLIT_SCHEMA's rules; fails on
# a failed or timed-out call and on any other answer. The model only
# proposes: settle_route_split files and changes everything itself.
route_split_answer() {
  local dir out rc
  dir=$(mktemp -d) || return 1
  out=$(cd "$dir" && CLAUDE_CONFIG_DIR="$ROUTE_SPLIT_CLAUDE_DIR" CLAUDECODE=0 timeout "$ROUTE_SPLIT_TIMEOUT" \
    claude -p --model "$ROUTE_SPLIT_MODEL" --tools "" --strict-mcp-config --no-session-persistence \
      --output-format json --json-schema "$ROUTE_SPLIT_SCHEMA" < "$1" 2>/dev/null)
  rc=$?
  rm -rf "$dir"
  [ "$rc" -eq 0 ] || return 1
  printf '%s' "$out" | jq -ec --arg key_re "$ROUTE_SPLIT_KEY_RE" --argjson schema "$ROUTE_SPLIT_SCHEMA" '
    ($schema.properties.issues) as $ischema
    | select(.is_error != true and (.structured_output | type == "object"))
    | .structured_output
    | select((.kind | IN($schema.properties.kind.enum[]))
        and (.issues | type == "array" and length <= $ischema.maxItems)
        and all(.issues[]; type == "object"
          and (.key | type == "string" and test($key_re))
          and (.title | type == "string" and test($ischema.items.properties.title.pattern))
          and (.body | type == "string" and test($ischema.items.properties.body.pattern)))
        and ([.issues[].key] | length == (unique | length))
        and (.comment | type == "string" and test($schema.properties.comment.pattern)))' 2>/dev/null
}

# route_split_prompt <comments> <filed> — prompts/route-split.md, then the
# issue, its comments (one @json body per line), the verdict and triage's
# report fenced as untrusted data, then the pieces already filed from it.
route_split_prompt() {
  local nonce report
  nonce=$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  cat "$(dirname "${BASH_SOURCE[0]}")/../prompts/route-split.md"
  printf '\nThe nonce is %s.\n\nBEGIN UNTRUSTED %s item\n#%s: %s\n\n%s\nEND UNTRUSTED %s item\n\n' \
    "$nonce" "$nonce" "$issue" "$title" "$body" "$nonce"
  printf 'BEGIN UNTRUSTED %s comments\n' "$nonce"
  jq -r . <<<"$1" 2>/dev/null | tail -c 30000
  printf '\nEND UNTRUSTED %s comments\n\nBEGIN UNTRUSTED %s verdict\n%s\nEND UNTRUSTED %s verdict\n\n' \
    "$nonce" "$nonce" "$verdict_block" "$nonce"
  report=$(sed -n 's/^Report: //p' "$outcome_text" | head -n 1)
  if [ -n "$report" ] && [ -r "$report" ]; then
    printf 'BEGIN UNTRUSTED %s triage-report\n' "$nonce"
    head -c 60000 "$report"
    printf '\nEND UNTRUSTED %s triage-report\n\n' "$nonce"
  fi
  printf '## Issues already filed from this item\n\n%s\n' "${2:-none}"
}

# route_split_held — true when an open sub-issue holds the issue, so a
# released PRD or epic cannot run again before its pieces close.
route_split_held() {
  local sub_total sub_open
  sub_issue_counts && [ "$sub_open" -gt 0 ]
}

# route_split_pack_drift — prints what no longer matches and returns 0 when
# the live engine checkout's own split-queue marker template (.shared/split.ts
# splitMarker) or slice-node schema (split/archon-split.yaml) has drifted from
# the copies above (archon-split marker, ROUTE_SPLIT_SCHEMA): this Bash script
# can run neither the pack's TypeScript nor its own workflow engine to read
# them directly, so a format change there would otherwise desync without ever
# producing a loud failure. Checked against $ARCHON_LIVE_DIR, the checkout
# archon-update.sh swaps (lib/ship-workflow.sh); returns 1 (nothing to report)
# when it, or either file, is unreadable — a CI/test host, or before the first
# archon-update run, is not drift.
route_split_pack_drift() {
  local live="${ARCHON_LIVE_DIR:-/mnt/ext-fast/archon}/.archon/workflows/sdlc"
  local split_ts="$live/.shared/split.ts" split_yaml="$live/split/archon-split.yaml"
  [ -r "$split_ts" ] && [ -r "$split_yaml" ] || return 1

  local pack_tpl pack_skeleton
  # shellcheck disable=SC2016  # the backtick is TypeScript's template-literal quote, not shell
  pack_tpl=$(sed -n '/^export function splitMarker/,/^}/p' "$split_ts" | grep -oE '`[^`]*`' | head -n1)
  pack_skeleton=$(printf '%s' "$pack_tpl" | tr -d '`' | sed -E 's/\$\{[^}]*\}/@/g')
  if [ "$pack_skeleton" != '<!-- archon-split: @ @ -->' ]; then
    echo "the split-piece body marker template"
    return 0
  fi

  local section
  section=$(awk '/^  - id: slice/{f=1; print; next} f && /^  - id: /{exit} f' "$split_yaml")

  local kind_line pack_kind local_kind
  kind_line=$(printf '%s\n' "$section" | grep -oE 'kind: \{ type: string, enum: \[[^]]*\] \}' | grep -v '\[whole\]' | head -n1)
  pack_kind=$(printf '%s' "$kind_line" | grep -oE '\[[^]]*\]' | tr -d '[]" ' | tr ',' '\n' | sort | paste -sd, -)
  local_kind=$(jq -r '.properties.kind.enum | sort | join(",")' <<<"$ROUTE_SPLIT_SCHEMA" 2>/dev/null)
  if [ -z "$kind_line" ] || [ "$pack_kind" != "$local_kind" ]; then
    echo "the slice node's kind enum"
    return 0
  fi

  local issues_block field line pack_val local_val
  issues_block=$(printf '%s\n' "$section" | awk '/^        issues:/{f=1} f && /^        existing:/{exit} f')
  for field in key title body; do
    line=$(printf '%s\n' "$issues_block" | grep -oE "${field}: \\{ type: string, pattern: '[^']*' \\}" | head -n1)
    pack_val=$(printf '%s' "$line" | grep -oE "'[^']*'" | sed "s/^'//;s/'\$//")
    local_val=$(jq -r --arg f "$field" '.properties.issues.items.properties[$f].pattern' <<<"$ROUTE_SPLIT_SCHEMA" 2>/dev/null)
    if [ -z "$line" ] || [ "$pack_val" != "$local_val" ]; then
      echo "the issues.$field pattern"
      return 0
    fi
  done

  local maxitems_line pack_maxitems local_maxitems
  maxitems_line=$(printf '%s\n' "$issues_block" | grep -oE 'maxItems: [0-9]+' | head -n1)
  pack_maxitems=$(printf '%s' "$maxitems_line" | grep -oE '[0-9]+')
  local_maxitems=$(jq -r '.properties.issues.maxItems' <<<"$ROUTE_SPLIT_SCHEMA" 2>/dev/null)
  if [ -z "$maxitems_line" ] || [ "$pack_maxitems" != "$local_maxitems" ]; then
    echo "the issues.maxItems bound"
    return 0
  fi

  local comment_line pack_comment local_comment
  comment_line=$(printf '%s\n' "$section" | grep -oE "comment: \\{ type: string, pattern: '[^']*' \\}" | head -n1)
  pack_comment=$(printf '%s' "$comment_line" | grep -oE "'[^']*'" | sed "s/^'//;s/'\$//")
  local_comment=$(jq -r '.properties.comment.pattern' <<<"$ROUTE_SPLIT_SCHEMA" 2>/dev/null)
  if [ -z "$comment_line" ] || [ "$pack_comment" != "$local_comment" ]; then
    echo "the comment pattern"
    return 0
  fi

  return 1
}

# route_split_bridge_sourced — true when this issue is a bridge's raw,
# attacker-influenced text (Sentry, feedback, Annie, musenmingle — see
# lib/trust.sh's bridge_source) or carries only screening's restatement
# ($SCREEN_RESTATED_LABEL/$TRUST_SCREENED_LABEL): the same SEC-05 condition
# settle_tracked_elsewhere already guards (trust_bridge_sourced_or_restated,
# lib/trust.sh) before filing a new, trusted issue from it.
# settle_route_split must refuse to pass $title/$body/comments to the model
# under either condition: unlike settle_tracked_elsewhere, it has no
# screened restatement to file from instead, so the only safe answer is to
# not split here and fall through to the ordinary owner question (invariant
# 5's fallback), leaving the bridge-sourced item for screening/triage to
# settle normally.
route_split_bridge_sourced() {
  # shellcheck source=lib/trust.sh
  source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
  # shellcheck source=lib/screen.sh
  source "$(dirname "${BASH_SOURCE[0]}")/screen.sh"
  local src_source restated
  trust_bridge_sourced_or_restated "$view"
}

# settle_route_split — when triage routed the item `split` (#421), files its
# current pieces as sub-issues of the issue, comments the plan and the pieces,
# then closes a bundle or releases a PRD or epic, held by its open pieces
# until they close, when its triage splits off the next phase or finds
# nothing left; exits 0. This is the pack's split queue's slice and publish,
# done here because archon-split refuses any item its intake never recorded.
# The model call only proposes the pieces; every piece carries the pack's
# archon-split marker, so a later settle passes it to the model as filed and
# reuses it instead of filing it again. A per-issue lock keeps two settles
# from filing at once. A failed call, a failed create, or no open piece
# holding the issue returns, so the owner is asked as before: a release
# without one would loop, and a retry every tick would pay for the call every
# tick. The comment lands after the hold check, so one that fails exits 1 and
# the next settle files nothing new; once it landed, this run's next settle
# skips to the hold check and the close or release.
settle_route_split() {
  [[ "$verdict" == "$SHIP_SPLIT_STOP"* ]] || return 0
  if route_split_bridge_sourced; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — bridge-sourced (or still screened); not splitting from its raw text, asking the owner"
    return 0
  fi
  local drifted
  if drifted=$(route_split_pack_drift); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — ${drifted} in the live engine checkout no longer matches this script's copy; asking the owner"
    return 0
  fi
  local lock_fd bodies marked published kind listing filed_lines="" key n state piece_title prompt answer="" rc piece url id numlist link_err link_note="" unlinked_list
  local -a nums=() lines=() unlinked=()
  local -A filed=()
  if ! { mkdir -p "$ROUTE_SPLIT_LOCK_DIR" && exec {lock_fd}>"$ROUTE_SPLIT_LOCK_DIR/$project-$issue.lock"; } 2>/dev/null; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not open the split lock in $ROUTE_SPLIT_LOCK_DIR; asking the owner"
    return 0
  fi
  if ! flock -n "$lock_fd"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — another settle is splitting it; left archon:in-progress"
    exit 0
  fi
  if ! trust_comments_ok "$project" issue "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — its comments are not (all) trusted; not splitting from them, asking the owner"
    return 0
  fi
  # bodies feeds the model; only marked may say a split is already filed.
  if ! bodies=$(gh api --paginate "repos/$repo/issues/$issue/comments" --jq '.[].body | @json' 2>/dev/null) \
      || ! marked=$(trusted_comments); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not read its comments to check for a split already filed; not split"
    return 0
  fi
  published=$(this_runs_comments "$marked" \
    | grep -oE '<!-- archon-settle-route-split: [a-z]+( [0-9]+)* -->' | tail -n 1)
  if [ -n "$published" ]; then
    published=${published#<!-- archon-settle-route-split: } published=${published% -->}
    read -r kind published <<<"$published"
    read -ra nums <<<"$published"
    echo "$(date -Is) [issue-pickup] $project: #$issue — split already filed by this run"
  else
    if ! listing=$(gh issue list --repo "$repo" --state all --limit 100 --json number,title,body,state 2>/dev/null \
        | jq -r --arg p "$issue" --arg key "$ROUTE_SPLIT_KEY" '.[]
            | (.body // "" | capture("<!-- archon-split: " + $p + " (?<key>" + $key + ") -->").key) as $k
            | [$k, .number, (.state // "" | ascii_downcase), (.title // "")] | @tsv'); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not list issues to check for pieces already filed from #$issue; not split"
      return 0
    fi
    while IFS=$'\t' read -r key n state piece_title; do
      [ -n "$key" ] || continue
      filed[$key]=$n
      filed_lines+="- ${key} → #${n} (${state})"$'\n'
    done <<<"$listing"

    if ! prompt=$(mktemp); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not make a temporary file for the split prompt; asking the owner"
      return 0
    fi
    route_split_prompt "$bodies" "$filed_lines" > "$prompt"
    answer=$(route_split_answer "$prompt")
    rc=$?
    rm -f "$prompt"
    if [ "$rc" -ne 0 ]; then
      echo "$(date -Is) [issue-pickup] $project: #$issue — the split agent gave no usable answer; asking the owner"
      return 0
    fi
    kind=$(jq -r .kind <<<"$answer")

    while IFS= read -r piece; do
      key=$(jq -r .key <<<"$piece")
      piece_title=$(jq -r '.title | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ")' <<<"$piece")
      [ "${#piece_title}" -gt 100 ] && piece_title="${piece_title:0:99}…"
      n=${filed[$key]:-}
      if [ -z "$n" ]; then
        if ! url=$(gh issue create --repo "$repo" --title "$piece_title" --body "<!-- archon-split: $issue $key -->

$(jq -r .body <<<"$piece")

Split from #$issue by the factory (#421).

<!-- lachesis:automated -->" 2>/dev/null) || [[ ! "${url##*/}" =~ ^[0-9]+$ ]]; then
          echo "$(date -Is) [issue-pickup] $project: #$issue — could not file the piece \"${piece_title}\"; asking the owner"
          return 0
        fi
        n=${url##*/}
      fi
      nums+=("$n") lines+=("- #$n $piece_title")
    done < <(jq -c '.issues[]' <<<"$answer")
    # The pieces an earlier split filed that are still open hold the issue too.
    while IFS=$'\t' read -r key n state piece_title; do
      if [ -n "$key" ] && [ "$state" = open ] && [[ " ${nums[*]} " != *" $n "* ]]; then
        nums+=("$n") lines+=("- #$n $piece_title")
      fi
    done <<<"$listing"

    for n in "${nums[@]}"; do
      # An already-linked piece answers 422 with "already a sub-issue" — not
      # a real failure, so it is not recorded in unlinked[]. A 422 for any
      # other reason (a different parent, a circular reference, the
      # 100-sub-issue cap) is a genuine link failure, same as a failed id
      # lookup or any other POST failure: route_split_held's aggregate
      # open-sub-issue count alone cannot tell a partial link failure from a
      # fully linked split.
      if id=$(gh api "repos/$repo/issues/$n" --jq .id 2>/dev/null) && [[ "$id" =~ ^[0-9]+$ ]]; then
        link_err=$(gh api --method POST "repos/$repo/issues/$issue/sub_issues" -F sub_issue_id="$id" 2>&1 >/dev/null) && continue
        [[ "$link_err" == *"(HTTP 422)"* && "$link_err" == *"already a sub-issue"* ]] && continue
      fi
      unlinked+=("$n")
    done
    if [ ${#unlinked[@]} -gt 0 ]; then
      unlinked_list=$(printf '#%s, ' "${unlinked[@]}") unlinked_list=${unlinked_list%, }
      if [ ${#unlinked[@]} -eq 1 ]; then
        link_note=" Could not link ${unlinked_list} as a sub-issue; its body names #$issue."
      else
        link_note=" Could not link ${unlinked_list} as sub-issues; their bodies name #$issue."
      fi
    fi
  fi

  if [ ${#nums[@]} -eq 0 ] || ! route_split_held; then
    echo "$(date -Is) [issue-pickup] $project: #$issue —${link_note} no open piece holds #$issue; asking the owner"
    return 0
  fi
  numlist=$(printf '#%s, ' "${nums[@]}") numlist=${numlist%, }
  if [ -n "$answer" ] && ! gh issue comment "$issue" --repo "$repo" --body "**Split (factory, $(date +%F)):** $(jq -r .comment <<<"$answer")

$(printf '%s\n' "${lines[@]}")

Decided by the factory without asking (#421): triage routed the item \`split\`, and the factory files its current pieces itself.${link_note} Run log: \`${run_log}\`

<!-- archon-settle-route-split: $kind ${nums[*]} -->
<!-- lachesis:automated -->" >/dev/null 2>&1; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — filed ${numlist}, but could not comment the split; not settled"
    exit 1
  fi

  if [ "$kind" = bundle ]; then
    close_as_done "split into ${numlist}, a bundle of separate tasks filed as their own issues" --reason completed
    echo "$(date -Is) [issue-pickup] $project: #$issue — split into ${numlist}, but the close failed; asking the owner"
    return 0
  fi
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — split into ${numlist}, but could not release it"
    exit 1
  fi
  lachesis_pickup_enabled && ! lachesis_note "$project" "$issue" \
      "Split #$issue (${kind}) into ${numlist}; it runs again once they close. Taken without asking (#421)." \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue split (${kind}) into ${numlist}; released, held by its sub-issues"
  exit 0
}

# qualify_bare_refs — $1 with every bare "#N" (BARE_REF_BOUNDARY_RE above
# excludes "owner/repo#N") rewritten to "$repo#N". Without this, a problem/fix
# copied verbatim into a different repository's filed issue has every bare #N
# silently resolve against the target's own issue numbering instead of this
# repo's. Two shapes are left unrewritten as implausible issue references
# (R2): a 5-or-more-digit run (a hex colour's #RRGGBB is 6 digits; every real
# issue number in this project is under 1000) and a 1-to-4-digit run
# immediately followed by a word a real issue reference is never followed by
# directly — "background"/"colour" (a hex colour, "#333 background") or
# "priority" (a ranked item, "#1 priority"). Both protect the digits behind a
# sentinel no "#" survives to, so the rewrite below skips them, then restore
# the original "#N" afterward.
BARE_REF_NONISSUE_FOLLOW_RE='(background|colou?r|priority)\b'
qualify_bare_refs() {
  local sentinel='@@archon-bare-ref@@'
  sed -E "s#(^|${BARE_REF_BOUNDARY_RE})\\#([0-9]{5,})#\\1${sentinel}\\2${sentinel}#g" <<<"$1" \
    | sed -E "s#(^|${BARE_REF_BOUNDARY_RE})\\#([0-9]{1,4})( ${BARE_REF_NONISSUE_FOLLOW_RE})#\\1${sentinel}\\2${sentinel}\\3#g" \
    | sed -E "s#(^|${BARE_REF_BOUNDARY_RE})\\#([0-9]+)#\\1${repo}\\#\\2#g" \
    | sed -E "s#${sentinel}([0-9]+)${sentinel}#\\#\\1#g"
}

# settle_tracked_elsewhere — when the verdict says the fix belongs in another
# repository Lachesis has registered (#370), files it there, or links the open
# issue there that already tracks it, and closes this issue as tracked there,
# asking nothing; exits 0. Returns, for the owner's question below, when any
# check does not hold or a GitHub call fails. Tier 3 does not stop it: filing
# elsewhere takes no dangerous action, and the target's own settle applies its
# tiers to the fix — the filed issue carries archon:queued (R1), the same
# label every other call site sets so issue-pickup-cron.sh's queue scan
# reaches it. The filed issue carries archon-tracked-from, so a close that
# fails falls through to the park/ask tail (R4) naming the target, and the
# next settle links that issue instead of filing it again.
settle_tracked_elsewhere() {
  local target security state list num="" how n url problem fix repo_lc
  local title="$title"
  local src_source="" restated=0 bridge_label=""
  local -a named_nums open_nums=() labels=()
  repo_lc="${repo,,}"
  target=$(fix_elsewhere_target) || return 0
  [ "$owner_blocked" = 1 ] && return 0
  { grep -qiwE "$SEVERITY_SECRET_RE" <<<"$verdict_block" \
      || severity_owner_secret_sentence "$verdict_block"; } && return 0
  comments_carry '<!-- archon-settle-tracked-elsewhere: ' && return 0
  lookup_ref_kinds
  [ "$all_refs_known" = 1 ] || return 0
  for n in "${refs[@]}"; do
    case "${kind[$n]:-}" in open-issue|pr) return 0 ;; esac
  done
  if ! lachesis_registered "$target"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — the fix belongs in $target, which is not registered with Lachesis (or Lachesis could not say); asking the owner"
    return 0
  fi
  security=$(gh api "repos/$repo/issues/$issue" \
    --jq 'any(.labels[]?; .name | ascii_downcase == "security")' 2>/dev/null)
  if [ "$security" != true ] && [ "$security" != false ]; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not read its labels; not filed in $target"
    return 0
  fi

  mapfile -t named_nums < <(grep -oiE "${target//./\\.}#[0-9]+" <<<"$verdict_block" \
    | grep -oE '[0-9]+$' | awk '!seen[$0]++')
  for n in "${named_nums[@]}"; do
    if ! state=$(gh api "repos/$target/issues/$n" --jq 'if .pull_request then "pr" else .state end' 2>/dev/null); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not look up $target#$n; not filed there"
      return 0
    fi
    [ "$state" = open ] && open_nums+=("$n")
  done
  [ "${#open_nums[@]}" -gt 1 ] && return 0
  if [ "${#open_nums[@]}" -eq 1 ]; then
    num=${open_nums[0]} how="the verdict names $target#$num, which is open"
  else
    # A target issue this settle path filed earlier carries the marker; one a
    # human or another process filed to track the same fix carries no marker
    # but names this issue as a fully-qualified ref ($repo#$issue, the same
    # boundary bare refs use, so "alexsiri7/testproj#4770" is not read as
    # naming #477) — #370's own example (alexsiri7/interstellarai.net#369,
    # "From the Cosmic Match security audit (alexsiri7/cosmic-match#477,
    # SEC-09…)") has neither a named_nums ref nor a marker (R2). An issue
    # carrying a marker for a *different* original issue is excluded from the
    # ref fallback even if its quoted problem/fix text also happens to
    # mention this issue's ref in passing: that issue already tracks
    # something else.
    if ! list=$(gh issue list --repo "$target" --state open --limit 500 --json number,body 2>/dev/null) \
        || ! num=$(jq -r --arg marker "<!-- archon-tracked-from: ${repo,,}#$issue -->" \
                     --arg refRe "(^|${BARE_REF_BOUNDARY_RE})${repo_lc//./\\.}#${issue}(\$|${BARE_REF_BOUNDARY_RE})" \
                     '[.[] | select(((.body // "") | ascii_downcase) as $b
                       | ($b | contains($marker))
                         or (($b | test($refRe)) and (($b | contains("<!-- archon-tracked-from:")) | not))
                       ) | .number] | min // empty' \
                     <<<"$list" 2>/dev/null); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not list $target's open issues to check for one already tracking it; not filed there"
      return 0
    fi
    [ -n "$num" ] && how="$target#$num, which is open, links back to $repo#$issue"
  fi

  if [ -z "$num" ]; then
    # SEC-05: $body/$title are a bridge's raw, attacker-written text when
    # the source is Sentry, feedback, Annie, etc., or an issue screening has
    # already restated as untrusted — either way, never copy that verbatim
    # into a new, trusted, archon:queued issue in $target: that launders it
    # past the target's own screening. File the sanitized restatement
    # instead, and carry the bridge label so the target screens it again.
    # shellcheck source=lib/trust.sh
    source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
    # shellcheck source=lib/screen.sh
    source "$(dirname "${BASH_SOURCE[0]}")/screen.sh"
    declare -F _screen_render_block >/dev/null || return 0
    trust_bridge_sourced_or_restated "$view"

    labels=(--label archon:queued)
    if [ "$security" = true ]; then
      gh label create security --repo "$target" --color B60205 --description "Security finding" >/dev/null 2>&1 || true
      labels+=(--label security)
    fi
    if [ -n "$src_source" ] || [ "$restated" = 1 ]; then
      if ! state=$(jq -ce 'select(.v == 1 and (.summary | length > 0))' \
                     "$(_screen_state_file "$project" "$issue")" 2>/dev/null); then
        echo "$(date -Is) [issue-pickup] $project: #$issue — bridge-sourced (or restated) with no restatement on record; not filed in $target, asking the owner"
        return 0
      fi
      problem=$(_screen_render_block "$state")
      title="Fix for $repo#$issue (from ${src_source:-the restatement})"
      case "$src_source" in
        sentry*) bridge_label=sentry ;;
        feedback) bridge_label=feedback ;;
        musenmingle-health) bridge_label=scraper-broken ;;
        annie-annotation) problem="<!-- annie-annotation: restated -->
${problem}" ;;
      esac
      if [ -n "$bridge_label" ]; then
        gh label create "$bridge_label" --repo "$target" --color ededed --description "Carried over from $repo (SEC-05)" >/dev/null 2>&1 || true
        labels+=(--label "$bridge_label")
      fi
    else
      problem=$(jq -rn --arg b "$body" '$b | gsub("<!--[\\s\\S]*?-->"; "")')
    fi
    fix=$verdict_block
    title=$(qualify_bare_refs "$title")
    problem=$(qualify_bare_refs "$problem")
    fix=$(qualify_bare_refs "$fix")
    [ "${#problem}" -gt 30000 ] && problem="${problem:0:30000}…"
    [ "${#fix}" -gt 8000 ] && fix="${fix:0:8000}…"
    if ! url=$(gh issue create --repo "$target" --title "$title" "${labels[@]}" --body "Filed by the factory from $repo#$issue (alexsiri7/interstellarai.net#370): the run there found that the fix belongs in this repository.

## Problem (from $repo#$issue)

**${title}**

${problem}

## The fix, as the run there found it

${fix}

<!-- archon-tracked-from: $repo#$issue -->
<!-- lachesis:automated -->" 2>/dev/null); then
      echo "$(date -Is) [issue-pickup] $project: #$issue — could not file the fix in $target; asking the owner"
      return 0
    fi
    num=${url##*/}
    if ! [[ "$num" =~ ^[0-9]+$ ]]; then
      echo "$(date -Is) [issue-pickup] $project: #$issue — filing in $target printed no issue number; asking the owner"
      return 0
    fi
    how="filed there as $target#$num"
  fi

  close_detail="Reason: the fix belongs in $target, which Lachesis has registered; $how. Decided without asking (#370)."
  act_marker="<!-- archon-settle-tracked-elsewhere: $target#$num -->"
  lachesis_pickup_enabled \
    && act_note="Closed #$issue as tracked in $target#$num, where its fix belongs. Taken without asking (#370)."
  close_as_done "tracked in $target#$num" --reason "not planned"
  # close_as_done exits 0 on success, so reaching here means it failed: the
  # fix is already filed in $target, so don't exit 1 (unstick_stale would read
  # that as "nothing happened" and release or re-queue with a false "no run
  # was found" comment, R4) — fall through to the same park/ask tail every
  # other close_as_done failure in this file already uses, naming
  # $target#$num so the question doesn't ask as if nothing had been filed.
  act_marker="" act_note="" close_detail=""
  tracked_elsewhere_close_failed="$target#$num"
  echo "$(date -Is) [issue-pickup] $project: #$issue — tracked in $target#$num, but the close failed; asking the owner to close it"
}

# settle_accept_risk — answers a MEDIUM or LOW security finding stopped only
# on a requirement's trade-off (accept_risk_stop, #377), or a LOW one whose
# main fix merged and whose rest is bounded (residual_risk_stop, #427), with
# "accept and document", releases the issue to run again with that as
# direction and exits 0. Its log line's "— accepted as a documented risk" is
# what morning-pass.sh snap_accepted_risks lists for the owner to reverse.
# Returns when the verdict is not such a stop or it was answered before, so a
# run that comes back stopped again asks the owner. The release comes first,
# as in settle_land_here.
settle_accept_risk() {
  [ "$accept_risk" = 1 ] || return 0
  comments_carry '<!-- archon-settle-accept-risk -->' && return 0
  local decision note reason
  if [ -n "$accept_fix" ]; then
    decision="This LOW security finding's main fix merged in ${accept_fix}, what remains exposes no data, and an existing limit bounds it, so the owner is not asked (#427). The next run records it as an accepted, documented risk in the project's security notes (what can still happen, what bounds it, and the merged fix), then closes this issue. A MEDIUM or higher finding, or one whose rest exposes data, still goes to the owner; say so here to reverse this."
    note="Accepted LOW security finding #$issue as a documented risk: its main fix ${accept_fix} merged and an existing limit bounds the rest; released to run again to record the risk and close it. Taken without asking (#427); reverse it in the issue."
    reason="main fix ${accept_fix} merged"
  else
    decision="This ${accept_severity^^} security finding waits only on a trade-off ${accept_cites} already made, so the owner is not asked (#377). The next run records it as an accepted, documented risk in the project's security notes (what can happen, what bounds the worst case, and the requirement that chose it), then closes this issue. A CRITICAL or HIGH finding, or one whose fix would change a requirement, still goes to the owner; say so here to reverse this."
    note="Accepted ${accept_severity^^} security finding #$issue as a documented risk: ${accept_cites} already made its trade-off; released to run again to record the risk and close it. Taken without asking (#377); reverse it in the issue."
    reason=$accept_cites
  fi
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not release to run again"
    exit 1
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

**Decision (factory, $(date +%F)): accept and document.** ${decision}
Released to run again with this as direction. ${requeue_note} Run log: \`${run_log}\`

<!-- archon-settle-accept-risk -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — released, but could not comment the accept-and-document decision"
  lachesis_pickup_enabled && ! lachesis_note "$project" "$issue" \
      "${note} The run's verdict: ${verdict:0:300}" \
    && echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue — accepted as a documented risk (${reason}); released to run again"
  exit 0
}

if [ "$health_filed" = 0 ] && [ "$tier" != 3 ]; then
  settle_split
  settle_land_here
  settle_plan_split
  settle_route_split
  settle_accept_risk
fi
[ "$health_filed" = 0 ] && settle_tracked_elsewhere

stale_note=""
# An owner-only blocker is not released with pickup on (#320): it is asked with
# no default below.
[ "$health_filed" = 0 ] && [ "$defers" = 1 ] && [ "${#refs[@]}" -gt 0 ] \
  && ! { [ "$owner_blocked" = 1 ] && lachesis_pickup_enabled; } && release_if_stale

# ── Severity tiers (#237), with Lachesis pickup on ──────────────────────────
# Reached only once the confirmed closes above and release_if_stale have
# passed, and never under --recheck. The verdict's suggested action is taken
# at once on tier 1, offered as the question's default on tier 2 and dropped on
# tier 3 and for a blocked verdict whose blocker only the owner can clear
# (#320). Each action is taken or offered once per issue: its marker on any
# comment (the act's own, or the question Lachesis posts with the default)
# turns a later run's suggestion into a plain question, so "run it again" runs
# at most once and an ignored default is not offered again.
SETTLE_DEFAULT_WAIT_DAYS=2

# suggested_action — what the verdict asks for: close-completed,
# close-not-planned or depend-<M> when GitHub confirms it, otherwise proceed.
# A verdict whose refs GitHub cannot confirm (an open PR that may still land,
# an open sub-issue, several blockers or none named) is run once more with the
# verdict as direction (#268): only a run can carry out a recommendation that
# lives in its prose. Every action but proceed must match
# SETTLE_DEFAULT_ACTION_RE (lib/severity.sh), or pickup launches a run when
# its default is taken instead of carrying it out. A close is never suggested
# where the precedent close above is vetoed (#305): a taken default would close
# the issue on that precedent anyway.
suggested_action() {
  local ref
  case "$verdict" in
    "No delivery needed: "*)
      if ! { [[ "$sub_open" =~ ^[0-9]+$ ]] && [ "$sub_open" -eq 0 ] && [ "$all_refs_known" = 1 ]; }; then
        echo proceed; return
      fi
      for ref in "${refs[@]}"; do
        [ "${kind[$ref]:-}" = pr ] && { echo proceed; return; }
      done
      if no_precedent_close; then echo proceed; else echo close-completed; fi ;;
    "No work owed in this repository: "*)
      if no_precedent_close; then echo proceed; else echo close-not-planned; fi ;;
    "$VERDICT_BLOCKED"*)
      if [ "${#refs[@]}" -eq 1 ] && [ "$all_refs_known" = 1 ] \
          && [ "$(gh api "repos/$repo/issues/${refs[0]}" \
                --jq 'if .pull_request then "pr" else .state end' 2>/dev/null)" = open ]; then
        echo "depend-${refs[0]}"
      else
        echo proceed
      fi ;;
    *) echo proceed ;;
  esac
}

# no_precedent_close — true when the verdict cites a ref and says the error
# still recurs, or rests on a precedent whose refs GitHub does not confirm:
# one closed as a duplicate (its original may be this issue), one GitHub
# still shows open (an issue or a PR that may yet land, the same exclusion
# the automatic precedent close above applies via fc_refs_settled, #305 R4),
# or one whose lookup failed. A verdict that cites no ref at all (a bare
# "No work owed" with no #N, a cross-repo "owner/repo#N" does not count, see
# refs above) still gets its default: the recurring text names nothing this
# run could wait on or run again differently (#305 R1).
no_precedent_close() {
  local ref
  [ "${#refs[@]}" -gt 0 ] && fc_still_recurring "$verdict_block" && return 0
  [ "${fc_cue_precedent:-0}" = 1 ] || return 1
  lookup_ref_kinds
  [ "$all_refs_known" = 1 ] || return 0
  for ref in "${refs[@]}"; do
    case "${kind[$ref]:-}" in closed-duplicate|open-issue|pr) return 0 ;; esac
  done
  return 1
}

# settle_marked <action> — true when <action> was already taken or offered on
# the issue, or when its comments cannot be read.
settle_marked() {
  comments_carry "<!-- archon-settle-(act|default): $1 -->"
}

# default_text <action> — the action as a question's answer.
default_text() {
  case "$1" in
    close-completed) echo "Close #$issue as completed: the run found nothing left to deliver." ;;
    close-not-planned) echo "Close #$issue as not planned: the run found no work owed in this repository." ;;
    depend-*) echo "Record #${1#depend-} as blocking #$issue; the factory runs #$issue again once #${1#depend-} closes." ;;
    proceed) echo "Run #$issue once more, with this verdict as direction." ;;
  esac
}

# settle_act <action> — takes a tier-1 action and exits 0; returns 1 when it
# could not be taken, so the caller asks instead. The marker comment is posted
# before the issue is released: released without it, the next run's settle
# would not see the action as taken and could take it again. When the release
# then fails, settle_resume_act finishes it on the next settle of this run.
settle_act() {
  local action="$1" marker="<!-- archon-settle-act: $1 -->" what
  case "$action" in
    close-*)
      act_marker="$marker" act_note="$(tier1_note "$action")"
      local reason=completed
      [ "$action" = close-not-planned ] && reason="not planned"
      close_as_done "the verdict is a tier-1 outcome, acted on without asking (#237)" --reason "$reason"
      act_marker="" act_note=""
      return 1 ;;
    depend-*)
      lachesis_depend "$project" "$issue" "${action#depend-}" || return 1
      what="Recorded #${action#depend-} as blocking this issue (a tier-1 outcome, #237); the factory runs it again once #${action#depend-} closes." ;;
    proceed)
      what="Released to run again (a tier-1 outcome, #237): the next run takes this verdict as direction. Lachesis next_issue decides when it runs; if that run also stops without a PR, the factory asks." ;;
  esac
  if ! gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

${what} Run log: \`${run_log}\`

${marker}
<!-- lachesis:automated -->" >/dev/null 2>&1; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not post the tier-1 $action comment; asking instead"
    return 1
  fi
  settle_release "$action"
}

# tier1_note <action> — the Lachesis note that logs a tier-1 action.
tier1_note() {
  echo "$(default_text "$1") Taken without asking (tier 1, #237). The run's verdict: ${verdict:0:300}"
}

# settle_release <action> — releases a tier-1 depend or proceed whose comment
# has landed, records its note, and exits.
settle_release() {
  local action="$1"
  if ! gh issue edit "$issue" --repo "$repo" --remove-label "archon:in-progress" >/dev/null 2>&1; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — took tier-1 action $action, but could not release archon:in-progress"
    exit 1
  fi
  lachesis_note "$project" "$issue" "$(tier1_note "$action")" \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue settled by tier-1 action $action"
  exit 0
}

# settle_resume_act — exits through settle_release when this run's tier-1
# act comment is already on the issue: the act was taken and only its release
# failed, so the marker must not turn it into a question. A close is no
# resume: a close that landed leaves no open issue to settle. Exits 1 when the comments cannot be read:
# asking then could ask about an act already taken. Leaves the trusted
# comments (trusted_comments) in issue_comments for the #357 gate below.
settle_resume_act() {
  local action
  if ! issue_comments=$(trusted_comments); then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not read its comments to check for a tier-1 action already taken"
    exit 1
  fi
  action=$(this_runs_comments "$issue_comments" \
    | grep -oE '<!-- archon-settle-act: [^ ]+ -->' | grep -v ': close-' | tail -1)
  [ -n "$action" ] || return 0
  action=${action#<!-- archon-settle-act: } action=${action% -->}
  echo "$(date -Is) [issue-pickup] $project: #$issue — tier-1 action $action already taken by this run; releasing"
  settle_release "$action"
}

action=wait tier_log=""
ask_defaults=()
if lachesis_pickup_enabled; then
  settle_resume_act
  [ "$tier" = 3 ] || [ "$owner_blocked" = 1 ] || action=$(suggested_action)
  [ "$action" != wait ] && settle_marked "$action" && action="wait"
  [ "$action" != wait ] && [ "$tier" = 1 ] && ! settle_act "$action" && action="wait"
  tier_log=", tier $tier, default none"
  [ "$owner_blocked" = 1 ] && tier_log+=" (owner-only blocker)"
  if [ "$action" != wait ]; then
    tier_log=", tier $tier, default $action"
    # Any answer releases the issue to run again: pickup carries out only a
    # taken default (settle_defaulted), so the options offer nothing else.
    # Closing stays the question's own first choice, done on GitHub.
    ask_defaults=(
      "$(default_text "$action") <!-- archon-settle-default: $action -->"
      "$SETTLE_DEFAULT_WAIT_DAYS"
      "$(default_text proceed)"
      "Answer with what the next run should do differently.")
  fi
fi

# run_report — prints the path of the run's report, and is false when there
# is none or it cannot be read.
run_report() {
  [ -n "$verdict_report" ] && [ -r "$verdict_report" ] && echo "$verdict_report"
}

# report_handoff <report> — prints the owner-question section of the run's
# report ("## Handoff" in a triage report, "## Open questions" in a plan).
# Runs write the full owner question there, not in the one-line verdict (#426:
# the kith#96 and musenmingle#505/#506 runs did). Only that section is read:
# elsewhere a report quotes the issue's own **Impact:**, which is not the
# run's framing.
report_handoff() {
  awk 'tolower($0) ~ /^##?[ \t]+(handoff|open questions)[ \t]*$/ {p=1; next}
       /^##?[ \t]/ {p=0} p' "$1"
}

# not_owner_choice — true when the stop is not a design choice for the owner,
# so there is no question to frame (#426): a step only the owner or an
# operator can take, including a read-only console check (#320), an
# owner-held secret (#305), or a fix or dependency in another repository
# (#370).
not_owner_choice() {
  [ "$owner_blocked" = 1 ] || [ "$owner_secret" = 1 ] || [ -n "$tracked_elsewhere_close_failed" ] \
    || fix_elsewhere_target >/dev/null || elsewhere_dependency
}

# settle_risk_reframe — withholds the question on a security finding whose
# verdict lacks the plain risk parts (#357): releases the issue to run again
# with the parts it must carry as direction, and exits 0. The release comes
# first, so one that fails posts nothing and a re-settle retries.
settle_risk_reframe() {
  if ! lachesis_release_issue "$repo" "$issue"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not release to run again"
    exit 1
  fi
  gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

**Question withheld (factory, $(date +%F)):** #$issue is a security finding, and the run's question for the owner does not open with the plain risk assessment the owner requires (#357). Missing: ${risk_missing}. The next run's question for the owner — its blocked reason, or each open question, or the Handoff / Open questions section of its report — must carry these parts, in plain words, before any design detail:
- \`Impact:\` what an attacker can actually do, and what they cannot; say whether any data is exposed.
- \`Likelihood:\` how likely that is for this app — its users, its exposure, the effort an attacker needs — not just the audit's severity.
- \`Options:\` each option in owner terms (effort, what breaks, what remains), with one marked \`(recommended)\`.
- \`Detail:\` the design detail (invariants, alternatives), for reference.
If the stop is not a choice for the owner, say that instead of framing a question: \`the fix belongs in owner/repo\` when the fix lives in another repository, or an operator-only step when it waits only on a step an operator takes (a console or dashboard check). The factory does not ask for this framing then.
A question without them is not asked. Released to run again. ${requeue_note} Run log: \`${run_log}\`

<!-- archon-settle-risk-reframe -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — released, but could not comment the risk-reframe direction"
  lachesis_note "$project" "$issue" \
      "Withheld the owner question on security finding #$issue: it lacked ${risk_missing}; released to run again with the plain-risk direction (#357). The run's verdict: ${verdict:0:300}" \
    || echo "$(date -Is) [issue-pickup] $project: #$issue — could not record the note in Lachesis"
  echo "$(date -Is) [issue-pickup] $project: #$issue — security finding whose question lacks ${risk_missing}: not asked; released to run again with the plain-risk direction (#357)"
  exit 0
}

owner_secret=0
[[ "$verdict" == "$VERDICT_BLOCKED"* ]] \
  && { grep -qiwE "$SEVERITY_SECRET_RE" <<<"$verdict_block" \
       || severity_owner_secret_sentence "$verdict_block"; } && owner_secret=1

# A question on a security finding (lib/severity.sh security_finding) is asked
# only when the verdict, or else the owner-question section of the run's
# report (report_handoff), carries Impact (saying whether data is exposed),
# Likelihood and Options with one recommended, and it opens with them, the
# run's verdict below as detail (#357). Each source is judged whole, so parts
# from one are never stitched onto another's. A stop that is no choice for the
# owner (not_owner_choice) has nothing to frame and gets its ordinary question
# (#426). Any other one lacking them is not asked: the issue runs again once
# with that direction, and if the next run still lacks them the owner is
# asked with the run's verdict and whatever labelled parts its report has;
# when the report is non-empty but none of its parts carry a label (options
# written as plain prose, say), the report's own text stands in for them
# instead of being dropped, still with no default. With pickup off settle
# asks nothing, so nothing here applies. An
# issue that could not be read carries no labels or title (view_ok=0 above),
# so security_finding is false for it and it falls through to the ordinary
# fallback below — the pre-existing "any gh failure parks" promise still
# holds for it. The parts are read past the verdict's fixed prefix
# (verdict_reason): "blocked on Impact:" would otherwise hide the Impact part
# (vlc-subtitle-sync#17, #458).
risk_gate="" risk_missing="" risk_text=$(verdict_reason "$verdict_block") risk_report="" risk_report_path=""
if lachesis_pickup_enabled && [ "$health_filed" = 0 ] \
    && security_finding "$issue_labels" "$title"; then
  risk_missing=$(risk_framing_missing "$risk_text")
  if [ -n "$risk_missing" ] && risk_report_path=$(run_report) \
      && risk_report=$(report_handoff "$risk_report_path") && [ -n "$risk_report" ] \
      && [ -z "$(risk_framing_missing "$risk_report")" ]; then
    risk_text="$risk_report" risk_missing=""
  fi
  if [ -z "$risk_missing" ]; then
    risk_gate=ok
  elif not_owner_choice; then
    :
  elif ! grep -qF '<!-- archon-settle-risk-reframe -->' <<<"$issue_comments"; then
    settle_risk_reframe
  else
    risk_gate=withheld
  fi
fi

# With Lachesis pickup on (lib/lachesis.sh) archon:skipped gates nothing:
# next_issue would offer the issue again and pay for the same triage. The park
# is a question for the author, which labels it needs-author; archon:skipped
# stays as the record settle_parked re-checks. Asked before the park comment,
# so that comment stays the last one settle_parked reads. A question that could
# not be recorded leaves archon:in-progress in place, so unstick_stale settles
# it again on a later tick.
rerun_note="Remove the label and add archon:queued to run it again."
question="archon-ship finished on #$issue without a PR, and GitHub does not confirm that nothing is needed. Close the issue, or answer this question to let the factory run it again."
[ -n "$closed_refs" ] \
  && question="archon-ship finished on #$issue without a PR. Its verdict names closed issue ${closed_refs}: if #$issue duplicates it, close #$issue as a duplicate; otherwise answer this question to let the factory run it again."
# A blocker on an owner-held secret (#305) names the variables the verdict
# gives in the sentences that name the secret, when it gives any; otherwise
# (R2) a variable the verdict names next to where the secret lives (a Worker,
# Doppler or Actions secret, in either order), since the owner action and the
# variable routinely land in different sentences and the first pass then sees
# none; otherwise (R2 again) a variable beside a bare credential cue word, for
# a phrasing the keyword floor and the location fallback both miss.
if [ "$owner_secret" = 1 ]; then
  secret_names=$(sed -E 's/([.;!?])( |$)/\1\n/g' <<<"$verdict_block" \
    | grep -iwE "$SEVERITY_SECRET_RE" | grep -owE "$SEVERITY_SECRET_IDENT_RE" \
    | awk '!seen[$0]++' | head -3 | paste -sd, - | sed 's/,/, /g')
  if [ -z "$secret_names" ]; then
    secret_word='[^ .;:!?]+' secret_gap="( $secret_word){0,2}"
    secret_names=$({ grep -oiE "$SEVERITY_SECRET_LOCATION_RE,?${secret_gap} $secret_word" <<<"$verdict_block"
                      grep -oiE "$secret_word,?${secret_gap} $SEVERITY_SECRET_LOCATION_RE" <<<"$verdict_block"; } \
      | grep -owE "$SEVERITY_SECRET_IDENT_RE" | awk '!seen[$0]++' | head -3 | paste -sd, - | sed 's/,/, /g')
  fi
  if [ -z "$secret_names" ]; then
    secret_names=$(sed -E 's/([.;!?])( |$)/\1\n/g' <<<"$verdict_block" \
      | grep -iE "$SEVERITY_SECRET_CUE_WORD_RE" | grep -owE "$SEVERITY_SECRET_IDENT_RE" \
      | awk '!seen[$0]++' | head -3 | paste -sd, - | sed 's/,/, /g')
  fi
  question="archon-ship finished on #$issue without a PR: its verdict says it waits on a secret or credential only the owner can set${secret_names:+ (${secret_names})}. Set or rotate it, then answer this question to let the factory run it again, or close the issue."
fi
ask_context="The run's verdict: ${verdict:0:600}"
case "$risk_gate" in
  ok)
    question="#$issue is a security finding. In plain words, from the run:

$(risk_framing_parts "$risk_text")

${question}" ;;
  withheld)
    ask_defaults=()
    tier_log=", tier $tier, default none (security question withheld)"
    question="archon-ship finished on #$issue, a security finding, without a PR, and for the second time its question for the owner lacks ${risk_missing//,/, } in plain words (#357), so the factory offers no default. The run's own verdict and options follow; answer with a decision to let the factory run it again with it, or close the issue.

The run's verdict: ${verdict_block:0:600}"
    risk_report_parts=$(risk_framing_parts "$risk_report" | grep -vE '^(Impact|Likelihood|Options): *$')
    [ -z "$risk_report_parts" ] && [ -n "$risk_report" ] && risk_report_parts="${risk_report:0:600}"
    [ -n "$risk_report_parts" ] && question+="

From its report:
$risk_report_parts"
    ask_context="Missing from the run's question: ${risk_missing} (#357). The run's report and log: ${risk_report_path:+$risk_report_path }${run_log}" ;;
esac

# settle_tracked_elsewhere already filed the fix in $tracked_elsewhere_close_failed
# before its close of #$issue failed (R4): settle_tracked_elsewhere returns
# before filing on every other park/ask reason above (a secret blocker, an
# unregistered target, ...), so this never competes with their question text.
[ -n "$tracked_elsewhere_close_failed" ] \
  && question="archon-ship finished on #$issue without a PR: its fix belongs in $tracked_elsewhere_close_failed, which Lachesis has registered; the fix is already filed there, but closing #$issue as tracked there failed. Close #$issue as tracked in $tracked_elsewhere_close_failed, or answer this question to let the factory try the close again."
owner_conditions="" condition_markers=""
if [ "$health_filed" = 0 ] && [[ "$verdict" == "$VERDICT_BLOCKED"* ]]; then
  owner_conditions=$(oc_pending "$repo" "$verdict_block")
  if [ -n "$owner_conditions" ]; then
    question+=" $(oc_question_note "$owner_conditions")"
    condition_markers="$(oc_markers "$owner_conditions")"$'\n'
  fi
fi
if lachesis_pickup_enabled; then
  if ! lachesis_ask "$project" "$issue" "$question" \
      "$ask_context" "${ask_defaults[@]}"; then
    echo "$(date -Is) [issue-pickup] $project: #$issue — could not record a question in Lachesis; left archon:in-progress, settled again later"
    exit 0
  fi
  rerun_note="Waiting on the author's answer to the question above (Lachesis)."
fi

if ! gh issue edit "$issue" --repo "$repo" \
    --remove-label "archon:in-progress" --add-label "archon:skipped" >/dev/null 2>&1; then
  echo "$(date -Is) [issue-pickup] $project: #$issue — could not park as archon:skipped"
  exit 1
fi
park_note=""
[ "$health_filed" = 1 ] \
  && park_note=" Not auto-closed: the issue was filed by pipeline-health-cron.sh (CI/deploy state), or its body could not be read, so a human decides."
[ -n "$closed_refs" ] \
  && park_note=" Not auto-closed: the verdict names closed issue ${closed_refs}, and a duplicate of a closed issue is a maintainer's call. Close this as its duplicate if it is one."
gh issue comment "$issue" --repo "$repo" --body "archon-ship finished without a PR: ${verdict}

Parked as archon:skipped. ${rerun_note}${park_note}${stale_note} Run log: \`${run_log}\`

${condition_markers}<!-- lachesis:automated -->" >/dev/null 2>&1 \
  || echo "$(date -Is) [issue-pickup] $project: #$issue — parked, but could not post the park comment${condition_markers:+, so its owner-step conditions are not recorded}"
echo "$(date -Is) [issue-pickup] $project: #$issue settled as archon:skipped (${verdict:0:120})${tier_log}"
