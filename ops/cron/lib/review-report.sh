#!/usr/bin/env bash
# The PR comment an archon review run posts as its report, and what it says.
#
# Each review round rewrites one comment carrying $REVIEW_REPORT_MARKER; its
# "Reviewed commit:" line names the head it judged and its "Verdict:" line
# what it decided. Only a trusted author's report counts (lib/trust.sh).
#
#   source "$SCRIPT_DIR/lib/trust.sh"
#   source "$SCRIPT_DIR/lib/review-report.sh"
#   report_verdict <body>                       # ready, not-ready or unknown
#   report_reviewed_sha <body>                  # the "Reviewed commit:" line's sha, or ""
#   latest_review_report <project> <pr>         # "<sha>\t<verdict>\t<url>"
#   latest_review_report_body <project> <pr> [<head>]  # decoded body

[ -n "${_REVIEW_REPORT_SH:-}" ] && return 0
_REVIEW_REPORT_SH=1

REVIEW_REPORT_MARKER='<!-- archon-review-report -->'

# report_verdict <body> — ready, not-ready or unknown, for a review report
# body with its markdown emphasis stripped. The report's own "Verdict:" line
# decides ("Verdict: ready" exactly, or "Verdict: not ready ..."); only a
# report without one falls back to its "ready: true|false".
report_verdict() {
  local verdict
  verdict=$(printf '%s\n' "$1" | grep -iE -m1 '^verdict:' || true)
  if [ -n "$verdict" ]; then
    if printf '%s' "$verdict" | grep -qiE '^verdict: *ready[[:space:]]*$'; then echo ready
    elif printf '%s' "$verdict" | grep -qiE '^verdict: *not ready'; then echo not-ready
    else echo unknown; fi
  elif printf '%s\n' "$1" | grep -qiE 'ready: *false'; then echo not-ready
  elif printf '%s\n' "$1" | grep -qiE 'ready: *true'; then echo ready
  else echo unknown; fi
}

# report_reviewed_sha <body> — the report's "Reviewed commit:" line, with any
# markdown/backtick noise after the sha trimmed off. "" when the body names
# none. Always exits 0 (a caller under pipefail must not trip on a report with
# no such line).
report_reviewed_sha() {
  printf '%s\n' "$1" | grep -iE -m1 '^reviewed commit:' \
    | sed -E 's/^[^:]*: *//; s/[[:space:]].*$//' || true
}

# latest_review_report <project> <pr> — print "<reviewed sha>\t<verdict>\t<url>"
# for the PR's newest trusted review report (by updated_at: the run rewrites
# one comment each round); the verdict is report_verdict's. Exit 1 when there
# is none, 2 when the comments cannot be read.
latest_review_report() {
  local rows login type url b64 body reviewed
  rows=$(gh api --paginate "repos/alexsiri7/$1/issues/$2/comments" \
    --jq ".[] | select((.body // \"\") | contains(\"$REVIEW_REPORT_MARKER\")) | [(.updated_at // .created_at // \"\"), (.user.login // \"\"), (.user.type // \"\"), (.html_url // \"\"), (.body | @base64)] | @tsv" \
    2>/dev/null) || return 2
  while IFS=$'\t' read -r _ login type url b64; do
    [ -n "$b64" ] || continue
    trust_comment_author_ok "$login" "$type" || continue
    body=$(printf '%s' "$b64" | base64 -d 2>/dev/null | tr -d '*`') || return 2
    reviewed=$(report_reviewed_sha "$body")
    # "-" for a report naming no commit: read's tab IFS would drop an empty field.
    printf '%s\t%s\t%s\n' "${reviewed:--}" "$(report_verdict "$body")" "$url"
    return 0
  done < <(printf '%s\n' "$rows" | sort -r)
  return 1
}

# latest_review_report_body <project> <pr> [<head>] — print the decoded body
# of the PR's newest trusted review report comment (by updated_at: the run
# rewrites one comment each round), markdown emphasis stripped. Given a head,
# only when that report's "Reviewed commit:" line is that head; a report on
# an earlier head is stale. Exit 1 when there is no report, no trusted one,
# or (given a head) none matching it; also exit 1 when the comments cannot be
# read (callers treat an unreadable report the same as none).
latest_review_report_body() {
  local rows login type b64 body reviewed
  rows=$(gh api --paginate "repos/alexsiri7/$1/issues/$2/comments" \
    --jq ".[] | select((.body // \"\") | contains(\"$REVIEW_REPORT_MARKER\")) | [(.updated_at // .created_at // \"\"), (.user.login // \"\"), (.user.type // \"\"), (.body | @base64)] | @tsv" \
    2>/dev/null) || return 1
  [ -n "$rows" ] || return 1
  while IFS=$'\t' read -r _ login type b64; do
    [ -n "$b64" ] || continue
    trust_comment_author_ok "$login" "$type" || continue
    body=$(printf '%s' "$b64" | base64 -d 2>/dev/null | tr -d '*`') || return 1
    if [ -n "${3:-}" ]; then
      reviewed=$(report_reviewed_sha "$body")
      [ "$reviewed" = "$3" ] || return 1
    fi
    printf '%s\n' "$body"
    return 0
  done < <(printf '%s\n' "$rows" | sort -r)
  return 1
}
