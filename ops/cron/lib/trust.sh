#!/usr/bin/env bash
# Shared trust gate: which GitHub issues, PRs and comments the factory may act
# on. Several factory repos are public, and every archon run is a Claude
# session on this workstation (which holds every secret), so an issue, PR or
# comment from anyone else is untrusted input: it is never triaged, queued,
# reviewed, maintained, merged or handed to archon. See README "Trust model".
#
# Usage:
#   source "$SCRIPT_DIR/lib/trust.sh"
#   trust_issue_ok "<author login>"                 # issue author trusted?
#   trust_pr_level "<author login>" "<isCrossRepository>"   # full|merge|none
#   trust_is_dependabot "<author login>"            # dependabot's PR?
#   trust_filter_issues <project> <<<"$issues_json" # trusted issues only
#   trust_filter_prs <project> full|merge <<<"$prs_json"
#   trust_comments_ok <project> issue|pr <number>   # no untrusted commenter?
#   branch=$(trust_record_launch <project> <issue>) # before a ship run starts
#   trust_is_factory_pr "<author login>" "<headRefName>"    # opened by a run?
#   trust_launch_issues <project> <headRefName> <createdAt> # its source issues
#   trust_issue_screened_only <project> <issue>     # true|false, by label events
#
# Author lists (space-separated logins; GitHub Apps as `<slug>[bot]`), set in
# the environment or in $ARCHON_CRON_TRUST_FILE (default
# ~/.config/archon-cron/trust.env, sourced when present; values there win):
#   TRUSTED_AUTHORS            full trust: issues, PRs, comments.
#   TRUSTED_ISSUE_BOTS         issues and comments only (bots that file issues
#                              the pipeline works: Sentry, repo workflows).
#   TRUSTED_MERGE_ONLY_AUTHORS PRs merged by pr-maintenance when CLEAN, but no
#                              archon run ever reads them (their bodies embed
#                              third-party text, e.g. upstream release notes).
#   TRUSTED_COMMENT_BOTS       comments only, and only when GitHub reports the
#                              commenter's user type as "Bot" (deploy-preview
#                              and CI apps that comment on every PR).
# An empty list trusts nobody. Logins compare case-insensitively; gh's `--json
# author` form `app/<slug>` is the same identity as REST's `<slug>[bot]`.
#
# Issues filed by a bridge (a service that files issues under the owner's
# token with a caller's text: Sentry, the feedback workers, Muse & Mingle's
# public forms) need lib/screen.sh's restatement (`archon:auto-approved`) or the
# owner's `archon:approved` label; see bridge_source.
#
# Untrusted items get one log line and one ntfy per (project, kind, number),
# marker in $TRUST_STATE_DIR (default ~/.archon/state/untrusted). Everything
# here fails closed: an empty or unknown login, a missing isCrossRepository,
# or a comment listing that cannot be read all count as untrusted.

[ -n "${_ARCHON_TRUST_SH:-}" ] && return 0
_ARCHON_TRUST_SH=1

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

: "${TRUSTED_AUTHORS=alexsiri7 alexsiri7-factory alex-siri-ltd-factory[bot]}"
: "${TRUSTED_ISSUE_BOTS=sentry[bot] github-actions[bot]}"
: "${TRUSTED_MERGE_ONLY_AUTHORS=dependabot[bot] github-actions[bot]}"
: "${TRUSTED_COMMENT_BOTS=cloudflare-workers-and-pages[bot] vercel[bot] railway-app[bot] dependabot[bot] github-actions[bot] netlify[bot] sentry-io[bot]}"
TRUST_FILE="${ARCHON_CRON_TRUST_FILE:-$HOME/.config/archon-cron/trust.env}"
if [ -r "$TRUST_FILE" ]; then
  # shellcheck source=/dev/null
  . "$TRUST_FILE"
fi
TRUST_STATE_DIR="${TRUST_STATE_DIR:-$HOME/.archon/state/untrusted}"
TRUST_OWNER="${TRUST_OWNER:-alexsiri7}"

