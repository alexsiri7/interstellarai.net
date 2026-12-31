#!/usr/bin/env bats
# Unit tests for ops/cron/lib/claude-auth.sh: the real-request probe of a
# Claude config dir, the once-a-day ntfy, the single `human-needed` tracking
# issue and its close on recovery — plus check_claude_auth in
# pipeline-health-cron.sh, which runs the probe over every account once a day.
#
# Run: bunx bats ops/cron/tests/claude-auth.bats

setup() {
    TEST_TMP="$(mktemp -d)"
    export CLAUDE_AUTH_STATE_DIR="$TEST_TMP/state"
    export GH_CALLS="$TEST_TMP/gh-calls"
    export GH_ISSUES="$TEST_TMP/gh-issues.json"
    export NTFY_SENTINEL="$TEST_TMP/ntfy"
    echo '[]' > "$GH_ISSUES"
    mkdir -p "$TEST_TMP/bin" "$TEST_TMP/good" "$TEST_TMP/bad"
    touch "$TEST_TMP/bad/broken"

    # A config dir holding a `broken` file answers like the dead secondary token.
    cat > "$TEST_TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "$CLAUDE_CONFIG_DIR" >> "$(dirname "$0")/../claude-calls"
if [ -e "$CLAUDE_CONFIG_DIR/broken" ]; then
  echo "Failed to authenticate. API Error: 401 OAuth access token is invalid."
  exit 1
fi
echo "ok"
EOF
    cat > "$TEST_TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case "$1 $2" in
  "issue list") [ -e "$GH_ISSUES.fail" ] && exit 1; cat "$GH_ISSUES" ;;
  "issue create") echo "https://github.com/alexsiri7/interstellarai.net/issues/7" ;;
esac
exit 0
EOF
    chmod +x "$TEST_TMP/bin/claude" "$TEST_TMP/bin/gh"
    export PATH="$TEST_TMP/bin:$PATH"

    log() { echo "$*"; }
    notify() { echo "$1 | ${2//$'\n'/ }" >> "$NTFY_SENTINEL"; }   # one line per ntfy

    unset _ARCHON_CLAUDE_AUTH_SH
    # shellcheck source=../lib/claude-auth.sh
    source "$BATS_TEST_DIRNAME/../lib/claude-auth.sh"
    GOOD="$TEST_TMP/good"
    BAD="$TEST_TMP/bad"
}

teardown() {
    rm -rf "$TEST_TMP"
}

open_issue_for() {
    printf '[{"number":7,"title":"Claude account auth failing: %s"}]' "$1" > "$GH_ISSUES"
}

@test "healthy account: probe passes, no ntfy, no gh call" {
    run claude_auth_check "$GOOD"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_SENTINEL" ]
    [ ! -f "$GH_CALLS" ]
}

@test "401 account: fails, ntfys with the re-login command, opens one human-needed issue" {
    run claude_auth_check "$BAD"
    [ "$status" -eq 1 ]
    [[ "$output" == *"401 OAuth access token is invalid"* ]]
    grep -q "CLAUDE_CONFIG_DIR=$BAD claude auth login" "$NTFY_SENTINEL"
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 1 ]
    grep '^issue create' "$GH_CALLS" | grep -q -- "--label human-needed"
    grep -q "^CLAUDE_CONFIG_DIR=$BAD claude auth login" "$GH_CALLS"    # issue body
    grep -q "^Failed to authenticate. API Error: 401" "$GH_CALLS"
}

@test "5-hour-limited account: fails, but no ntfy and no human-needed issue asking for a re-login" {
    cat > "$TEST_TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "You've hit your 5-hour limit · resets 3pm (Europe/London)"
exit 1
EOF
    run claude_auth_check "$GOOD"
    [ "$status" -eq 1 ]
    [[ "$output" == *"usage limit, not an auth failure"*"hit your 5-hour limit"* ]]
    [ ! -f "$NTFY_SENTINEL" ]
    [ ! -f "$GH_CALLS" ]
}

