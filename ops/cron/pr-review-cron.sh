#!/usr/bin/env bash
# pr-review-cron.sh — run every 5 minutes from cron.
# Fires archon-review against non-draft open PRs in managed repos, once per
# (repo, pr_number, head_sha), in a worktree cut from the PR's head branch.
# A PR that already has a review report is not reviewed from scratch: the review
# continues from that report, or is skipped when the report covers the head
# (lib/prior-review.sh).
# Each tick it also closes running or paused reviews whose PR has merged.
# Uses the user's Claude.ai subscription auth (same as issue-pickup-cron.sh /
# pr-maintenance-cron.sh); no Anthropic API key required.
#
# Crontab:
#   */5 * * * * <repo>/ops/cron/pr-review-cron.sh >> ~/.local/state/archon-cron/logs/pr-review.log 2>&1
#
# State (per PR):
#   ~/.archon/state/pr-review/${project}-${pr}.pid          — PID:SHA, in-flight
#   ~/.archon/state/pr-review/${project}-${pr}-reviewed.sha — last reviewed SHA
#
# Flow:
#   Tick A: PR has no reviewed.sha (or SHA changed) AND no live pid file → fire
#           archon, write pid file with $!:headSha.
#   Tick B: pid file exists → if PID still alive skip; if dead read SHA from
#           pid file, write to reviewed.sha, remove pid file.

set -uo pipefail

# Cron has a minimal PATH; prepend where archon / gh / bun live.
export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

# Bail early with a clear log line if a required tool is missing.
for tool in gh jq archon; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "$(date -Is) [pr-review] FATAL: '$tool' not in PATH ($PATH)" >&2
    exit 1
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
load_archon_projects DEFAULT_PROJECTS
# shellcheck source=lib/throttle.sh
source "$SCRIPT_DIR/lib/throttle.sh"
should_tick "pr-review" || exit 0
runas_may_launch "pr-review" || exit 0
# shellcheck source=lib/ship-breaker.sh
source "$SCRIPT_DIR/lib/ship-breaker.sh"
# shellcheck source=lib/quota-pause.sh
source "$SCRIPT_DIR/lib/quota-pause.sh"
# Every launch here is an archon run: none while the Claude account is rate
# limited. Reaping waits for the next tick; nothing it does is urgent.
quota_may_launch "pr-review" || exit 0
# shellcheck source=lib/archon-active-runs.sh
source "$SCRIPT_DIR/lib/archon-active-runs.sh"
archon_runs_snapshot
# shellcheck source=lib/merged-reviews.sh
source "$SCRIPT_DIR/lib/merged-reviews.sh"
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
# shellcheck source=lib/held-review.sh
source "$SCRIPT_DIR/lib/held-review.sh"
# shellcheck source=lib/prior-review.sh
source "$SCRIPT_DIR/lib/prior-review.sh"

BASE_DIR="${BASE_DIR:-/mnt/ext-fast}"
STATE_DIR="$HOME/.archon/state/pr-review"
# pr-maintenance-cron.sh's per-PR markers (read only: <project>-<pr>.corrected).
MAINTENANCE_STATE_DIR="$HOME/.archon/state/pr-maintenance"
LOG_PREFIX="[pr-review]"
mkdir -p "$STATE_DIR"

