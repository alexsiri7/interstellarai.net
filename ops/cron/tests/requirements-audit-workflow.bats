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

# validate_node — validate run against $REPO/requirements/coverage.yaml, the
# way spec_source/load_spec run spec-source/load-spec.
validate_node() { (cd "$REPO" && bash -c "$(node_bash validate)"); }

# load_spec — load-spec run on spec-source's output, substituted the way the
# engine substitutes a node output into a bash node (single-quoted).
load_spec() {
    local src
    src=$(spec_source)
    (cd "$REPO" && bash -c "$(node_bash load-spec | sed "s/\\\$spec-source\\.output/'$src'/g")")
}

# group_undocumented_login — group-undocumented-login run with a stub gh on
# PATH, the way spec_source/load_spec run their nodes, so a branch swap is
# caught by which branch actually executes rather than only by substrings
# present somewhere in the node's text (review #447 R6).
group_undocumented_login() {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "called" >> "$GH_CALLS"
echo "stub-login"
EOF
    chmod +x "$bin/gh"
    : > "$BATS_TEST_TMPDIR/gh-calls"
    env GITHUB_APP_SLUG="${GITHUB_APP_SLUG:-}" GH_CALLS="$BATS_TEST_TMPDIR/gh-calls" PATH="$bin:$PATH" \
        bash -c "$(node_bash group-undocumented-login)"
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

# group-undocumented's issue-selection step used to pick the oldest open
# issue of the right title by ANY author, with no author check (review #447
# R1) — on a public repo a stranger's issue of the right title could become
# "the" group issue that a privileged session reads, edits and closes real
# findings against. sweep-audits.sh's own match for this issue
# (`creator=$login`) already scopes it to the factory's own login.
@test "the group issue is looked up scoped to the run's own author, not any author" {
    local block
    block=$(node_block group-undocumented)
    grep -qF -- '--author "$group-undocumented-login.output"' <<<"$block"
}

# group-undocumented-login used to be `gh api user --jq .login` / `--author
# @me` inlined into the group-undocumented prompt, which both resolve via
# /user — a call an installation token cannot make (review #447 R2), unlike
# gh_factory_creator_login's App-mode branch for this exact same gap in
# sweep-audits.sh. Archon's own App mode sets GITHUB_APP_SLUG in the run's
# environment, so the bash node branches on that instead of needing
# gh-factory.sh's sudo/app.env machinery.
@test "the group issue's author login resolves in App mode without calling /user" {
    local block
    block=$(node_bash group-undocumented-login)
    [[ "$block" == *'-n "$GITHUB_APP_SLUG"'* ]]
    [[ "$block" == *'${GITHUB_APP_SLUG}[bot]'* ]]
    [[ "$block" == *'gh api user --jq .login'* ]]
}

# The substring test above proves both branches' text exists, but not which
# one runs — a branch swap (if/else bodies exchanged) would still pass it
# (review #447 R6). This executes the node for real, the way spec_source/
# load_spec already do for their nodes.
@test "the group issue's login node actually takes the App-mode branch when GITHUB_APP_SLUG is set" {
    GITHUB_APP_SLUG=alex-siri-ltd-factory
    run group_undocumented_login
    [ "$status" -eq 0 ]
    [ "$output" = "alex-siri-ltd-factory[bot]" ]
    [ ! -s "$BATS_TEST_TMPDIR/gh-calls" ]
}

@test "the group issue's login node actually falls back to gh api user when GITHUB_APP_SLUG is unset" {
    unset GITHUB_APP_SLUG
    run group_undocumented_login
    [ "$status" -eq 0 ]
    [ "$output" = "stub-login" ]
    grep -qx called "$BATS_TEST_TMPDIR/gh-calls"
}

@test "the group issue's login node runs before the node that consumes it" {
    node_block group-undocumented | grep -q 'depends_on:.*group-undocumented-login'
}

# The grouped issue's title prefix is hand-duplicated between sweep-audits.sh
# and this workflow (review #447 R2) — unlike the marker and label pairs
# below, nothing enforced the two sides agreeing. This reads the prefix out
# of sweep-audits.sh instead of hardcoding it a second time.
@test "the grouped issue's title agrees with sweep-audits.sh's own title-prefix match" {
    local prefix
    prefix=$(sed -n 's/^ *group_title_prefix="\(.\{1,\}\)"$/\1/p' "$BATS_TEST_DIRNAME/../sweep-audits.sh")
    [ -n "$prefix" ]
    node_block group-undocumented | grep -qF "gh issue create --title \"$prefix"
}

# sweep-audits.sh counts the grouped issue as findings only when it sees a
# comment matching this regex, written by an LLM prompt node instructed to
# produce the literal text (review #447 R2) — nothing enforced the two sides
# agreeing, unlike the title prefix above. This reads the regex out of
# sweep-audits.sh and the instructed literal out of the workflow, instead of
# hand-typing either a second time, and proves one matches the other.
@test "the grouped issue's 'Added N items' comment agrees with sweep-audits.sh's own regex match" {
    local regex literal instance
    regex=$(sed -n 's/.*test("\(\^Added[^"]*\)").*/\1/p' "$BATS_TEST_DIRNAME/../sweep-audits.sh")
    [ -n "$regex" ]
    literal=$(node_block group-undocumented | sed -n 's/.*--body "\(Added[^"]*\)".*/\1/p')
    [ -n "$literal" ]
    instance=${literal/<k>/3}
    [ "$(jq -n --arg s "$instance" --arg r "$regex" '$s | test($r)')" = true ]
}

# The app/<slug> <-> <slug>[bot] identity fold trust_canon_login (lib/trust.sh)
# owns is re-described in English for this node's prompt, which cannot call
# the bash function (review #447 R1) — unlike the title-prefix and
# comment-literal pairs above, nothing tied the two descriptions together.
# This reads trust_canon_login's two steps (lowercase; then strip the app/
# prefix and append [bot]) out of lib/trust.sh in their actual order and
# asserts the prompt still names both operations in that same order, instead
# of hand-typing the fold's description a second time.
@test "the group-undocumented node's app/<slug> normalization instructions agree with lib/trust.sh's trust_canon_login" {
    local trust_fn
    trust_fn=$(awk '/^trust_canon_login\(\) \{/,/^}/' "$BATS_TEST_DIRNAME/../lib/trust.sh")
    [ -n "$trust_fn" ]
    local lower_line strip_line
    lower_line=$(grep -nF '${1,,}' <<<"$trust_fn" | head -1 | cut -d: -f1)
    strip_line=$(grep -nF 'app/*' <<<"$trust_fn" | head -1 | cut -d: -f1)
    [ -n "$lower_line" ] && [ -n "$strip_line" ]
    [ "$lower_line" -lt "$strip_line" ]

    local prose
    prose=$(node_block group-undocumented | tr '\n' ' ' | tr -s ' ')
    grep -qF 'trust_canon_login' <<<"$prose"
    [[ "$prose" == *"lowercase, then strip the \`app/\` prefix and add \`[bot]\`"* ]]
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

# A trigger_rule on synthesize or on a node acting on its output would let
# one trace's half of the audit file issues, close them or open a PR (#463).
@test "synthesize and every node acting on its output run only when both traces succeeded" {
    node_block synthesize | grep -qxF '    depends_on: [trace-forward, trace-reverse]'
    local node
    for node in validate file-issues group-undocumented; do
        node_block "$node" | grep -qE '^    depends_on: \[(.*, )?synthesize(, .*)?\]$'
    done
    node_block create-pr | grep -qE '^    depends_on: \[(.*, )?validate(, .*)?\]$'
    for node in synthesize validate file-issues group-undocumented create-pr; do
        if node_block "$node" | grep -q '^    trigger_rule:'; then return 1; fi
    done
}

@test "coverage.yaml is validated and its PR opened only with the requirements.yaml source" {
    local node
    for node in validate create-pr; do
        node_block "$node" | grep -qxF "    when: \"\$spec-source.output == 'requirements-yaml'\""
    done
}

# Nothing ran validate's own bash body before (#447 R4) — only that its
# `when:` matched create-pr's. A regression weakening its structural check
# (e.g. dropping the coverage: key assertion) would report PASS on a
# malformed coverage.yaml and no test would notice.
@test "validate fails a missing or structurally broken coverage.yaml, and passes a well-formed one" {
    run validate_node
    [[ "$output" == *"VALIDATION_STATUS: FAIL"* ]]

    mkdir -p "$REPO/requirements"
    cat > "$REPO/requirements/coverage.yaml" <<'EOF'
meta:
  generated: 2026-01-01
orphans: []
EOF
    run validate_node
    [[ "$output" == *"VALIDATION_STATUS: FAIL"* ]]

    # coverage: present, meta: absent — isolates the meta half of the
    # conjunction (review #447 R5): a regression dropping it would still
    # report PASS here, since the only other fixture missing a key is this
    # one's mirror image (coverage: absent).
    cat > "$REPO/requirements/coverage.yaml" <<'EOF'
coverage: []
orphans: []
EOF
    run validate_node
    [[ "$output" == *"VALIDATION_STATUS: FAIL"* ]]

    cat > "$REPO/requirements/coverage.yaml" <<'EOF'
meta:
  generated: 2026-01-01
coverage: []
orphans: []
EOF
    run validate_node
    [[ "$output" == *"VALIDATION_STATUS: PASS"* ]]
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
    local file_issues_label group_label
    file_issues_label=$(node_block file-issues | sed -n 's/.*gh label create \([^ ]*\).*/\1/p' | head -1)
    group_label=$(node_block group-undocumented | sed -n 's/.*--label \([^ ]*\).*/\1/p' | head -1)
    [ -n "$file_issues_label" ]
    [ -n "$group_label" ]

    local ingest_line
    ingest_line=$(grep '^INGEST_LABELS=' "$BATS_TEST_DIRNAME/../issue-pickup-cron.sh")
    [[ "$ingest_line" == *'"enhancement"'* ]]
    [[ "$ingest_line" != *'"requirements-gap"'* ]]

    # shellcheck source=../lib/human-labels.sh
    source "$BATS_TEST_DIRNAME/../lib/human-labels.sh"
    [ "$REQUIREMENTS_GAP_LABEL" = "requirements-gap" ]
    [ "$file_issues_label" = "$REQUIREMENTS_GAP_LABEL" ]
    [ "$group_label" = "enhancement" ]
    local l enhancement_is_human=0 gap_is_human=0
    for l in "${HUMAN_LABELS[@]}"; do
        [ "$l" = "enhancement" ] && enhancement_is_human=1
        [ "$l" = "$REQUIREMENTS_GAP_LABEL" ] && gap_is_human=1
    done
    [ "$enhancement_is_human" -eq 0 ]
    [ "$gap_is_human" -eq 1 ]
}
