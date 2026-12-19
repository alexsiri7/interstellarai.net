#!/usr/bin/env bash
# The severity tier of an archon-ship outcome that ended without a PR, which
# decides what lib/settle-ship-outcome.sh does with it (#237).
#
#   source "$SCRIPT_DIR/lib/severity.sh"
#   tier=$(severity_tier "$declared" "$verdict_and_title")   # 1, 2 or 3
#
# The owner's policy of 2026-10-27:
#   1 act      reversible, low blast radius (close, add a dependency, run it
#              again with the verdict as direction): no question, a note.
#   2 default  reversible but visible: ask, with the verdict's own suggested
#              action as the default taken after two days.
#   3 wait     prod data deletion or migration, history rewrites, repo
#              visibility, legal/GDPR, money or accounts, secret rotation or a
#              secret the owner holds outside the repo (a Worker, Doppler or
#              Actions secret, a third-party credential, #305), store
#              publishing: ask with no default.
# A "Not done: blocked on" verdict whose blocker only the owner can clear
# (owner_only_blocker) is asked with no default whatever its tier (#320).
# An outcome that declares no tier is tier 2. The keyword floor below reads the
# verdict and the issue title, never the body, and only ever raises a tier: a
# false positive costs a question with no default (the factory's behaviour
# before #237), a false negative lets a tier-3 outcome close itself.

[ -n "${_SEVERITY_SH:-}" ] && return 0
_SEVERITY_SH=1
# shellcheck source=lib/human-labels.sh
source "$(dirname "${BASH_SOURCE[0]}")/human-labels.sh"

