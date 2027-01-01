#!/usr/bin/env bash
# issue-pickup-cron.sh — run every 15 minutes from cron.
# Autonomous pipeline: auto-labels new issues, then picks up one per repo (a
# repo holds up to SHIP_SLOTS runs, ship_slot_busy)
# per tick and fires archon-ship on the oldest queued one — or, with the
# owner's LACHESIS_PICKUP switch on, on the issue Lachesis next_issue offers
# (lachesis_pick; ops/cron/README.md "Lachesis pickup").
#
# Crontab:
#   */15 * * * * <repo>/ops/cron/issue-pickup-cron.sh >> ~/.local/state/archon-cron/logs/issue-pickup.log 2>&1

set -uo pipefail

# Cron has a minimal PATH; prepend where archon / gh / bun live.
export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
load_archon_projects DEFAULT_PROJECTS
# shellcheck source=lib/throttle.sh
source "$SCRIPT_DIR/lib/throttle.sh"
should_tick "issue-pickup" || exit 0
runas_may_launch "issue-pickup" || exit 0
# shellcheck source=lib/archon-active-runs.sh
source "$SCRIPT_DIR/lib/archon-active-runs.sh"
archon_runs_snapshot
# shellcheck source=lib/ship-breaker.sh
source "$SCRIPT_DIR/lib/ship-breaker.sh"
# shellcheck source=lib/ship-verdict.sh
source "$SCRIPT_DIR/lib/ship-verdict.sh"
# shellcheck source=lib/ship-workflow.sh
source "$SCRIPT_DIR/lib/ship-workflow.sh"
# shellcheck source=lib/quota-pause.sh
source "$SCRIPT_DIR/lib/quota-pause.sh"
# shellcheck source=lib/issue-pickup-log.sh
source "$SCRIPT_DIR/lib/issue-pickup-log.sh"
# Checked once per tick: while the Claude account is rate limited no phase
# below launches archon (label hygiene still runs). See lib/quota-pause.sh.
QUOTA_HELD=0
quota_may_launch "issue-pickup" || QUOTA_HELD=1
# Likewise while the factory's GitHub identity cannot open PRs (flagged
# account, GraphQL limit exhausted): a run would spend Claude tokens on work
# that can never ship. See lib/gh-factory.sh.
# shellcheck source=lib/gh-factory.sh
source "$SCRIPT_DIR/lib/gh-factory.sh"
GH_FACTORY_HELD=0
gh_factory_may_launch "issue-pickup" || GH_FACTORY_HELD=1

# A repo runs up to SHIP_SLOTS archon-ship at once, those in SHIP_ONE_SLOT_REPOS
# one: their issues still build on each other's code. A run beyond a repo's
# first also needs the host to hold fewer than SHIP_EXTRA_MAX_TOTAL runs and a
# Claude account with room (ship_extra_ok).
SHIP_SLOTS="${SHIP_SLOTS:-2}"
SHIP_EXTRA_MAX_TOTAL="${SHIP_EXTRA_MAX_TOTAL:-6}"
SHIP_ONE_SLOT_REPOS="${SHIP_ONE_SLOT_REPOS-leave-now}"

# Age (seconds) after which an issue labeled archon:in-progress with no
# corresponding live archon process and no open PR is considered stuck and
# re-queued. Archon workflows usually finish in under an hour; 2h gives
# plenty of margin for slow CI and rate-limit backoff.
STUCK_AGE_SECONDS=7200
# After a blocked verdict an issue is not relaunched for an hour, unless someone
# comments after it (blocked_verdict_recent, #306).
LAUNCH_BLOCKED_COOLDOWN_SECONDS=3600
# The factory's triage drops archon:triage-in-progress and adds archon:skipped
# within seconds; within this window the pair reads as its skip
# (claim_triage_skip, #451).
TRIAGE_SKIP_WINDOW_SECONDS=60
# The longest --input value ops/host/archon-user/archon-as-archon passes on.
SHIP_INPUT_MAX=8000
BASE_DIR="/mnt/ext-fast"
LOG_PREFIX="[issue-pickup]"

# Labels that make an issue a candidate for autonomous processing.
INGEST_LABELS=("enhancement" "bug")

# Labels archon already manages — presence of any of these means "don't re-queue".
ARCHON_LABELS=("archon:queued" "archon:in-progress" "archon:triage-in-progress" "archon:done" "archon:failed" "archon:skipped" "archon:blocked")

# shellcheck source=lib/human-labels.sh
source "$SCRIPT_DIR/lib/human-labels.sh"
# Every issue list below is passed through trust_filter_issues: an issue whose
# author is not trusted is never triaged, labelled, queued, re-queued, deduped
# or handed to archon, and the owner gets one ntfy about it. Before any archon
# run the thread's comments must be trusted too (trust_comments_ok).
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
# shellcheck source=lib/heartbeat.sh
source "$SCRIPT_DIR/lib/heartbeat.sh"
# Bridge-filed issues are screened (heuristics + classifier) before any of the
# phases below may act on them: closed, or restated so archon works from the
# restatement instead of the bridge's text (fire_ship); see lib/screen.sh.
# shellcheck source=lib/screen.sh
source "$SCRIPT_DIR/lib/screen.sh"
# Lachesis pickup (owner's switch, off by default): the issue to work comes from
# Lachesis next_issue, not the archon:queued label scan, and labels record run
# state and gate only the claim. See lib/lachesis.sh and lachesis_pick below.
# shellcheck source=lib/lachesis.sh
source "$SCRIPT_DIR/lib/lachesis.sh"
# shellcheck source=lib/severity.sh
source "$SCRIPT_DIR/lib/severity.sh"
# shellcheck source=lib/owner-conditions.sh
source "$SCRIPT_DIR/lib/owner-conditions.sh"
# shellcheck source=lib/trials.sh
source "$SCRIPT_DIR/lib/trials.sh"
# shellcheck source=lib/issue-size.sh
source "$SCRIPT_DIR/lib/issue-size.sh"
LACHESIS_PICKUP_ON=0
lachesis_pickup_enabled && LACHESIS_PICKUP_ON=1