# NTFY_TOPIC only — never the whole store: its DB URLs would land in the
# environment of every archon run these scripts start.
# shellcheck source=secrets.sh
source "$(dirname "${BASH_SOURCE[0]}")/secrets.sh"
# shellcheck source=ntfy.sh
source "$(dirname "${BASH_SOURCE[0]}")/ntfy.sh"
[ -n "${NTFY_TOPIC:-}" ] || NTFY_TOPIC=$(secret_get NTFY_TOPIC)

_trust_log() { echo "$(date -Is) [trust] $*" >&2; }

# trust_canon_login <login> — lowercase; `app/<slug>` → `<slug>[bot]`.
trust_canon_login() {
  local l="${1,,}"
  case "$l" in app/*) l="${l#app/}[bot]" ;; esac
  printf '%s' "$l"
}

# _TRUST_CANON_LOGIN_JQ — trust_canon_login's fold as a jq function, for a jq
# program that needs the same app/<slug> <-> <slug>[bot] identity (e.g.
# sweep-audits.sh's grouped-issue comment match) instead of retyping it.
# Interpolate ahead of the program that calls `trust_canon_login`, the same
# way _TRUST_SOURCE_JQ below is used.
# shellcheck disable=SC2016  # jq program, not shell
_TRUST_CANON_LOGIN_JQ='
  def trust_canon_login:
    ascii_downcase | if startswith("app/") then ltrimstr("app/") + "[bot]" else . end;'

# trust_is_dependabot <login> — true when the login is dependabot's, however
# GitHub spells it.
trust_is_dependabot() {
  [ "$(trust_canon_login "$1")" = "dependabot[bot]" ]
}

# _trust_in_list <login> <space-separated list...> — exact membership; an
# empty login never matches. Split with read -a, not word splitting, so a
# `[bot]` entry is never treated as a glob.
_trust_in_list() {
  local who; who=$(trust_canon_login "$1"); shift
  case "$who" in ''|ghost|null) return 1 ;; esac
  local list e
  local -a entries
  for list in "$@"; do
    read -r -a entries <<<"$list"
    for e in "${entries[@]}"; do
      [ -n "$e" ] && [ "$who" = "$(trust_canon_login "$e")" ] && return 0
    done
  done
  return 1
}

trust_issue_ok() { _trust_in_list "${1:-}" "$TRUSTED_AUTHORS" "$TRUSTED_ISSUE_BOTS"; }
trust_commenter_ok() { trust_issue_ok "$@"; }

# trust_comment_author_ok <login> <user type> — a comment's author is trusted:
# on the issue lists (whatever its type), or a GitHub App on
# TRUSTED_COMMENT_BOTS that GitHub itself reports as type "Bot". A human
# account cannot be type Bot, and the type is never read from the login.
trust_comment_author_ok() {
  trust_commenter_ok "$1" && return 0
  [ "${2:-}" = "Bot" ] && _trust_in_list "$1" "$TRUSTED_COMMENT_BOTS"
}

# trust_pr_level <author> <isCrossRepository> — prints full, merge or none.
# A PR whose head lives in another repository (a fork) is never trusted,
# whatever the login says.
trust_pr_level() {
  local author="${1:-}" cross="${2:-}"
  if [ "$cross" != "false" ]; then echo none; return; fi
  if _trust_in_list "$author" "$TRUSTED_AUTHORS"; then echo full
  elif _trust_in_list "$author" "$TRUSTED_MERGE_ONLY_AUTHORS"; then echo merge
  else echo none; fi
}

_trust_marker() {
  printf '%s/%s-%s-%s' "$TRUST_STATE_DIR" "$1" "$2" "$3"
}

# trust_notified <project> <kind> <number> — true when trust_notify_once has
# already recorded this notification.
trust_notified() {
  [ -f "$(_trust_marker "$1" "$2" "$3")" ]
}

# trust_notify_once <project> <kind> <number> <message> [title] — log + ntfy
# the owner once per (project, kind, number). The marker is written only once
# the ntfy went out (or there is no topic to send to), so a failed push is
# retried by the caller's next tick. A caller that does not come back to the item
# uses lib/ntfy.sh's ntfy_alert -u instead.
trust_notify_once() {
  local project="$1" kind="$2" num="$3" msg="$4" title="${5:-Untrusted $2 on $1}"
  local marker
  trust_notified "$project" "$kind" "$num" && return 0
  marker=$(_trust_marker "$project" "$kind" "$num")
  mkdir -p "$TRUST_STATE_DIR" 2>/dev/null || true
  # No marker can be written (full disk): notifying now would repeat every
  # tick. The item stays blocked either way; say so in the log only.
  if ! touch "$marker.probe" 2>/dev/null; then
    _trust_log "$project: $msg (state dir not writable: ntfy skipped)"
    return 0
  fi
  rm -f "$marker.probe"
  _trust_log "$project: $msg"
  if [ -z "${NTFY_TOPIC:-}" ]; then
    _trust_log "$project: NTFY_TOPIC not set — logged only"
    touch "$marker" 2>/dev/null || true
    return 0
  fi
  if ntfy_send "$title" "$msg" default shield; then
    touch "$marker" 2>/dev/null || true
  else
    _trust_log "$project: ntfy failed, retrying next tick"
  fi
}

# Bridges: services that file issues under the owner's token (so an author
# check passes them) with text chosen by whoever called them. An issue from one
# is untrusted until lib/screen.sh restates it ($TRUST_SCREENED_LABEL) or the
# owner adds $TRUST_APPROVED_LABEL. One jq expression,
# evaluated per issue, names the bridge or yields "". Detection keys on what the
# bridge itself sets and the caller cannot remove: its labels, its title
# prefix, its body marker, the Sentry App as author.
#   sentry-app        author app/sentry (Sentry's GitHub integration)
#   sentry-bridge     label `sentry`, title "[Sentry] …" or a body that
#                     starts "Automatically created from Sentry"
#                     (interstellarai.net workers/sentry-bridge; events can be
#                     forged with the public DSN)
#   feedback          label `feedback`, or title "Bug: …" / "Feature: …"
#                     (workers/feedback — unauthenticated — and word-coach-annie
#                     /api/feedback; the caller picks bug/feature/other)
#   content-report    label `content-report` (word-coach-annie report route)
#   annie-annotation  body that starts "<!-- annie-annotation:<id> -->" (interstellarai.net
#                     ops/cron/story-sync.sh bundle mode: a note left on a game
#                     screenshot in Annie, quoted verbatim; Annie's API token
#                     and its MCP and AI tools can write one too)
#   musenmingle-suggestion  body "Suggested via `POST /v1/suggestions`" or
#                     "_Filed automatically by musenmingle-api._" (the public
#                     suggest form/API; archon then scrapes that URL). Not the
#                     `new-scraper` label: the owner files those too.
#   musenmingle-health      body "_Filed automatically by musenmingle-ingest._"
#                     or label `scraper-broken` (body carries scraper error
#                     text from third-party sites)
# venue-request (musenmingle contact form) and content-report (annie) are
# human-only (lib/human-labels.sh): operational requests, never built.
TRUST_APPROVED_LABEL="${TRUST_APPROVED_LABEL:-archon:approved}"
# archon:auto-approved: set by lib/screen.sh on an issue it restated.
# needs-owner-review: the unsafe-change gate's PR hold (pr-maintenance); on an
# issue only a legacy hold from before screening stopped holding.
TRUST_SCREENED_LABEL="${TRUST_SCREENED_LABEL:-archon:auto-approved}"
TRUST_HELD_LABEL="${TRUST_HELD_LABEL:-needs-owner-review}"
# archon:source-vetted: on a factory PR whose source issues all need no
# unsafe-change check (pr-maintenance), for a project's own check.py to read.
TRUST_SOURCE_VETTED_LABEL="${TRUST_SOURCE_VETTED_LABEL:-archon:source-vetted}"
# One append-only file per project, a "<epoch>\t<issue>\t<branch>" line per ship
# run the owner's crons launched. In the owner's home, which the archon user a
# run executes as cannot enter (ARCHON_RUN_AS=archon).
TRUST_LAUNCH_DIR="${TRUST_LAUNCH_DIR:-$HOME/.archon/state/launches}"
# shellcheck disable=SC2016  # jq program, not shell
_TRUST_SOURCE_JQ='
  def bridge_source:
    ([.labels[]?.name]) as $l | (.title // "") as $t | (.body // "") as $b
    | ((.author.login // "") | ascii_downcase) as $a
    | if $a == "app/sentry" or $a == "sentry[bot]" then "sentry-app"
      elif ($l | index("sentry")) or ($t | startswith("[Sentry] "))
           or ($b | startswith("Automatically created from Sentry")) then "sentry-bridge"
      elif ($l | index("feedback")) or ($t | test("^(Bug|Feature): ")) then "feedback"
      elif ($l | index("content-report")) then "content-report"
      elif ($b | startswith("<!-- annie-annotation:")) then "annie-annotation"
      elif ($b | test("Suggested via `POST /v1/suggestions`|_Filed automatically by musenmingle-api\\._")) then "musenmingle-suggestion"
      elif ($l | index("venue-request")) or ($b | test("Sent with the contact form on the site")) then "musenmingle-contact"
      elif ($l | index("scraper-broken")) or ($b | test("_Filed automatically by musenmingle-ingest\\._")) then "musenmingle-health"
      else "" end;'

# trust_bridge_sourced_or_restated <view> — true (rc 0) when $view (a single
# issue's JSON, as returned by `gh issue view --json`) is a bridge's raw,
# attacker-influenced text (Sentry, feedback, Annie, musenmingle — see
# bridge_source above) or carries only screening's restatement
# ($SCREEN_RESTATED_LABEL/$TRUST_SCREENED_LABEL, lib/screen.sh must already
# be sourced): the one SEC-05 condition that must never be copied verbatim
# into a new, trusted issue or model prompt. Sets src_source (the bridge
# name, or "") and restated (1 or 0) in the caller's scope — the caller must
# declare them `local` first. Fails closed: a source lookup that cannot run
# (missing/renamed lib/trust.sh, a jq hiccup) reads as bridge-sourced (rc 0),
# never as "not bridge-sourced" — the opposite direction would silently
# disable this gate at the one moment it matters.
trust_bridge_sourced_or_restated() {
  local view="$1"
  if ! src_source=$(jq -r "$_TRUST_SOURCE_JQ"' bridge_source' <<<"$view" 2>/dev/null); then
    src_source=""
    restated=1
    return 0
  fi
  restated=0
  jq -e --arg r "$SCREEN_RESTATED_LABEL" --arg s "$TRUST_SCREENED_LABEL" \
    'any(.labels[]?.name; . == $r or . == $s)' <<<"$view" >/dev/null 2>&1 && restated=1
  [ -n "$src_source" ] || [ "$restated" = 1 ]
}

# _trust_rows <json> — one row per item, fields separated by US (0x1f, not a
# tab: read collapses runs of whitespace IFS, which would shift an empty field
# into the next): number, author, isCrossRepository ("missing" when absent),
# bridge source ("" = none), approval (owner = archon:approved, held =
# needs-owner-review, screened = archon:auto-approved, else no), createdAt,
# title (one line, 80 chars).
_trust_rows() {
  jq -r --arg approved "$TRUST_APPROVED_LABEL" --arg screened "$TRUST_SCREENED_LABEL" --arg held "$TRUST_HELD_LABEL" "$_TRUST_SOURCE_JQ"'
    .[]? | [(.number|tostring), (.author.login // ""),
            (if .isCrossRepository == null then "missing" else (.isCrossRepository|tostring) end),
            bridge_source,
            ([.labels[]?.name] | if index($approved) then "owner"
                                 elif index($held) then "held"
                                 elif index($screened) then "screened" else "no" end),
            (.createdAt // ""),
            ((.title // "") | gsub("[[:cntrl:]]"; " ") | .[0:80])]
    | join("\u001f")' < <(printf '%s' "$1") 2>/dev/null
}

_trust_keep() {
  printf '%s' "$2" | jq -c --arg keep "$1" '[.[]? | select(.number|tostring|IN($keep|split(" ")[]))]' 2>/dev/null || echo '[]'
}

# trust_filter_issues <project> — stdin: a `gh issue list --json` array that
# includes author, and labels,title,body for the bridge check; stdout: the
# same array holding only issues the factory may act on. An issue passes when
# the owner labelled it $TRUST_APPROVED_LABEL, or its author is trusted AND
# either no bridge filed it or automated screening passed it
# ($TRUST_SCREENED_LABEL without $TRUST_HELD_LABEL). Each rejected issue is notified once, unless TRUST_QUIET is
# set (closed-issue listings, counts). TRUST_AUTHOR_ONLY=1 skips the bridge
# check, for paths that start no archon run and only act on the bridges' own
# issues (dedupe_sentry). Unparseable input yields [].
trust_filter_issues() {
  local project="$1" json keep="" num author _cross source approved _created _title
  json=$(cat)
  while IFS=$'\x1f' read -r num author _cross source approved _created _title; do
    [ -n "$num" ] || continue
    [ -n "${TRUST_AUTHOR_ONLY:-}" ] && source=""
    if [ "$approved" = "owner" ] || { trust_issue_ok "$author" && { [ -z "$source" ] || [ "$approved" = "screened" ]; }; }; then
      keep="$keep $num"
    elif [ -n "${TRUST_QUIET:-}" ]; then
      :
    elif ! trust_issue_ok "$author"; then
      trust_notify_once "$project" issue "$num" \
        "External issue #$num on $project by ${author:-unknown} — not touched by the factory. https://github.com/$(project_repo "$project")/issues/$num"
    fi
    # A bridge issue not yet screened is silent here: lib/screen.sh screens
    # it (restates or closes it; it never holds one for the owner).
  done < <(_trust_rows "$json")
  _trust_keep "$keep" "$json"
}

# Dependabot PRs are merge-only (never read by archon), and even then only
# once the release has aged TRUST_DEPENDABOT_MIN_AGE_H hours (a hijacked
# upstream release is usually yanked within days) and only when the title's
# "from X to Y" keeps the major version. Grouped or major bumps wait for the
# owner. A missing or unparseable title/createdAt fails closed.
TRUST_DEPENDABOT_MIN_AGE_H="${TRUST_DEPENDABOT_MIN_AGE_H:-72}"
trust_dependabot_merge_ok() {
  local title="$1" created="$2" created_s now_s from to
  created_s=$(date -d "$created" +%s 2>/dev/null) || return 1
  now_s=$(date +%s)
  [ $(( now_s - created_s )) -ge $(( TRUST_DEPENDABOT_MIN_AGE_H * 3600 )) ] || return 1
  [[ "$title" =~ from[[:space:]]+[^0-9]*([0-9]+)[^[:space:]]*[[:space:]]+to[[:space:]]+[^0-9]*([0-9]+) ]] || return 1
  from="${BASH_REMATCH[1]}"; to="${BASH_REMATCH[2]}"
  [ "$from" = "$to" ]
}

# trust_filter_prs <project> full|merge — stdin: `gh pr list --json
# …,author,isCrossRepository` array (plus title,createdAt where merge-only
# bots' PRs may be merged); stdout: only PRs at the given level (merge also
# admits full). Untrusted PRs are notified once; merge-only PRs dropped by a
# `full` filter, and dependabot PRs still inside their cooldown, are expected
# and only logged (once).
trust_filter_prs() {
  local project="$1" need="$2" json keep="" num author cross _source _approved created title level
  json=$(cat)
  while IFS=$'\x1f' read -r num author cross _source _approved created title; do
    [ -n "$num" ] || continue
    level=$(trust_pr_level "$author" "$cross")
    case "$need:$level" in
      full:full|merge:full) keep="$keep $num" ;;
      merge:merge)
        if trust_is_dependabot "$author" \
           && ! trust_dependabot_merge_ok "$title" "$created"; then
          local held="$TRUST_STATE_DIR/$project-dependabot-held-$num"
          if [[ "$title" =~ from[[:space:]]+[^0-9]*([0-9]+)[^[:space:]]*[[:space:]]+to[[:space:]]+[^0-9]*([0-9]+) ]] \
             && [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ]; then
            # Same major, still cooling down: clears by itself, log once.
            if [ ! -f "$held" ]; then
              _trust_log "$project: dependabot PR #$num (\"$title\") waits until ${TRUST_DEPENDABOT_MIN_AGE_H}h old before auto-merge"
              mkdir -p "$TRUST_STATE_DIR" 2>/dev/null && touch "$held" 2>/dev/null
            fi
          else
            # Major, grouped or unparseable: never auto-merged; tell the owner.
            trust_notify_once "$project" dependabot "$num" \
              "Dependabot PR #$num on $project (\"$title\") is a major or grouped bump — not auto-merged, needs the owner. https://github.com/$(project_repo "$project")/pull/$num"
          fi
        else
          keep="$keep $num"
        fi
        ;;
      full:merge) ;;
      *)
        local what="PR"
        [ "$cross" = "true" ] && what="fork PR"
        trust_notify_once "$project" pr "$num" \
          "External $what #$num on $project by ${author:-unknown} — not touched by the factory. https://github.com/$(project_repo "$project")/pull/$num"
        ;;
    esac
  done < <(_trust_rows "$json")
  _trust_keep "$keep" "$json"
}

# trust_comments_ok <project> issue|pr <number> — true when every comment (and
# for a PR every review and review comment) is by a trusted author
# (trust_comment_author_ok: the listing carries each author's login and user
# type, as "<login>|<type>"; logins cannot contain "|"). Call right
# before an archon run that reads the thread. Fails closed: a listing that
# cannot be read counts as untrusted for this tick (returns 2, so a caller can
# tell it from a stranger's comment, 1). A stranger's comment blocks
# the item until the owner deletes it (hiding it does not: the API still
# returns it).
trust_comments_ok() {
  local project="$1" kind="$2" num="$3" repo="$(project_repo "$1")" logins l t bad=""
  local -a eps=("repos/$repo/issues/$num/comments")
  [ "$kind" = "pr" ] && eps+=("repos/$repo/pulls/$num/reviews" "repos/$repo/pulls/$num/comments")
  local ep
  for ep in "${eps[@]}"; do
    if ! logins=$(gh api --paginate "$ep" --jq '.[] | "\(.user.login // "")|\(.user.type // "")"' 2>/dev/null); then
      _trust_log "$project: $kind #$num — could not list $ep, not starting archon this tick"
      return 2
    fi
    [ -n "$logins" ] || continue
    # Count what the loop actually judged: a loop that could not read its
    # input (full disk, broken pipe) must not read as "no strangers".
    local want got=0
    want=$(printf '%s\n' "$logins" | grep -c '')
    while IFS= read -r l; do
      got=$((got + 1))
      # "<login>|<type>"; a bare login (no "|") has no known type.
      t=""
      case "$l" in *"|"*) t="${l##*|}"; l="${l%|*}" ;; esac
      [ -n "$l" ] || { bad="$bad unknown"; continue; }
      trust_comment_author_ok "$l" "$t" || bad="$bad $l"
    done < <(printf '%s\n' "$logins")
    if [ "$got" != "$want" ] || [ "$want" = 0 ]; then
      _trust_log "$project: $kind #$num — comment check incomplete, not starting archon this tick"
      return 2
    fi
  done
  [ -z "$bad" ] && return 0
  local path=issues; [ "$kind" = "pr" ] && path=pull
  trust_notify_once "$project" "$kind-comment" "$num" \
    "$kind #$num on $project has comments by untrusted authors (${bad# }) — the factory will not run archon on it until they are deleted. https://github.com/$(project_repo "$project")/$path/$num"
  return 1
}

# trust_is_factory_pr <author> <headRefName> — true for a PR an archon run may
# have opened: an archon/* head, whoever opened it (a run can act as the owner),
# or a TRUSTED_AUTHORS login other than the owner's (the factory's identities).
trust_is_factory_pr() {
  [[ "$2" != archon/* ]] || return 0
  _trust_in_list "$1" "$TRUSTED_AUTHORS" \
    && [ "$(trust_canon_login "$1")" != "$(trust_canon_login "$TRUST_OWNER")" ]
}

# trust_record_launch <project> <issue> — prints the branch the ship run about
# to start must use (`archon workflow run --branch`), once that branch and its
# issue are on record. Return 1 when they could not be recorded: do not launch,
# the run's PR would be held as one of unknown source.
trust_record_launch() {
  local id branch
  id=$(cat /proc/sys/kernel/random/uuid) || return 1
  branch="archon/task-archon-ship-$id"
  mkdir -p "$TRUST_LAUNCH_DIR" || return 1
  printf '%s\t%s\t%s\n' "$(date +%s)" "$2" "$branch" >> "$TRUST_LAUNCH_DIR/$1" || return 1
  printf '%s\n' "$branch"
}

# trust_launch_issues <project> <headRefName> <createdAt> — prints the issues of
# the launch on this PR's head branch and of every launch after it until GitHub
# says the PR was created, one per line. Runs overlap, so a newer launch does not
# make the PR's source unknown; but its run could have reused the branch of this
# earlier, maybe approved one, so a caller must judge the PR by every issue
# printed. A run launched before the branch's own and still going could use it
# too, and is not covered: the record does not say when a run ends. Return 1 when
# the issues are unknown, and 3 when that is because no launch on record ever
# used the branch.
trust_launch_issues() {
  local at record="$TRUST_LAUNCH_DIR/$1"
  [ -n "$3" ] && at=$(date -d "$3" +%s 2>/dev/null) || return 1
  [ -e "$record" ] || return 3
  [ -r "$record" ] || return 1
  awk -F'\t' -v at="$at" -v head="$2" '
    $3 == head { recorded = 1 }
    $1 !~ /^[0-9]+$/ || $1 + 0 > at + 0 { next }
    $3 == head { own = 1; bad = 0; issues = "" }
    own { if ($2 !~ /^[0-9]+$/) bad = 1; issues = issues $2 "\n" }
    END { if (own && !bad) printf "%s", issues; else exit recorded ? 1 : 3 }' \
    "$record" 2>/dev/null
}

# trust_issue_screened_only <project> <issue> — prints true when only automated
# screening vetted the issue, else false, from its label events and who caused
# them: the factory can write labels itself, so an $TRUST_APPROVED_LABEL counts
# only when the owner added it, and a removed $TRUST_SCREENED_LABEL still counts.
# Return 1 when the events cannot be read or parsed.
trust_issue_screened_only() {
  local events
  events=$(gh api --paginate "repos/$(project_repo "$1")/issues/$2/events" 2>/dev/null) || return 1
  printf '%s' "$events" | jq -s -r --arg screened "$TRUST_SCREENED_LABEL" \
    --arg approved "$TRUST_APPROVED_LABEL" --arg owner "$TRUST_OWNER" '
      (add // []) as $events
      | [$events[] | select((.event == "labeled" or .event == "unlabeled") and .label.name == $approved)] as $approvals
      | if ($approvals | length) > 0 and $approvals[-1].event == "labeled"
        then (($approvals[-1].actor.login // "") | ascii_downcase) != ($owner | ascii_downcase)
        else any($events[]; .event == "labeled" and .label.name == $screened) end' 2>/dev/null
}