# Secrets and credentials only the owner can rotate or set: each clause names
# where the secret lives or whose it is, or says only the owner holds it, never
# a bare key, token or secret. A secret named by where it lives counts only
# beside an owner action or an incident ("set the Worker secret", "the upstream
# key is rejected", "the Doppler secret X, which only the owner can set"): "the
# workflow reads repository secrets correctly" must not hold up an unrelated
# close. "Only the owner" counts when the owner alone acts on the secret or has
# it ("only the owner has", "can access"), not when the owner merges something
# beside it ("only the maintainer can merge", "only the owner has to merge").
# The access/possession verbs ("knows", "has", "can fix/see/view/supply/
# change") take an arbitrary object in ordinary English ("only the owner can
# fix the flaky test"), so each is admitted only at a clause end or before a
# pronoun/"access": a bare object noun after them ("the flaky test", "the merge
# rights") does not count as the secret (#305 R9).
# A keystore or signing key the run is blocked on counts when the verdict says
# the owner holds or must supply it, even past one clause break ("blocked on the
# release keystore file. Only the owner holds it.", "(owner-held)", "must be
# added by the owner"), or names it the owner's ("the owner's release keystore"),
# or the run lacks access to it. Merely naming the owner does not count: "blocked
# on the keystore. No secret is decoded and the owner need do nothing" waits on
# no secret (#458). The bare "owner holds/owns/controls/keeps" phrasing needs an
# object or adverb before the clause end or pronoun ("owner holds it.", "owner
# keeps offline;"), or none at all only when the verdict truly ends there with
# nothing more to read ("...which the owner holds" at end of input); the verb
# followed immediately by a clause break with more verdict after it does not
# count, so a disclaiming verdict that goes on to merely mention the owner
# ("the fork the owner controls.", "No owner-held secret is involved") does not
# count either (#458 R3).
_SEVERITY_OWNER_ACT='(set|setting|add|adding|rotate|rotating|repair|repairing|replace|replacing|renew|renewing|regenerate|regenerating|reissue|reissuing|reset|resetting|provision|provisioning|configure|configuring|update|updating|grant|granting|obtain|obtaining|provide|providing|create|creating)'
# The modal before the owner action, including the passive "has to be
# rotated"/"needs to be set" (issue #305's own wording) alongside the bare
# "must rotate": each may take an optional "be " before the participle, which
# $act(e?d)? below admits for every verb in _SEVERITY_OWNER_ACT (#305 R1).
_SEVERITY_OWNER_MODAL='(can|could|must|should|has to|have to|needs? to|needs?|to)'
_SEVERITY_INCIDENT='(missing|invalid|expired|rejected|rejecting|rejects|revoked|unset|wrong|stale|not set)'
_SEVERITY_WORD='[^ .;:!?]+'
_SEVERITY_OWNER_END="(\$|[,.;:!?)]| (it|them|access))"
_SEVERITY_OWNER_ONLY="only (the )?(owner|maintainer) (holds?|owns?|controls?|knows?$_SEVERITY_OWNER_END|has(\$|[,.;:!?)]| (access|it|them))|($_SEVERITY_WORD ){0,2}($_SEVERITY_OWNER_ACT|(can|could) (access|see|view|retrieve|fix|supply|change)$_SEVERITY_OWNER_END))"
_severity_owner_held() {
  local act=$_SEVERITY_OWNER_ACT bad=$_SEVERITY_INCIDENT w=$_SEVERITY_WORD modal=$_SEVERITY_OWNER_MODAL
  printf '%s\n' "$act( $w){0,6} ($1)" "$bad( $w){0,2} ($1)" \
    "($1),?( $w){0,6} ($bad|$modal (be )?$act(e?d)?|$_SEVERITY_OWNER_ONLY)"
}
_severity_owner_keystore() {
  local w=$_SEVERITY_WORD key='(keystores?|signing keys?)' who='(owner|maintainer)'
  local end='($|[.;:!?)]| (it|them|access))'
  local bare_verb_end="(\$| ${w}[.;:!?)]| (it|them|access))"
  local held="$_SEVERITY_OWNER_ONLY|only on (the )?$who.?s|${who}[- ]held$end|$who (holds?|owns?|controls?|keeps?)$bare_verb_end|$who $_SEVERITY_OWNER_MODAL (be )?($_SEVERITY_OWNER_ACT|upload|supply)|be (${_SEVERITY_OWNER_ACT}(e?d)?|uploaded|supplied) by (the )?$who"
  printf '%s\n' "blocked on( $w){0,4} ${key}( $w){0,3}[,.;:]?( $w){0,10} \\(?($held)" \
    "blocked on (the )?$who.?s( $w){0,3} ${key}([,.;:!?)]|\$)" \
    "blocked on access to( $w){0,3} ${key}([,.;:!?)]|\$)"
}
# Where an owner-held secret lives, reused by lib/settle-ship-outcome.sh (#305
# R2) to find the variable name next to it when the sentence that names the
# owner action does not also name the variable.
# shellcheck disable=SC2034  # read by lib/settle-ship-outcome.sh
SEVERITY_SECRET_LOCATION_RE='(worker|wrangler|cloudflare|doppler|github|actions|repository|repo|deployment|environment|production|prod) secrets?'
mapfile -t SEVERITY_SECRET_WORDS < <(
  printf '%s\n' \
    'rotat(e|es|ed|ing|ion) (of )?(the |a |an |all )?([a-z_-]+ )?(secrets?|keys?|tokens?|credentials?|passwords?)' \
    'secret rotation' \
    'leaked ([a-z_-]+ )?(secrets?|keys?|tokens?|credentials?|passwords?)'
  _severity_owner_held '(keystores?|signing keys?)'
  _severity_owner_keystore
  _severity_owner_held "$SEVERITY_SECRET_LOCATION_RE"
  _severity_owner_held 'secrets? (access|store|manager)'
  _severity_owner_held 'third[- ]party (accounts?|credentials?|api keys?|keys?|tokens?|secrets?)'
  _severity_owner_held '(upstream|external|owner.?s) (api )?(credentials?|keys?|tokens?|secrets?)'
  printf '%s\n' "(secrets?|credentials?),?( $_SEVERITY_WORD){0,6} $_SEVERITY_OWNER_ONLY"
)
# shellcheck disable=SC2034  # read by lib/settle-ship-outcome.sh
SEVERITY_SECRET_RE=$(IFS='|'; echo "${SEVERITY_SECRET_WORDS[*]}")

# A credential cue word, matched as a plain substring (not `-w`) so a
# variable name like UR_REQUESTY_KEY counts on its own, without needing a
# bare "key"/"token"/"secret" word beside it.
# shellcheck disable=SC2034  # read by lib/settle-ship-outcome.sh
SEVERITY_SECRET_CUE_WORD_RE='(key|token|secret|credential|password)s?'