@test "weekly-limited account: fails, but no ntfy and no human-needed issue asking for a re-login" {
    cat > "$TEST_TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "You've hit your weekly limit · resets 2pm (Europe/London)"
exit 1
EOF
    run claude_auth_check "$GOOD"
    [ "$status" -eq 1 ]
    [[ "$output" == *"usage limit, not an auth failure"*"hit your weekly limit"* ]]
    [ ! -f "$NTFY_SENTINEL" ]
    [ ! -f "$GH_CALLS" ]
}

@test "same account failing again the same day: no second ntfy, no second issue, no comment" {
    claude_auth_check "$BAD" || true
    open_issue_for "$BAD"
    : > "$GH_CALLS"
    run claude_auth_check "$BAD"
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$NTFY_SENTINEL")" -eq 1 ]
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 0 ]
    [ "$(grep -c '^issue comment' "$GH_CALLS")" -eq 0 ]
}

@test "still failing on a later day: one more ntfy and a comment on the open issue" {
    claude_auth_check "$BAD" || true
    open_issue_for "$BAD"
    echo "2026-01-01" > "$CLAUDE_AUTH_STATE_DIR/${BAD//\//_}.alerted"
    : > "$GH_CALLS"
    run claude_auth_check "$BAD"
    [ "$(wc -l < "$NTFY_SENTINEL")" -eq 2 ]
    grep -q '^issue comment 7' "$GH_CALLS"
    grep -qx -- '<!-- lachesis:automated -->' "$GH_CALLS"
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 0 ]
}

@test "a failed issue listing never opens a duplicate issue" {
    touch "$GH_ISSUES.fail"
    run claude_auth_check "$BAD"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 0 ]
    [[ "$output" == *"could not list issues"* ]]
    [ -f "$NTFY_SENTINEL" ]
}

@test "an issue for another account does not count as this account's issue" {
    open_issue_for "/elsewhere/.claude"
    run claude_auth_check "$BAD"
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 1 ]
}

@test "recovery closes the tracking issue and clears the state" {
    claude_auth_check "$BAD" || true
    open_issue_for "$BAD"
    rm "$BAD/broken"
    run claude_auth_check "$BAD"
    [ "$status" -eq 0 ]
    grep -q '^issue close 7' "$GH_CALLS"
    grep -qx -- '<!-- lachesis:automated -->' "$GH_CALLS"
    [[ "$output" == *"recovered — closed #7"* ]]
    [ ! -e "$CLAUDE_AUTH_STATE_DIR/${BAD//\//_}.failing" ]
    [ ! -e "$CLAUDE_AUTH_STATE_DIR/${BAD//\//_}.alerted" ]
}

@test "a failed issue listing during recovery is logged and keeps the failing state" {
    claude_auth_check "$BAD" || true
    rm "$BAD/broken"
    touch "$GH_ISSUES.fail"
    run claude_auth_check "$BAD"
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not list issues"*"recovery check for $BAD"* ]]
    [ -e "$CLAUDE_AUTH_STATE_DIR/${BAD//\//_}.failing" ]
}

