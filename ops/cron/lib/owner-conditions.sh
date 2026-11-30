#!/usr/bin/env bash
# The owner-only setup steps a "Not done: blocked on" verdict waits on, as
# conditions the factory can test against GitHub (#356).
#
#   source "$SCRIPT_DIR/lib/owner-conditions.sh"
#   conditions=$(oc_pending "$repo" "$verdict_block")   # settle: what to record
#   evidence=$(oc_check "$repo" "$condition"); rc=$?    # pickup: 0 holds, 1 unmet,
#                                                       # 2 unreadable, 3 unknown
#
# reli#1803 was parked on 2026-11-17 waiting on two per-environment
# RAILWAY_PROJECT_TOKEN secrets. The owner set both on 2026-11-19, and the
# question sat open until a person happened to check on 2026-11-28: nothing
# ever tested whether the step was done. Settle (lib/settle-ship-outcome.sh)
# now records each step this library can read off the verdict as a marker on
# its park comment, and issue-pickup (recheck_owner_conditions) tests them on
# every tick and releases the issue once all of them hold.
#
# The verdict is free prose, so the conditions are extracted against the
# repo's own environment names, and only three kinds exist, each read through
# an endpoint that returns metadata, never a secret's value:
#   env-secret <env> <NAME> present   environment <env> has secret <NAME>
#   repo-secret <NAME> absent         repository secret <NAME> no longer exists
#   env-branch-policy <env>           environment <env> has a deployment branch policy
# A wrong condition costs at most one run that blocks again; a missed one
# leaves the question as it was before #356.

[ -n "${_OWNER_CONDITIONS_SH:-}" ] && return 0
_OWNER_CONDITIONS_SH=1

# shellcheck source=lib/severity.sh
source "$(dirname "${BASH_SOURCE[0]}")/severity.sh"

OC_MARKER='archon-owner-condition'
OC_MAX=6
OC_WIDE_NAME_RE='[A-Z][A-Z0-9]*(_[A-Z0-9]+)+'
OC_REMOVE_RE='(delet|remov|drop)(e|es|ed|ing)'
OC_BRANCH_RE='deployment[- _]branch[- _]?(rules?|polic(y|ies)|restrictions?)|branch (rules?|restrictions?)'
# Every character a condition may hold goes into an API path unencoded.
OC_VALID_RE='^(env-secret [A-Za-z0-9_.-]+ [A-Z][A-Z0-9_]* present|repo-secret [A-Z][A-Z0-9_]* absent|env-branch-policy [A-Za-z0-9_.-]+)$'

# oc_valid <condition> — 0 when <condition> is one of the three kinds.
oc_valid() {
  [[ "$1" =~ $OC_VALID_RE ]]
}

# oc_describe <condition> — the condition in words.
oc_describe() {
  local -a w
  read -ra w <<<"$1"
  case "${w[0]}" in
    env-secret) printf "environment \`%s\` has secret \`%s\`\n" "${w[1]}" "${w[2]}" ;;
    repo-secret) printf "repository secret \`%s\` is deleted\n" "${w[1]}" ;;
    env-branch-policy) printf "environment \`%s\` has a deployment branch rule\n" "${w[1]}" ;;
  esac
}