# An UPPER_SNAKE identifier whose own trailing segment is itself a cue word
# (UR_REQUESTY_KEY, not CACHE_KEY_PREFIX or MAX_TOKENS, whose cue word sits
# mid-identifier or is pluralized): the only pattern that correctly picks the
# secret's own name out of a verdict's prose, as opposed to any nearby
# UPPER_SNAKE identifier (#305 R1).
# shellcheck disable=SC2034  # read by lib/settle-ship-outcome.sh
SEVERITY_SECRET_IDENT_RE='[A-Z][A-Z0-9]*(_[A-Z0-9]+)*_(KEY|TOKEN|SECRET|PASSWORD|CREDENTIALS?)\b'

# severity_owner_secret_sentence <text> — true when some sentence of <text>
# names a credential cue word beside an UPPER_SNAKE variable whose own last
# segment is itself a cue word (UR_REQUESTY_KEY, not CACHE_KEY_PREFIX or
# MAX_TOKENS, whose cue word sits mid-identifier or is pluralized), or beside
# a "third-party account", and the same sentence also names an owner/
# maintainer or an owner action or incident: a structural fallback for an
# owner-held secret blocker whose own wording misses the keyword floor above
# (SEVERITY_SECRET_RE reads fixed phrasings of where a secret lives or whose
# it is; a plain "the owner must replace UR_REQUESTY_KEY", a bare "Doppler
# project", or an "only the owner has access to <noun>" that names no
# location word falls outside it). Read only for a "Not done: blocked on"
# verdict (lib/settle-ship-outcome.sh), which already declares no code fix
# possible, so a false positive here costs only a question, never a close
# (#305 R2). Without both the trailing-segment and owner/incident
# requirements, an ordinary identifier like CACHE_KEY_PREFIX or MAX_TOKENS
# beside unrelated prose was enough to misfire (#305 R1).
severity_owner_secret_sentence() {
  local sentence act=$_SEVERITY_OWNER_ACT bad=$_SEVERITY_INCIDENT
  while IFS= read -r sentence; do
    grep -qiE "$SEVERITY_SECRET_CUE_WORD_RE" <<<"$sentence" || continue
    grep -qiE "\\b(owner|maintainer)\\b|\\b($act)\\b|\\b($bad)\\b" <<<"$sentence" || continue
    { grep -qE "$SEVERITY_SECRET_IDENT_RE" <<<"$sentence" \
        || grep -qiE 'third[- ]party accounts?' <<<"$sentence"; } && return 0
  done < <(sed -E 's/([.;!?])( |$)/\1\n/g' <<<"$1")
  return 1
}

# Whole words, case-insensitive. Bare "migration", "truncate", "visibility" and
# "account" are left out: ordinary code issues use them (a schema migration,
# truncating a log line, a button's visibility, a Claude account).
SEVERITY_TIER3_WORDS=(
  # prod data deletion or migration
  '(prod|production) (data|database|db)' 'data (loss|deletion|migration)'
  'drop (table|column|database|schema)' 'truncate (the )?table' 'backfill'
  'migrate (the )?(prod|production)'
  # history rewrites
  'force[- ]push(ed|ing)?' 'rewrit(e|es|ing) (the )?(git )?history'
  'history rewrite' 'filter-(repo|branch)'
  # repo visibility
  '(repo|repository) visibility' 'make (it|the repo|the repository) (public|private)'
  '(public|private) (repo|repository)'
  # legal / GDPR
  'gdpr' 'ccpa' 'legal' 'lawyer' 'terms of (service|use)' 'data processing agreement'
  'right to (erasure|be forgotten)' 'copyright' 'trademark' 'licen[cs]e[sd]?'
  # money / accounts
  'billing' 'payments?' 'invoices?' 'refunds?' 'stripe' 'paypal' 'pricing'
  'subscriptions?' 'in-app purchases?' 'credit cards?'
  '(delete|close|cancel|transfer) (the |an |a |my |user )?accounts?'
  # secret rotation, owner-held secrets; a bare keystore or signing key still
  # raises the tier, though it counts as owner-held above only beside an owner
  # action or an incident ("no secret is decoded" from the keystore, #458)
  "${SEVERITY_SECRET_WORDS[@]}" 'revok(e|es|ed|ing)' 'keystore' 'signing key'
  # store publishing
  'play store' 'google play' 'app store' 'testflight' 'store listing' 'production track'
)
SEVERITY_TIER3_RE=$(IFS='|'; echo "${SEVERITY_TIER3_WORDS[*]}")

