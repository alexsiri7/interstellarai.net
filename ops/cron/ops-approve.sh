#!/usr/bin/env bash
# ops-approve.sh — the owner's one step: approve the next thing that waits for
# the owner. It merges it and, on the factory's own repo, makes it live.
#
#   ops/cron/ops-approve.sh              # show the next one, ask, do it
#   ops/cron/ops-approve.sh --list       # one line for everything that waits
#   ops/cron/ops-approve.sh --show       # show the next one, change nothing
#   ops/cron/ops-approve.sh --yes <sha>  # approve what --show showed, unasked:
#                                        # only while <sha> is still the next one's
#
# What waits, in this order:
#   1. ops/** commits on origin/main that are not live (ops-self-update.sh
#      holds them): someone merged them other than through this script.
#   2. The PRs ops-pr-review.sh and held-pr-review.sh left for the owner
#      (lib/owner-digest.sh), the longest waiting first. One that cannot merge
#      now (conflicts, checks not green, a draft) is passed over until it can.
#
# Approving a PR squash-merges exactly the head that was shown. On OPS_REPO
# ops-self-update.sh --approve-reviewed then makes that one commit live and
# installs ops/host when it changed. On another repo the merge is all there is;
# a branch GitHub wants up to date first is updated, and pr-maintenance merges
# it once its checks pass (lib/held-review.sh).
#
# Merging on GitHub is not an approval: the factory holds a token for the
# owner's account too, so only this script, run as asiri, counts.
#
# Everything a PR says is printed without control characters, so its text
# cannot hide part of the diff from the terminal.
#
# Exit: 0 approved, closed, or nothing waits; 1 not approved or failed.
set -uo pipefail

export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
# shellcheck source=lib/ci-skip.sh
source "$SCRIPT_DIR/lib/ci-skip.sh"
# shellcheck source=lib/owner-digest.sh
source "$SCRIPT_DIR/lib/owner-digest.sh"
# shellcheck source=lib/held-review.sh
source "$SCRIPT_DIR/lib/held-review.sh"

CHECKOUT="${OPS_CHECKOUT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
OPS_REPO="${OPS_REPO:-alexsiri7/interstellarai.net}"
STATE="${OPS_REVIEW_STATE:-$HOME/.local/state/archon-cron/ops-pr-review}"
OPS_SELF_UPDATE="${OPS_SELF_UPDATE:-$SCRIPT_DIR/ops-self-update.sh}"

usage() { echo "usage: $0 [--list | --show | --yes <40-hex sha>]" >&2; exit 2; }
MODE=ask WANT=""
case "${1:-}" in
  "") ;;
  --list|--show) [ $# -eq 1 ] || usage; MODE=${1#--} ;;
  --yes) [ $# -eq 2 ] && [[ "$2" =~ ^[0-9a-f]{40}$ ]] || usage; MODE=yes WANT=$2 ;;
  *) usage ;;
esac

die() { echo "$*" >&2; exit 1; }
# Tabs and newlines stay; every other control character goes.
plain() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

# wanted <sha> — under --yes, whether <sha> is what was asked for.
wanted() {
  [ "$MODE" != yes ] || [ "$1" = "$WANT" ] \
    || die "not approved: ${WANT:0:10} is not what waits next (${1:0:10} is). Run --show again."
}

# ---------------------------------------------------------------- 1. held update
if runas_archon; then
  git -C "$CHECKOUT" fetch -q origin main || die "git fetch failed in $CHECKOUT"
  TARGET=$(git -C "$CHECKOUT" rev-parse FETCH_HEAD) || exit 1
  if [ -n "$(git -C "$CHECKOUT" diff --name-only "HEAD...$TARGET" -- ops/)" ]; then
    echo "Merged but not live: ops/ changes on main up to $TARGET"
    git -C "$CHECKOUT" --no-pager log --format='  %h %s' "HEAD..$TARGET" -- ops/ | plain
    case "$MODE" in
      ask) exec "$OPS_SELF_UPDATE" --approve ;;
      yes) wanted "$TARGET"; exec "$OPS_SELF_UPDATE" --approve "$TARGET" ;;
      show)
        echo
        git -C "$CHECKOUT" --no-pager diff "HEAD...$TARGET" -- ops/ | plain
        printf '\nApprove with: %s --yes %s\n' "$0" "$TARGET"
        exit 0 ;;
    esac
  fi
