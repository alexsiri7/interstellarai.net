#!/usr/bin/env bash
# The closes the factory takes without asking the owner, beyond the two the
# SDLC pack's default triage policy allows (#259). Sourced by
# lib/settle-ship-outcome.sh, which decides when each applies, and by
# pipeline-health-cron.sh, which labels the alerts it closes on recovery.
#
# The owner's rule (2026-11-08): the factory may close any issue when it can
# say why, and the closing comment gives the reason and the evidence. It asks
# the owner only when closing would change what the project should be (a spec
# decision) or when the run cannot give a reason. Every such close carries the
# label FACTORY_CLOSED_LABEL, so the morning briefing can list them and the
# owner can reopen any that are wrong.
#
# Each reason here pairs a cue in the run's verdict (free prose, the pack's
# default triage policy still makes the run call these closes a maintainer's)
# with a fact this file looks up on GitHub. Prose alone never closes (#103):
#
#   self-resolved  a pipeline-health alert whose condition is false now:
#                  main's push CI is green at HEAD, or prod deployed the
#                  alert's SHA or HEAD successfully. No cue needed.
#   owner-decided  the verdict says the owner already decided, and the
#                  owner's latest own comment on the issue (not one the
#                  factory posted under the owner's token) says to close it.
#   precedent      the verdict calls the issue a false positive, duplicate or
#                  superseded and names closed same-repo issues (checked by
#                  settle) as the precedent: not a ref itself closed as a
#                  duplicate (its original is the precedent), and not when the
#                  verdict says the error still recurs (#305).
#   spec           the verdict says the spec already decides it, citing a
#                  spec file that exists on the default branch.
#   feedback       in-app feedback whose text describes no defect, which the
#                  verdict calls praise or no defect.
#   setting-read   a MEDIUM or LOW security finding that waits only on a
#                  production setting's value, which the morning pass read in
#                  the app's own startup logs and recorded on the issue
#                  (#455). No cue: the verdict's fixed grammar (FC_SETTING_RE)
#                  names it, matched only when it is the whole blocked_reason
#                  — nothing else owed. The caller gates this one on severity
#                  too (settle-ship-outcome.sh): a CRITICAL/HIGH or unstated
#                  severity still asks the owner whatever the record says,
#                  since the record's own "owner's login, OWNER association"
#                  check cannot tell the owner's account apart from the
#                  factory's own gh running as it.
#
# The caller vetoes precedent, spec and feedback on a tier-3 outcome
# (lib/severity.sh) and on a verdict that leaves a spec decision to the owner
# (FC_SPEC_DECISION_RE).

[ -n "${_FACTORY_CLOSE_SH:-}" ] && return 0
_FACTORY_CLOSE_SH=1

FACTORY_CLOSED_LABEL="${FACTORY_CLOSED_LABEL:-factory-closed}"

