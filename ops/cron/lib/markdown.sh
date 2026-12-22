#!/usr/bin/env bash
# Renders text the factory does not control inert in a GitHub issue, comment
# or PR body: a backtick run in it cannot close its code span or fence, and an
# @name in it, written literally or as a character reference, cannot ping
# anyone.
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
#   md_inert — the & of &# and &commat; as &amp;, so no character reference
#              (&#64;) decodes into an @, and @ followed by U+200D (zero-width
#              joiner), so no mention resolves. Any other & is left alone: a
#              bare URL does not decode &amp;. In a code span inside such text
#              that &amp; shows as is, and a bare URL containing an @ gets the
#              joiner too, which changes where it points.
# Each takes any JSON value, rendered as string interpolation would.
# shellcheck disable=SC2016
_MD_JQ='
def md_ticks: [tostring | scan("`+") | length] | max // 0;
def md_span: (tostring | gsub("[\r\n]+"; " ")) | ("`" * (md_ticks + 1)) as $t
  | (if test("^`|`$") then " " else "" end) as $p | $t + $p + . + $p + $t;
def md_fence: tostring | ("`" * ([md_ticks + 1, 3] | max)) as $f | $f + "\n" + . + "\n" + $f;
def md_inert: tostring | gsub("&(?=#|commat;)"; "&amp;") | gsub("@"; "@\u200d");
'

# md_span <text> / md_fence <text> — echo the text wrapped, as the jq defs do.
md_span()  { jq -nr --arg s "$1" "$_MD_JQ"' $s | md_span'; }
md_fence() { jq -nr --arg s "$1" "$_MD_JQ"' $s | md_fence'; }

# md_inert <text> — echo the text made inert, as the jq def does. Pure bash, so
# a per-line caller starts no subprocess.
md_inert() {
    local zwj=$'\xe2\x80\x8d'  # U+200D, as bytes: cron may run in the C locale
    local amp='&amp;'
    # Quoted: bash 5.2 expands a bare & in a replacement to the match.
    local text="${1//'&#'/"$amp#"}"
    text="${text//'&commat;'/"${amp}commat;"}"
    printf '%s' "${text//@/@$zwj}"
}
