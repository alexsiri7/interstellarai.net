#!/usr/bin/env bats
# Tests for ops/host/archon-user/workflows/archon-test-audit.yaml: its
# file-bugs node, run against a stub gh, files each bug the audit recorded even
# when the run failed (#591), and keeps the detail of one with security weight
# out of a repo that is not private (#487). What it writes is checked against its
# readers' own values, and its bug files are built from what bug-format asks for.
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
# and writes each created issue to $ISSUES/<n>, one "<flag> <value>" at a time,
# or refuses it when $CREATE_FAILS is set. It lists the created issues that carry
# the asked-for label, through the caller's own --jq filter.
setup() {
    REPO="$BATS_TEST_TMPDIR/repo"
    git init -q "$REPO"
    git -C "$REPO" remote add origin git@github.com:example/site.git
    export ARTIFACTS_DIR="$BATS_TEST_TMPDIR/artifacts" ISSUES="$BATS_TEST_TMPDIR/issues" VISIBILITY=public CREATE_FAILS=""
    mkdir -p "$ARTIFACTS_DIR/bugs" "$ISSUES" "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/example/site") [ -n "$VISIBILITY" ] || exit 1; echo "$VISIBILITY" ;;
  "issue create")
    [ -z "$CREATE_FAILS" ] || exit 1
    n=$(( $(ls "$ISSUES" | wc -l) + 1 ))
    shift 2
    while [ $# -gt 0 ]; do printf '%s %s\n' "$1" "$2"; shift 2; done > "$ISSUES/$n"
    echo "https://github.com/example/site/issues/$n" ;;
  "issue list")
    while [ $# -gt 0 ]; do
      case "$1" in --label) label=$2 ;; --jq) filter=$2 ;; esac
      shift
    done
    for f in "$ISSUES"/*; do
      sed -n 's/^--label //p' "$f" | tr , '\n' | grep -qxF "$label" || continue
      jq -n --arg n "${f##*/}" --arg t "$(sed -n 's/^--title //p' "$f")" \
        --arg b "$(sed -n '/^--body /,$ { s/^--body //; p }' "$f")" '{number: ($n | tonumber), title: $t, body: $b}'
    done | jq -s . | jq -r "$filter" ;;
esac
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

# run_node <id> — the node's script, run in the clone with the stub gh.
run_node() {
    (cd "$REPO" && PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -c "$(node_bash "$1")")
}

file_bugs() { run_node file-bugs; }

issue_count() { find "$ISSUES" -type f | wc -l; }

# record_bug <n> <title> <security> <detail> — a bug file as bug-format asks for
# it: its path, its template, and for a <security> it offers, its Weakness line.
record_bug() {
    local format path security="Security: $3"
    format=$(run_node bug-format)
    path=$(grep -oE '[^ ]*/bug-<n>\.md' <<<"$format")
    if [ "$3" != no ]; then
        grep -qF "\"$security\"" <<<"$format"
        security+=$'\n'$(grep -oE '"[A-Za-z]+: <class of weakness only>"' <<<"$format" | tr -d '"')
        security=${security/<*>/missing authorization check}
    fi
    awk '/^# </ { t = 1 } /^The first line/ { exit } t' <<<"$format" \
        | TITLE="$2" SECURITY="$security" DETAIL="$4" awk '
            /^# </ { print "# " ENVIRON["TITLE"]; next }
            $0 == "Security: no" { print ENVIRON["SECURITY"]; next }
            /^<what happens/ { print ENVIRON["DETAIL"]; next }
            { print }' > "${path/<n>/$1}"
}

plain_bug() { record_bug 1 'The score resets on reload' no 'loadScore drops it'; }

# security_bug [severity]
security_bug() {
    record_bug 2 'Anyone can read orders at /api/orders' "${1:-HIGH}" 'getOrders skips the owner test'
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

@test "a bug whose Security value is not one of the format's files nothing and fails the node" {
    security_bug
    sed -i 's/^Security: HIGH$/Security: Medium/' "$ARTIFACTS_DIR/bugs/bug-2.md"
    grep -qx 'Security: Medium' "$ARTIFACTS_DIR/bugs/bug-2.md"
    run file_bugs
    [ "$status" -eq 1 ]
    [ "$(issue_count)" -eq 0 ]
}

@test "a bug GitHub refuses fails the node and is filed on the next run" {
    plain_bug
    CREATE_FAILS=1 run file_bugs
    [ "$status" -eq 1 ]
    [ "$(issue_count)" -eq 0 ]
    run file_bugs
    [ "$status" -eq 0 ]
    [ "$(issue_count)" -eq 1 ]
}

@test "bugs are filed under the label the sweep counts for a tests audit" {
    local workflow issue_label
    eval "$(sed -n '/^audit_spec() {$/,/^}$/p' "$BATS_TEST_DIRNAME/../sweep-audits.sh")"
    audit_spec tests
    [ "$workflow" = archon-test-audit ]
    [ -n "$issue_label" ]
    plain_bug
    security_bug
    file_bugs
    [ "$(issue_count)" -eq 2 ]
    [ "$(sed -n 's/^--label //p' "$ISSUES"/* | tr , '\n' | grep -cxF "$issue_label")" -eq 2 ]
}

@test "open-issues shows plan the bugs file-bugs filed, with where a withheld one's detail is" {
    plain_bug
    security_bug
    file_bugs
    run run_node open-issues
    [[ "$output" == *"#1 The score resets on reload"* ]]
    [[ "$output" == *"#2 [Security] missing authorization check"* ]]
    [[ "$output" == *"$ARTIFACTS_DIR/bugs/bug-2.md"* ]]
}

@test "a security bug has the label and the title security_finding recognises" {
    # shellcheck source=../lib/human-labels.sh
    source "$BATS_TEST_DIRNAME/../lib/human-labels.sh"
    # shellcheck source=../lib/severity.sh
    source "$BATS_TEST_DIRNAME/../lib/severity.sh"
    security_bug
    file_bugs
    sed -n 's/^--label //p' "$ISSUES/1" | tr , '\n' | grep -qxF "$SECURITY_FINDING_LABEL"
    security_finding "" "$(sed -n 's/^--title //p' "$ISSUES/1")"
}

# Its accept-and-document path (#377) takes only MEDIUM and LOW.
@test "a security bug's body starts with the Severity line settle-ship-outcome.sh matches" {
    local regex severity
    regex=$(sed -n "s/.*accept_severity=\$(grep -m1 -oiE '\([^']*\)'.*/\1/p" "$BATS_TEST_DIRNAME/../lib/settle-ship-outcome.sh")
    [ -n "$regex" ]
    for severity in MEDIUM LOW; do
        rm -rf "${ISSUES:?}"/* "$ARTIFACTS_DIR"/bugs/*
        security_bug "$severity"
        file_bugs
        sed -n 's/^--body //p' "$ISSUES/1" | grep -qiE "$regex"
    done
}

@test "file-bugs runs whatever became of the steps before it" {
    node_block file-bugs | grep -qx '    trigger_rule: all_done'
    ! node_block file-bugs | grep -q 'depends_on:.*create-pr' || false
}