fi

# ---------------------------------------------------------------- 2. waiting PRs
QUEUE=$(owner_queue)
if [ "$MODE" = list ]; then
  [ -n "$QUEUE" ] || { echo "Nothing waits for your approval."; exit 0; }
  while IFS=$'\t' read -r project pr _ ready title why day; do
    printf 'https://github.com/%s/pull/%s — %s\n    waiting since %s; why it needs the owner: %s\n' "$(project_repo "$project")" "$pr" "$title" "$day" "$why"
    [ "$ready" = ready ] || printf '    not ready to merge: %s\n' "$ready"
  done <<<"$QUEUE"
  exit 0
fi
NEXT=$(awk -F'\t' '$4 == "ready"' <<<"$QUEUE" | head -n 1)
if [ -z "$NEXT" ]; then
  if [ -n "$QUEUE" ]; then echo "Nothing can be approved right now; see --list for what is not ready."
  else echo "Nothing waits for your approval."; fi
  [ "$MODE" != yes ] || exit 1
  exit 0
fi
IFS=$'\t' read -r PROJECT PR SHA _ TITLE WHY _ <<<"$NEXT"
REPO="$(project_repo "$PROJECT")"
wanted "$SHA"

BODY=$(gh pr view "$PR" --repo "$REPO" --json body --jq '.body // ""') || die "could not read $REPO#$PR"
# GitHub refuses to render a very large diff; the PR must not block the queue.
if ! DIFF=$(gh pr diff "$PR" --repo "$REPO" 2>/dev/null); then
  DIFF=$(gh api --paginate "repos/$REPO/pulls/$PR/files" --jq '.[] | "\(.status) \(.filename) +\(.additions) -\(.deletions)"') \
    || die "could not read the diff of $REPO#$PR"
  DIFF="GitHub does not show this diff (too large). NOT SHOWN here; the files it changes:"$'\n'"$DIFF"
fi
# The diff above is the head's; make sure that head is still the reviewed one.
[ "$(gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid)" = "$SHA" ] \
  || die "$REPO#$PR moved while it was read; run this again."

if [ "$MODE" != yes ]; then
  printf '%s\nhttps://github.com/%s/pull/%s at %s\n\nWhy it needs you: %s\n\n' "$TITLE" "$REPO" "$PR" "$SHA" "$WHY"
  printf '%s\n' "$BODY" | plain | head -n 60
  printf '\n%s\n' "$DIFF" | plain
  if [ "$MODE" = show ]; then
    printf '\nApprove with: %s --yes %s\n' "$0" "$SHA"
    exit 0
  fi
  if [ "$REPO" = "$OPS_REPO" ]; then
    printf '\n%s\nThis merges it and makes it live: it runs as %s from cron, and ops/host changes are installed as root.\n' "$TITLE" "$(id -un)"
  else
    printf '\n%s\nThis merges it into %s.\n' "$TITLE" "$REPO"
  fi
  printf 'Approve? [y = yes, c = close the PR instead, anything else = leave it] '
  read -r answer || answer=""
  case "$answer" in
    y|Y) ;;
    c|C)
      gh pr close "$PR" --repo "$REPO" --comment "Closed by the owner."$'\n\n<!-- lachesis:automated -->' || exit 1
      owner_queue_drop "$PROJECT" "$PR"
      exit 0 ;;
    *) echo "left waiting"; exit 1 ;;
  esac
fi

