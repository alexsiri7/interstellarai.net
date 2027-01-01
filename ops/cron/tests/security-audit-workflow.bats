#!/usr/bin/env bats
# Tests for ops/host/archon-user/workflows/archon-security-audit.yaml: its
# repo-visibility node (run against a stub gh), and the label, title and
# Severity line its issues keep so the pipeline still reads them while the
# detail is withheld on a repo that is not private (#487).
#
# Run: npx bats@1.13.0 ops/cron/tests/security-audit-workflow.bats

WORKFLOW="$BATS_TEST_DIRNAME/../../host/archon-user/workflows/archon-security-audit.yaml"

# node_block <id> — the node's lines, up to the next node.
node_block() {
    awk -v id="  - id: $1" '$0 == id { n = 1; print; next } n && /^  - id: / { exit } n' "$WORKFLOW"
}

# node_bash <id> — the node's bash script, unindented.
node_bash() {
    node_block "$1" | awk '/^    bash: \|$/ { b = 1; next } b && !/^      / && !/^$/ { exit } b { sub(/^      /, ""); print }'
}

setup() {
    REPO="$BATS_TEST_TMPDIR/repo"
    git init -q "$REPO"
    git -C "$REPO" remote add origin git@github.com:example/site.git
}

# repo_visibility <gh exit status> <gh output> — repo-visibility run in a
# clone of example/site with a stub gh on PATH that records its arguments.
repo_visibility() {
    local bin="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$bin"
    cat > "$bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$BATS_TEST_TMPDIR/gh-calls"
printf '%s\n' "$2"
exit $1
EOF
    chmod +x "$bin/gh"
    (cd "$REPO" && PATH="$bin:$PATH" bash -c "$(node_bash repo-visibility)")
}

# withheld_body — the body template file-issues files on a repo that is not private.
withheld_body() {
    node_block file-issues | awk '/withhold the detail/ { w = 1 } w && /^        ```$/ { if (b) exit; b = 1; next } b { sub(/^        /, ""); print }'
}

@test "repo-visibility reports the visibility gh gives for the origin repo" {
    run repo_visibility 0 public
    [ "$output" = public ]
    grep -qF 'api repos/example/site' "$BATS_TEST_TMPDIR/gh-calls"
    run repo_visibility 0 private
    [ "$output" = private ]
}

@test "repo-visibility reports unknown when gh fails or answers anything else" {
    run repo_visibility 1 private
    [ "$output" = unknown ]
    run repo_visibility 0 ""
    [ "$output" = unknown ]
    run repo_visibility 0 secret
    [ "$output" = unknown ]
}

@test "file-issues runs after repo-visibility and is given its output" {
    node_block file-issues | grep -q 'depends_on:.*repo-visibility'
    node_block file-issues | grep -qF 'Repository visibility: $repo-visibility.output'
}

# A run that dies in validate or the PR step still files what it found (#591).
@test "file-issues runs whatever became of the steps before it" {
    node_block file-issues | grep -qx '    trigger_rule: all_done'
    node_block file-issues | grep -q 'depends_on:.*create-pr'
    ! node_block repo-visibility | grep -qE 'depends_on:.*(fix-security|validate)' || false
}

# file-issues takes .pr-number to mean the fixes are delivered; without it every
# CRITICAL and HIGH finding is filed too.
@test "create-pr saves the PR number only once the PR is ready and set to merge" {
    local script bin="$BATS_TEST_TMPDIR/bin"
    export ARTIFACTS_DIR="$BATS_TEST_TMPDIR" FAILS
    script=$(node_block create-pr | awk '/^ *```bash$/ { b = 1; next } /^ *```$/ { b = 0 } b')
    [ "$(node_block create-pr | grep -c '> .*\.pr-number')" -eq 1 ]
    mkdir -p "$bin"
    cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
[ "$2" != "$FAILS" ] || exit 1
[ "$2" != view ] || echo 7
EOF
    chmod +x "$bin/gh"
    for FAILS in ready merge; do
        (cd "$REPO" && PATH="$bin:$PATH" bash -c "$script") || true
        [ ! -e "$ARTIFACTS_DIR/.pr-number" ]
    done
    FAILS=""
    (cd "$REPO" && PATH="$bin:$PATH" bash -c "$script")
    [ "$(cat "$ARTIFACTS_DIR/.pr-number")" = 7 ]
}

@test "only the private branch files a finding's file:line; the withheld body has none" {
    local body
    body=$(withheld_body)
    [ -n "$body" ]
    [[ "$body" != *"file:line"* ]]
    [[ "$body" != *"suggested fix"* ]]
    [ "$(node_block file-issues | grep -c 'file:line')" -eq 1 ]
    node_block file-issues | grep -F 'file:line' | grep -qF '**Severity:** <LEVEL>'
}