# Verdict cues, matched case-insensitively (grep -iE).
# shellcheck disable=SC2034  # the cues are read by lib/settle-ship-outcome.sh
FC_PRECEDENT_RE='false[- ]positive|false premise|premise (is|was) false|not a (real )?bug|duplicat|same (as|issue|report|claim|false positive)|precedent|supersed|supersession'
# shellcheck disable=SC2034
FC_PRECEDENT_NEG_RE='not (a |an )?(false[- ]positive|duplicate)|is ?n.t (a |an )?(false[- ]positive|duplicate)'
# A verdict saying the error is still live: a closed precedent did not end it.
# A veto, so a phrasing it misses lets the close through: it lists the ways a
# verdict says an error came back, with any subject ("the deploy failed again",
# "the 500s came back"), but not a bare "recurring", since "a recurring
# false-positive pattern" (musenmingle #449) is a precedent.
# shellcheck disable=SC2034
FC_RECURRING_RE='still (recurring|recurs|firing|fires|occurring|occurs|happening|happens|failing|fails|crashing|crashes|broken|live|active|ongoing|reproduces)|(keeps?|kept) (recurring|firing|happening|failing|crashing|coming back)|recurring since|recur(s|red)([^a-z]|$)|(happened|happening|fired|firing|failed|failing|crashed|crashing|occurred|occurring|broke) again|(came|comes|coming|come) back|resurfac(e|es|ed|ing)|reappear(s|ed|ing)?|persis(t|ts|ted|ting)([^a-z]|$)|remains? (unresolved|open|broken|an issue)|continu(e|es|ed|ing) to (occur|happen|fail|recur)|unresolved|unfixed'
# What came back, or failed again, that is not the error: "the rerun came back
# green", "the lookup came back as closed", "the menu reappears correctly", "the
# test failed again only because the runner was offline", "the error has not
# come back since the fix". A check or run that came back is its result, not
# the error, unless FC_RECURRING_RESULT_RE says the result is the failure; an
# error that came back again "because" the fix never shipped is still the
# error. A bare check-noun subject needs its own benign result word ("the
# health check came back" alone, with no result, names the error returning,
# not its result) and a negated recurrence verb (come back, recur, happen/
# fail/crash/occur/break again, resurface, reappear) is never a recurrence
# (#305 R3, R10, R11).
_FC_CHECK='\b(rerun|re-run|run|retry|test|check|health ?check|lookup|query|search|probe|request|response|result|build|job|ci|pipeline|workflow)s?'
# A 2xx code (not any three-digit number, which admits 4xx/5xx error codes)
# and a fixed list of benign "as …" forms (not any following word, which
# admits "as a regression") — a bare error code or an open-ended "as X" struck
# an error's own return as benign (#305 R2). Only struck beside a
# $_FC_CHECK-subject "came back" (below): without that subject requirement, an
# error's own subject ("the crash came back with no fix deployed", "the 500s
# came back 200 times") was struck as benign too (#305 R2).
_FC_BENIGN_RESULT='(green|clean|passing|fine|ok|okay|empty|healthy|successful|correct(ly)?|as (closed|expected|empty)|with no [a-z]+|2[0-9]{2})'
_FC_NEG='(not|n.t|never|no longer|nothing)'
FC_RECURRING_BENIGN_RE="$_FC_NEG (come|came|comes|coming) back( \\w+)?|$_FC_CHECK (has |have )?(came|comes|coming|come) back $_FC_BENIGN_RESULT|reappear(s|ed|ing)? (correctly|as expected|normally|fine)|$_FC_CHECK (failed|fails|failing) again,? (only|just) because|$_FC_NEG recur(s|red)([^a-z]|\$)|$_FC_NEG (happened|happening|fired|firing|failed|failing|crashed|crashing|occurred|occurring|broke) again|$_FC_NEG resurfac(e|es|ed|ing)|$_FC_NEG reappear(s|ed|ing)?"
# A check or run that came back failing: the error, whatever it came back as.
FC_RECURRING_RESULT_RE='(came|comes|coming|come) back (failing|failed|red|broken|erroring|with (the same |new )?(errors?|failures?|500s?))'

# fc_still_recurring <verdict> — true when the verdict says the error is still
# live, once each benign phrasing (including a negated "come back") is struck
# out first.
fc_still_recurring() {
  local struck
  struck=$(sed -E "s/$FC_RECURRING_BENIGN_RE//Ig" <<<"$1")
  grep -qiE "$FC_RECURRING_RESULT_RE" <<<"$struck" || grep -qiE "$FC_RECURRING_RE" <<<"$struck"
}
# shellcheck disable=SC2034
FC_OWNER_CUE_RE='(owner|maintainer|author)[^.]{0,120}(decided|said|asked|answered|confirmed|agreed|wrote|stated|instructed|directed|ruled)'
# shellcheck disable=SC2034
FC_SPEC_CUE_RE='spec[^ ]*[^.]{0,160}(already )?(decides|decided|states|says|requires|affirms|specifies|rules)|(by design|on purpose|deliberate(ly)?|as specified|per (the )?spec)'
# shellcheck disable=SC2034
FC_FEEDBACK_CUE_RE='praise|compliment|thank|positive feedback|no defect|not a bug report|nothing to fix|no (bug|defect|problem|fault) (is )?(described|reported)'
# A verdict that leaves what the project should be to the owner. None of the
# judgment closes above is taken on it.
# shellcheck disable=SC2034
FC_SPEC_DECISION_RE='(revise|change|amend|update|rewrite|reopen) (the |its |this )?spec|spec (change|decision|revision)|whether to (revise|change|reaffirm|keep)|product decision|owner-level (product )?decision'