# The default actions settle offers (lib/settle-ship-outcome.sh
# suggested_action) that pickup carries out when Lachesis takes them
# (issue-pickup-cron.sh settle_defaulted). proceed is not among them: a taken
# proceed default needs only the launch that follows.
# shellcheck disable=SC2034  # read by issue-pickup-cron.sh settle_defaulted
SETTLE_DEFAULT_ACTION_RE='close-completed|close-not-planned|depend-[0-9]+'

# A "Not done: blocked on" verdict naming a step only the owner can take is
# asked with no default (#320, the owner's decision of 2026-11-15): running it
# again stops in the same place. The issue names four such classes: a console
# or settings change, a secret or token only the owner can get, an account or
# billing action, and a hand merge of a sensitive path. No run declares its
# blocker's kind, so this list is matched over the verdict only, never the
# title, as whole words, case-insensitive. A false positive costs a question
# with no default, a false negative the ordinary default. Each entry names who
# must act or the step, never a bare feature noun ("the owner settings page"),
# and spells its verbs out rather than matching a stem. A read-only check only
# an operator can make on a console or dashboard counts too (#426,
# musenmingle#505's "a Railway-dashboard-only check").
SETTLE_OWNER_BLOCKER_SITES='(railway|aws|gcp|google cloud|firebase|play|cloudflare|vercel|netlify|supabase|sentry|doppler|github|apple developer|app store connect)'
SETTLE_OWNER_BLOCKER_WORDS=(
  # a step only a person can take
  'human[- ]only (steps?|actions?|tasks?|changes?|administration)'
  '(a|an|one|is) (human|manual) (step|action|task)'
  '(needs?|requires?|takes?) ((a|one|some) )?(human|manual) (steps?|actions?|tasks?)'
  '(purely )?human administration'
  '(owner|operator)[- ](only|gated) (steps?|actions?|changes?|tasks?|checks?|confirmations?|paths?|merges?|merge paths?)'
  'only (a human|a person|a maintainer|the owner|the maintainer) (can|could) (take|do|perform|make|get|obtain|provide|create|grant|set|merge|upgrade|purchase|verify|authori[sz]e|pay for)'
  'the (owner|maintainer)(.s)? (has to|needs to|must|is to) (create|add|set|store|rotate|enable|configure|grant|provide|provision|obtain|upgrade|purchase|verify|authori[sz]e|pay for)'
  'the (owner|maintainer) (creating|adding|setting|storing|rotating|enabling|configuring|granting|providing|provisioning|obtaining|upgrading|purchasing|verifying|authori[sz]ing|paying for)'
  'outside ((the )?(agent|factory|automation)(.s)? )?reach' 'no git-tracked representation'
  '(agent|factory|automation|pipeline|archon|run|bot|token)(.s)? (is |are |was )?not authori[sz]ed to'
  # a console or settings change, as a step
  "(steps?|actions?|changes?|tasks?) (in|on|via|through) (the )?(${SETTLE_OWNER_BLOCKER_SITES}[- ](console|dashboard)|doppler)"
  "(${SETTLE_OWNER_BLOCKER_SITES}[- ](console|dashboard)|(repo|repository|github|org|organi[sz]ation|environment)[- ](settings|secrets))( (and|\+) [a-z-]+)? (steps?|actions?|changes?|tasks?|administration)"
  "${SETTLE_OWNER_BLOCKER_SITES}( ?/ ?${SETTLE_OWNER_BLOCKER_SITES})? console administration"
  "${SETTLE_OWNER_BLOCKER_SITES}[- ](console|dashboard)[- ]only (steps?|actions?|changes?|tasks?|checks?|confirmations?|facts?|values?)"
  '(turn(s|ing)? on|enabl(e|es|ing)|set(ting)? up|configur(e|es|ing)) (the )?(branch protection|required reviewers)'
  # a hand merge of a gated path
  'merged? by hand' '(a|needs?( a)?|requires?( a)?) (hand|manual)[- ]merge'
  # an account or billing action
  '(an?|the) (account|billing) action'
  'owner[- ](only|gated) (payment method|account verification|billing change|plan upgrade|quota increase)'
)
SETTLE_OWNER_BLOCKER_RE=$(IFS='|'; echo "${SETTLE_OWNER_BLOCKER_WORDS[*]}")

