#!/usr/bin/env bash
# Renders text the factory does not control inert in a GitHub issue, comment
# or PR body: a backtick run in it cannot close its code span or fence, and an
# @name in it cannot ping anyone.
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/markdown.sh"
#   body="**Node**: $(md_span "$node")"$'\n\n'"$(md_fence "$error")"
#   jq -r "$_MD_JQ"' "\(.title | md_span): \(.note | md_inert)"'
#
# GitHub resolves no mention inside a code span or fence, so md_span and
# md_fence close both gaps; md_inert is for text that renders as prose. Ported
# from workers/feedback/src/issue.ts (codeSpan, codeBlock, plainTitleText);
# interstellarai.net#495.

# Guard against being sourced more than once.
[ -n "${_ARCHON_MARKDOWN_SH:-}" ] && return 0
_ARCHON_MARKDOWN_SH=1

# The jq defs, for bodies built in jq: prepend "$_MD_JQ" to the program.
#   md_span  — inline code span one backtick longer than the longest run in the
#              text, padded with a space when the text starts or ends with one.
#              Line breaks become a space: a blank line would end the span.
#   md_fence — fenced block of max(3, longest run + 1) backticks, no info string.
#   md_inert — @ followed by U+200D (zero-width joiner), so no mention resolves.
# Each takes any JSON value, rendered as string interpolation would.
# shellcheck disable=SC2016
_MD_JQ='
def md_ticks: [tostring | scan("`+") | length] | max // 0;
def md_span: (tostring | gsub("[\r\n]+"; " ")) | ("`" * (md_ticks + 1)) as $t
  | (if test("^`|`$") then " " else "" end) as $p | $t + $p + . + $p + $t;
def md_fence: tostring | ("`" * ([md_ticks + 1, 3] | max)) as $f | $f + "\n" + . + "\n" + $f;
def md_inert: tostring | gsub("@"; "@\u200d");
'

# md_span <text> / md_fence <text> — echo the text wrapped, as the jq defs do.
md_span()  { jq -nr --arg s "$1" "$_MD_JQ"' $s | md_span'; }
md_fence() { jq -nr --arg s "$1" "$_MD_JQ"' $s | md_fence'; }

# md_inert <text> — echo the text with every @ made inert. Pure bash, so a
# per-line caller starts no subprocess.
md_inert() {
    local zwj=$'\xe2\x80\x8d'  # U+200D, as bytes: cron may run in the C locale
    printf '%s' "${1//@/@$zwj}"
}