# What an owner comment must say to settle the issue, and what turns it into
# its opposite ("rather than closing it", "can't be auto-closed", "keep it open").
FC_CLOSE_INTENT_RE='(^|[^a-z])(close|closing|closed)([^a-z]|$)|out of (this repo.?s |this repository.?s |)scope|won.?t ?fix|not planned|no ([a-z-]+ )?change (is )?needed|nothing (to do|is needed)'
FC_CLOSE_NEG_RE='(do not|don.t|not|never|n.t|rather than|instead of|before|until)( be)? (auto-)?clos|keep (it |this )?open|leave (it |this )?open|leaving it|reopen'

# Defect words that mean a feedback note reports a problem, not praise.
FC_DEFECT_RE='crash|error|bug|broken|break|fail|doesn.?t|does not|didn.?t|can.?t|cannot|won.?t|unable|freez|stuck|wrong|problem|slow|lag|glitch|issue|missing|not work|please fix|should'

# fc_ensure_label <repo> — creates FACTORY_CLOSED_LABEL; an existing label (or
# any failure) is fine: the label is then added in its own edit, so a missing
# label never costs the archon:done relabel.
fc_ensure_label() {
  gh label create "$FACTORY_CLOSED_LABEL" --repo "$1" --color 5319e7 \
    --description "Closed by the factory with a cited reason (#259); reopen if wrong" \
    >/dev/null 2>&1 || true
}

# fc_main_head <repo> — main's HEAD SHA, or fails.
fc_main_head() {
  local sha
  sha=$(gh api "repos/$1/commits/main" --jq '.sha' 2>/dev/null) || return 1
  [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] || return 1
  echo "$sha"
}

# fc_prod_deployed <repo> <sha> — 0 when a production run or deployment
# succeeded at <sha>, judged as pipeline-health's check_prod_deploy does: the
# newest "Production" workflow run at the SHA, else the newest production
# deployment at the SHA and its latest status.
fc_prod_deployed() {
  local repo="$1" sha="$2" runs conclusion dep_id state
  runs=$(gh run list --repo "$repo" --branch main --commit "$sha" --limit 20 \
    --json name,conclusion,createdAt 2>/dev/null) || runs=""
  conclusion=$(jq -r '[.[]? | select(.name | test("Production"; "i"))] | sort_by(.createdAt) | last | .conclusion // empty' \
    <<<"$runs" 2>/dev/null)
  if [ -n "$conclusion" ]; then
    [ "$conclusion" = success ]
    return
  fi
  dep_id=$(gh api "repos/$repo/deployments?sha=$sha&per_page=10" 2>/dev/null \
    | jq -r '[.[]? | select(.environment | test("production"; "i"))] | .[0].id // empty' 2>/dev/null)
  [ -n "$dep_id" ] || return 1
  state=$(gh api "repos/$repo/deployments/$dep_id/statuses?per_page=1" --jq '.[0].state // empty' 2>/dev/null)
  [ "$state" = success ]
}