# The review workflow set unanchored, for matching inside a command line.
review_workflows=${ARCHON_REVIEW_WORKFLOWS_RE#^}
review_workflows=${review_workflows%$}

PROJECTS=("${DEFAULT_PROJECTS[@]}")
[ $# -gt 0 ] && PROJECTS=("$@")

log() { echo "$(date -Is) $LOG_PREFIX $*"; }

# reap_finished: for this project, sweep any stale pid-files whose PID has
# exited. When a PID is dead, record the SHA we were reviewing as the
# "reviewed" SHA so the same head doesn't get re-fired. Best-effort —
# archon's own logfile captures the actual review result.
reap_finished() {
  local project="$1"
  shopt -s nullglob
  local pidfile
  for pidfile in "$STATE_DIR/${project}"-*.pid; do
    local base pr_num pid sha
    base=$(basename "$pidfile" .pid)
    pr_num="${base#${project}-}"
    # Only accept numeric PR suffix — guards against stray files.
    [[ "$pr_num" =~ ^[0-9]+$ ]] || continue

    IFS=: read -r pid sha < "$pidfile" 2>/dev/null || continue
    [ -n "${pid:-}" ] || { rm -f "$pidfile"; continue; }

    if kill -0 "$pid" 2>/dev/null; then
      continue  # still running
    fi

    if [ -n "${sha:-}" ]; then
      echo "$sha" > "$STATE_DIR/${project}-${pr_num}-reviewed.sha"
      log "$project: PR #$pr_num — archon finished (pid $pid), recorded SHA ${sha:0:10}"
    else
      log "$project: PR #$pr_num — archon finished (pid $pid) with no SHA record"
    fi
    rm -f "$pidfile"
  done
  shopt -u nullglob
}

# corrected_since <project> <pr> <headRefOid> — true when pr-maintenance-cron
# launched a review correction for this PR at an earlier head: the current head
# may be that correction's push, which no ship run reviewed.
corrected_since() {
  local marker="$MAINTENANCE_STATE_DIR/$1-$2.corrected" corrected
  corrected=$(cat "$marker" 2>/dev/null) || return 1
  [ -n "$corrected" ] && [ "$corrected" != "$3" ]
}

# process_project: list open PRs, filter to non-draft, and for each decide
# whether to skip (already-reviewed / in-flight / running-archon) or fire.
process_project() {
  local project="$1"
  local repo_dir="$BASE_DIR/$project"

  if [ ! -d "$repo_dir/.git" ]; then
    log "$project: no repo at $repo_dir, skipping"
    return
  fi

  local prs_json all_json
  all_json=$(gh pr list --repo "alexsiri7/$project" --state open \
    --json number,headRefOid,headRefName,baseRefName,mergeStateStatus,isDraft,labels,updatedAt,author,isCrossRepository --limit 50 2>/dev/null || echo "[]")

  local n_open n_nondraft n_trusted
  n_open=$(echo "$all_json" | jq 'length' 2>/dev/null || echo 0)
  n_nondraft=$(echo "$all_json" | jq '[.[] | select(.isDraft == false)] | length' 2>/dev/null || echo 0)
  # Only PRs archon may read (lib/trust.sh `full`): the review is a Claude
  # session that reads the PR's title, body, diff and comments. Fork PRs and
  # strangers' PRs are dropped (owner ntfy'd once); merge-only bots' PRs
  # (dependabot) are dropped silently — pr-maintenance merges them on green CI.
  prs_json=$(trust_filter_prs "$project" full <<<"$all_json")
  n_trusted=$(echo "$prs_json" | jq '[.[] | select(.isDraft == false)] | length' 2>/dev/null || echo 0)

  local reviewed=0 skipped_running=0 fired=0 in_flight=0 held=0 untrusted_comments=0 ship_merging=0 covered=0

  # Third column: "true" when the PR carries the `hold` label (see
  # pr-maintenance-cron.sh) or needs-owner-review (the trust gate parked it)
  # — a held PR gets no automated review either.
  # Fourth column: "true" for a CLEAN archon-ship PR. The ship run reviewed it
  # itself before flipping it ready, and pr-maintenance merges it on its next
  # tick: a review fired now only races that merge. A head pushed after a
  # review correction (corrected_since) is reviewed like any other, and so is
  # one pr-maintenance leaves for a human (runas_merge_blocked): no merge comes,
  # and a head pushed since the ship run (a rebase) was reviewed by nobody. A PR
  # whose files cannot be listed counts as left: pr-maintenance will not merge
  # it either, and a diff too large for GitHub to serve fails every tick.
  # Fifth column: the PR's base branch. Sixth: its head branch, which the
  # review's worktree is cut from. Git branch names cannot contain spaces.
  local rows
  rows=$(echo "$prs_json" | jq -r --arg held "$TRUST_HELD_LABEL" '.[] | select(.isDraft == false) | "\(.number) \(.headRefOid) \((.labels // []) | map(.name) | (index("hold") or index($held))) \(.mergeStateStatus == "CLEAN" and ((.headRefName // "") | startswith("archon/task-archon-ship-"))) \(.baseRefName // "main") \(.headRefName)"' 2>/dev/null || true)

  while IFS=' ' read -r pr_num sha on_hold ship_clean base_ref head_ref; do
    [ -z "${pr_num:-}" ] && continue

    if [ "${on_hold:-false}" = "true" ]; then
      held=$((held + 1))
      log "$project: PR #$pr_num is on hold — skipping"
      continue
    fi

    # held-pr-review.sh handed it back at this head: its approval is what
    # Phase 1 merges, its block report what Phase 2 corrects. A report fired
    # now would land over it.
    if held_review_at_head "$project" "$pr_num" "$sha"; then
      held=$((held + 1))
      log "$project: PR #$pr_num — reviewed by held-pr-review at this head, skipping"
      continue
    fi

    if [ "${ship_clean:-false}" = "true" ] && ! corrected_since "$project" "$pr_num" "$sha" \
        && ! runas_merge_blocked "$project" "$pr_num" >/dev/null; then
      ship_merging=$((ship_merging + 1))
      log "$project: PR #$pr_num is a CLEAN archon-ship PR, reviewed by its run and about to merge — skipping"
      continue
    fi

    local pidfile="$STATE_DIR/${project}-${pr_num}.pid"
    local reviewed_file="$STATE_DIR/${project}-${pr_num}-reviewed.sha"

    # Still-running (reaped above or just fired) → skip
    if [ -f "$pidfile" ]; then
      in_flight=$((in_flight + 1))
      continue
    fi

    # Already reviewed at this SHA → skip.
    if [ -f "$reviewed_file" ] && [ "$(cat "$reviewed_file" 2>/dev/null)" = "$sha" ]; then
      reviewed=$((reviewed + 1))
      continue
    fi

    # Dedupe against a live archon process for THIS repo + PR. Anchor on the
    # project name inside the command line (cd "$repo_dir" puts the project
    # slug in the process's cwd/command) and on "#$pr_num" to be precise.
    if pgrep -fa "archon workflow run $review_workflows" 2>/dev/null \
         | grep -E "(^|[[:space:]=/])$project([[:space:]/]|\$)" \
         | grep -qE "#${pr_num}\\b"; then
      skipped_running=$((skipped_running + 1))
      continue
    fi
    # Parked-run guard: DB-active run (running or paused) for this repo + PR.
    if archon_run_active "$repo_dir" "$project" "$ARCHON_REVIEW_WORKFLOWS_RE" "#${pr_num}([^0-9]|$)"; then
      skipped_running=$((skipped_running + 1))
      continue
    fi

    # Last gate before archon reads the thread: every comment and review on
    # it must be by a trusted author (a stranger may comment on a trusted PR).
    if ! trust_comments_ok "$project" pr "$pr_num"; then
      untrusted_comments=$((untrusted_comments + 1))
      continue
    fi

    # What the PR's last review already covers (lib/prior-review.sh).
    local plan
    local -a prior_input=()
    # </dev/null: nothing it runs may read the PR rows this loop is fed.
    plan=$(prior_review_plan "$project" "$pr_num" "$sha" "$base_ref" "$head_ref" </dev/null)
    case "$plan" in
      "skip "*)
        covered=$((covered + 1))
        echo "$sha" > "$reviewed_file"
        log "$project: PR #$pr_num — no review at ${sha:0:10}: ${plan#skip }"
        continue
        ;;
      "continue "*) prior_input=(--input "prior_report=${plan#continue }") ;;
    esac

    # Fire archon. --base makes archon fetch the PR's branch and cut the
    # review's fresh worktree from origin/<head>, so the review sees the PR's
    # head rather than main (#227). --branch <head> would collide with the
    # ship run's registered worktree for that branch, and --from <sha> needs a
    # commit archon's clone may not have fetched.
    (
      cd "$repo_dir" || exit 1
      mkdir -p .archon-logs
      local logf=".archon-logs/pr-review-${pr_num}-$(date +%Y%m%d-%H%M%S).log"
      CLAUDECODE=0 nohup archon workflow run archon-review --base "$head_ref" --input "scope=${pr_num}" "${prior_input[@]}" "review PR #${pr_num}" \
        >"$logf" 2>&1 &
      disown
      echo "$!:$sha" > "$STATE_DIR/${project}-${pr_num}.pid"
      echo "LAUNCHED pid=$! log=$logf"
    ) > /tmp/.pr-review-fire.$$ 2>&1
    local fire_rc=$?
    local fire_out
    fire_out=$(cat /tmp/.pr-review-fire.$$ 2>/dev/null || true)
    rm -f /tmp/.pr-review-fire.$$
    if [ "$fire_rc" -eq 0 ] && echo "$fire_out" | grep -q '^LAUNCHED '; then
      fired=$((fired + 1))
      log "$project: PR #$pr_num — fired archon-review at SHA ${sha:0:10} from ${head_ref}, ${plan:-full} (${fire_out#LAUNCHED })"
    else
      log "$project: PR #$pr_num — failed to launch archon: $fire_out"
    fi
  done <<< "$rows"

  log "$project: $n_open open, $n_nondraft non-draft, $((n_nondraft - n_trusted)) not-for-archon (untrusted or merge-only author), $untrusted_comments untrusted-comments, $reviewed reviewed-at-this-SHA, $in_flight in-flight, $skipped_running skipped-running, $held on-hold, $ship_merging ship-merging, $fired fired, $covered already-covered"
}

# close_merged_reviews runs first: a PR merged by any route since the last tick
# leaves its review spending budget or parked waiting to page the owner.
for PROJECT in "${PROJECTS[@]}"; do
  close_merged_reviews "$BASE_DIR/$PROJECT" "$PROJECT"
  reap_finished "$PROJECT"
  process_project "$PROJECT"
done

log "Done"
