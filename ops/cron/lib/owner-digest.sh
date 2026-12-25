#!/usr/bin/env bash
# The owner's queue: every PR the factory's reviewers leave for the owner, and
# one ntfy at a time about the next one (#267).
#
# held-pr-review.sh and ops-pr-review.sh add a PR here when only the owner may
# merge it: the access review (lib/access-review.sh) says it gives access or
# weakens a check, it is too large to review automatically, its text names a
# precondition only the owner can meet, or it is built from a public form's text. The owner's only step is ops-approve.sh, which takes them
# one by one. A waiting PR blocks nothing but itself.
#
#   source "$SCRIPT_DIR/lib/owner-digest.sh"
#   owner_digest_add <project> <pr> <sha> <title> <verdict>
#   owner_queue                       # what waits, the longest waiting first
#   owner_queue_drop <project> <pr>
#   owner_queue_notify                # end of every reviewer run
#   owner_merge_lock                  # held until the caller exits or unlocks
#
# State in OWNER_DIGEST_STATE:
#   pending/<project>-<pr>  {project, pr, sha, title, verdict, since}, one JSON
#                           line; `since` survives a new head of the same PR
#   notified                "<project>-<pr> <week>": the last ntfy sent
#   filed                   left by the weekly digest issue this replaced; the
#                           issue it names is closed once

[ -n "${_OWNER_DIGEST_SH:-}" ] && return 0
_OWNER_DIGEST_SH=1

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

# shellcheck source=trust.sh
source "$(dirname "${BASH_SOURCE[0]}")/trust.sh"
# shellcheck source=check-runs.sh
source "$(dirname "${BASH_SOURCE[0]}")/check-runs.sh"

OWNER_DIGEST_STATE="${OWNER_DIGEST_STATE:-$HOME/.local/state/archon-cron/owner-digest}"
OWNER_DIGEST_REPO="${OWNER_DIGEST_REPO:-alexsiri7/interstellarai.net}"

_owner_digest_log() { echo "$(date -Is) [owner-digest] $*"; }

# _owner_digest_write <file> <content> — tmp+mv: two crons write here.
_owner_digest_write() {
  mkdir -p "$(dirname "$1")" 2>/dev/null &&
    printf '%s\n' "$2" > "$1.tmp" 2>/dev/null &&
    mv "$1.tmp" "$1" 2>/dev/null
}

owner_digest_add() {
  local entry f="$OWNER_DIGEST_STATE/pending/$1-$2" since
  since=$(jq -r '.since // empty' "$f" 2>/dev/null)
  [[ "$since" =~ ^[0-9]+$ ]] || since=$(date +%s)
  entry=$(jq -nc --arg p "$1" --argjson n "$2" --arg s "$3" --arg t "$4" --arg v "$5" --argjson since "$since" \
    '{project: $p, pr: $n, sha: $s, title: $t, verdict: $v, since: $since}') || return 1
  _owner_digest_write "$f" "$entry"
}

owner_queue_drop() { rm -f "$OWNER_DIGEST_STATE/pending/$1-$2"; }

# _owner_queue_ready <view-json> — "ready", or why the PR cannot merge now. The
# unsafe-change check failing is why a PR is here, so it does not count.
_owner_queue_ready() {
  local rest
  [ "$(printf '%s' "$1" | jq -r .isDraft)" = false ] || { echo "it is a draft"; return; }
  case "$(printf '%s' "$1" | jq -r .mergeStateStatus)" in
    CLEAN|UNSTABLE|BLOCKED|BEHIND|HAS_HOOKS) ;;
    DIRTY) echo "it has merge conflicts"; return ;;
    *) echo "GitHub has not worked out whether it can merge"; return ;;
  esac
  rest=$(printf '%s' "$1" | jq -c '.statusCheckRollup |= map(select((.name // .context // "") | IN("unsafe-change", "safe-change") | not))')
  checks_green "$rest" || { echo "its checks are not all green"; return; }
  echo ready
}