# oc_extract <repo> <verdict_block> — the conditions the verdict names, one per
# line, at most OC_MAX. An environment counts only where a sentence names it
# as a whole word (`production` is not inside `deploy-production`); a secret
# counts for it only in a sentence that also says "environment", and not when
# a removal verb comes just before it.
oc_extract() {
  local repo="$1" sentence e q n
  local -a envs=() found
  while IFS= read -r e; do
    [[ "$e" =~ ^[A-Za-z0-9_.-]+$ ]] && envs+=("$e")
  done < <(gh api --paginate "repos/$repo/environments?per_page=100" --jq '.environments[].name' 2>/dev/null)
  while IFS= read -r sentence; do
    found=()
    for e in "${envs[@]}"; do
      q=${e//./\\.}
      grep -qE "(^|[ \`(/\"])${q}([ \`)/\",.;:']|\$)" <<<"$sentence" && found+=("$e")
    done
    grep -oE "\\b${OC_REMOVE_RE} (the )?([a-z]+ ){0,2}(repository|repo)([- ](level|wide|scoped))? (secrets? )?\`?${OC_WIDE_NAME_RE}" <<<"$sentence" \
      | grep -oE "${OC_WIDE_NAME_RE}\$" | sed 's/^/repo-secret /; s/$/ absent/'
    [ "${#found[@]}" -gt 0 ] || continue
    grep -qiE "$OC_BRANCH_RE" <<<"$sentence" && printf 'env-branch-policy %s\n' "${found[@]}"
    grep -qiwE 'environments?' <<<"$sentence" || continue
    while IFS= read -r n; do
      grep -qE "${OC_REMOVE_RE}( [^ ]+){0,5} \`?${n}" <<<"$sentence" && continue
      for e in "${found[@]}"; do printf 'env-secret %s %s present\n' "$e" "$n"; done
    done < <(grep -oE "$SEVERITY_SECRET_IDENT_RE" <<<"$sentence" | awk '!seen[$0]++')
  done < <(sed -E 's/([.;!?])( |$)/\1\n/g' <<<"$2") | awk '!seen[$0]++' | head -n "$OC_MAX"
}

# _oc_failed <gh output> — the return code of a failed lookup: 2 when GitHub
# refuses the factory's token, 1 for a 404, 3 for anything else.
_oc_failed() {
  case "$1" in
    *"HTTP 401"*|*"HTTP 403"*) return 2 ;;
    *"HTTP 404"*) return 1 ;;
    *) return 3 ;;
  esac
}

# oc_check <repo> <condition> — prints the evidence and returns 0 when the
# condition holds; 1 when it does not, 2 when GitHub refuses to show it, 3
# when the lookup failed otherwise or the condition is not valid.
oc_check() {
  local repo="$1" out rc
  local -a w
  oc_valid "$2" || return 3
  read -ra w <<<"$2"
  case "${w[0]}" in
    env-secret)
      if out=$(gh api "repos/$repo/environments/${w[1]}/secrets/${w[2]}" --jq .updated_at 2>&1); then
        printf "environment \`%s\` has secret \`%s\` (updated %s)\n" "${w[1]}" "${w[2]}" "$out"
        return 0
      fi
      _oc_failed "$out" ;;
    repo-secret)
      out=$(gh api "repos/$repo/actions/secrets/${w[1]}" --jq .updated_at 2>&1) && return 1
      _oc_failed "$out"; rc=$?
      [ "$rc" = 1 ] || return "$rc"
      printf "repository secret \`%s\` is gone (GitHub answers 404)\n" "${w[1]}" ;;
    env-branch-policy)
      out=$(gh api "repos/$repo/environments/${w[1]}" \
        --jq '.deployment_branch_policy // empty | if .protected_branches then "protected branches only" else "custom branch policies" end' 2>&1) \
        || { _oc_failed "$out"; return; }
      [ -n "$out" ] || return 1
      printf "environment \`%s\` deploys only from %s\n" "${w[1]}" "$out" ;;
  esac
}

# oc_pending <repo> <verdict_block> — the conditions the verdict names that do
# not hold now: one already true cannot be what the run is blocked on.
oc_pending() {
  local c
  while IFS= read -r c; do
    oc_check "$1" "$c" >/dev/null && continue
    echo "$c"
  done < <(oc_extract "$1" "$2")
}

# oc_markers <conditions> [suffix] — the marker for each condition: the park
# comment's with no suffix, the release's with -met, the refusal's with
# -unreadable.
oc_markers() {
  local c
  while IFS= read -r c; do
    [ -n "$c" ] && echo "<!-- $OC_MARKER${2:-}: $c -->"
  done <<<"$1"
}

# oc_question_note <conditions> — the sentence settle adds to its question.
oc_question_note() {
  local c words=""
  while IFS= read -r c; do
    [ -n "$c" ] && words+="${words:+; }$(oc_describe "$c")"
  done <<<"$1"
  echo "The factory re-checks on every pickup whether ${words}, and once all of them hold it answers this question itself with the evidence and runs the issue again (#356)."
}