# ops-pr-review.sh merges and releases under the same lock, so neither lands a
# commit between the other's merge and its release.
owner_merge_lock || die "ops-pr-review is merging right now; run this again in a minute."
if [ "$REPO" = "$OPS_REPO" ] && runas_archon; then
  git -C "$CHECKOUT" fetch -q origin main || die "git fetch failed in $CHECKOUT"
  [ -z "$(git -C "$CHECKOUT" diff --name-only HEAD...FETCH_HEAD -- ops/)" ] \
    || die "another ops/ change landed on main meanwhile; run this again."
fi

SUBJECT=$(ci_skip_clean_line "$TITLE")
if ! OUT=$(cd / && gh pr merge "$PR" --repo "$REPO" --squash --delete-branch --match-head-commit "$SHA" \
     --subject "${SUBJECT:-Merge pull request} (#$PR)" --body "$(strip_ci_skip_tokens "$BODY")" 2>&1); then
  if [ "$REPO" != "$OPS_REPO" ] \
     && [ "$(gh pr view "$PR" --repo "$REPO" --json mergeStateStatus --jq .mergeStateStatus)" = BEHIND ]; then
    # GitHub wants the branch up to date. Carry the approval to the updated
    # head only when that head is the approved one merged with its base.
    BASE_SHA=$(gh api "repos/$REPO/pulls/$PR" --jq .base.ref | xargs -I{} gh api "repos/$REPO/commits/{}" --jq .sha)
    gh api -X PUT "repos/$REPO/pulls/$PR/update-branch" -f expected_head_sha="$SHA" >/dev/null \
      || die "could not update the branch of $REPO#$PR"
    for _ in 1 2 3 4 5 6; do
      sleep "${OPS_APPROVE_POLL:-5}"
      NEW=$(gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid)
      [ "$NEW" = "$SHA" ] || break
    done
    PARENTS=$(gh api "repos/$REPO/commits/$NEW" --jq '[.parents[].sha] | join(" ")')
    [ -n "$BASE_SHA" ] && [ "$PARENTS" = "$SHA $BASE_SHA" ] \
      || die "$REPO#$PR is not just the approved change on its base after the update; it is reviewed again."
    LABEL=$(held_review_get "$PROJECT" "$PR" | cut -d' ' -f3); LABEL="${LABEL:-$TRUST_HELD_LABEL}"
    { held_review_set "$PROJECT" "$PR" "$NEW" approve "$LABEL" \
        && gh pr edit "$PR" --repo "$REPO" --add-label "$TRUST_APPROVED_LABEL" --remove-label "$LABEL" >/dev/null; } \
      || die "could not hand $REPO#$PR back to be merged"
    owner_queue_drop "$PROJECT" "$PR"
    echo "Approved. The branch was behind, so it was updated; pr-maintenance merges it once its checks pass."
    exit 0
  fi
  die "GitHub refused the merge of $REPO#$PR: $OUT"
fi
owner_queue_drop "$PROJECT" "$PR"

if [ "$REPO" = "$OPS_REPO" ] && runas_archon; then
  MERGE=$(gh pr view "$PR" --repo "$REPO" --json mergeCommit --jq .mergeCommit.oid)
  [[ "$MERGE" =~ ^[0-9a-f]{40}$ ]] || die "merged, but not live: could not read the merge commit. Run this again."
  # Until it is live, ops-pr-review.sh retries this release on every run.
  mkdir -p "$STATE" && echo "$MERGE $PR" > "$STATE/pending-approve"
  "$OPS_SELF_UPDATE" --approve-reviewed "$MERGE" || die "merged, but not live: see above. Run this again."
  rm -f "$STATE/pending-approve"
  echo "Approved, merged and live: $REPO#$PR"
else
  echo "Approved and merged: $REPO#$PR"
fi
LEFT=$(owner_queue | awk -F'\t' '$4 == "ready"' | grep -c '')
[ "$LEFT" -eq 0 ] || echo "$LEFT more can be approved: run this again."
exit 0