# fc_alert_resolved <repo> <title> <body> — echoes the evidence and returns 0
# when the condition a pipeline-health alert reports is false now. Main CI
# red: every failing workflow the body names has a newest push run at main's
# HEAD that succeeded. Prod deploy lagging/failed: prod deployed the alert's
# SHA or HEAD successfully. Any other alert, or any lookup that fails, is not
# verified.
fc_alert_resolved() {
  local repo="$1" title="$2" body="$3" head sha wfs wf runs c checked=""
  head=$(fc_main_head "$repo") || return 1
  case "$title" in
    "Main CI red"*)
      wfs=$(sed -nE 's/^\*\*Failing workflows at this SHA\*\*: *//p' <<<"$body" | head -1)
      [ -n "$wfs" ] || wfs=$(sed -nE 's/^\*\*Workflow\*\*: *//p' <<<"$body" | head -1)
      [ -n "$wfs" ] || return 1
      runs=$(gh run list --repo "$repo" --branch main --commit "$head" --event push --limit 50 \
        --json name,status,conclusion,createdAt 2>/dev/null) || return 1
      while IFS= read -r wf; do
        wf=$(sed -E 's/^ +| +$//g' <<<"$wf")
        [ -n "$wf" ] || continue
        c=$(jq -r --arg wf "$wf" '[.[]? | select(.name == $wf)] | sort_by(.createdAt) | last
              | if . == null then "" else "\(.status)/\(.conclusion // "")" end' <<<"$runs" 2>/dev/null)
        [ "$c" = completed/success ] || return 1
        checked+="${checked:+, }$wf"
      done < <(tr ',' '\n' <<<"$wfs")
      [ -n "$checked" ] || return 1
      echo "main's push CI ($checked) is green now at HEAD ${head:0:10}" ;;
    "Prod deploy lagging main"*|"Prod deploy failed"*)
      # shellcheck disable=SC2016  # the backticks are issue markdown
      sha=$(grep -oE '^\*\*(main HEAD|SHA)\*\*: `[0-9a-f]{7,40}`' <<<"$body" | head -1 | grep -oE '[0-9a-f]{7,40}')
      if [ -n "$sha" ] && fc_prod_deployed "$repo" "$sha"; then
        echo "prod deployed the alert's SHA ${sha:0:10} successfully"
      elif fc_prod_deployed "$repo" "$head"; then
        echo "prod deployed main's HEAD ${head:0:10} successfully"
      else
        return 1
      fi ;;
    *) return 1 ;;
  esac
}

# fc_owner_latest <repo> <issue> <jq condition on a comment> — echoes the
# repository owner's latest own comment (owner login, OWNER association) on
# the issue that meets the condition, as a JSON [url, body] pair; empty when
# there is none, false when the comments could not be read.
fc_owner_latest() {
  local owner="${1%%/*}"
  local jqf=".[] | select(.user.login == \"$owner\" and .author_association == \"OWNER\")"
  jqf+=" | select($3) | [.html_url // \"\", .body] | @json"
  gh api --paginate "repos/$1/issues/$2/comments" --jq "$jqf" 2>/dev/null | tail -n 1
}

# fc_owner_decision <repo> <issue> — echoes "<url><TAB><quote>" for the
# owner's latest own comment on the issue when it says to close it. Every
# factory comment is posted under the owner's token, so login and association
# cannot tell them apart; the factory's comments carry <!-- lachesis:automated -->
# or an <!-- archon… --> marker, and a comment with either is not the owner's.
# A latest own comment that does not say close (or says not to) decides
# nothing, even when an older one did.
fc_owner_decision() {
  local last url text
  last=$(fc_owner_latest "$1" "$2" \
    '(.body // "") | (contains("<!-- lachesis:automated -->") or contains("<!-- archon")) | not') || return 1
  [ -n "$last" ] || return 1
  url=$(jq -r '.[0]' <<<"$last" 2>/dev/null) text=$(jq -r '.[1]' <<<"$last" 2>/dev/null) || return 1
  grep -qiE "$FC_CLOSE_INTENT_RE" <<<"$text" || return 1
  grep -qiE "$FC_CLOSE_NEG_RE" <<<"$text" && return 1
  text=$(tr '\n' ' ' <<<"$text" | sed -E 's/ +/ /g; s/^ //; s/ $//')
  [ "${#text}" -gt 300 ] && text="${text:0:300}…"
  printf '%s\t%s\n' "$url" "$text"
}

