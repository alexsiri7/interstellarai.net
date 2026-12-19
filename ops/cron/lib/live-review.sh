#!/usr/bin/env bash
# Is pr-review-cron's archon-review still running, or paused, on a PR at a
# given head? (#464)
#
# pr-maintenance-cron.sh's correction loop waits for it rather than push over
# it (#336): publish-review refuses to post onto a head that moved under it,
# so a push here would waste that review round. ops-pr-review.sh waits for it
# rather than review or merge the same head unattended at the same time: its
# own "block" report, or a direct merge, must not race archon-review's own
# verdict at the same head — whichever posts last would otherwise silently
# decide for both, since a review report's "newest wins" (lib/review-report.sh)
# does not know which of two unattended reviewers is authoritative.
#
#   source "$SCRIPT_DIR/lib/archon-active-runs.sh"; archon_runs_snapshot
#   source "$SCRIPT_DIR/lib/merged-reviews.sh"   # ARCHON_REVIEW_WORKFLOWS_RE
#   source "$SCRIPT_DIR/lib/live-review.sh"
#   archon_review_live_at <repo_dir> <project> <pr> <sha>   # true or false
#
# A paused run has no live process and the run DB records no head, so the
# head is the one pr-review-cron last fired at: its pidfile's, or once
# reaped, the -reviewed.sha it leaves behind (it fires no new review while
# one is active). Without a run snapshot this tick a review at this head is
# presumed live, as pr_owned_by_live_run presumes a ship run is.

[ -n "${_LIVE_REVIEW_SH:-}" ] && return 0
_LIVE_REVIEW_SH=1

REVIEW_STATE_DIR="${REVIEW_STATE_DIR:-$HOME/.archon/state/pr-review}"

archon_review_live_at() {
  local repo_dir="$1" project="$2" pr="$3" sha="$4"
  local marker="$REVIEW_STATE_DIR/${project}-$pr" pid="" rsha
  { IFS=: read -r pid rsha < "$marker.pid"; } 2>/dev/null \
    || rsha=$(cat "$marker-reviewed.sha" 2>/dev/null) || return 1
  [ "$rsha" = "$sha" ] || return 1
  { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } && return 0
  archon_runs_known || return 0
  archon_run_active "$repo_dir" "$project" "$ARCHON_REVIEW_WORKFLOWS_RE" "#$pr([^0-9]|$)"
}
