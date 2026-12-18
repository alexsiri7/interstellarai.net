#!/usr/bin/env bats
# Tests for ops/host/archon-user/workflows/archon-requirements-audit.yaml: the
# specification it audits against (its spec-source and load-spec bash nodes,
# run on fixture repos), the labels its issues get, and the closing-comment
# marker ops/cron/morning-pass.sh reads (#430).
#
# Run: npx bats@1.13.0 ops/cron/tests/requirements-audit-workflow.bats

WORKFLOW="$BATS_TEST_DIRNAME/../../host/archon-user/workflows/archon-requirements-audit.yaml"
MORNING_PASS="$BATS_TEST_DIRNAME/../morning-pass.sh"

setup() {
    REPO="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$REPO"
}

# node_block <id> — the node's lines, up to the next node.
node_block() {
    awk -v id="  - id: $1" '$0 == id { n = 1; print; next } n && /^  - id: / { exit } n' "$WORKFLOW"
}

# node_bash <id> — the node's bash script, unindented.
node_bash() {
    node_block "$1" | awk '/^    bash: \|$/ { b = 1; next } b && !/^      / && !/^$/ { exit } b { sub(/^      /, ""); print }'
}

spec_source() { (cd "$REPO" && bash -c "$(node_bash spec-source)"); }

# load_spec — load-spec run on spec-source's output, substituted the way the
# engine substitutes a node output into a bash node (single-quoted).
load_spec() {
    local src
    src=$(spec_source)
    (cd "$REPO" && bash -c "$(node_bash load-spec | sed "s/\\\$spec-source\\.output/'$src'/g")")
}

spec() { mkdir -p "$REPO/openspec/specs/$1"; printf '%s\n' "${@:2}" > "$REPO/openspec/specs/$1/spec.md"; }
yaml() { mkdir -p "$REPO/requirements"; echo "requirements: [{id: REQ-1, title: login}]" > "$REPO/requirements/requirements.yaml"; }

@test "openspec specs are the source, even beside a requirements.yaml" {
    spec auth "# Auth"
    run spec_source
    [ "$output" = openspec ]
    yaml
    run spec_source
    [ "$output" = openspec ]
}

@test "requirements.yaml is the source without openspec specs, or with an openspec/specs/ that holds none" {
    yaml
    run spec_source
    [ "$output" = requirements-yaml ]
    mkdir -p "$REPO/openspec/specs/empty"
    touch "$REPO/openspec/specs/empty/README.md"
    run spec_source
    [ "$output" = requirements-yaml ]
}

@test "with neither, the source is none" {
    run spec_source
    [ "$output" = none ]
}

@test "load-spec indexes each openspec spec by its requirement titles, without the scenarios" {
    spec scoring "# Scoring" "### Requirement: Daily streak" "The system SHALL count a streak." \
        "#### Scenario: streak kept" "- WHEN a user plays two days" "### Requirement: Best score"
    spec auth "### Requirement: Sign in"
    run load_spec
    [ "$status" -eq 0 ]
    [[ "$output" == *"openspec/specs/auth/spec.md"$'\n'"- Sign in"$'\n'"== openspec/specs/scoring/spec.md"$'\n'"- Daily streak"$'\n'"- Best score"* ]]
    [[ "$output" != *"streak kept"* ]]
    [[ "$output" != *"SHALL count"* ]]
}

@test "load-spec prints requirements.yaml whole when it is the source" {
    yaml
    run load_spec
    [ "$status" -eq 0 ]
    [[ "$output" == *"requirements: [{id: REQ-1, title: login}]"* ]]
}

@test "disagreements are filed under requirements-gap only; undocumented behaviour under enhancement only" {
    run node_block file-issues
    [[ "$output" == *'ONLY `requirements-gap`'* ]]
    [[ "$output" != *"--label enhancement"* ]]
    [[ "$output" != *"orphan:"* ]]
    run node_block group-undocumented
    [[ "$output" == *"--label enhancement"* ]]
    [[ "$output" != *"--label requirements-gap"* ]]
    [[ "$output" != *'--label "requirements-gap"'* ]]
}

@test "every node that closes an issue marks its comment with the marker the morning pass reads" {
    local marker
    marker=$(sed -n "s/^REQUIREMENTS_AUDIT_SETTLED_MARKER='\(.*\)'$/\1/p" "$MORNING_PASS")
    [ -n "$marker" ]
    local node
    for node in recheck group-undocumented; do
        node_block "$node" | grep -q 'gh issue close'
        node_block "$node" | grep -qF "$marker"
    done
    [ "$(grep -c 'gh issue close' "$WORKFLOW")" -eq 2 ]
}

@test "coverage.yaml is validated and its PR opened only with the requirements.yaml source" {
    local node
    for node in validate create-pr; do
        node_block "$node" | grep -qxF "    when: \"\$spec-source.output == 'requirements-yaml'\""
    done
}

# create-pr used to receive validate's VALIDATION_STATUS as inert context,
# with nothing telling it to act on a FAIL (#447 R3) — it would still commit,
# push and open the draft PR off a coverage.yaml validate had just rejected.
@test "create-pr is explicitly told to stop on VALIDATION_STATUS: FAIL before it stages, commits or pushes anything" {
    local block
    block=$(node_block create-pr)
    grep -qF 'VALIDATION_STATUS: FAIL' <<<"$block"
    grep -qE 'stop now|stop\.' <<<"$block"
    # The gate instruction must precede the git/gh steps it guards.
    local gate_line stage_line
    gate_line=$(grep -nF 'VALIDATION_STATUS: FAIL' <<<"$block" | head -1 | cut -d: -f1)
    stage_line=$(grep -nF 'git add requirements/coverage.yaml' <<<"$block" | head -1 | cut -d: -f1)
    [ "$gate_line" -lt "$stage_line" ]
}

# file-issues and group-undocumented hardcode "requirements-gap" and
# "enhancement" as bare literals (#430 R2): nothing else ties them to
# issue-pickup-cron.sh's INGEST_LABELS (which label auto-queues without
# vetting) or lib/human-labels.sh's HUMAN_LABELS (which label never does).
# This proves today's literals still agree with those live arrays, the same
# way the marker test above reads the marker out of morning-pass.sh instead
# of hardcoding it a second time.
@test "the workflow's hardcoded labels still agree with the live ingest/human-label arrays" {
    local ingest_line
    ingest_line=$(grep '^INGEST_LABELS=' "$BATS_TEST_DIRNAME/../issue-pickup-cron.sh")
    [[ "$ingest_line" == *'"enhancement"'* ]]
    [[ "$ingest_line" != *'"requirements-gap"'* ]]

    # shellcheck source=../lib/human-labels.sh
    source "$BATS_TEST_DIRNAME/../lib/human-labels.sh"
    [ "$REQUIREMENTS_GAP_LABEL" = "requirements-gap" ]
    local l enhancement_is_human=0 gap_is_human=0
    for l in "${HUMAN_LABELS[@]}"; do
        [ "$l" = "enhancement" ] && enhancement_is_human=1
        [ "$l" = "$REQUIREMENTS_GAP_LABEL" ] && gap_is_human=1
    done
    [ "$enhancement_is_human" -eq 0 ]
    [ "$gap_is_human" -eq 1 ]
}