# The blocked_reason this project's triage policy gives a security finding
# that waits only on a production setting the morning pass read (#455):
#   a confirmed production setting: `<SETTING>` = `<value the finding needs>`; merged: #<PR>, #<PR>
# Anchored to the start of the verdict (owner review of 2026-12-19): matched
# with a plain =~ search, a blocked_reason that opens with this fixed wording
# and then tacks on another open blocker ("...merged: #510; also blocked on
# OWNER_SECRET") still found the fixed-wording substring and closed the
# finding, silently dropping the extra blocker the model was still raising.
# The trailing `(\.|$)` requires the merged-PR list to end the reason outright
# — the literal "." ship_verdict_line always appends before a real run's
# summary, or the true end of the string a test fixture (or a v0.14 engine's
# own plain-text line) gives with no summary at all. Anything else right there
# — a semicolon, "and", free prose — means the reason owes more than this
# form says, so it no longer matches and settle asks the owner as before.
# "Not done: blocked on " is lib/ship-verdict.sh's VERDICT_BLOCKED, duplicated
# as a literal rather than referenced: this file is sourced standalone by
# pipeline-health-cron.sh, which never sources ship-verdict.sh.
# shellcheck disable=SC2016,SC2034  # the backticks are literal; read by settle
FC_SETTING_RE='^Not done: blocked on a confirmed production setting: `([A-Za-z_][A-Za-z0-9_.-]*)` = `([^`]+)`; merged: (#[0-9]+(, #[0-9]+)*)(\.|$)'
# A setting whose name says it holds a credential. Its value is never
# recorded, so no reading of it can confirm anything.
# shellcheck disable=SC2034
FC_SECRET_SETTING_RE='KEY|TOKEN|SECRET|PASS|CREDENTIAL|PRIVATE|DSN|AUTH|COOKIE|SALT|CERT'
# The first line of the morning pass's record (prompts/morning-pass.md, "A
# production setting read in the startup logs") and its marker.
FC_SETTING_HEAD="Production setting read in the app's startup logs (morning pass, "
FC_SETTING_MARKER='<!-- morning-pass:production-setting -->'

# fc_setting_reading <repo> <issue> <setting> <value> — echoes the evidence
# paragraph, and is true, when the morning pass's latest record of <setting>
# on the issue shows <value> at every startup it covers. Otherwise echoes why
# not and is false. The morning pass posts with the owner's own gh, so a
# record counts only from the repository owner's login with OWNER
# association: anyone can comment the same text on a public repository, or
# type the lachesis:automated marker. A record must open with
# FC_SETTING_HEAD, which no settle or park comment does.
#
# Each startup line's trailing quote must itself be backtick-quoted (owner
# review of 2026-12-19): the morning pass's startup log line can hold more
# than the one setting (another setting's value, a request id, a hostname),
# and some repositories are public, so the record — and this close's evidence
# paragraph, posted in a comment on the same repository — hold only the part
# of that line naming the setting and its value, never the line verbatim. A
# line whose quote is not fenced in backticks is not in the morning pass's
# form at all, the same as a missing Startups: count below.
# shellcheck disable=SC2016  # the backticks are the record's markdown
fc_setting_reading() {
  local repo="$1" issue="$2" setting="$3" want="$4" last url rec
  local value count first lastd lines n values cond
  cond="(.body // \"\") | gsub(\"\\r\"; \"\") | startswith(\"$FC_SETTING_HEAD\")"
  cond+=" and contains(\"$FC_SETTING_MARKER\") and contains(\"\\nSetting: \`$setting\`\\n\")"
  if ! last=$(fc_owner_latest "$repo" "$issue" "$cond"); then
    echo "its comments could not be read"; return 1
  fi
  [ -n "$last" ] || { echo "no morning-pass record of \`$setting\` is on the issue"; return 1; }
  url=$(jq -r '.[0]' <<<"$last") rec=$(jq -r '.[1] | gsub("\r"; "")' <<<"$last")
  value=$(sed -nE 's/^Value: `([^`]+)`$/\1/p' <<<"$rec" | head -1)
  read -r count first lastd < <(sed -nE \
    's/^Startups: ([0-9]+), ([0-9]{4}-[0-9]{2}-[0-9]{2}) to ([0-9]{4}-[0-9]{2}-[0-9]{2})$/\1 \2 \3/p' <<<"$rec" | head -1)
  lines=$(grep -E '^- [0-9]{4}-[0-9]{2}-[0-9]{2}[^`]* value `[^`]+`: `[^`]+`$' <<<"$rec")
  n=$(grep -c . <<<"$lines")
  if [ -z "$value" ] || [ -z "$count" ] || [ "$count" -lt 1 ] || [ "$n" -ne "$count" ]; then
    echo "the record $url is not in the morning pass's form"; return 1
  fi
  values=$(sed -E 's/^[^`]* value `([^`]+)`: .*/\1/' <<<"$lines" | sort -u)
  if [ "$values" != "$value" ]; then
    echo "the startups the record $url covers disagree on the value ($(paste -sd, - <<<"$values"))"; return 1
  fi
  [ "$value" = "$want" ] || { echo "the record $url reads \`$value\`, not the \`$want\` the finding needs"; return 1; }
  printf 'the morning pass read `%s` = `%s` in the app'\''s own startup log at all %s startups from %s to %s (%s):\n%s\n' \
    "$setting" "$value" "$count" "$first" "$lastd" "$url" "$(sed -E 's/^- /> /' <<<"$lines")"
}

