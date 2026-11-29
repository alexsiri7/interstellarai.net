#!/usr/bin/env bats
# Tests for the validate node of ops/host/archon-user/workflows/archon-architect-sweep.yaml:
# fix-failures and create-pr read its output whole, so a long test log must stay
# in $ARTIFACTS_DIR and out of that output (#352).
#
# Run: bunx bats ops/cron/tests/architect-sweep-workflow.bats

WORKFLOW="$BATS_TEST_DIRNAME/../../host/archon-user/workflows/archon-architect-sweep.yaml"

setup() {
    TEST_TMP="$(mktemp -d)"
    export ARTIFACTS_DIR="$TEST_TMP/artifacts"
    mkdir -p "$TEST_TMP/proj" "$TEST_TMP/bin"
    touch "$TEST_TMP/proj/pubspec.yaml"
    sed -n '/^  - id: validate$/,/^    depends_on: \[simplify\]$/p' "$WORKFLOW" \
        | sed '1,2d;$d' | sed 's/^      //' > "$TEST_TMP/validate.sh"
    cat > "$TEST_TMP/bin/flutter" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  analyze) [ -n "${ANALYZE_FAIL:-}" ] && { echo "error • Undefined name 'x' • lib/main.dart:3:1"; exit 1; }
           echo "No issues found!" ;;
  test) for i in $(seq 5000); do printf '00:%02d +%d: test/some_widget_test.dart: a test with a long descriptive name %0200d\n' $((i % 60)) "$i" 0; done
        echo "All tests passed!" ;;
esac
EOF
    chmod +x "$TEST_TMP/bin/flutter"
}

teardown() {
    rm -rf "$TEST_TMP"
}

validate() { cd "$TEST_TMP/proj" && PATH="$TEST_TMP/bin:$PATH" bash "$TEST_TMP/validate.sh"; }

@test "a long passing test log stays in artifacts; the node output is small and passes" {
    grep -q 'run_soft "FLUTTER TEST" flutter test' "$TEST_TMP/validate.sh"
    run validate
    [ "$status" -eq 0 ]
    [ "${#output}" -lt 20000 ]
    [ "${output##*$'\n'}" = "VALIDATION_STATUS: PASS" ]
    [[ "$output" == *"All tests passed!"* ]]
    [ "$(grep -c 'some_widget_test' "$ARTIFACTS_DIR/validate/flutter-test.log")" -eq 5000 ]
}

@test "a failing analyze shows its last lines and fails validation" {
    ANALYZE_FAIL=1 run validate
    [[ "$output" == *"FLUTTER ANALYZE: FAIL"* ]]
    [[ "$output" == *"Undefined name 'x'"* ]]
    [ "${output##*$'\n'}" = "VALIDATION_STATUS: FAIL" ]
}

# nodes <workflow file> — every node but validate, as written.
nodes() { awk '/^  - id: /{cur=$3} /^  #/ || /^[^ ]/{cur=""} cur!="" && cur!="validate"' "$1"; }

@test "every node but validate matches the checked-in archon-architect baseline" {
    local baseline="$BATS_TEST_DIRNAME/fixtures/archon-architect.yaml"
    [ -f "$baseline" ] || { echo "missing baseline fixture at $baseline — see its header for the sync procedure" >&2; return 1; }
    [ "$(nodes "$WORKFLOW" | grep -c '^  - id: ')" -eq 6 ]
    diff <(nodes "$baseline") <(nodes "$WORKFLOW")
}

@test "the installed archon-architect override, when present, matches the checked-in baseline" {
    local baseline="$BATS_TEST_DIRNAME/fixtures/archon-architect.yaml"
    local live="$HOME/.archon/workflows/archon-architect.yaml"
    [ -f "$live" ] || skip "no archon-architect override installed at $live"
    diff <(nodes "$live") <(nodes "$baseline")
}