# settle-ship-outcome.sh's accept-and-document path (#377) reads the severity
# from the body's first **Severity:** line; this reads its regex out of that
# file instead of typing it a second time.
@test "the withheld body's first line is the Severity line settle-ship-outcome.sh matches" {
    local regex first
    regex=$(sed -n "s/.*accept_severity=\$(grep -m1 -oiE '\([^']*\)'.*/\1/p" "$BATS_TEST_DIRNAME/../lib/settle-ship-outcome.sh")
    [ -n "$regex" ]
    first=$(withheld_body | head -1)
    [[ "$first" == '**Severity:** <CRITICAL|HIGH|MEDIUM|LOW>' ]]
    grep -qiE "$regex" <<<"${first/<*>/MEDIUM}"
    grep -qiE "$regex" <<<"${first/<*>/LOW}"
}

@test "issues are filed with the label and title prefix security_finding recognises" {
    # shellcheck source=../lib/human-labels.sh
    source "$BATS_TEST_DIRNAME/../lib/human-labels.sh"
    # shellcheck source=../lib/severity.sh
    source "$BATS_TEST_DIRNAME/../lib/severity.sh"
    local block
    block=$(node_block file-issues)
    [ "$(grep -c "issue with label \"$SECURITY_FINDING_LABEL\"" <<<"$block")" -eq 2 ]
    [ "$(grep -c 'Title: "\[Security\] FINDING_ID: ' <<<"$block")" -eq 2 ]
    security_finding "" "[Security] SEC-01: missing authorization check"
    security_finding "$SECURITY_FINDING_LABEL" "x"
}

@test "file-issues appends Refs #N to the fix PR body once and writes nothing if the read fails" {
    local script bin="$BATS_TEST_TMPDIR/bin" body="$BATS_TEST_TMPDIR/pr-body" patches="$BATS_TEST_TMPDIR/patches"
    script=$(node_block file-issues | awk '/^ *```bash$/ { b = 1; s = ""; next } b && /^ *```$/ { b = 0; if (s ~ /PATCH/) print s; next } b { s = s $0 "\n" }')
    [ -n "$script" ]
    mkdir -p "$bin"
    printf 'Existing summary.\r\nRefs #66 (SEC-02), #67 (SEC-03)\r\n' > "$body"
    : > "$patches"
    cat > "$bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$2" = --method ] && [ "$3" = PATCH ]; then
    [ -z "${PATCH_FAILS:-}" ] || exit 1
    for arg in "$@"; do
        case "$arg" in
            body=@*) cp "${arg#body=@}" "$PR_BODY_FILE" ;;
        esac
    done
    echo "$*" >> "$PATCH_LOG"
    exit 0
fi
[ -z "${READ_FAILS:-}" ] || exit 1
cat "$PR_BODY_FILE"
EOF
    chmod +x "$bin/gh"

    # An annotated line pickup does not read for #67 still gets a clean Refs #67 line.
    export ORIGIN_REPO="example/site" PR_NUM=65 ISSUE_NUM=67 PR_BODY_FILE="$body" PATCH_LOG="$patches"
    (cd "$REPO" && PATH="$bin:$PATH" bash -c "$script")
    [ "$(wc -l < "$patches")" -eq 1 ]
    grep -qF 'Existing summary.' "$body"
    grep -qx 'Refs #67' "$body"

    # A second run (even with CRLF line endings) adds nothing and does not PATCH again.
    sed -i 's/$/\r/' "$body"
    (cd "$REPO" && PATH="$bin:$PATH" bash -c "$script")
    [ "$(wc -l < "$patches")" -eq 1 ]
    [ "$(tr -d '\r' < "$body" | grep -cx 'Refs #67')" -eq 1 ]

    # A failed read writes nothing and reports the failure.
    run bash -c "cd \"\$1\" && ISSUE_NUM=68 READ_FAILS=1 PATH=\"\$2:\$PATH\" bash -c \"\$3\"" _ "$REPO" "$bin" "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"link failed"* ]]
    [ "$(wc -l < "$patches")" -eq 1 ]
    ! grep -q '#68' "$body" || false

    # A failed PATCH reports the failure.
    run bash -c "cd \"\$1\" && ISSUE_NUM=68 PATCH_FAILS=1 PATH=\"\$2:\$PATH\" bash -c \"\$3\"" _ "$REPO" "$bin" "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"link failed"* ]]
}