# fc_spec_paths <repo> <verdict text> — echoes the spec files the verdict
# cites (path[:line], at most three checked) that exist on the default branch.
# A spec file is one whose path names a spec or requirements document. A path
# with a ".." segment is never looked up: it could address another API endpoint.
fc_spec_paths() {
  local repo="$1" cite path found=""
  while IFS= read -r cite; do
    path="${cite%%:*}"
    [[ "$path" =~ (^|/)(open)?specs?(/|\.|-)|(^|/)requirements(/|\.)|(^|/)SPEC ]] || continue
    [[ "/$path/" != */../* ]] || continue
    [ "$(gh api "repos/$repo/contents/$path" --jq '.type' 2>/dev/null)" = file ] || continue
    found+="${found:+, }\`$cite\`"
  done < <(grep -oE '[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*\.(md|ya?ml)(:[0-9]+)?' <<<"$2" \
             | grep -vE '^(triage|investigation|plan)\.md' | awk '!seen[$0]++' | head -3)
  [ -n "$found" ] || return 1
  echo "$found"
}

# fc_feedback_text <title> <body> — echoes the sender's note when the issue is
# in-app feedback (workers/feedback: title "Bug: …"/"Feature: …", or the
# **App version:** context block) whose note is short and names no defect.
# The note is a stranger's text going into a comment under the owner's token,
# so it is echoed through screening's restatement charset (lib/screen.sh): no
# #refs, @mentions, links, backticks, markup or HTML comments survive.
fc_feedback_text() {
  local title="$1" body="$2" note
  [[ "$title" =~ ^(Bug|Feature):\  || "$body" == *"**App version:**"* ]] || return 1
  note=$(awk '/^---[ \t]*$/ || /^### Context/ {exit} {print}' <<<"$body" | tr '\n' ' ' \
    | sed -E 's/ +/ /g; s/^ //; s/ $//')
  [ -n "$note" ] || note="${title#*: }"
  [ "${#note}" -le 300 ] || return 1
  grep -qiE "$FC_DEFECT_RE" <<<"$note" && return 1
  note=$(tr -cd "A-Za-z0-9 .,:;_/=+'-" <<<"$note" | sed -E 's#://##g; s/ +/ /g; s/^ //; s/ $//')
  [ -n "$note" ] || return 1
  echo "$note"
}