@test "the tracking issue's label is one issue-pickup-cron.sh never ingests" {
    SCRIPT_FILE="$BATS_TEST_DIRNAME/../issue-pickup-cron.sh"
    # shellcheck disable=SC1090
    source <(awk '/^has_human_label\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    has_human_label "[\"bug\",\"$HUMAN_NEEDED_LABEL\"]"
}

@test "a probe that hangs is cut off and counts as a failure" {
    cat > "$TEST_TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
sleep 5
EOF
    CLAUDE_AUTH_PROBE_TIMEOUT=1
    run claude_auth_check "$GOOD"
    [ "$status" -eq 1 ]
    [[ "$output" == *"probe timed out after 1s"* ]]
}

@test "check_claude_auth probes every account once a day" {
    SCRIPT_FILE="$BATS_TEST_DIRNAME/../pipeline-health-cron.sh"
    source "$BATS_TEST_DIRNAME/../lib/run-as.sh"
    # shellcheck disable=SC1090
    source <(awk '/^check_claude_auth\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    CLAUDE_ACCOUNTS="$GOOD:$BAD"
    run check_claude_auth
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMP/claude-calls")" = "$GOOD
$BAD" ]
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 1 ]
    [[ "$output" == *"$GOOD ok"* ]]
    run check_claude_auth
    [ "$(wc -l < "$TEST_TMP/claude-calls")" -eq 2 ]    # second tick today: no probe
}

@test "under ARCHON_RUN_AS=archon the factory user's own credential is probed, through the wrapper" {
    SCRIPT_FILE="$BATS_TEST_DIRNAME/../pipeline-health-cron.sh"
    export ARCHON_RUN_AS=archon
    unset _ARCHON_RUN_AS_SH
    source "$BATS_TEST_DIRNAME/../lib/run-as.sh"
    # shellcheck disable=SC1090
    source <(awk '/^check_claude_auth\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    printf '#!/usr/bin/env bash\necho "$*" >> "%s/sudo-calls"\necho ok\n' "$TEST_TMP" > "$TEST_TMP/bin/sudo"
    chmod +x "$TEST_TMP/bin/sudo"
    CLAUDE_ACCOUNTS="$GOOD:$BAD"
    run check_claude_auth
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMP/claude-calls" ]                  # the owner's accounts are not touched
    [[ "$(cat "$TEST_TMP/sudo-calls")" == "-n -u archon /usr/local/bin/archon-as-archon claude-probe "* ]]
    [[ "$output" == *"archon ok"* ]]
}

@test "a failing factory credential names the setup-token fix, not CLAUDE_CONFIG_DIR" {
    [[ "$(claude_auth_login_cmd archon)" == "claude setup-token"* ]]
    [ "$(claude_auth_login_cmd /x/.claude)" = "CLAUDE_CONFIG_DIR=/x/.claude claude auth login" ]
}

# A sudo stub for the wrapper: --account main answers like a dead main token
# while $TEST_TMP/main-broken exists.
stub_wrapper() {
    cat > "$TEST_TMP/bin/sudo" <<EOF2
#!/usr/bin/env bash
echo "\$*" >> "$TEST_TMP/sudo-calls"
if [[ " \$* " == *" --account main "* ]] && [ -e "$TEST_TMP/main-broken" ]; then
  echo "Failed to authenticate. API Error: 401 OAuth access token is invalid."
  exit 1
fi
echo ok
EOF2
    chmod +x "$TEST_TMP/bin/sudo"
}

source_check_claude_auth() {
    SCRIPT_FILE="$BATS_TEST_DIRNAME/../pipeline-health-cron.sh"
    source "$BATS_TEST_DIRNAME/../lib/run-as.sh"
    # main_account_enabled comes from the cron script's own source line, so
    # dropping that line fails the main-account cases.
    # shellcheck disable=SC1090,SC2016
    SCRIPT_DIR="$BATS_TEST_DIRNAME/.." source <(grep -x 'source "$SCRIPT_DIR/lib/main-account.sh"' "$SCRIPT_FILE")
    # shellcheck disable=SC1090
    source <(awk '/^check_claude_auth\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    CLAUDE_ACCOUNTS="$GOOD"
}

main_account_on() {
    export MAIN_ACCOUNT_FLAG_TEST=1 MAIN_ACCOUNT_FLAG="$TEST_TMP/main-account"
    echo "ARCHON_MAIN_ACCOUNT=${1:-on}" > "$MAIN_ACCOUNT_FLAG"
}

@test "with ARCHON_MAIN_ACCOUNT on, a failing main account gets its own ntfy and issue, through the wrapper" {
    source_check_claude_auth
    stub_wrapper
    main_account_on
    touch "$TEST_TMP/main-broken"
    run check_claude_auth
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMP/claude-calls")" = "$GOOD" ]
    [[ "$(cat "$TEST_TMP/sudo-calls")" == "-n -u archon /usr/local/bin/archon-as-archon --account main claude-probe "* ]]
    grep '^issue create' "$GH_CALLS" | grep -q -- "--title Claude account auth failing: main"
    grep -q -- "--set-claude-token --account main" "$GH_CALLS"    # issue body
    grep -q "^Claude account auth failing: main |.*--set-claude-token --account main" "$NTFY_SENTINEL"
}

@test "main's tracking issue says it blocks the factory's fallback, not sweep-audits" {
    [[ "$(claude_auth_impact main)" == *"factory"* ]]
    [[ "$(claude_auth_impact main)" != *"sweep-audits"* ]]
    [[ "$(claude_auth_impact "$GOOD")" == *"sweep-audits"* ]]
}

@test "a main account that passes the probe again has its issue closed" {
    source_check_claude_auth
    stub_wrapper
    main_account_on
    touch "$TEST_TMP/main-broken"
    claude_auth_check main || true
    open_issue_for main
    rm "$TEST_TMP/main-broken"
    run check_claude_auth
    [ "$status" -eq 0 ]
    grep -q '^issue close 7' "$GH_CALLS"
    [[ "$output" == *"main recovered — closed #7"* ]]
    [ ! -e "$CLAUDE_AUTH_STATE_DIR/main.failing" ]
}

@test "with ARCHON_MAIN_ACCOUNT off, main is not probed at all" {
    source_check_claude_auth
    stub_wrapper
    main_account_on off
    run check_claude_auth
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMP/claude-calls")" = "$GOOD" ]
    [ ! -e "$TEST_TMP/sudo-calls" ]
}

@test "a secret or email in the probe error is redacted in the public issue and its comment" {
    local detail="API Error: 401 for owner@example.com with ghs_abcdefghijklmnopqrstuvwxyz"
    claude_auth_failed "$BAD" "$detail"
    grep -q '^API Error: 401 for \[redacted\] with \[redacted\]$' "$GH_CALLS"
    open_issue_for "$BAD"
    rm "$CLAUDE_AUTH_STATE_DIR"/*.alerted
    claude_auth_failed "$BAD" "$detail"
    grep -q '^issue comment 7 .*`API Error: 401 for \[redacted\] with \[redacted\]`' "$GH_CALLS"
    ! grep -q 'owner@example\|ghs_' "$GH_CALLS"
}

@test "check_playwright_browsers runs once a day under archon mode and ntfys on failure" {
    SCRIPT_FILE="$BATS_TEST_DIRNAME/../pipeline-health-cron.sh"
    export STATE_DIR="$TEST_TMP/ph-state" LOG_DIR="$TEST_TMP/ph-logs"
    export ARCHON_RUN_AS=archon
    unset _ARCHON_RUN_AS_SH
    source "$BATS_TEST_DIRNAME/../lib/run-as.sh"
    # shellcheck disable=SC1090
    source <(awk '/^check_playwright_browsers\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")

    cat > "$TEST_TMP/bin/sudo" <<EOF2
#!/usr/bin/env bash
echo "\$*" >> "$TEST_TMP/sudo-calls"
echo "ok npm 1.64.1"
if [ -e "$TEST_TMP/pw-fail" ]; then
  echo "FAILED py 1.66.1"
  exit 1
fi
EOF2
    chmod +x "$TEST_TMP/bin/sudo"

    run check_playwright_browsers
    [ "$status" -eq 0 ]
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$LOG_DIR/playwright-browsers.log" ] && break; sleep 0.1; done
    [ "$(cat "$TEST_TMP/sudo-calls")" = "-n -u archon /usr/local/bin/archon-as-archon playwright-browsers" ]
    [ "$(cat "$STATE_DIR/playwright-browsers")" = "$(date +%F)" ]
    [ ! -e "$NTFY_SENTINEL" ]

    # Second tick today does nothing.
    run check_playwright_browsers
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$TEST_TMP/sudo-calls")" -eq 1 ]

    # New day + failure -> ntfy names the FAILED line and the log.
    rm -f "$STATE_DIR/playwright-browsers"
    touch "$TEST_TMP/pw-fail"
    run check_playwright_browsers
    [ "$status" -eq 0 ]
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$NTFY_SENTINEL" ] && break; sleep 0.1; done
    grep -q "Playwright browsers sync failed | FAILED py 1.66.1; log: $LOG_DIR/playwright-browsers.log" "$NTFY_SENTINEL"
}