# severity_tier <declared> <text> — <declared> when it is 1, 2 or 3, else 2;
# 3 whenever <text> matches the tier-3 floor.
severity_tier() {
  local tier=2
  [[ "$1" =~ ^[123]$ ]] && tier="$1"
  grep -qiwE "$SEVERITY_TIER3_RE" <<<"$2" && tier=3
  echo "$tier"
}

# owner_only_blocker <text> — 0 when <text> names a blocker only the owner can clear.
owner_only_blocker() {
  grep -qiwE "$SETTLE_OWNER_BLOCKER_RE" <<<"$1"
}

# An owner question on a security finding opens with a plain risk assessment
# (#357, the owner's answer on reli#1802 of 2026-11-28: "Too complex to
# understand. Don't ask questions without good context and real risk
# assessment"). A security finding is what the security audit files
# (sweep-audits.sh audit_spec): label SECURITY_FINDING_LABEL, title
# `[Security] SEC-…`. Either marks one; an issue with neither is not a
# security finding here.
#
# security_finding <label names, one per line> <title>
security_finding() {
  grep -qxiF "$SECURITY_FINDING_LABEL" <<<"$1" || grep -qiE '^\[security\]' <<<"$2"
}

# _risk_framing_part <impact|likelihood|options> <text> — the text after the
# first "<Label>:" up to the next Impact/Likelihood/Options/Detail label or the
# end; nothing when it is absent. A label counts only where a line or a
# sentence starts, after any list or emphasis markup ("- `Impact:`",
# "**Impact:**"), so "the impact: …" inside a sentence is prose, not a label.
# mawk (CI's awk) has no IGNORECASE, so the label is matched on tolower($0).
_risk_framing_part() {
  # shellcheck disable=SC2016  # the backticks are markdown, not shell
  sed -E 's/([.;!?])[ \t]+([-*>`]*[ \t]*(impact|likelihood|options|detail)[*`]*:)/\1\n\2/Ig' <<<"$2" \
    | awk -v want="$1" '
        { low = tolower($0) }
        match(low, /^[-*>` \t]*(impact|likelihood|options|detail)[*`]*:[*`]*/) {
          label = substr(low, 1, RLENGTH); gsub(/[^a-z]/, "", label)
          if (got || label != want) { if (got) exit; next }
          got = 1; $0 = substr($0, RLENGTH + 1); sub(/^[ \t]+/, "")
        }
        got { print }'
}

_risk_words() { tr -cs 'A-Za-z0-9' '\n' <<<"$1" | grep -c .; }

# risk_framing_missing <text> — the parts <text> lacks, comma-separated in the
# order impact,likelihood,options; empty when it carries all three. Each needs
# three words; Impact must also say whether data is exposed (the word "data")
# and Options must mark one option "(recommended)". These are structural checks:
# whether a Likelihood speaks to this app, not just the audit's severity, is
# for the direction settle gives the run (lib/settle-ship-outcome.sh).
risk_framing_missing() {
  local part
  local -a missing=()
  part=$(_risk_framing_part impact "$1")
  { [ "$(_risk_words "$part")" -ge 3 ] && grep -qiw data <<<"$part"; } || missing+=(impact)
  part=$(_risk_framing_part likelihood "$1")
  [ "$(_risk_words "$part")" -ge 3 ] || missing+=(likelihood)
  part=$(_risk_framing_part options "$1")
  { [ "$(_risk_words "$part")" -ge 3 ] && grep -qiF '(recommended)' <<<"$part"; } || missing+=(options)
  local IFS=,
  echo "${missing[*]}"
}

# risk_framing_parts <text> — "Impact: …", "Likelihood: …" and "Options: …",
# in that order, each from its own line, without the Detail that follows them.
risk_framing_parts() {
  local label
  for label in Impact Likelihood Options; do
    printf '%s: %s\n' "$label" "$(_risk_framing_part "${label,,}" "$1")"
  done
}