PROJECTS=("${DEFAULT_PROJECTS[@]}")
[ $# -gt 0 ] && PROJECTS=("$@")

log() { echo "$(date -Is) $LOG_PREFIX $*"; }

# Per-tick, per-project summary state. Reset at the start of each project
# iteration, populated by the phases, emitted after pick_and_fire.
SUMMARY_IN_PROGRESS=0
SUMMARY_STALE=0
SUMMARY_QUEUED=0
SUMMARY_BLOCKED=0
SUMMARY_PROMOTED=0
SUMMARY_DEDUPED=0
SUMMARY_SETTLED=0
SUMMARY_ACTION="none"
SUMMARY_NOTE=""
# Issue numbers this tick flipped to archon:queued, for pick_and_fire to
# union with its own search — see the comment there. auto_queue owns
# QUEUED_ISSUES, promote_unblocked owns PROMOTED_ISSUES.
QUEUED_ISSUES=()
PROMOTED_ISSUES=()

ensure_labels() {
  local repo="$1"
  for label in archon:queued archon:in-progress archon:triage-in-progress archon:done archon:failed archon:skipped archon:blocked; do
    gh label create "$label" --repo "$(project_repo "$repo")" \
      --color "c2e0c6" --description "Archon pipeline state" 2>/dev/null || true
  done
  # The ship circuit breaker parks with it (lib/ship-breaker.sh); a missing
  # label fails its whole `gh issue edit`.
  gh label create "manual-review" --repo "$(project_repo "$repo")" \
    --color "d93f0b" --description "Needs a human before the factory touches it" 2>/dev/null || true
  gh label create "$TRUST_APPROVED_LABEL" --repo "$(project_repo "$repo")" \
    --color "0e8a16" --description "Owner vetted: the factory may work this bridge-filed issue" 2>/dev/null || true
  gh label create "$SCREEN_AUTO_LABEL" --repo "$(project_repo "$repo")" \
    --color "c2e0c6" --description "Passed automated screening: the factory may work this bridge-filed issue" 2>/dev/null || true
  gh label create "$SCREEN_RESTATED_LABEL" --repo "$(project_repo "$repo")" \
    --color "c2e0c6" --description "The factory works this issue from screening's restatement only" 2>/dev/null || true
  gh label create "$TRUST_HELD_LABEL" --repo "$(project_repo "$repo")" \
    --color "d93f0b" --description "Held by the factory for the owner" 2>/dev/null || true
}

# Returns 0 (blocked) if the issue has at least one open "blocker" — defined
# as either an explicit `blocked_by` dependency OR an open sub-issue (child).
# Returns 1 (clear) otherwise.
#
# The child rule lets PRD/epic issues naturally park themselves while their
# phase children are in flight — no archon:skipped hygiene needed. When the
# last child closes, the PRD unblocks and gets picked up, which triggers a
# finalization archon run over the completed work.
#
# On API error, defaults to "clear" — we'd rather let a candidate run than
# freeze the pipeline on a transient failure; worst case is a phase runs
# slightly out of order.
has_open_blockers() {
  local project="$1" issue_num="$2"
  local blockers children
  blockers=$(gh api "repos/$(project_repo "$project")/issues/$issue_num/dependencies/blocked_by" \
    --jq '[.[] | select(.state == "open")] | length' 2>/dev/null || echo 0)
  if [ "${blockers:-0}" -gt 0 ]; then
    return 0
  fi
  children=$(gh api "repos/$(project_repo "$project")/issues/$issue_num/sub_issues" \
    --jq '[.[] | select(.state == "open")] | length' 2>/dev/null || echo 0)
  [ "${children:-0}" -gt 0 ]
}

# launch_blockers <project> <issue> [body] — the open issues blocking <issue>,
# checked right before a launch (#306): its native blocked_by dependencies and
# its sub-issues, in any repository, and the open issues its body names after
# "depends on / blocked by / waits on" in the same clause (up to a ';' or the
# end of a sentence) or in the list under such a line (blank lines before its
# first item allowed). Other mentions never count ("Part of #121; depends on
# #120" names only #120), a clause that negates the phrase never counts either
# ("no longer depends on #9", "not blocked by #9", "was blocked by #9"), and a
# named ref that is a PR, is closed or does not resolve (404, or 410 for a repo
# with issues disabled) is ignored, so a typo cannot hold an issue forever. A
# body-named ref outside the issue's own repo and alexsiri7's is never looked up or recorded —
# the body is someone else's text, and this is the owner's token.
# Prints `owner/repo<TAB>number<TAB>source` (dependency, sub-issue or body), one
# per blocker. Exit 0 with blockers, 1 with none, 2 when a lookup failed: unlike
# has_open_blockers this one gates a launch, so the caller fails closed.
launch_blockers() {
  local project="$1" issue="$2" body="${3:-}" this="$(project_repo "$1")" found named ref r n src out owner
  local open='.[] | select(.state == "open") | [(.repository_url | sub("^.*/repos/"; "")), .number'
  found=$(gh api "repos/$this/issues/$issue/dependencies/blocked_by?per_page=100" \
    --jq "$open, \"dependency\"] | @tsv" 2>/dev/null) || return 2
  found+=$'\n'$(gh api "repos/$this/issues/$issue/sub_issues?per_page=100" \
    --jq "$open, \"sub-issue\"] | @tsv" 2>/dev/null) || return 2

  # mawk: no IGNORECASE, hence tolower(). A clause that negates the phrase
  # ("no longer depends on #9", "not blocked by #9", "was blocked by #9") is
  # not a live blocker and is skipped — "un-" is already excluded by the
  # phrase's own boundary check ("unblocked" has no non-letter before "blocked").
  named=$(awk '
    /^[[:space:]]*```/ { fence = !fence; next }
    fence { next }
    list && /^[[:space:]]*([-*]|[0-9]+\.)[[:space:]]/ { print; items = 1; next }
    list && !items && /^[[:space:]]*$/ { next }
    { list = 0 }
    {
      n = split($0, clause, /;|\.[[:space:]]/)
      for (i = 1; i <= n; i++) {
        c = tolower(clause[i])
        if (match(c, /(^|[^a-z])(depends? on|blocked (by|on)|waits? (on|for))([^a-z]|$)/)) {
          if (substr(c, 1, RSTART - 1) ~ /(^|[^a-z])(no longer|never|not|was)[[:space:]]*$/) continue
          print substr(clause[i], RSTART + RLENGTH - 1); list = /:[[:space:]]*$/; items = 0
        }
      }
    }' <<<"$body" \
    | grep -oE 'https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/issues/[0-9]+|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+|(^|[^A-Za-z0-9/_.-])#[0-9]+' \
    | while IFS= read -r ref; do
        case "$ref" in
          https://*) r="${ref#https://github.com/}"; r="${r%/issues/*}" ;;
          */*) r="${ref%#*}" ;;
          *) r="$this" ;;
        esac
        n="${ref##*[#/]}"
        is_project_repo "$project" "$r" && r="$this"
        # Only the owner's own repos: a body can name anyone's issue number,
        # but a blocker worth looking up (and, downstream, recording as a
        # native link or asking Lachesis about) must be one the factory's
        # token actually has standing over.
        owner="${r%%/*}"; [ "$r" = "$this" ] || [ "${owner,,}" = "alexsiri7" ] || continue
        [ "$r" = "$this" ] && [ "$n" = "$issue" ] && continue
        printf '%s\t%s\n' "$r" "$n"
      done | awk '!seen[tolower($0)]++' | head -n 10)

  while IFS=$'\t' read -r r n; do
    [ -n "$r" ] || continue
    if ! out=$(gh api "repos/$r/issues/$n" \
        --jq '[(if .pull_request then "pr" else "issue" end), .state] | @tsv' 2>&1); then
      [[ "$out" == *"HTTP 404"* || "$out" == *"HTTP 410"* ]] && continue
      return 2
    fi
    [ "$out" = $'issue\topen' ] && found+=$'\n'"$r"$'\t'"$n"$'\tbody'
  done <<<"$named"

  # GitHub names a transferred repository by its new owner.
  found=$(while IFS=$'\t' read -r r n src; do
      [ -n "$src" ] || continue
      is_project_repo "$project" "$r" && r="$this"
      printf '%s\t%s\t%s\n' "$r" "$n" "$src"
    done <<<"$found" | awk -F'\t' '!seen[tolower($1) "#" $2]++')
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

# blocker_refs <project> — launch_blockers' lines on stdin as one phrase,
# "#50 (sub-issue), owner/other#7 (dependency)".
blocker_refs() {
  awk -F'\t' -v this="$(project_repo "$1")" '
    { printf "%s%s#%s (%s)", (NR > 1 ? ", " : ""), (tolower($1) == tolower(this) ? "" : $1), $2, $3 }'
}

# blocked_verdict_recent <project> <issue> — true when the issue's newest
# comment is the settle comment for a blocked verdict (lib/settle-ship-outcome.sh)
# and is under LAUNCH_BLOCKED_COOLDOWN_SECONDS old: a run on it now would only
# reach the same verdict (#306; #304 was relaunched 27 minutes after one). Any
# later comment is a person speaking, or Lachesis taking a default, and lifts
# the hold. Exit 1 when it is not, 2 when the comments could not be read.
blocked_verdict_recent() {
  local newest at verdict
  newest=$(gh api --paginate "repos/$(project_repo "$1")/issues/$2/comments" \
    --jq '.[-1] // empty | [.created_at, ((.body // "") | startswith("archon-ship finished without a PR: '"$VERDICT_BLOCKED"'"))] | @tsv' \
    2>/dev/null) || return 2
  IFS=$'\t' read -r at verdict <<<"$(tail -n 1 <<<"$newest")"
  [ "$verdict" = true ] || return 1
  [ $(( $(date +%s) - $(date -d "$at" +%s) )) -lt "$LAUNCH_BLOCKED_COOLDOWN_SECONDS" ]
}

# covering_pr <project> <issue> — an open, trusted same-repo PR covering <issue>:
# prints `<pr> open` (exit 0) for an ordinary PR, or `<pr> live` (exit 0) for a
# `spec-change/` PR only while another live run works on that branch or a sibling
# issue it references. Exit 1 when none covers <issue>, 2 when the PRs cannot be
# read, 3 (printing `<pr>`) when a `spec-change/` PR matches, neither live check
# found a run, and the run list is unknown (archon_runs_known).
covering_pr() {
  local project="$1" issue="$2" prs pr head others runs unknown_pr=""
  prs=$(gh pr list --repo "alexsiri7/$project" --state open --limit 200 \
    --json number,title,headRefName,body,author,isCrossRepository,createdAt 2>/dev/null) \
    && jq -e 'type == "array"' <<<"$prs" >/dev/null 2>&1 || return 2
  # Issue numbers on a `Refs #N` line (comma / and / & lists allowed) or after
  # a closing keyword; prose mentions ("Not fixed here: #68") do not match.
  prs=$(trust_filter_prs "$project" full <<<"$prs" | jq -r --argjson n "$issue" '
    def list: "#[0-9]+(?:(?:[ \\t]*,[ \\t]*|[ \\t]+and[ \\t]+|[ \\t]*&[ \\t]*)#[0-9]+)*";
    def refs: (.body // "")
      | [scan("(?im)^[ \\t>*-]*refs?:?[ \\t]+(" + list + ")"),
         scan("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?):?[ \\t]+(" + list + ")")]
      | [.[][0] | scan("[0-9]+") | tonumber] | unique;
    .[] | refs as $r | select($r | index($n))
    | [.number, .headRefName, ($r - [$n] | map("#\(.)") | join(" ")) ] | join("\u001f")' 2>/dev/null) || return 2
  while IFS=$'\x1f' read -r pr head others; do
    [ -n "$pr" ] || continue
    # spec-change/ PRs own their acceptance-test issues, which commit to that
    # PR's branch; holding until the PR closes would deadlock them, so they
    # wait only while another live run works on that branch or a sibling issue.
    if [[ "$head" != spec-change/* ]]; then printf '%s open\n' "$pr"; return 0; fi
    runs=$(ship_runs "$project") || runs=""
    # shellcheck disable=SC2086 # $others is space-separated #N tokens from jq
    if archon_branch_active_run "$head" >/dev/null \
        || { [ -n "$others" ] && grep -qxF "$(printf 'fix %s\n' $others)" <<<"$runs"; }; then
      printf '%s live\n' "$pr"; return 0
    fi
    if ! archon_runs_known; then unknown_pr="${unknown_pr:-$pr}"; fi
  done <<<"$prs"
  if [ -n "$unknown_pr" ]; then printf '%s\n' "$unknown_pr"; return 3; fi
  return 1
}

has_archon_label() {
  local labels="$1"
  for al in "${ARCHON_LABELS[@]}"; do
    echo "$labels" | grep -q "\"$al\"" && return 0
  done
  return 1
}

has_human_label() {
  local labels="$1"
  for hl in "${HUMAN_LABELS[@]}"; do
    echo "$labels" | grep -q "\"$hl\"" && return 0
  done
  return 1
}

# --- Phase 0.5: auto-triage one issue that has no ingest label ---
# Picks the oldest untriaged issue (no archon:* and no bug/enhancement label,
# no human-intent label) and fires archon-triage-issue as a background workflow.
# One issue per tick, matching the pick_and_fire pattern for fixes. Blocked
# candidates are parked as archon:blocked on the way past, without a triage run.
# Only called when no fix workflow is already running for this repo (gated in
# the main loop by checking SUMMARY_ACTION after pick_and_fire). Launch-smoke
# issues (a release's smoke crash, filed by Sentry or its bridge) are passed
# over untouched: they record a release, not work (un-reminder #232, #237).
auto_triage() {
  local project="$1" launch_smoke_re='^(\[Sentry\] )?launch-smoke '
  local repo_dir="$BASE_DIR/$project"

  if [ -n "$(project_setup_gap "$project")" ]; then return; fi
  [ "$QUOTA_HELD" = 1 ] && return
  [ "${GH_FACTORY_HELD:-0}" = 1 ] && return

  # Don't stack — skip if any archon workflow is already running for this repo.
  if pgrep -fa "archon workflow run.*--cwd.*$repo_dir" >/dev/null 2>&1; then
    return
  fi
  if pgrep -fa "archon workflow run" 2>/dev/null \
      | grep -qE "(^|[[:space:]=/])$project([[:space:]/]|\$)"; then
    return
  fi
  # Parked-run guard: sdlc runs suspended at a wait: node have no process.
  if archon_run_active "$repo_dir" "$project" "^archon-($SHIP_WF_ALT|fix-github-issue|triage-issue)\$"; then
    return
  fi

  local issues
  issues=$(gh issue list --repo "$(project_repo "$project")" --state open --limit 100 \
    --json number,labels,createdAt,author,title,body 2>/dev/null || echo "[]")
  issues=$(trust_filter_issues "$project" <<<"$issues")

  local now_sec; now_sec=$(date +%s)
  local triage_issue=""

  # archon-triage-issue is the only thing that removes archon:triage-in-progress,
  # so a run that died before classifying (2026-09-11: the weekly rate limit
  # killed extract-issue-number in 20s) leaves a label nothing revisits and
  # pipeline-health counts as pending work forever. The guards above proved no
  # triage run is live or parked for this repo; once the label is older than
  # STUCK_AGE_SECONDS, drop it and let this tick's scan classify the issue.
  local stale_num
  while IFS= read -r stale_num; do
    [ -n "$stale_num" ] || continue
    local labeled_at labeled_sec label_age
    # --paginate: the API lists events oldest first, 30 to a page, so on a long
    # thread page one ends days before the label was last added (see
    # unstick_stale). Each page prints its matches; the last line is the newest.
    labeled_at=$(gh api --paginate "repos/$(project_repo "$project")/issues/$stale_num/events" \
      --jq '.[] | select(.event=="labeled" and .label.name=="archon:triage-in-progress") | .created_at' 2>/dev/null | tail -n 1)
    [ -z "$labeled_at" ] || [ "$labeled_at" = "null" ] && continue
    labeled_sec=$(date -d "$labeled_at" +%s 2>/dev/null || echo 0)
    label_age=$((now_sec - labeled_sec))
    [ "$label_age" -lt "$STUCK_AGE_SECONDS" ] && continue
    log "$project: #$stale_num — triage-in-progress for ${label_age}s with no run, retrying triage"
    if gh issue edit "$stale_num" --repo "$(project_repo "$project")" \
        --remove-label "archon:triage-in-progress" 2>/dev/null; then
      issues=$(echo "$issues" | jq --argjson n "$stale_num" \
        'map(if .number == $n then .labels |= map(select(.name != "archon:triage-in-progress")) else . end)')
    else
      log "$project: #$stale_num — could not remove archon:triage-in-progress"
    fi
  done < <(echo "$issues" | jq -r '.[] | select(.labels | map(.name) | index("archon:triage-in-progress")) | .number' 2>/dev/null)

  while IFS= read -r row; do
    local num labels_json created created_sec age
    num=$(echo "$row" | jq -r '.number')
    [[ "$(jq -r '.title // ""' <<<"$row")" =~ $launch_smoke_re ]] && continue
    labels_json=$(echo "$row" | jq -c '[.labels[].name]')
    created=$(echo "$row" | jq -r '.createdAt')
    created_sec=$(date -d "$created" +%s 2>/dev/null || echo 0)
    age=$((now_sec - created_sec))

    [ "$age" -lt 300 ] && continue
    has_archon_label "$labels_json" && continue
    echo "$labels_json" | grep -q '"archon:triage-in-progress"' && continue

    local has_ingest=0
    for il in "${INGEST_LABELS[@]}"; do
      echo "$labels_json" | grep -q "\"$il\"" && has_ingest=1 && break
    done
    [ "$has_ingest" = "1" ] && continue

    has_human_label "$labels_json" && continue

    # An untriaged issue with open blockers cannot be picked up until they
    # close, so classifying it now buys nothing. Park it directly and keep
    # scanning — otherwise a freshly-filed blocked_by chain spends every tick's
    # one triage run on leaves and the root waits for the whole chain. Fixes #63.
    if has_open_blockers "$project" "$num"; then
      log "$project: labeling #$num archon:blocked (untriaged, open blockers)"
      if gh issue edit "$num" --repo "$(project_repo "$project")" \
          --add-label "archon:blocked" 2>/dev/null; then
        SUMMARY_BLOCKED=$((SUMMARY_BLOCKED + 1))
      else
        log "$project: #$num — could not add archon:blocked label"
      fi
      continue
    fi

    # archon-triage-issue reads the thread; a stranger's comment on a trusted
    # issue is untrusted input all the same. Skip it (owner ntfy'd once).
    trust_comments_ok "$project" issue "$num" || continue

    triage_issue="$num"
    break
  done < <(echo "$issues" | jq -c 'sort_by(.createdAt)[]' 2>/dev/null)

  [ -z "$triage_issue" ] && return

  gh issue edit "$triage_issue" --repo "$(project_repo "$project")" \
    --add-label "archon:triage-in-progress" 2>/dev/null || true

  cd "$repo_dir"
  mkdir -p .archon-logs
  local logf=".archon-logs/cron-triage-$triage_issue-$(date +%Y%m%d-%H%M%S).log"
  CLAUDECODE=0 nohup archon workflow run archon-triage-issue \
    "triage #$triage_issue" --no-worktree >"$logf" 2>&1 &
  disown
  log "$project: triage launched for #$triage_issue (pid=$!, log=$logf)"
  SUMMARY_ACTION="triage #$triage_issue"
}

# --- Phase -1: close duplicate Sentry issues ---
# Every Sentry crash is filed twice about a second apart: once by Sentry's own
# GitHub app (Alert Rule action, body "Sentry Issue: [X](…/issues/<id>/)") and
# once by workers/sentry-bridge (body carries "**Sentry issue ID:** <id>" and the
# same link). Without this both get worked (#103: un-reminder #431/#432). The
# `sentry` label is no key — the app's issues do not carry it — so issues are
# grouped by the sentry.io/issues/<id> link in their body, across open issues and
# the 100 most recently closed-completed ones. Issues closed any other way
# (including by this phase) never survive, or tick N+1 would close tick N's
# survivor as a duplicate of the issue tick N closed.
#
# Survivor, first match wins: a closed issue (already worked), an in-progress
# one (never kill a live run), the bridge's (it is queued at filing time and
# carries the sentry label), the lowest number. Every other open member is closed
# as its duplicate, except in-progress and human-owned ones. Only the two filed
# shapes are ever closed: a hand-written issue that pastes the link (say, a
# regression report) must not be closed against the old fixed issue.
dedupe_sentry() {
  local project="$1"
  local open_json closed_json
  # Trusted authors only, open and closed: a stranger can file a Sentry-shaped
  # body and close it as completed, which would make it the survivor the real
  # Sentry issues get closed against.
  open_json=$(gh issue list --repo "$(project_repo "$project")" --state open --limit 100 \
    --json number,body,labels,author 2>/dev/null || echo "[]")
  # Author only: this phase starts no archon run, and the issues it dedupes
  # are the Sentry bridges' own, which the bridge check would drop.
  open_json=$(TRUST_AUTHOR_ONLY=1 trust_filter_issues "$project" <<<"$open_json")
  closed_json=$(gh issue list --repo "$(project_repo "$project")" --state closed --limit 100 \
    --json number,body,stateReason,author 2>/dev/null || echo "[]")
  closed_json=$(TRUST_AUTHOR_ONLY=1 TRUST_QUIET=1 trust_filter_issues "$project" <<<"$closed_json")

  local num survivor sentry_id labels_json
  while IFS=$'\t' read -r num survivor sentry_id labels_json; do
    [ -n "$num" ] || continue
    if echo "$labels_json" | grep -q '"archon:in-progress"'; then
      log "$project: #$num duplicates #$survivor (Sentry $sentry_id) but is in progress, leaving it"
      continue
    fi
    if has_human_label "$labels_json"; then
      log "$project: #$num duplicates #$survivor (Sentry $sentry_id) but is human-owned, leaving it"
      continue
    fi
    if gh issue close "$num" --repo "$(project_repo "$project")" --duplicate-of "$survivor" \
        --comment "Duplicate of #$survivor: both carry Sentry issue $sentry_id. Closed by issue-pickup's Sentry dedupe.

<!-- lachesis:automated -->" >/dev/null 2>&1; then
      log "$project: #$num closed as duplicate of #$survivor (Sentry $sentry_id)"
      SUMMARY_DEDUPED=$((SUMMARY_DEDUPED + 1))
    else
      log "$project: #$num — could not close as duplicate of #$survivor"
    fi
  done < <(printf '%s\n%s\n' "$open_json" "$closed_json" | jq -rs '
    def sentry_id: [(.body // "") | capture("sentry\\.io/issues/(?<id>[0-9]+)")][0].id;
    (.[0] | map({number, open: true, labels: [.labels[].name],
                 bridge: ((.body // "") | test("\\*\\*Sentry issue ID:\\*\\*")),
                 app: ((.body // "") | test("^Sentry Issue: \\[")),
                 id: sentry_id})) as $open
    | (.[1] | map(select(.stateReason == "COMPLETED")
                  | {number, open: false, labels: [], bridge: false, id: sentry_id})) as $closed
    | $open + $closed | map(select(.id != null)) | group_by(.id)[]
    | select(length > 1 and any(.open))
    | ((map(select(.open | not)) | min_by(.number))
       // (map(select(.labels | index("archon:in-progress"))) | min_by(.number))
       // (map(select(.bridge)) | min_by(.number))
       // min_by(.number)) as $survivor
    | .[] | select(.open and (.bridge or .app) and .number != $survivor.number)
    | [.number, $survivor.number, .id, (.labels | tojson)] | @tsv' 2>/dev/null)
}

# --- Phase -1b: re-check parked "No delivery needed" verdicts ---
# settle-ship-outcome.sh parks a verdict GitHub cannot confirm when the run ends
# (the PR it names is not merged yet, an epic still has an open sub-issue), and
# everything parked before #104 was parked unconfirmed. Nothing else ever looks
# at them again (#103), so every tick re-runs the same confirmation (--recheck)
# on each open archon:skipped issue whose last comment is that parked verdict.
# A human comment after the verdict opts the issue out; so does the close
# comment on a reopened issue, which lacks the park marker. Human-intent labels
# do not: they keep autonomous work from starting, and this starts none — the
# run-time settle already closes such issues on the same evidence. The same
# list feeds recheck_owner_conditions first, for parked blocked verdicts; that
# one does honour them when it would re-queue an issue.
settle_parked() {
  local project="$1"
  local issues nums num verdict_file
  issues=$(gh issue list --repo "$(project_repo "$project")" --state open --label "archon:skipped" \
    --limit 100 --json number,comments,author,labels 2>/dev/null || echo "[]")
  # Author only: a re-check starts no archon run; it closes or leaves the issue.
  issues=$(TRUST_AUTHOR_ONLY=1 trust_filter_issues "$project" <<<"$issues")
  recheck_owner_conditions "$project" "$issues"
  # issue list returns at most the oldest 100 comments of each issue, so on a
  # longer thread [-1] is not the last comment and could hide a human's reply.
  nums=$(echo "$issues" | jq -r '.[]
    | select((.comments // []) | length < 100)
    | ((.comments // [])[-1].body // "") as $b
    | select(($b | startswith("archon-ship finished without a PR: No delivery needed: "))
             and ($b | contains("\n\nParked as archon:skipped.")))
    | .number' 2>/dev/null)
  [ -n "$nums" ] || return 0

  verdict_file=$(mktemp)
  for num in $nums; do
    # The verdict is posted under the owner's token. Anyone can post a comment
    # that reads like one, so only a trusted author's verdict is re-checked.
    local by
    by=$(echo "$issues" | jq -r --argjson n "$num" '.[] | select(.number == $n) | .comments[-1].author.login // ""')
    trust_commenter_ok "$by" || continue
    echo "$issues" | jq -r --argjson n "$num" '.[] | select(.number == $n)
      | .comments[-1].body | sub("^archon-ship finished without a PR: "; "")' > "$verdict_file"
    if "$SCRIPT_DIR/lib/settle-ship-outcome.sh" --recheck "$project" "$num" "$verdict_file"; then
      SUMMARY_SETTLED=$((SUMMARY_SETTLED + 1))
    fi
  done
  rm -f "$verdict_file"
}

# --- Phase -1c: re-check the owner-only steps a blocked verdict waits on ---
# settle-ship-outcome.sh records on its park comment, as markers, the owner-only
# setup steps a "Not done: blocked on" verdict names that GitHub can show the
# factory (lib/owner-conditions.sh, #356). Nothing told the factory when the
# owner did them: reli #1803 waited nine days after both secrets were set. Every
# tick this tests the conditions on each issue whose newest park carries them
# and where only automated comments came since. The park and the -met and
# -unreadable markers count only from a TRUSTED_AUTHORS account (SEC-25, #493).
# Once all of them hold, it
# answers the issue's settle question with the evidence (pickup on: Lachesis
# then drops needs-author and next_issue offers it again), or re-queues it as
# archon:queued (pickup off), once per condition (a -met marker). A condition
# GitHub refuses to show is said so on the issue once per condition, and is
# still tested every tick, so a permission granted later just works. An unmet
# condition, or a lookup that failed, waits for the next tick without a word.
recheck_owner_conditions() {
  local project="$1" issues="$2" repo="$(project_repo "$1")" row n park all labels
  local rows login body trusted thread picked
  local c ev rc held evidence unreadable_note ids id answered
  local -a conditions unreadable
  while IFS= read -r row; do
    n=$(jq -r .number <<<"$row") labels=$(jq -r .labels <<<"$row")
    # Authors come from REST: the listing's GraphQL form names the factory App
    # without its [bot], which TRUSTED_AUTHORS does not match.
    rows=$(gh api --paginate "repos/$repo/issues/$n/comments" \
      --jq '.[] | "\(.user.login // "")\u001f\(.body // "" | @json)"' 2>/dev/null) || continue
    thread=$(while IFS=$'\x1f' read -r login body; do
      [ -n "$body" ] || continue
      trusted=false
      _trust_in_list "$login" "$TRUSTED_AUTHORS" && trusted=true
      printf '{"trusted":%s,"body":%s}\n' "$trusted" "$body"
    done <<<"$rows")
    picked=$(jq -sc --arg marker "<!-- $OC_MARKER: " --arg met "<!-- $OC_MARKER-met: " '. as $c
      | ([range(0; $c | length)
          | select($c[.].trusted and ($c[.].body
                   | startswith("archon-ship finished without a PR: '"$VERDICT_BLOCKED"'")
                     and contains("\n\nParked as archon:skipped.") and contains($marker)))]
         | last) as $i
      | select($i != null)
      | select(all($c[$i + 1:][]; .trusted as $t | .body
          | contains("<!-- lachesis:automated -->")
            and (startswith("archon-ship finished") | not) and (($t and contains($met)) | not)))
      | {park: $c[$i].body, all: ([$c[] | select(.trusted) | .body] | join("\n"))}' <<<"$thread" 2>/dev/null)
    [ -n "$picked" ] || continue
    park=$(jq -r .park <<<"$picked") all=$(jq -r .all <<<"$picked")
    conditions=() unreadable=() evidence=""
    while IFS= read -r c; do
      c=${c#"<!-- $OC_MARKER: "} c=${c%" -->"}
      oc_valid "$c" && conditions+=("$c")
    done < <(grep -oE "<!-- $OC_MARKER: [^>]* -->" <<<"$park")
    [ "${#conditions[@]}" -gt 0 ] || continue
    held=1
    for c in "${conditions[@]}"; do
      rc=0; ev=$(oc_check "$repo" "$c") || rc=$?
      case "$rc" in
        0) evidence+="- ${ev}"$'\n' ;;
        2) held=0
           grep -qF "<!-- $OC_MARKER-unreadable: $c -->" <<<"$all" || unreadable+=("$c") ;;
        *) held=0 ;;
      esac
      grep -qF "<!-- $OC_MARKER-met: $c -->" <<<"$all" && held=0
    done

    if [ "${#unreadable[@]}" -gt 0 ]; then
      unreadable_note=""
      for c in "${unreadable[@]}"; do unreadable_note+="- $(oc_describe "$c")"$'\n'; done
      if gh issue comment "$n" --repo "$repo" --body "The factory cannot check what this issue waits on: GitHub refuses its token (HTTP 401/403) a look at whether
${unreadable_note}
Answer the question here by hand once the step is done; the factory keeps checking, and once it can read the step and it holds, it releases the issue itself (#356).

$(oc_markers "$(printf '%s\n' "${unreadable[@]}")" -unreadable)
<!-- lachesis:automated -->" >/dev/null 2>&1; then
        log "$project: #$n — owner-step conditions GitHub refuses to show the factory: ${unreadable[*]}"
      else
        log "$project: #$n — could not comment the owner-step conditions GitHub refuses to show"
      fi
    fi
    [ "$held" = 1 ] || continue

    answered="**Owner step done (factory check, $(date +%F)):** every condition recorded with this issue's question holds now:
${evidence}
Released to run again; the next run checks what, if anything, still remains (#356).

$(oc_markers "$(printf '%s\n' "${conditions[@]}")" -met)
<!-- lachesis:automated -->"
    if [ "${LACHESIS_PICKUP_ON:-0}" = 1 ]; then
      lachesis_questions_fetch || continue
      ids=$(lachesis_questions_blocking "$repo" "$n" | jq -r --argjson n "$n" '
        select(.asker == "factory"
               and ((.question // "") | startswith("archon-ship finished on #\($n) without a PR")))
        | .id' 2>/dev/null)
      if [ -z "$ids" ]; then
        log "$project: #$n — owner-step conditions hold, but no open settle question to answer"
        continue
      fi
      for id in $ids; do
        if ! lachesis_call answer_question "$(jq -nc --arg repo "$repo" --argjson id "$id" --arg a "$answered" \
            '{repo: $repo, id: $id, answer: $a, answerer: "factory", outcome: "none"}')" >/dev/null; then
          log "$project: #$n — owner-step conditions hold, but Lachesis did not take the answer to question $id; tried again next tick"
          continue 2
        fi
      done
    else
      if has_human_label "$labels"; then
        log "$project: #$n — owner-step conditions hold, but it carries a human-intent label; not re-queued"
        continue
      fi
      if ! gh issue edit "$n" --repo "$repo" --remove-label "archon:skipped" --add-label "archon:queued" >/dev/null 2>&1; then
        log "$project: #$n — owner-step conditions hold, but could not re-queue it"
        continue
      fi
      gh issue comment "$n" --repo "$repo" --body "$answered" >/dev/null 2>&1 \
        || log "$project: #$n — re-queued, but could not comment the owner-step evidence"
    fi
    SUMMARY_SETTLED=$((SUMMARY_SETTLED + 1))
    log "$project: #$n — owner-step conditions hold; released (#356)"
  # The pre-filter spares the REST read for a thread with nothing to release.
  # It decides no trust: the listing names the factory App without its [bot], so
  # it compares logins with that suffix off both sides.
  done < <(jq -c --arg marker "<!-- $OC_MARKER: " --arg met "<!-- $OC_MARKER-met: " \
      --arg trusted "$TRUSTED_AUTHORS" "$_TRUST_CANON_LOGIN_JQ"'
    def loose: trust_canon_login | rtrimstr("[bot]");
    ($trusted | [splits("\\s+") | select(. != "") | loose]) as $names
    | .[]
    | select((.comments // []) | length < 100)
    | (.comments // []) as $c
    | ([range(0; $c | length)
        | select((($c[.].author.login // "") | loose | IN($names[]))
                 and (($c[.].body // "")
                   | startswith("archon-ship finished without a PR: '"$VERDICT_BLOCKED"'")
                     and contains("\n\nParked as archon:skipped.") and contains($marker)))]
       | last) as $i
    | select($i != null)
    | select(all($c[$i + 1:][];
        ((.author.login // "") | loose | IN($names[])) as $t | (.body // "")
        | contains("<!-- lachesis:automated -->")
          and (startswith("archon-ship finished") | not) and (($t and contains($met)) | not)))
    | {number, labels: ([.labels[]?.name] | tojson)}' <<<"$issues" 2>/dev/null)
}

# --- Phase 0: un-stick stale archon:in-progress issues ---
# If an issue has been archon:in-progress for a long time and there's no
# running archon process for it and no open PR that references it, treat it
# as stuck (e.g. previous run died from rate-limit or crash) and re-queue.
# Uses the issue events API to find when the in-progress label was last added.
# The repo is the one the owner's clone's origin names, falling back to
# the owner the project list names: gh's label filter is a search, and search at a moved
# repo's old owner lists nothing (filmduel#984 stuck in-progress, #424).
unstick_stale() {
  local project="$1"
  local repo_dir="$BASE_DIR/$project"
  local gh_repo; gh_repo=$(github_repo_of "$repo_dir") || gh_repo="$(project_repo "$project")"
  local issues
  issues=$(gh issue list --repo "$gh_repo" --state open \
    --label "archon:in-progress" --limit 50 --json number,author,labels,title,body 2>/dev/null || echo "[]")
  issues=$(trust_filter_issues "$project" <<<"$issues")

  local nums
  nums=$(echo "$issues" | jq -r '.[].number' 2>/dev/null)
  SUMMARY_IN_PROGRESS=$(echo "$issues" | jq 'length' 2>/dev/null || echo 0)
  [ -z "$nums" ] && return

  local now_sec; now_sec=$(date +%s)

  local num
  for num in $nums; do
    # Skip if a live archon process is working on this issue's repo and
    # references this issue number. Best-effort — we match on the archon
    # command line which includes the issue number in "fix #N".
    # Anchor project match to $repo_dir so e.g. `reli` does not substring-match
    # a worktree path containing `reliability`.
    if pgrep -fa "archon workflow run archon-($SHIP_WF_ALT|fix-github-issue) .*#$num\\b" >/dev/null 2>&1 \
        && pgrep -fa "archon workflow run archon-($SHIP_WF_ALT|fix-github-issue) " | grep -qE "(^|[[:space:]=/])$project([[:space:]/]|\$)"; then
      continue
    fi

    # Parked-run guard: an archon-ship run waiting durably on CI has status
    # paused and no live process — it is working, not stuck. Never re-queue it.
    if archon_run_active "$repo_dir" "$project" "^archon-($SHIP_WF_ALT|fix-github-issue)\$" "#$num([^0-9]|$)"; then
      continue
    fi

    # Skip if any open PR body/title references this issue (GH auto-links
    # "Fixes #N" / "Closes #N", and archon's PRs include "Closes #N").
    local linked_prs
    linked_prs=$(gh pr list --repo "$gh_repo" --state open --search "#$num in:body,title" --json number --jq 'length' 2>/dev/null || echo 0)
    if [ "${linked_prs:-0}" -gt 0 ]; then
      continue
    fi

    # Find when archon:in-progress was last added via issue events (the
    # /events API: labels, assignments — not the much longer /timeline, #50).
    # It must be paginated: events come oldest first, 30 to a page, and an issue
    # the pipeline has cycled has hundreds (lachesis #174: 249). Unpaginated,
    # `last` read a days-old label, every stale check passed the moment a run
    # ended, and the issue was relaunched every tick (2026-10-02/03: 52 runs).
    local labeled_at
    labeled_at=$(gh api --paginate "repos/$gh_repo/issues/$num/events" \
      --jq '.[] | select(.event=="labeled" and .label.name=="archon:in-progress") | .created_at' 2>/dev/null | tail -n 1)
    [ -z "$labeled_at" ] || [ "$labeled_at" = "null" ] && continue

    local labeled_sec; labeled_sec=$(date -d "$labeled_at" +%s 2>/dev/null || echo 0)
    local age=$((now_sec - labeled_sec))
    if [ "$age" -lt "$STUCK_AGE_SECONDS" ]; then
      continue
    fi

    # A run that ended with a "nothing to deliver" verdict is not stuck: settle
    # it (close or park) instead of paying for the same triage again. Reads the
    # newest run log for this issue, pick_and_fire's or pipeline-health's; see
    # lib/settle-ship-outcome.sh. A held issue (covering_pr) has no run of its
    # own, so skip any log older than its in-progress label.
    local last_log log_mtime=0
    last_log=$(ls -t "$repo_dir"/.archon-logs/$(issue_pickup_log_glob "$num") \
      "$repo_dir"/.archon-logs/health-*-issue-"$num"-*.log 2>/dev/null | head -1)
    [ -n "$last_log" ] && log_mtime=$(stat -c %Y "$last_log" 2>/dev/null || echo 0)
    if [ -n "$last_log" ] && [ "$log_mtime" -ge "$labeled_sec" ] \
        && "$SCRIPT_DIR/lib/settle-ship-outcome.sh" "$project" "$num" "$last_log"; then
      SUMMARY_STALE=$((SUMMARY_STALE + 1))
      continue
    fi

    # Lachesis pickup: no queue label to go back to. Releasing archon:in-progress
    # is enough for next_issue to offer the issue again in its computed place.
    if [ "${LACHESIS_PICKUP_ON:-0}" = 1 ]; then
      log "$project: #$num is stuck (in-progress for ${age}s, no live or parked run, no PR) — releasing it to Lachesis"
      gh issue edit "$num" --repo "$gh_repo" \
        --remove-label "archon:in-progress" 2>/dev/null || {
          log "$project: #$num — could not remove archon:in-progress"
          continue
        }
      SUMMARY_STALE=$((SUMMARY_STALE + 1))
      gh issue comment "$num" --repo "$gh_repo" \
        --body "archon was labeled in-progress ${age}s ago but no live or parked (paused) run and no linked PR were found. Released archon:in-progress: Lachesis next_issue decides when it runs again.

<!-- lachesis:automated -->" 2>/dev/null || true
      continue
    fi

    # A human-owned issue (manual-review etc.) must not go back in the queue,
    # but leaving it archon:in-progress with no run behind it is worse: it
    # reads as permanent pending work, so pipeline-health fires its
    # no-progress diagnostic every 2h for nothing (2026-09-14: #71-#74, three
    # days after their ship runs died on the weekly rate limit). Park it.
    local issue_labels
    issue_labels=$(gh issue view "$num" --repo "$gh_repo" --json labels \
      --jq '.labels | map(.name) | @json' 2>/dev/null || echo "[]")
    if has_human_label "$issue_labels"; then
      log "$project: #$num — stale in-progress with human-intent label, parking as archon:skipped"
      gh issue edit "$num" --repo "$gh_repo" \
        --remove-label "archon:in-progress" --add-label "archon:skipped" 2>/dev/null || {
          log "$project: #$num — could not park as archon:skipped"
          continue
        }
      SUMMARY_STALE=$((SUMMARY_STALE + 1))
      gh issue comment "$num" --repo "$gh_repo" \
        --body "archon was labeled in-progress ${age}s ago but no live or parked (paused) run and no linked PR were found. This issue carries a human-intent label, so it was parked as archon:skipped instead of re-queued. Remove the label and add archon:queued to run it again.

<!-- lachesis:automated -->" 2>/dev/null || true
      continue
    fi

    log "$project: #$num is stuck (in-progress for ${age}s, no live or parked run, no PR) — re-queuing"
    gh issue edit "$num" --repo "$gh_repo" \
      --remove-label "archon:in-progress" --add-label "archon:queued" 2>/dev/null || {
        log "$project: #$num — could not swap labels"
        continue
      }
    SUMMARY_STALE=$((SUMMARY_STALE + 1))
    gh issue comment "$num" --repo "$gh_repo" \
      --body "archon was labeled in-progress ${age}s ago but no live or parked (paused) run and no linked PR were found. Re-queued for another attempt.

<!-- lachesis:automated -->" 2>/dev/null || true
  done
}

# --- Phase 1: auto-queue discovered issues ---
# Find issues labeled with any INGEST_LABEL that have NO archon:* label yet,
# add archon:queued to them. Only for issues older than 5 minutes to let
# humans explicitly skip via archon:skipped if they want to.
auto_queue() {
  local project="$1"
  local issues
  issues=$(gh issue list --repo "$(project_repo "$project")" --state open --limit 100 \
    --json number,labels,createdAt,author,title,body 2>/dev/null || echo "[]")
  issues=$(trust_filter_issues "$project" <<<"$issues")

  local now_sec; now_sec=$(date +%s)
  QUEUED_ISSUES=()
  # Process substitution, not a pipe: a piped `while` runs in a subshell and
  # its QUEUED_ISSUES appends would vanish before pick_and_fire reads them.
  local row
  while read -r row; do
    local num created has_ingest
    num=$(echo "$row" | jq -r '.number')
    created=$(echo "$row" | jq -r '.createdAt')
    local labels_json
    labels_json=$(echo "$row" | jq -c '[.labels[].name]')

    if has_archon_label "$labels_json"; then
      continue
    fi

    # Human-owned issues stay out of the queue even with an ingest label:
    # triage may have added `bug` before a human parked the issue, and
    # requirements-gap issues are vetted before ingest. Same rule as
    # auto_triage; auto_queue used to check only the ingest label (#72).
    if has_human_label "$labels_json"; then
      continue
    fi

    # Must have at least one ingest label
    has_ingest=0
    for il in "${INGEST_LABELS[@]}"; do
      echo "$labels_json" | grep -q "\"$il\"" && has_ingest=1 && break
    done
    [ "$has_ingest" = "1" ] || continue

    # Age check: must be > 5 min old
    local created_sec; created_sec=$(date -d "$created" +%s 2>/dev/null || echo 0)
    local age=$((now_sec - created_sec))
    [ "$age" -lt 300 ] && continue

    # Dep-aware: if the issue has open blockers, park it in archon:blocked
    # instead of archon:queued. promote_unblocked will flip it later.
    local initial_label="archon:queued"
    if has_open_blockers "$project" "$num"; then
      initial_label="archon:blocked"
      log "$project: auto-labeling #$num archon:blocked (open blockers)"
    else
      log "$project: auto-queuing #$num (age ${age}s)"
    fi
    if gh issue edit "$num" --repo "$(project_repo "$project")" --add-label "$initial_label" 2>/dev/null; then
      if [ "$initial_label" = "archon:queued" ]; then
        QUEUED_ISSUES+=("$num")
      fi
    else
      log "$project: #$num — could not add $initial_label label"
    fi
  done < <(echo "$issues" | jq -c '.[]' 2>/dev/null)
}

# --- Phase 1.5: promote archon:blocked issues whose blockers are all closed ---
# Runs after auto_queue so newly-filed sub-issues that happen to be unblocked
# get picked up on the same tick.
promote_unblocked() {
  local project="$1"
  PROMOTED_ISSUES=()
  local blocked_json
  blocked_json=$(gh issue list --repo "$(project_repo "$project")" --state open \
    --label "archon:blocked" --limit 100 --json number,author,labels,title,body 2>/dev/null || echo "[]")
  blocked_json=$(trust_filter_issues "$project" <<<"$blocked_json")
  SUMMARY_BLOCKED=$(echo "$blocked_json" | jq 'length' 2>/dev/null || echo 0)

  local nums
  nums=$(echo "$blocked_json" | jq -r '.[].number' 2>/dev/null)
  [ -z "$nums" ] && return

  local num
  for num in $nums; do
    if has_open_blockers "$project" "$num"; then
      continue
    fi
    log "$project: #$num unblocked — promoting archon:blocked → archon:queued"
    if gh issue edit "$num" --repo "$(project_repo "$project")" \
        --remove-label "archon:blocked" --add-label "archon:queued" 2>/dev/null; then
      PROMOTED_ISSUES+=("$num")
      SUMMARY_PROMOTED=$((SUMMARY_PROMOTED + 1))
      SUMMARY_BLOCKED=$((SUMMARY_BLOCKED - 1))
    else
      log "$project: #$num — could not swap blocked→queued"
    fi
  done
}

# ship_runs <project> — "fix #N", one per line, for each issue an archon-ship
# run works on in <project>: running or parked. Two views, as neither sees all:
# the process list, and the run DB, which also has a run suspended at a durable
# wait (CI pause) and so without a process.
ship_runs() {
  local project="$1" repo_dir="$BASE_DIR/$1"
  {
    pgrep -fa "archon workflow run archon-($SHIP_WF_ALT|fix-github-issue) .*--cwd.*$repo_dir" 2>/dev/null
    # Runs started via direct cd (no --cwd). Anchor project match so e.g. `reli`
    # does not false-positive on `reliability` or another slug containing it.
    pgrep -fa "archon workflow run archon-($SHIP_WF_ALT|fix-github-issue) " 2>/dev/null \
      | grep -E "(^|[[:space:]=/])$project([[:space:]/]|\$)"
    archon_run_active_msgs "$repo_dir" "$project" "^archon-($SHIP_WF_ALT|fix-github-issue)\$"
  } | grep -oE 'fix #[0-9]+' | sort -u
}

# ship_extra_ok <project> — whether <project> may start a run beside the one it
# has; EXTRA_WHY says why not. The host must hold fewer than
# SHIP_EXTRA_MAX_TOTAL runs, and a Claude account must have usage left today:
# current, not paused, within its pace and not down to its reserve. next_issue
# holds other work to the pace itself, but offers security work past it. Fails
# closed: an unread run list or fuel report means no extra run.
EXTRA_WHY=""
EXTRA_FUEL=""   # "" not asked yet this tick, ok, or why not
ship_extra_ok() {
  local project="$1" total p
  EXTRA_WHY=""
  if [ "$SHIP_SLOTS" -lt 2 ] || [[ " $SHIP_ONE_SLOT_REPOS " == *" $project "* ]]; then
    EXTRA_WHY="one run at a time here"; return 1
  fi
  archon_runs_known || { EXTRA_WHY="the run list could not be read"; return 1; }
  total=$(for p in "${PROJECTS[@]}"; do ship_runs "$p" | sed "s|^|$p |"; done | grep -c '')
  if [ $(( total + EXTRA_LAUNCHED )) -ge "$SHIP_EXTRA_MAX_TOTAL" ]; then
    EXTRA_WHY="$total runs on the host"; return 1
  fi
  if [ -z "$EXTRA_FUEL" ]; then
    if lachesis_call read_fuel '{}' 2>/dev/null | jq -e \
        "$LACHESIS_ACCOUNT_USABLE_JQ"'any(.accounts[]?; account_usable)' >/dev/null 2>&1; then
      EXTRA_FUEL=ok
    else
      EXTRA_FUEL="no Claude account has usage left for today, or it could not be read"
    fi
  fi
  [ "$EXTRA_FUEL" = ok ] || { EXTRA_WHY=$EXTRA_FUEL; return 1; }
}
EXTRA_LAUNCHED=0   # launches this tick, not in the run list yet (fire_ship)

# ship_slot_busy <project> — true (with SUMMARY_ACTION/NOTE set) when no
# archon-ship may start on <project> this tick: no clone, as many runs live or
# parked on the repo as it may have, or the Claude rate limit holds. A tick
# starts one run per repo at most.
ship_slot_busy() {
  local project="$1" runs n=0 why
  why=$(project_setup_gap "$project")
  if [ -n "$why" ]; then
    log "$project: $why, skipping"
    SUMMARY_ACTION="skip"
    SUMMARY_NOTE="not set up: $why"
    return 0
  fi

  runs=$(ship_runs "$project")
  [ -z "$runs" ] || n=$(grep -c '' <<<"$runs")
  if [ "$n" -gt 0 ]; then
    if [ "$n" -ge "$SHIP_SLOTS" ]; then why="$n of $SHIP_SLOTS slots taken"
    elif ship_extra_ok "$project"; then why=""
    else why="no second run: $EXTRA_WHY"
    fi
    if [ -n "$why" ]; then
      runs=$(grep -oE '#[0-9]+' <<<"$runs" | paste -sd' ')
      log "$project: archon already running (or parked) for $runs, skipping — $why"
      SUMMARY_ACTION="skip-running"
      SUMMARY_NOTE="archon running or parked for $runs; $why"
      return 0
    fi
  fi

  if [ "$QUOTA_HELD" = 1 ]; then
    SUMMARY_ACTION="skip-quota"
    SUMMARY_NOTE="Claude rate limit in effect"
    return 0
  fi

  if [ "${GH_FACTORY_HELD:-0}" = 1 ]; then
    SUMMARY_ACTION="skip-gh-identity"
    SUMMARY_NOTE="factory GitHub identity cannot open PRs: ${GH_FACTORY_DETAIL:-see log}"
    return 0
  fi

  return 1
}

# mark_in_progress <project> <issue> — label <issue> archon:in-progress (and
# drop archon:queued while label pickup is in use). Returns gh's status.
mark_in_progress() {
  local project="$1" issue="$2"
  # Lachesis pickup: no queue label to remove, and archon:in-progress is what
  # next_issue passes over, so it must not ride on a removal that can fail.
  local -a relabel=(--add-label "archon:in-progress")
  [ "${LACHESIS_PICKUP_ON:-0}" = 1 ] || relabel=(--remove-label "archon:queued" "${relabel[@]}")
  gh issue edit "$issue" --repo "$(project_repo "$project")" "${relabel[@]}" 2>/dev/null
}

# hold_covered <project> <issue> <pr> <open|live> — hold <issue> because open
# PR #<pr> already covers it (or another live run works on that PR's branch).
# For an ordinary open PR, mark it archon:in-progress and comment once so
# next_issue passes over it and unstick_stale releases it once no open PR
# mentions #<issue> and the hold is at least STUCK_AGE_SECONDS old.
# For a live run on a spec-change/ PR, set no label (unstick_stale would not
# release it while the PR stays open); the next tick checks again.
hold_covered() {
  local project="$1" issue="$2" pr="$3" mode="$4"
  if [ "$mode" = live ]; then
    SUMMARY_NOTE="#$issue waits on a live run on PR #$pr"
    CLAIM_RESERVED_LABEL="live run on PR #$pr"
    log "$project: #$issue — another live run is on PR #$pr; not launching this tick"
    return 0
  fi
  SUMMARY_NOTE="#$issue covered by open PR #$pr"
  CLAIM_RESERVED_LABEL="covered by PR #$pr"
  if ! mark_in_progress "$project" "$issue"; then
    log "$project: #$issue — open PR #$pr covers it, but could not label it archon:in-progress; not launching, tried again next tick"
    return 0
  fi
  log "$project: #$issue — held as archon:in-progress: open PR #$pr already covers it"
  gh issue comment "$issue" --repo "alexsiri7/$project" --body "Open PR #$pr already covers this issue; holding it as \`archon:in-progress\` so no parallel run starts on the same branch. If this issue is still open once no open PR mentions \`#$issue\` and the hold is at least 2 hours old, the factory releases it automatically.

<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || log "$project: #$issue — held for PR #$pr, but could not post the hold comment"
}

# fire_ship <project> <issue> — mark <issue> archon:in-progress and launch
# archon-ship on it in the background.
fire_ship() {
  local project="$1" issue="$2"
  local repo_dir="$BASE_DIR/$project"

  # A restated bridge issue is worked from screening's restatement, passed as
  # the run's target, never from its raw text (lib/screen.sh). No restatement
  # on record, or labels that cannot be read: no launch this tick.
  local target
  if ! target=$(screen_ship_target "$project" "$issue"); then
    log "$project: #$issue — restated issue without a usable restatement here, not launching"
    SUMMARY_NOTE="#$issue waits for its restatement"
    return 0
  fi
  # The factory's handoff notes from earlier runs on the issue (#435) ride in
  # the target after it, first lines only (lachesis_handoff_lines).
  local handoffs with_notes
  if [ "${LACHESIS_PICKUP_ON:-0}" = 1 ]; then
    handoffs=$(lachesis_handoff_lines "$project" "$issue") \
      || log "$project: #$issue — could not read its Lachesis notes; launching without them"
    if [ -n "$handoffs" ]; then
      with_notes="${target:-target=fix #$issue} Earlier archon-ship runs on this issue left these handoff notes in Lachesis, oldest first; start from what they found: $(awk '{printf "%s%d) %s", (NR > 1 ? "; " : ""), NR, $0}' <<<"$handoffs")"
      if [ "${#with_notes}" -le "$SHIP_INPUT_MAX" ]; then
        target=$with_notes
      else
        log "$project: #$issue — its Lachesis handoff notes would make the target too long; launching without them"
      fi
    fi
  fi
  local -a ship_input=()
  [ -n "$target" ] && ship_input=(--input "$target")

  local branch
  if ! branch=$(trust_record_launch "$project" "$issue"); then
    log "$project: #$issue — could not record its launch in $TRUST_LAUNCH_DIR, not launching"
    SUMMARY_NOTE="#$issue waits: its launch could not be recorded"
    return 0
  fi

  log "$project: picking up issue #$issue"
  mark_in_progress "$project" "$issue" || true
  SUMMARY_ACTION="pickup #$issue"

  cd "$repo_dir"
  mkdir -p .archon-logs
  local logf=".archon-logs/$(issue_pickup_log_name "$issue")"
  # The wrapper settles a no-PR verdict on the issue as soon as the run exits
  # (lib/settle-ship-outcome.sh); its own output lands in this cron's log.
  # Only the archon child may look like a live run to the pgrep guards: the
  # wrapper's command line carries the literal "archon workflow run
  # "$SHIP_WF"", never "archon workflow run archon-…", and the helper path and
  # project travel in the environment so no path substring can match another
  # project's anchor.
  # The workflow name rides in the environment too (lib/ship-workflow.sh), so
  # this wrapper's own script text never spells it out. A target's handoff
  # notes (#435) can still echo the name back, verbatim, from an earlier
  # run's own note ("archon-ship run ... ended"); that is harmless because
  # the guards above match only the adjacent phrase "archon workflow run
  # archon-<name>", never the name alone, and that phrase never appears in
  # this wrapper's own script (see the pgrep-guard test in
  # tests/issue-pickup-cron.bats).
  # A target (a restatement, handoff notes) rides as the arguments after the
  # log path, on one line: it names only this issue's "#N" (screening and
  # lachesis_handoff_lines strip every other "#"), so the guards' "#<issue>"
  # matchers still see one issue per run.
  # The branch is this side's choice, on record before the run starts: it is how
  # pr-maintenance ties the run's PR to this issue (trust_launch_issues).
  CLAUDECODE=0 SETTLE_SCRIPT="$SCRIPT_DIR/lib/settle-ship-outcome.sh" SETTLE_PROJECT="$project" \
    SHIP_WF="$(ship_workflow)" SHIP_BRANCH="$branch" nohup bash -c '
      n="$1" logf="$2"; shift 2
      archon workflow run "$SHIP_WF" "$@" "fix #$n" --branch "$SHIP_BRANCH" >"$logf" 2>&1
      "$SETTLE_SCRIPT" "$SETTLE_PROJECT" "$n" "$logf"' \
    ship-wrapper "$issue" "$logf" "${ship_input[@]}" 2>/dev/null &
  disown
  EXTRA_LAUNCHED=$((EXTRA_LAUNCHED + 1))
  log "$project: archon launched for #$issue (pid=$!, log=$logf)"
}

# claim_ok <project> <issue> — the last gate before fire_ship claims <issue>:
# its state and labels read again, from the issue itself (the REST issue, not
# the search-backed `gh issue list`, which lags label writes), right before the
# claim. Every list, next_issue answer and view this tick read earlier can be
# minutes old by now, and a label the owner adds in between must still win:
# annie #1735 was labelled archon:skipped at 14:29:37 and claimed at 14:31:03
# (2026-12-04) because next_issue does not know the label and lachesis_pick
# never looked at it. Refused (return 1, with the reason logged and in
# CLAIM_REFUSED) when the issue is closed, already archon:in-progress (another
# run claimed it), waiting on the author (needs-author), or reserved for the
# owner (a human-intent label from HUMAN_LABELS, or the owner's
# archon:skipped: the label in CLAIM_RESERVED_LABEL), or when it cannot be
# read (never launch blind).
# Two archon:skipped are not the owner's, with Lachesis pickup on. The
# factory's own park: settle-ship-outcome.sh leaves archon:skipped on a parked
# issue as its record while the question it asks holds the issue (needs-author),
# and an answer is what releases it to next_issue again. That park is told
# apart from the owner's label by time: the factory labels, then posts its
# "Parked as archon:skipped." comment, so the park comment is at least as new
# as the label's newest `labeled` event; a label the owner adds later is newer
# than every park comment. And the factory triage's skip (claim_triage_skip,
# CLAIM_TRIAGE_SKIP): a label nobody decided, which held vlc-subtitle-sync's
# pickup on #17 (#451); the caller removes it before the claim. A lookup that
# fails reads as the owner's label.
CLAIM_REFUSED=""
CLAIM_RESERVED_LABEL=""
CLAIM_TRIAGE_SKIP=""
claim_ok() {
  local project="$1" issue="$2" repo="$(project_repo "$1")" fresh state labels events l
  CLAIM_REFUSED=""
  CLAIM_RESERVED_LABEL=""
  CLAIM_TRIAGE_SKIP=""
  if ! fresh=$(gh api "repos/$repo/issues/$issue" --jq '{state, labels: [.labels[].name]}' 2>/dev/null) \
      || ! state=$(jq -er '.state' <<<"$fresh" 2>/dev/null) \
      || ! labels=$(jq -ec '.labels' <<<"$fresh" 2>/dev/null); then
    CLAIM_REFUSED="its labels could not be read again before the claim"
  elif [ "$state" != open ]; then
    CLAIM_REFUSED="it is $state"
  elif jq -e 'index("archon:in-progress")' <<<"$labels" >/dev/null; then
    CLAIM_REFUSED="it is already archon:in-progress"
  elif jq -e 'index("needs-author")' <<<"$labels" >/dev/null; then
    CLAIM_REFUSED="it waits on the author (needs-author)"
  elif jq -e 'index("archon:skipped")' <<<"$labels" >/dev/null; then
    events=""
    [ "${LACHESIS_PICKUP_ON:-0}" = 1 ] && { events=$(skip_label_events "$project" "$issue") || events=""; }
    if claim_factory_park "$project" "$issue" "$events"; then
      :
    elif claim_triage_skip "$events"; then
      CLAIM_TRIAGE_SKIP=1
    else
      CLAIM_REFUSED="it is labelled archon:skipped"
      CLAIM_RESERVED_LABEL="archon:skipped"
    fi
  fi
  if [ -z "$CLAIM_REFUSED" ]; then
    for l in "${HUMAN_LABELS[@]}"; do
      if jq -e --arg l "$l" 'index($l)' <<<"$labels" >/dev/null; then
        CLAIM_REFUSED="it carries the human-intent label $l"
        CLAIM_RESERVED_LABEL="$l"
        break
      fi
    done
  fi
  [ -z "$CLAIM_REFUSED" ] && return 0
  log "$project: #$issue — not claimed: $CLAIM_REFUSED (labels read again right before the claim)"
  return 1
}

# skip_label_events <project> <issue> — <issue>'s labeled/unlabeled events
# of archon:skipped and archon:triage-in-progress, oldest first, one
# {at, event, label, actor} object per line: the history claim_factory_park
# and claim_triage_skip read. Events come a page at a time, so readers look
# across every page's output, not inside one page's --jq.
skip_label_events() {
  gh api --paginate "repos/$(project_repo "$1")/issues/$2/events" \
    --jq '.[] | select((.event == "labeled" or .event == "unlabeled") and (.label.name == "archon:skipped" or .label.name == "archon:triage-in-progress")) | {at: .created_at, event, label: .label.name, actor: (.actor.login // "")}' 2>/dev/null
}

# claim_factory_park <project> <issue> <events> — true when <issue>'s
# archon:skipped is the factory's own park under Lachesis pickup (see
# claim_ok), from its skip_label_events. Label pickup re-queues a park only by
# removing archon:skipped, so there it is never one.
claim_factory_park() {
  local project="$1" issue="$2" events="$3" repo="$(project_repo "$1")" labeled parked
  labeled=$(jq -r 'select(.event == "labeled" and .label == "archon:skipped") | .at' <<<"$events" 2>/dev/null \
    | tail -n 1)
  [ -n "$labeled" ] || return 1
  parked=$(gh api --paginate "repos/$repo/issues/$issue/comments" \
    --jq '.[] | select((.body // "") | contains("\n\nParked as archon:skipped.")) | .created_at' 2>/dev/null \
    | tail -n 1)
  # A lookup that failed prints nothing, so it reads as the owner's label.
  [ -n "$parked" ] || return 1
  # ISO-8601 UTC timestamps compare as strings.
  [[ ! "$parked" < "$labeled" ]]
}

# claim_triage_skip <events> — true when the archon:skipped these
# skip_label_events show was added by the factory's own triage
# (archon-triage-issue) under Lachesis pickup (see claim_ok). Triage posts no
# comment with it, but its label step drops archon:triage-in-progress and adds
# archon:skipped as one actor within seconds, so the newest `labeled
# archon:skipped` directly follows that `unlabeled`, by the same actor, inside
# TRIAGE_SKIP_WINDOW_SECONDS. The actor alone cannot tell: under the owner
# fallback (gh-factory.sh) the factory acts as the owner's account. A label the
# owner adds, or adds again, has no such predecessor; no events (a lookup that
# failed) read as the owner's label.
claim_triage_skip() {
  jq -se --argjson w "$TRIAGE_SKIP_WINDOW_SECONDS" '
    (map(.event == "labeled" and .label == "archon:skipped") | rindex(true)) as $i
    | $i != null and $i > 0
      and (.[$i - 1] as $t | .[$i] as $s
           | $t.event == "unlabeled" and $t.label == "archon:triage-in-progress"
             and $t.actor == $s.actor
             and ($s.at | fromdateiso8601) - ($t.at | fromdateiso8601) <= $w)' \
    <<<"$1" >/dev/null 2>&1
}

# claim_release_triage_skip <project> <issue> — remove the factory triage's
# archon:skipped from <issue> (claim_triage_skip) and say why on the issue and
# in Lachesis, so the run claimed next ends in its settle's close, question or
# release. Removed rather than claimed past, so any later archon:skipped is a
# new `labeled` event read on its own. False when the label could not be
# removed.
claim_release_triage_skip() {
  local project="$1" issue="$2" repo="$(project_repo "$1")"
  gh issue edit "$issue" --repo "$repo" --remove-label "archon:skipped" >/dev/null 2>&1 || return 1
  gh issue comment "$issue" --repo "$repo" --body "The factory's own triage labelled this issue \`archon:skipped\`. While Lachesis orders the work that label is no one's decision, and it held this repository's pickup (alexsiri7/interstellarai.net#451). The factory removed it and runs the issue now; the run's outcome closes it with evidence, asks a question, or releases it. Add \`archon:skipped\` again to keep the factory off it.

<!-- lachesis:automated -->" >/dev/null 2>&1 \
    || log "$project: #$issue — could not comment on removing its triage archon:skipped"
  lachesis_note "$project" "$issue" "Removed the factory triage's archon:skipped from #$issue and launched it (#451)." \
    || log "$project: #$issue — could not record the note in Lachesis"
  log "$project: #$issue — archon:skipped was the factory triage's; removed it, claiming (#451)"
}

# --- Phase 2: pick up oldest queued issue per repo and fire archon ---
pick_and_fire() {
  local project="$1"

  # Fetch queued list once, reuse for count + pick.
  # Order among queued siblings is NOT a contract — if issue A must run before
  # issue B, declare A as a `blocked_by` dep of B. Don't rely on filing order,
  # issue number, or gh's list sort.
  local queued_json
  queued_json=$(gh issue list --repo "$(project_repo "$project")" --state open \
    --label "archon:queued" --limit 50 --json number,author,labels,title,body 2>/dev/null || echo "[]")
  queued_json=$(trust_filter_issues "$project" <<<"$queued_json")

  local -a candidates=()
  local num
  while IFS= read -r num; do
    [ -n "$num" ] && candidates+=("$num")
  done < <(echo "$queued_json" | jq -r '.[].number' 2>/dev/null)

  # GitHub's search index lags label writes, so an issue auto_queue or
  # promote_unblocked just flipped to archon:queued can still be missing from
  # the list above. Union in what this tick queued or the issue idles until the
  # next one (reli #1506 lost a 30-minute tick that way on 2026-09-14).
  for num in "${QUEUED_ISSUES[@]}" "${PROMOTED_ISSUES[@]}"; do
    printf '%s\n' "${candidates[@]}" | grep -qx "$num" || candidates+=("$num")
  done
  SUMMARY_QUEUED=${#candidates[@]}

  ship_slot_busy "$project" && return

  # First candidate whose thread is trusted end to end. Skip, never stop: an
  # issue a stranger commented on stays queued (owner ntfy'd once) without
  # wedging the rest of the queue behind it. The same for the ship circuit
  # breaker (lib/ship-breaker.sh): an issue whose recent runs keep failing is
  # parked for a human instead of relaunched, and the next candidate is tried.
  # And for the blocker gate (#306): an issue under an hour past a blocked
  # verdict, or with open blockers its labels missed (a sub-issue or a body
  # naming one added after it was queued, a cross-repo dependency), stays
  # queued and is checked again next tick; a body-named blocker is recorded as
  # a native dependency (gh_depend_body_blockers).
  local issue="" cand rc blockers body cover cover_pr cover_mode
  for cand in "${candidates[@]}"; do
    if ! trust_comments_ok "$project" issue "$cand"; then
      log "$project: #$cand has comments by untrusted authors (or they could not be read) — not starting archon on it"
      continue
    fi
    rc=0; blocked_verdict_recent "$project" "$cand" || rc=$?
    if [ "$rc" = 0 ]; then
      log "$project: #$cand — blocked verdict less than an hour old, not relaunching yet"
      continue
    elif [ "$rc" = 2 ]; then
      log "$project: #$cand — could not read its comments; not launching blind"
      continue
    fi
    # A candidate unioned in above is missing from queued_json: read its body.
    if ! body=$(jq -er --argjson n "$cand" 'first(.[] | select(.number == $n) | .body // "")' <<<"$queued_json" 2>/dev/null) \
        && ! body=$(gh issue view "$cand" --repo "$(project_repo "$project")" --json body 2>/dev/null | jq -er '.body // ""'); then
      log "$project: #$cand — could not read its body; not launching blind"
      continue
    fi
    rc=0; blockers=$(launch_blockers "$project" "$cand" "$body") || rc=$?
    if [ "$rc" = 0 ]; then
      log "$project: #$cand — open blockers ($(blocker_refs "$project" <<<"$blockers")), not launching"
      gh_depend_body_blockers "$project" "$cand" "$blockers"
      SUMMARY_BLOCKED=$((SUMMARY_BLOCKED + 1))
      continue
    elif [ "$rc" = 2 ]; then
      log "$project: #$cand — could not read its blockers; not launching blind"
      continue
    fi
    rc=0; cover=$(covering_pr "$project" "$cand") || rc=$?
    if [ "$rc" = 0 ]; then
      read -r cover_pr cover_mode <<<"$cover"
      claim_ok "$project" "$cand" || continue
      hold_covered "$project" "$cand" "$cover_pr" "$cover_mode"
      continue
    elif [ "$rc" = 2 ]; then
      log "$project: #$cand — could not read its open PRs; not launching blind"
      continue
    elif [ "$rc" = 3 ]; then
      log "$project: #$cand — could not read the run list to check PR #$cover; not launching blind"
      continue
    fi
    rc=0; ship_breaker_check "$project" "$cand" || rc=$?
    if [ "$rc" = 1 ]; then
      log "$project: #$cand — parked by the ship circuit breaker, not relaunching"
      continue
    elif [ "$rc" != 0 ]; then
      log "$project: #$cand — could not read its run history from the archon DB ($(ship_breaker_db)); not launching blind"
      continue
    fi
    # Last: the labels as they are now, not as the queued listing saw them.
    claim_ok "$project" "$cand" || continue
    issue="$cand"
    break
  done

  if [ -z "$issue" ]; then
    return  # nothing queued; SUMMARY_ACTION stays "none"
  fi

  fire_ship "$project" "$issue"
}

# --- Phase 2 (Lachesis pickup): launch the issue Lachesis orders first ---
# Replaces auto_queue, promote_unblocked and pick_and_fire while the owner's
# LACHESIS_PICKUP switch is on (lib/lachesis.sh). next_issue is asked once per
# tick, across every registered repo: it returns the issue to work first and,
# under also_eligible, the best issue of each other repo, in backlog order
# (interrupt, security, focus, active milestone, age), filtered for readiness,
# in-progress, needs-author, sprint budget and pace. Its blocker filter misses
# sub-issues and blockers in other repositories, so the offered issue's blockers
# are checked again before launch and, when open, recorded so next_issue stops
# offering it (lachesis_hold_blocked); an issue under an hour past a blocked
# verdict is not relaunched either (#306).
# Each repo with a free slot (ship_slot_busy) launches its own entry. Labels gate only the claim
# (claim_ok), and an entry reserved for the owner (a human-intent label or
# the owner's archon:skipped), or whose triage archon:skipped could not be
# removed, hands the repo's pickup to the next issue in its backlog
# (lachesis_fall_through). Every wait
# for the author is a Lachesis question, which labels the issue needs-author so
# next_issue passes over it: a stranger's issue or comment (prompt-injection
# gate, lib/trust.sh) and a ship circuit-breaker park. A settle question whose
# close or dependency default was taken is acted on instead of launched
# (settle_defaulted).
LACHESIS_NEXT_JSON=""
LACHESIS_NEXT_STATE=""   # "" not asked yet this tick, ok, failed

# lachesis_next_fetch — next_issue into LACHESIS_NEXT_JSON, once per tick.
lachesis_next_fetch() {
  case "$LACHESIS_NEXT_STATE" in
    ok) return 0 ;;
    failed) return 1 ;;
  esac
  if LACHESIS_NEXT_JSON=$(lachesis_call next_issue '{}') \
      && jq -e 'has("reason")' <<<"$LACHESIS_NEXT_JSON" >/dev/null 2>&1; then
    LACHESIS_NEXT_STATE=ok
    lachesis_next_record ok
    log "Lachesis next_issue: $(jq -r '.explanation // .reason' <<<"$LACHESIS_NEXT_JSON")"
    return 0
  fi
  LACHESIS_NEXT_STATE=failed
  # pipeline-health and pipeline-status report a streak of these as a failure.
  lachesis_next_record failed
  log "Lachesis next_issue could not be read — no pickup this tick"
  return 1
}

LACHESIS_QUESTIONS_JSON=""
LACHESIS_QUESTIONS_STATE=""   # "" not asked yet this tick, ok, failed

# lachesis_questions_fetch — list_open_questions into LACHESIS_QUESTIONS_JSON,
# once per tick (recheck_owner_conditions, lachesis_question_open).
lachesis_questions_fetch() {
  case "$LACHESIS_QUESTIONS_STATE" in
    ok) return 0 ;;
    failed) return 1 ;;
  esac
  if LACHESIS_QUESTIONS_JSON=$(lachesis_call list_open_questions '{}'); then
    LACHESIS_QUESTIONS_STATE=ok
    return 0
  fi
  LACHESIS_QUESTIONS_STATE=failed
  log "Lachesis list_open_questions could not be read this tick"
  return 1
}

# lachesis_questions_blocking <repo> <issue> — the fetched open questions in
# <repo> that block <issue>, one JSON record per line. Lachesis's question
# records carry repo_name (lachesis mcp/db.py _QUESTION_COLUMNS), not the repo
# key its next_issue answer uses.
lachesis_questions_blocking() {
  jq -c --arg repo "$1" --argjson n "$2" '
    if type == "array" then .[] else . end
    | select((.repo_name // "" | ascii_downcase) == ($repo | ascii_downcase)
             and ((.blocks // []) | index($n)) != null)' <<<"$LACHESIS_QUESTIONS_JSON" 2>/dev/null
}

# lachesis_question_open <project> <issue> — 0 when an open Lachesis question
# blocks <issue>, 1 when none does, 2 when the open questions cannot be read.
lachesis_question_open() {
  lachesis_questions_fetch || return 2
  [ -n "$(lachesis_questions_blocking "$(project_repo "$1")" "$2")" ]
}

# lachesis_issue_for <project> — the issue next_issue offers on <project>, if any.
lachesis_issue_for() {
  jq -r --arg repo "$(project_repo "$1")" '
    ([.issue // empty] + (.also_eligible // []))
    | map(select((.repo // "" | ascii_downcase) == ($repo | ascii_downcase)))
    | .[0].number // empty' <<<"$LACHESIS_NEXT_JSON" 2>/dev/null
}

# lachesis_why_none <project> — why next_issue offers <project> nothing: the
# repo's own outcome under .repos (a repo with every issue parked says so), not
# the whole answer's reason, which another repo's blocked or selected issue
# decides. A Lachesis answering .repos without the repo has not registered it;
# one answering no .repos at all falls back to the whole answer's reason.
lachesis_why_none() {
  jq -r --arg repo "$(project_repo "$1")" '
    if has("repos") then
      ((.repos | to_entries
        | map(select((.key | ascii_downcase) == ($repo | ascii_downcase))) | .[0].value)
       // null) as $own
      | if $own == null then "not registered with Lachesis"
        else "\($own.reason)" + (if $own.explanation then " — \($own.explanation)" else "" end)
        end
    else .reason end' <<<"$LACHESIS_NEXT_JSON" 2>/dev/null
}

lachesis_pick() {
  local project="$1" issue rc

  ship_slot_busy "$project" && return
  if ! lachesis_next_fetch; then
    SUMMARY_NOTE="Lachesis unavailable"
    return
  fi
  issue=$(lachesis_issue_for "$project")
  if [ -z "$issue" ]; then
    SUMMARY_NOTE="Lachesis offers nothing here: $(lachesis_why_none "$project")"
    lachesis_pickup_record "$project" idle
    return
  fi
  SUMMARY_QUEUED=1

  rc=0; lachesis_try "$project" "$issue" || rc=$?
  [ "$rc" = 2 ] && { rc=0; lachesis_fall_through "$project" "$issue" || rc=$?; }
  if [[ "$SUMMARY_ACTION" == "pickup #"* ]]; then
    lachesis_pickup_record "$project" picked
  elif [ "$rc" = 3 ]; then
    lachesis_pickup_record "$project" refused "$SUMMARY_NOTE"
  elif [ "$rc" = 4 ]; then
    lachesis_pickup_record "$project" idle
  fi
}

# lachesis_hold_untrusted <project> <issue> <key> <what> <question> <context> —
# hold <issue> on a trust gate with a question for the author, asked once
# (lachesis_ask_once). Once nothing blocking the issue is open in Lachesis the
# question was answered while its cause remains, and next_issue offers the
# issue every tick, holding the repo's pickup on it with nothing open: it is
# asked again, and needs-author moves pickup past it (#433).
lachesis_hold_untrusted() {
  local project="$1" issue="$2" key="$3" what="$4" question="$5" context="$6"
  local marker rc again=""
  marker=$(lachesis_ask_marker "$project" "$issue" "$key")
  if [ -e "$marker" ]; then
    rc=0; lachesis_question_open "$project" "$issue" || rc=$?
    case "$rc" in
      0) log "$project: #$issue — $what, waiting on the author in Lachesis"; return ;;
      2) log "$project: #$issue — $what; could not read Lachesis's open questions, not asking again this tick"; return ;;
    esac
    rm -f "$marker"
    again=1
    question="$question It was asked before and answered (or its default taken), but the cause is still there."
  fi
  if ! lachesis_ask_once "$project" "$issue" "$key" "$question" "$context"; then
    log "$project: #$issue — $what; could not record the question in Lachesis"
  elif [ -n "$again" ]; then
    log "$project: #$issue — $what, still so after its question was answered; asked again in Lachesis"
  else
    log "$project: #$issue — $what, waiting on the author in Lachesis"
  fi
}

# lachesis_claim_ok <project> <issue> — claim_ok with lachesis_try's codes: 2
# when <issue> is reserved for the owner (CLAIM_RESERVED_LABEL), 3 when it is
# refused otherwise.
lachesis_claim_ok() {
  claim_ok "$1" "$2" && return
  SUMMARY_NOTE="#$2 not claimed: $CLAIM_REFUSED"
  [ -n "$CLAIM_RESERVED_LABEL" ] && return 2
  return 3
}

# lachesis_try <project> <issue> — launch <issue> unless a check holds it. 0
# when it launched or a check held it, 2 when it was passed over — reserved
# for the owner (CLAIM_RESERVED_LABEL), covered by an open PR (or a live run on
# a spec-change/ PR), or its triage archon:skipped could not be removed (read
# again next tick) — 3 when it was refused otherwise or waits for screening.
lachesis_try() {
  local project="$1" issue="$2" view rc cover cover_pr cover_mode

  # The issue itself: a stranger's, or a bridge's with a legacy
  # needs-owner-review hold, waits for the owner to vet it (archon:approved
  # releases it); a bridge issue not yet screened waits for lib/screen.sh,
  # which runs every tick and never holds for the owner. Screening leaves
  # human-intent labels alone, so an unscreened issue reserved for the owner is
  # passed over here: it would wait forever (#592).
  if ! view=$(gh issue view "$issue" --repo "$(project_repo "$project")" \
      --json number,author,labels,title,body 2>/dev/null); then
    log "$project: #$issue — could not read the issue; not starting archon this tick"
    return
  fi
  if [ "$(jq -s '.' <<<"$view" | trust_filter_issues "$project" | jq 'length' 2>/dev/null)" != 1 ]; then
    if ! trust_issue_ok "$(jq -r '.author.login // ""' <<<"$view")" \
        || jq -e --arg held "$TRUST_HELD_LABEL" '[.labels[]?.name] | index($held)' <<<"$view" >/dev/null 2>&1; then
      lachesis_hold_untrusted "$project" "$issue" untrusted-issue "untrusted or held issue" \
        "The factory will not start archon on #$issue: it was filed by an author outside the trusted list, or carries a needs-owner-review hold from before screening stopped holding issues. Vet it, label it archon:approved if it is safe to work, or close it; then answer this question." \
        "Untrusted text is never handed to archon (prompt injection), whatever Lachesis's order says."
      return
    fi
    lachesis_claim_ok "$project" "$issue" || return
    log "$project: #$issue — waiting for screening before archon may start on it"
    SUMMARY_NOTE="#$issue waits for screening"
    return 3
  fi

  rc=0; trust_comments_ok "$project" issue "$issue" || rc=$?
  if [ "$rc" = 1 ]; then
    lachesis_hold_untrusted "$project" "$issue" untrusted-comment "comments by untrusted authors" \
      "The factory will not start archon on #$issue: its thread has comments by authors outside the trusted list. Delete them if they should not steer the work, then answer this question." \
      "Untrusted text is never handed to archon (prompt injection). Hiding a comment is not enough: the API still returns it."
    return
  elif [ "$rc" != 0 ]; then
    log "$project: #$issue — could not read its comments; not starting archon this tick"
    return
  fi

  settle_defaulted "$project" "$issue" && return

  rc=0; blocked_verdict_recent "$project" "$issue" || rc=$?
  if [ "$rc" = 0 ]; then
    log "$project: #$issue — blocked verdict less than an hour old, not relaunching yet"
    SUMMARY_NOTE="#$issue waits an hour after its blocked verdict"
    return
  elif [ "$rc" = 2 ]; then
    log "$project: #$issue — could not read its comments; not launching blind"
    return
  fi
  local blockers
  rc=0; blockers=$(launch_blockers "$project" "$issue" "$(jq -r '.body // ""' <<<"$view")") || rc=$?
  if [ "$rc" = 0 ]; then
    lachesis_hold_blocked "$project" "$issue" "$blockers"
    SUMMARY_NOTE="#$issue blocked by $(blocker_refs "$project" <<<"$blockers")"
    return
  elif [ "$rc" = 2 ]; then
    log "$project: #$issue — could not read its blockers; not launching blind"
    return
  fi

  rc=0; cover=$(covering_pr "$project" "$issue") || rc=$?
  if [ "$rc" = 0 ]; then
    read -r cover_pr cover_mode <<<"$cover"
    lachesis_claim_ok "$project" "$issue" || return
    hold_covered "$project" "$issue" "$cover_pr" "$cover_mode"
    return 2
  elif [ "$rc" = 2 ]; then
    log "$project: #$issue — could not read its open PRs; not launching blind"
    return
  elif [ "$rc" = 3 ]; then
    log "$project: #$issue — could not read the run list to check PR #$cover; not launching blind"
    return
  fi

  rc=0; SHIP_BREAKER_ASK=lachesis_ask ship_breaker_check "$project" "$issue" || rc=$?
  if [ "$rc" = 1 ]; then
    log "$project: #$issue — parked by the ship circuit breaker, not relaunching"
    return
  elif [ "$rc" != 0 ]; then
    log "$project: #$issue — could not read its run history from the archon DB ($(ship_breaker_db)); not launching blind"
    return
  fi

  # Last: next_issue passes over archon:in-progress and needs-author only, so
  # archon:skipped and the human-intent labels (and every label added since
  # the view above) are checked here. The owner's archon:skipped or a
  # human-intent label sends pickup on down the backlog
  # (lachesis_fall_through); the factory triage's archon:skipped is removed
  # and the issue claimed (#451).
  lachesis_claim_ok "$project" "$issue" || return
  if [ -n "$CLAIM_TRIAGE_SKIP" ] && ! claim_release_triage_skip "$project" "$issue"; then
    log "$project: #$issue — not claimed: its archon:skipped from the factory's triage could not be removed"
    SUMMARY_NOTE="#$issue not claimed: its triage archon:skipped could not be removed"
    CLAIM_RESERVED_LABEL="archon:skipped"
    return 2
  fi
  issue_size_ensure "$project" "$issue" <<<"$view"
  fire_ship "$project" "$issue"
}

# lachesis_fall_through <project> <offered> — past <offered>, which claim_ok
# reserved for the owner (a human-intent label or the owner's archon:skipped),
# covering_pr held for an open PR (or a live run on a spec-change/ PR),
# or whose triage archon:skipped could not be removed this tick, tries the next issues of Lachesis's own
# backlog order (get_backlog), in the same tick. Lachesis does not know these
# labels, so next_issue offers <offered> again every tick, and without this
# nothing behind it ever ran (#428, #451). Skipped as next_issue skips them: issues
# in progress, waiting on the author or blocked; and, from one listing of the
# repo's labels, those with a human-intent label (claim_ok's fresh read still
# gates each one tried; a listed archon:skipped is tried, since only that read
# tells the owner's from the factory's). get_backlog does not apply next_issue's sprint
# budget, pace or estimate fit, which hold only non-security work: an offer
# that is not a security issue proves budget and pace admit work this tick,
# while past a security offer only security issues are taken. The walk stops
# at the first issue tried that is not passed over the way <offered> was:
# 0 when it launched, 3 when it was refused otherwise or held (the tick still
# ended on <offered>'s refusal), or when nothing past <offered> could be tried
# (the backlog unreadable, or eligible issues held for the budget's sake); 4
# when every issue left is passed over.
lachesis_fall_through() {
  local project="$1" offered="$2" repo="$(project_repo "$1")" label="$CLAIM_RESERVED_LABEL"
  local refused="$SUMMARY_NOTE" backlog listed lines kind n rc
  local -a walk=() reserved=("$offered") held=()
  if ! backlog=$(lachesis_call get_backlog "$(jq -nc --arg r "$repo" '{repo: $r}')" 2>/dev/null) \
      || ! listed=$(gh issue list --repo "$repo" --state open --limit 1000 --json number,labels 2>/dev/null) \
      || ! lines=$(lachesis_backlog_walk "$offered" "$listed" <<<"$backlog" 2>/dev/null); then
    log "$project: could not read the backlog; nothing past #$offered this tick"
    SUMMARY_NOTE="$refused; the backlog past it could not be read"
    return 3
  fi
  [ -n "$lines" ] && mapfile -t walk <<<"$lines"
  if [ "${walk[0]:-}" = missing ]; then
    log "$project: #$offered is not in Lachesis's backlog; nothing past it this tick"
    SUMMARY_NOTE="$refused; it is not in the backlog"
    return 3
  fi
  for kind in "${walk[@]}"; do
    n=${kind#*$'\t'} kind=${kind%%$'\t'*}
    case "$kind" in
      reserved) reserved+=("$n"); continue ;;
      held) held+=("#$n"); continue ;;
    esac
    log "$project: #$offered is passed over ($label); trying #$n, next in backlog order${reserved[1]:+ past $(( ${#reserved[@]} - 1 )) more reserved ($(printf '#%s ' "${reserved[@]:1}" | sed 's/ $//'))}"
    rc=0; SUMMARY_NOTE=""; lachesis_try "$project" "$n" || rc=$?
    case "$rc" in
      2) reserved+=("$n") ;;
      0) [[ "$SUMMARY_ACTION" == "pickup #"* ]] && return 0
         SUMMARY_NOTE="$refused; #$n past it is held${SUMMARY_NOTE:+ ($SUMMARY_NOTE)}"
         return 3 ;;
      *) return "$rc" ;;
    esac
  done
  if [ "${#held[@]}" -gt 0 ]; then
    log "$project: past security issue #$offered only security work is taken; ${#held[@]} eligible issues wait (${held[*]})"
    SUMMARY_NOTE="$refused; ${#held[@]} issues past it wait: only security work is taken past a security issue"
    return 3
  fi
  log "$project: every issue left is passed over: ${#reserved[@]} carry a human-intent label, an archon:skipped that stays on, or a covering PR ($(printf '#%s ' "${reserved[@]}" | sed 's/ $//'))"
  SUMMARY_NOTE="$refused; every issue left is passed over (${#reserved[@]})"
  return 4
}

# lachesis_backlog_walk <offered> <gh issue list json> < get_backlog — the
# issues past <offered> in backlog order, one `reserved|held|candidate<TAB>N`
# line each (see lachesis_fall_through), or `missing` when <offered> is not in
# the backlog. FastMCP returns the list either as one JSON array or as one
# JSON object per row, joined; both are read.
lachesis_backlog_walk() {
  jq -rs --argjson off "$1" --argjson listed "$2" --arg sec "$SECURITY_FINDING_LABEL" '
    [.[] | if type == "array" then .[] else . end] as $b
    | ($listed | map({key: (.number | tostring), value: [.labels[].name]}) | from_entries) as $l
    | ($b | map(select(.number == $off)) | .[0].position) as $p
    | ($l[$off | tostring] | if . == null then true else index($sec) != null end) as $sec_only
    | if $p == null then "missing" else
        $b | map(select(.position > $p and (.in_progress | not)
                        and (.waiting_on_author | not) and (.blocked | not)))
        | sort_by(.position)[]
        | $l[.number | tostring] as $ls
        | if $ls != null and any($ls[]; IN($ARGS.positional[])) then "reserved\t\(.number)"
          elif $sec_only and ($ls == null or ($ls | index($sec)) == null) then "held\t\(.number)"
          else "candidate\t\(.number)" end
      end' --args "${HUMAN_LABELS[@]}"
}

# gh_depend_body_blockers <project> <issue> <launch_blockers lines> — record
# <issue>'s body-named blockers, in any repository, as GitHub blocked_by links:
# the label queue's record of a dependency, as Lachesis's is for lachesis_pick
# (lachesis_hold_blocked). Sub-issues and native dependencies already are one,
# and a recorded blocker comes back as a native one, so nothing is posted twice.
gh_depend_body_blockers() {
  local project="$1" issue="$2" lines="$3" r n src id failed=""
  while IFS=$'\t' read -r r n src; do
    [ "$src" = body ] || continue
    if ! id=$(gh api "repos/$r/issues/$n" --jq .id 2>/dev/null) || ! [[ "$id" =~ ^[0-9]+$ ]] \
        || ! gh api --method POST "repos/$(project_repo "$project")/issues/$issue/dependencies/blocked_by" \
          -F issue_id="$id" >/dev/null 2>&1; then
      failed+=", $r#$n"
    fi
  done <<<"$lines"
  [ -z "$failed" ] \
    || log "$project: #$issue — could not record ${failed#, } as its blocked_by dependencies; tried again next tick"
}

# lachesis_hold_blocked <project> <issue> <launch_blockers lines> — record
# <issue>'s open blockers in Lachesis so next_issue stops offering it: one in
# this repo as a dependency (add_dependency), those in other repositories as
# one question waiting on them (ask_question waits_on), which Lachesis answers
# itself once they close. A native dependency in this repo is already one.
# They mirror links the owner made; nothing is asked of anyone.
lachesis_hold_blocked() {
  local project="$1" issue="$2" lines="$3" r n src failed="" recorded=0 refs this
  this=$(project_repo "$project")
  local -a cross=()
  while IFS=$'\t' read -r r n src; do
    if [ "${r,,}" != "${this,,}" ]; then
      cross+=("$r#$n")
    elif [ "$src" != dependency ]; then
      if lachesis_depend "$project" "$issue" "$n"; then recorded=1; else failed+=", add_dependency #$n"; fi
    fi
  done <<<"$lines"
  if [ "${#cross[@]}" -gt 0 ]; then
    if lachesis_wait_on "$project" "$issue" \
        "The factory will not start archon on #$issue: it waits on ${cross[*]}, still open. Lachesis releases it when they close. To run it sooner, remove them as its blockers (its relationships, sub-issues, or the line in its body naming them)." \
        "Checked before launch (#306): GitHub shows these open." "${cross[@]}"; then
      recorded=1
    else
      failed+=", ask_question waits_on ${cross[*]}"
    fi
  fi
  refs=$(blocker_refs "$project" <<<"$lines")
  log "$project: #$issue — open blockers ($refs), not launching"
  [ -n "$failed" ] \
    && log "$project: #$issue — could not record its blockers in Lachesis (${failed#, }); not launching, tried again next tick"
  [ "$recorded" = 1 ] || return 0
  local note="Not launched: open blockers $refs; recorded as dependencies or a waits_on question before launch (#306)."
  [ -n "$failed" ] && note+=" Not recorded, tried again next tick: ${failed#, }."
  lachesis_note "$project" "$issue" "$note" \
    || log "$project: #$issue — could not record the note in Lachesis"
}

# settle_defaulted <project> <issue> — true when it took the default of a
# settle question (lib/settle-ship-outcome.sh, #237) instead of a launch.
# Lachesis takes an unanswered question's default by posting "No answer came
# within the wait, so the default was taken: <default>" and releasing the
# issue; for a close or a dependency, launching would only pay for a run that
# reaches the same verdict. Only when that note is the newest comment: any
# later one is a person speaking. Only from a TRUSTED_AUTHORS account: anyone
# can comment the note (SEC-25, #493). A default to run it again needs nothing here.
# A close or dependency that fails launches nothing either; tried next tick.
settle_defaulted() {
  local project="$1" issue="$2" repo="$(project_repo "$1")" newest by body action blocker
  local re="<!-- archon-settle-default: ($SETTLE_DEFAULT_ACTION_RE) -->"
  newest=$(gh api --paginate "repos/$repo/issues/$issue/comments" \
    --jq '.[-1] // empty | "\(.user.login // "")\u001f\(.body | @json)"' 2>/dev/null \
    | tail -n 1) || return 1
  IFS=$'\x1f' read -r by body <<<"$newest"
  _trust_in_list "$by" "$TRUSTED_AUTHORS" || return 1
  body=$(jq -r . <<<"$body" 2>/dev/null) || return 1
  [[ "$body" == "No answer came within the wait, so the default was taken: "* && "$body" =~ $re ]] || return 1
  action="${BASH_REMATCH[1]}"
  case "$action" in
    close-*)
      if ! gh issue close "$issue" --repo "$repo" \
          --reason "$([ "$action" = close-not-planned ] && echo "not planned" || echo completed)" \
          --comment "Closed as archon:done: the factory's question went unanswered and its default was taken. Reopen and add archon:queued to run it again.

<!-- archon-settle-act: $action -->
<!-- lachesis:automated -->" >/dev/null 2>&1; then
        log "$project: #$issue — its question's default ($action) was taken, but the close failed; not launching"
        return 0
      fi
      gh issue edit "$issue" --repo "$repo" --remove-label "archon:skipped" \
          --remove-label "archon:in-progress" --add-label "archon:done" >/dev/null 2>&1 \
        || log "$project: #$issue — closed, but could not relabel archon:done" ;;
    depend-*)
      blocker="${action#depend-}"
      if ! lachesis_depend "$project" "$issue" "$blocker"; then
        log "$project: #$issue — its question's default ($action) was taken, but Lachesis did not record the dependency; not launching"
        return 0
      fi
      gh issue comment "$issue" --repo "$repo" --body "Recorded #$blocker as blocking this issue: the factory's question went unanswered and its default was taken. The factory runs it again once #$blocker closes.

<!-- archon-settle-act: $action -->
<!-- lachesis:automated -->" >/dev/null 2>&1 \
        || log "$project: #$issue — recorded the dependency, but could not post its comment; the default note stays newest, so the next tick records it again" ;;
  esac
  lachesis_note "$project" "$issue" "Took the unanswered question's default on #$issue: $action." \
    || log "$project: #$issue — could not record the note in Lachesis"
  log "$project: #$issue — took its question's default ($action) instead of a launch"
  SUMMARY_ACTION="settled #$issue (default taken)"
  return 0
}

# lachesis_may_triage — with Lachesis pickup on, triage spends the allowance
# too: only when next_issue answered and holds no work for budget or pace.
lachesis_may_triage() {
  [ "$LACHESIS_PICKUP_ON" = 1 ] || return 0
  lachesis_next_fetch || return 1
  case "$(jq -r '.reason' <<<"$LACHESIS_NEXT_JSON")" in
    budget_spent|over_pace) return 1 ;;
  esac
  return 0
}

# pipeline-health watches this script and pr-maintenance; this watches it back.
# 30: its cron period in minutes, keep in sync with ops/cron/crontab.
heartbeat_watch pipeline-health 30

for PROJECT in "${PROJECTS[@]}"; do
  SUMMARY_IN_PROGRESS=0
  SUMMARY_STALE=0
  SUMMARY_QUEUED=0
  SUMMARY_DEDUPED=0
  SUMMARY_SETTLED=0
  SUMMARY_ACTION="none"
  SUMMARY_NOTE=""

  ensure_labels "$PROJECT"
  dedupe_sentry "$PROJECT"
  settle_parked "$PROJECT"
  screen_bridge_issues "$PROJECT"
  trials_settle_project "$PROJECT"
  unstick_stale "$PROJECT"
  if [ "$LACHESIS_PICKUP_ON" = 1 ]; then
    lachesis_pick "$PROJECT"
  else
    auto_queue "$PROJECT"
    promote_unblocked "$PROJECT"
    pick_and_fire "$PROJECT"
  fi
  # Triage only runs when the fix queue is idle — it fills otherwise-empty ticks.
  [ "$SUMMARY_ACTION" = "none" ] && lachesis_may_triage && auto_triage "$PROJECT"

  summary="$PROJECT: queued=$SUMMARY_QUEUED blocked=$SUMMARY_BLOCKED in-progress=$SUMMARY_IN_PROGRESS stale=$SUMMARY_STALE promoted=$SUMMARY_PROMOTED deduped=$SUMMARY_DEDUPED settled=$SUMMARY_SETTLED action=$SUMMARY_ACTION"
  [ -n "$SUMMARY_NOTE" ] && summary="$summary ($SUMMARY_NOTE)"
  log "$summary"
done

log "Done"
