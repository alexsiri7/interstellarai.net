#!/usr/bin/env bats
# Unit tests for ops/cron/lib/markdown.sh — text the factory does not control
# cannot close its code span or fence, and cannot @mention anyone (#495).
#
# Run: bunx bats ops/cron/tests/markdown.bats

# shellcheck disable=SC2016 # backticks are literal Markdown throughout

setup() {
    unset _ARCHON_MARKDOWN_SH
    SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    source "$SCRIPT_DIR/lib/markdown.sh"
    ZWJ=$'\xe2\x80\x8d'
}

@test "md_span leaves a plain value as a one-backtick span" {
    [ "$(md_span 'models/objects/lute.glb')" = '`models/objects/lute.glb`' ]
}

@test "md_span outlasts the longest backtick run in the value" {
    [ "$(md_span 'a``b`c')" = '```a``b`c```' ]
}

@test "md_span pads a value that starts or ends with a backtick" {
    [ "$(md_span '`x')" = '`` `x ``' ]
    [ "$(md_span 'x`')" = '`` x` ``' ]
}

@test "md_fence uses three backticks for plain text and outlasts a fence inside it" {
    [ "$(md_fence 'boom')" = $'```\nboom\n```' ]
    [ "$(md_fence $'one\n```\ntwo')" = $'````\none\n```\ntwo\n````' ]
}

@test "md_inert puts a zero-width joiner after every @" {
    [ "$(md_inert 'cc @alice and @bob')" = "cc @${ZWJ}alice and @${ZWJ}bob" ]
}

@test "the jq md_inert makes every @ inert, as the bash one does" {
    local out
    out=$(jq -nr --arg s 'cc @alice and @bob' "$_MD_JQ"' $s | md_inert')
    [ "$out" = "cc @${ZWJ}alice and @${ZWJ}bob" ]
    [ "$out" = "$(md_inert 'cc @alice and @bob')" ]
}

@test "md_inert leaves no character reference to decode into an @" {
    local value='&#64;a &commat;b &#x40;c <i>&#64d</i>'
    local want='&amp;#64;a &amp;commat;b &amp;#x40;c <i>&amp;#64d</i>'
    [ "$(md_inert "$value")" = "$want" ]
    [ "$(jq -nr --arg s "$value" "$_MD_JQ"' $s | md_inert')" = "$want" ]
}

@test "md_inert leaves an & that starts no @ reference alone, so URLs keep their parameters" {
    local value='https://example.com/s?a=1&b=2&comma=3 www.example.com/?x=1&y=2 R&D &amp; `a && b`'
    [ "$(md_inert "$value")" = "$value" ]
    [ "$(jq -nr --arg s "$value" "$_MD_JQ"' $s | md_inert')" = "$value" ]
}

@test "md_span keeps a value with line breaks on one line" {
    [ "$(md_span $'a\r\n\n@bob')" = '`a @bob`' ]
}

@test "the jq defs render null and numbers as interpolation would" {
    [ "$(jq -nr "$_MD_JQ"' [null, 7 | md_span, md_inert] | join(" ")')" = '`null` null `7` 7' ]
    [ "$(jq -nr "$_MD_JQ"' null | md_fence')" = $'```\nnull\n```' ]
}
