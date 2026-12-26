#!/usr/bin/env bats
# Tests for ops/host/archon-user/workflows/archon-test-audit.yaml: its
# file-bugs node, run against a stub gh, files each bug the audit recorded even
# when the run failed (#591), and keeps the detail of one with security weight
# out of a repo that is not private (#487).
#
# Run: npx bats@1.13.0 ops/cron/tests/test-audit-workflow.bats

WORKFLOW="$BATS_TEST_DIRNAME/../../host/archon-user/workflows/archon-test-audit.yaml"

# node_block <id> — the node's lines, up to the next node.
node_block() {
    awk -v id="  - id: $1" '$0 == id { n = 1; print; next } n && /^  - id: / { exit } n' "$WORKFLOW"
}

# node_bash <id> — the node's bash script, unindented.
node_bash() {
    node_block "$1" | awk '/^    bash: \|$/ { b = 1; next } b && !/^      / && !/^$/ { exit } b { sub(/^      /, ""); print }'
}

# The stub gh answers the visibility in $VISIBILITY (failing when it is empty)
# and writes each created issue to $ISSUES/<n>, one "<flag> <value>" at a time.
setup() {
    REPO="$BATS_TEST_TMPDIR/repo"
    git init -q "$REPO"
    git -C "$REPO" remote add origin git@github.com:example/site.git
    export ARTIFACTS_DIR="$BATS_TEST_TMPDIR/artifacts" ISSUES="$BATS_TEST_TMPDIR/issues" VISIBILITY=public
    mkdir -p "$ARTIFACTS_DIR/bugs" "$ISSUES" "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/example/site") [ -n "$VISIBILITY" ] || exit 1; echo "$VISIBILITY" ;;
  "issue create")
    n=$(( $(ls "$ISSUES" | wc -l) + 1 ))
    shift 2
    while [ $# -gt 0 ]; do printf '%s %s\n' "$1" "$2"; shift 2; done > "$ISSUES/$n"
    echo "https://github.com/example/site/issues/$n" ;;
esac
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

file_bugs() {
    (cd "$REPO" && PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -c "$(node_bash file-bugs)")
}

issue_count() { find "$ISSUES" -type f | wc -l; }

plain_bug() {
    printf '%s\n' '# The score resets on reload' 'Security: no' '' '## Problem' 'loadScore drops it' \
        > "$ARTIFACTS_DIR/bugs/bug-1.md"
}

security_bug() {
    printf '%s\n' '# Anyone can read orders at /api/orders' 'Security: HIGH' \
        'Weakness: missing authorization check' '' '## Problem' 'getOrders skips the owner test' \
        > "$ARTIFACTS_DIR/bugs/orders-route-open.md"
}

# files_withheld — the security bug's issue has its severity and class only, and
# names a file on the host that has the rest.
files_withheld() {
    security_bug
    run file_bugs
    [ "$status" -eq 0 ]
    grep -qxF -- '--title [Security] missing authorization check' "$ISSUES/1"
    grep -qxF -- '--label security,test-audit' "$ISSUES/1"
    grep -qxF -- '--body **Severity:** HIGH' "$ISSUES/1"
    ! grep -qE 'orders|getOrders|owner test' "$ISSUES/1" || false
    local detail
    detail=$(sed -n 's/^\*\*Detail:.* On the factory host: \(.*\)\.$/\1/p' "$ISSUES/1")
    grep -qF 'getOrders skips the owner test' "$detail"
}

@test "file-bugs files a bug with its labels and body, and once only" {
    plain_bug
    run file_bugs
    [ "$status" -eq 0 ]
    [ "$(issue_count)" -eq 1 ]
    grep -qxF -- '--repo example/site' "$ISSUES/1"
    grep -qxF -- '--title The score resets on reload' "$ISSUES/1"
    grep -qxF -- '--label bug,test-audit' "$ISSUES/1"
    grep -qxF 'loadScore drops it' "$ISSUES/1"
    run file_bugs
    [ "$status" -eq 0 ]
    [ "$(issue_count)" -eq 1 ]
}

@test "no recorded bug files nothing and succeeds" {
    run file_bugs
    [ "$status" -eq 0 ]
    [ "$(issue_count)" -eq 0 ]
}

@test "a security bug's detail is withheld on a public repo" {
    files_withheld
}

@test "a security bug's detail is withheld when the visibility cannot be read" {
    VISIBILITY=""
    files_withheld
}

@test "a security bug is filed in full on a private repo" {
    security_bug
    VISIBILITY=private
    run file_bugs
    [ "$status" -eq 0 ]
    grep -qxF -- '--title [Security] Anyone can read orders at /api/orders' "$ISSUES/1"
    grep -qxF -- '--body **Severity:** HIGH' "$ISSUES/1"
    grep -qxF 'getOrders skips the owner test' "$ISSUES/1"
}

@test "an unreadable bug file fails the node after the other bugs are filed" {
    echo 'The score is wrong' > "$ARTIFACTS_DIR/bugs/bug-0.md"
    plain_bug
    run file_bugs
    [ "$status" -eq 1 ]
    [ "$(issue_count)" -eq 1 ]
    grep -qxF -- '--title The score resets on reload' "$ISSUES/1"
}

@test "file-bugs runs whatever became of the steps before it" {
    node_block file-bugs | grep -qx '    trigger_rule: all_done'
    ! node_block file-bugs | grep -q 'depends_on:.*create-pr' || false
}