# owner_queue — one line per waiting PR, tab-separated: project, number, head,
# "ready" or why not, title, why it waits, and the day it was queued. A PR that
# closed is dropped. One whose head moved is not listed until it is reviewed
# again (its entry stays, for its place in the queue), nor is one that cannot
# be read.
owner_queue() {
  local f entry since project pr sha view
  for f in "$OWNER_DIGEST_STATE"/pending/*; do
    [[ -f "$f" && "$f" != *.tmp ]] || continue
    if ! entry=$(jq -ce 'select((.project | type) == "string" and (.pr | type) == "number" and (.sha | type) == "string")' "$f" 2>/dev/null); then
      rm -f "$f"; continue
    fi
    since=$(printf '%s' "$entry" | jq -r '.since // empty')
    [ -n "$since" ] || since=$(stat -c %Y "$f")
    printf '%s\t%s\n' "$since" "$entry"
  done | sort -n | while IFS=$'\t' read -r since entry; do
    project=$(printf '%s' "$entry" | jq -r .project)
    pr=$(printf '%s' "$entry" | jq -r .pr)
    sha=$(printf '%s' "$entry" | jq -r .sha)
    view=$(gh pr view "$pr" --repo "$(project_repo "$project")" \
      --json state,isDraft,headRefOid,mergeStateStatus,statusCheckRollup 2>/dev/null </dev/null) || continue
    case "$(printf '%s' "$view" | jq -r .state)" in
      OPEN) ;;
      MERGED|CLOSED) owner_queue_drop "$project" "$pr"; continue ;;
      *) continue ;;
    esac
    [ "$(printf '%s' "$view" | jq -r .headRefOid)" = "$sha" ] || continue
    printf '%s' "$entry" | jq -r --arg ready "$(_owner_queue_ready "$view")" --arg day "$(date -u -d "@$since" +%F)" '
      def line: gsub("[[:cntrl:]]"; " ") | .[0:300];
      "\(.project)\t\(.pr)\t\(.sha)\t\($ready)\t\(.title | line)\t\(.verdict | line)\t\($day)"'
  done
}

# owner_queue_notify — one ntfy about the first PR that can be approved: when it
# becomes the first, and once a week for as long as it stays it.
owner_queue_notify() {
  local next project pr title why key old
  if read -r _ old 2>/dev/null < "$OWNER_DIGEST_STATE/filed"; then
    gh issue close "$old" --repo "$OWNER_DIGEST_REPO" \
      --comment "The weekly list is gone: \`ops/cron/ops-approve.sh\` shows what waits for the owner, one at a time."$'\n\n<!-- lachesis:automated -->' >/dev/null 2>&1 \
      && rm -f "$OWNER_DIGEST_STATE/filed" "$OWNER_DIGEST_STATE/asked"
  fi
  next=$(owner_queue | awk -F'\t' '$4 == "ready"' | head -n 1)
  [ -n "$next" ] || return 0
  IFS=$'\t' read -r project pr _ _ title why _ <<<"$next"
  key="$project-$pr ${OWNER_DIGEST_WEEK:-$(date -u +%G-W%V)}"
  [ "$(cat "$OWNER_DIGEST_STATE/notified" 2>/dev/null)" != "$key" ] || return 0
  _owner_digest_log "next for the owner: $project#$pr"
  if [ -n "${NTFY_TOPIC:-}" ]; then
    curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s --fail -m 20 -o /dev/null \
      -H "Title: Needs your approval" -H "Priority: default" -H "Tags: lock" \
      --data-raw "$title ($project#$pr). Why you: $why. Approve with ops/cron/ops-approve.sh — https://github.com/$(project_repo "$project")/pull/$pr" 2>/dev/null \
      || { _owner_digest_log "ntfy failed, retrying next run"; return 0; }
  fi
  _owner_digest_write "$OWNER_DIGEST_STATE/notified" "$key" || true
}

# owner_merge_lock [seconds] / owner_merge_unlock — one merge-and-release at a
# time on the factory's own repo, between ops-approve.sh and ops-pr-review.sh.
owner_merge_lock() {
  mkdir -p "$OWNER_DIGEST_STATE" && exec 8>"$OWNER_DIGEST_STATE/merge.lock" && flock -w "${1:-60}" 8
}
owner_merge_unlock() { exec 8>&-; }
