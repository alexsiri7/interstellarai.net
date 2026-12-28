#!/usr/bin/env bats
# Unit tests for ops/cron/lib/antigravity.sh (#358): the owner switch, the
# daily plugin install and agy login probe with its once-a-day ntfy and single
# human-needed issue, and the route_run → `archon workflow run --model` flags.
#
# Run: bunx bats ops/cron/tests/antigravity.bats

bats_require_minimum_version 1.5.0

setup() {
    TEST_TMP="$(mktemp -d)"
    export ANTIGRAVITY_STATE_DIR="$TEST_TMP/state"
    export ANTIGRAVITY_FLAG="$TEST_TMP/antigravity-flag"
    export LACHESIS_FLAG_TEST=1
    export ARCHON_RUN_AS=asiri
    export GH_CALLS="$TEST_TMP/gh-calls"
    export GH_ISSUES="$TEST_TMP/gh-issues.json"
    export NTFY_SENTINEL="$TEST_TMP/ntfy"
    export ARCHON_CALLS="$TEST_TMP/archon-calls"
    export ARCHON_DB="$TEST_TMP/missing.db"
    export AGY_USAGE_FIXTURE="$BATS_TEST_DIRNAME/fixtures/agy-usage.json"
    export LACHESIS_CALLS="$TEST_TMP/lachesis-calls"
    export LACHESIS_CALL_CMD="$TEST_TMP/bin/lachesis-call"
    echo '[]' > "$GH_ISSUES"
    mkdir -p "$TEST_TMP/bin"

    # agy: `models` fails while $TEST_TMP/agy-broken exists.
    cat > "$TEST_TMP/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2" = "-p /usage" ]; then
  [ -e "$(dirname "$0")/../usage-broken" ] && { echo "error: quota unavailable"; exit 1; }
  cat "$AGY_USAGE_FIXTURE"; exit 0
fi
if [ -e "$(dirname "$0")/../agy-broken" ]; then
  echo "error: not authenticated: run agy to sign in"
  exit 1
fi
echo "gemini-3.8-flash-low	Gemini 3.8 Flash (Low)"
EOF
    cat > "$TEST_TMP/bin/archon" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$ARCHON_CALLS"
case "$1 $2" in
  "plugin list") f="$(dirname "$0")/../plugin-installed"
    [ -e "$f" ] && echo "alexsiri7/Archon/plugins/provider-antigravity  provider  $(cat "$f")  0aaa6e7932f3  archon >=0.15.0" ;;
  "plugin add"|"plugin update")
    if [ -e "$(dirname "$0")/../plugin-add-fails" ]; then echo "error: requires archon >=0.15.0"; exit 1; fi
    echo "${3##*@}" > "$(dirname "$0")/../plugin-installed"; echo "Installed $3" ;;
esac
exit 0
EOF
    cat > "$TEST_TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_CALLS"
case "$1 $2" in
  "issue list") cat "$GH_ISSUES" ;;
  "issue create") echo "https://github.com/alexsiri7/interstellarai.net/issues/9" ;;
esac
exit 0
EOF
    cat > "$TEST_TMP/bin/lachesis-call" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "$LACHESIS_CALLS"
echo '{}'
EOF
    chmod +x "$TEST_TMP/bin/"*
    export PATH="$TEST_TMP/bin:$PATH"

    log() { echo "$*"; }
    notify() { echo "$1 | ${2//$'\n'/ }" >> "$NTFY_SENTINEL"; }

    unset _ARCHON_ANTIGRAVITY_SH
    # shellcheck source=../lib/antigravity.sh
    source "$BATS_TEST_DIRNAME/../lib/antigravity.sh"
}

teardown() {
    rm -rf "$TEST_TMP"
}

switch_on() { echo "ANTIGRAVITY=on" > "$ANTIGRAVITY_FLAG"; }

@test "switch off: the daily check does nothing" {
    run antigravity_daily
    [ "$status" -eq 0 ]
    [ ! -f "$ARCHON_CALLS" ]
    [ ! -f "$GH_CALLS" ]
}

@test "switch on: installs the plugin once, probes the login, files nothing when it works" {
    switch_on
    run antigravity_daily
    [ "$status" -eq 0 ]
    grep -q "plugin add alexsiri7/Archon/plugins/provider-antigravity@provider-antigravity-v0.2.0" "$ARCHON_CALLS"
    [[ "$output" == *"login ok"* ]]
    [ ! -f "$NTFY_SENTINEL" ]
    [ ! -f "$GH_CALLS" ]
}

@test "an installed plugin is not reinstalled" {
    switch_on
    echo provider-antigravity-v0.2.0 > "$TEST_TMP/plugin-installed"
    run antigravity_daily
    run ! grep -qE "plugin (add|update)" "$ARCHON_CALLS"
    antigravity_plugin_ready
}

@test "another installed version is updated to the pinned one, even after today's check" {
    switch_on
    mkdir -p "$ANTIGRAVITY_STATE_DIR"
    date +%F > "$ANTIGRAVITY_STATE_DIR/last-check"
    echo provider-antigravity-v0.1.0 > "$TEST_TMP/plugin-installed"
    run ! antigravity_plugin_ready
    antigravity_daily
    grep -qx "plugin update alexsiri7/Archon/plugins/provider-antigravity@provider-antigravity-v0.2.0" "$ARCHON_CALLS"
    antigravity_plugin_ready
}

@test "runs once a day" {
    switch_on
    antigravity_daily
    : > "$ARCHON_CALLS"
    run antigravity_daily
    [ ! -s "$ARCHON_CALLS" ]
}

@test "a failing login opens one human-needed issue and one ntfy a day, naming the sign-in" {
    switch_on
    touch "$TEST_TMP/agy-broken"
    run antigravity_daily
    [ "$status" -eq 0 ]
    grep -q "issue create" "$GH_CALLS"
    grep -q -- "--label human-needed" "$GH_CALLS"
    [ "$(wc -l < "$NTFY_SENTINEL")" -eq 1 ]
    grep -q "Antigravity login failing" "$NTFY_SENTINEL"
    grep -q "not authenticated" "$NTFY_SENTINEL"
    # same day, issue now open: a second failure neither refiles nor re-alerts
    printf '[{"number":9,"title":"%s"}]' "$(antigravity_issue_title)" > "$GH_ISSUES"
    antigravity_failed "still broken"
    [ "$(grep -c "issue create" "$GH_CALLS")" -eq 1 ]
    [ "$(wc -l < "$NTFY_SENTINEL")" -eq 1 ]
}

@test "a missing agy is reported as not installed" {
    switch_on
    rm "$TEST_TMP/bin/agy"
    PATH="$TEST_TMP/bin:/usr/bin:/bin" run -127 antigravity_probe
    [ "$status" -eq 127 ]
    [[ "$output" == *"agy is not installed for"* ]]
}

@test "recovery closes the tracking issue" {
    switch_on
    mkdir -p "$ANTIGRAVITY_STATE_DIR"
    touch "$ANTIGRAVITY_STATE_DIR/login.failing"
    printf '[{"number":9,"title":"%s"}]' "$(antigravity_issue_title)" > "$GH_ISSUES"
    run antigravity_daily
    grep -q "issue close 9" "$GH_CALLS"
    [ ! -f "$ANTIGRAVITY_STATE_DIR/login.failing" ]
    [ ! -f "$ANTIGRAVITY_STATE_DIR/login.alerted" ]
}

@test "a login still failing on a later day comments on the open issue and alerts again" {
    switch_on
    mkdir -p "$ANTIGRAVITY_STATE_DIR"
    date -d yesterday +%F > "$ANTIGRAVITY_STATE_DIR/login.alerted"
    printf '[{"number":9,"title":"%s"}]' "$(antigravity_issue_title)" > "$GH_ISSUES"
    antigravity_failed "still broken"
    grep -q "^issue comment 9 --repo alexsiri7/interstellarai.net --body Still failing on $(date +%F): \`still broken\`" "$GH_CALLS"
    ! grep -q "issue create" "$GH_CALLS"
    [ "$(wc -l < "$NTFY_SENTINEL")" -eq 1 ]
    [ "$(cat "$ANTIGRAVITY_STATE_DIR/login.alerted")" = "$(date +%F)" ]
}

@test "a plugin install failing on its first day is only logged" {
    switch_on
    touch "$TEST_TMP/plugin-add-fails"
    run antigravity_plugin_ensure
    [ "$status" -eq 1 ]
    [[ "$output" == *"plugin install not done yet: error: requires archon >=0.15.0"* ]]
    [ ! -f "$NTFY_SENTINEL" ]
}

@test "a plugin install still failing on a later day alerts, and a success clears it" {
    switch_on
    touch "$TEST_TMP/plugin-add-fails"
    mkdir -p "$ANTIGRAVITY_STATE_DIR"
    date -d yesterday +%F > "$ANTIGRAVITY_STATE_DIR/plugin.failing"
    run antigravity_plugin_ensure
    [ "$status" -eq 1 ]
    grep -q "Antigravity plugin not installed | .* since $(date -d yesterday +%F): error: requires archon >=0.15.0" "$NTFY_SENTINEL"
    rm "$TEST_TMP/plugin-add-fails"
    antigravity_plugin_ensure
    [ ! -f "$ANTIGRAVITY_STATE_DIR/plugin.failing" ]
}

@test "archon mode: the probe runs as archon in a fresh environment, and the sign-in names archon's home" {
    switch_on
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s/sudo-argv"\necho ok\n' "$TEST_TMP" > "$TEST_TMP/bin/sudo"
    chmod +x "$TEST_TMP/bin/sudo"
    ARCHON_RUN_AS=archon run antigravity_probe
    [ "$status" -eq 0 ]
    [ "$(paste -sd ' ' "$TEST_TMP/sudo-argv")" = "-n -u archon setpriv --no-new-privs -- env -i HOME=/mnt/ext-fast/archon-home USER=archon LOGNAME=archon LANG=C.UTF-8 PATH=$ANTIGRAVITY_AS_PATH timeout 60 agy models" ]
    ARCHON_RUN_AS=archon run antigravity_login_cmd
    [[ "$output" == "sudo -u archon env HOME=/mnt/ext-fast/archon-home PATH=/mnt/ext-fast/archon-home/.local/bin:"*" agy "* ]]
}

@test "model args: an Antigravity route binds every tier" {
    switch_on
    ARCHON_RUN_AS=archon run antigravity_model_args '{"via":"antigravity","model":"gemini-4-neon-high","trial":true}'
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' --model small=antigravity/gemini-4-neon-high --model medium=antigravity/gemini-4-neon-high --model large=antigravity/gemini-4-neon-high)" ]
}

@test "model args: coding work binds only the implement step, and only with the pinned plugin" {
    switch_on
    route='{"via":"antigravity","model":"gemini-4-neon-high","trial":true}'
    ARCHON_RUN_AS=archon run antigravity_model_args "$route" implementation
    [ -z "$output" ]
    mkdir -p "$ANTIGRAVITY_STATE_DIR"
    echo "$ANTIGRAVITY_PLUGIN" > "$ANTIGRAVITY_STATE_DIR/plugin-ready"
    ARCHON_RUN_AS=archon run antigravity_model_args "$route" implementation
    [ "$output" = "$(printf '%s\n' --model @implementer=antigravity/gemini-4-neon-high)" ]
}

@test "model args: nothing for a Claude route, a bad model id, outside archon mode, or the switch off" {
    switch_on
    export ARCHON_RUN_AS=archon
    run antigravity_model_args '{"via":"allowance","model":"claude-opus-5-5","account":"factory"}'
    [ -z "$output" ]
    run antigravity_model_args '{"via":"antigravity","model":"x; rm -rf /"}'
    [ -z "$output" ]
    ARCHON_RUN_AS=asiri run antigravity_model_args '{"via":"antigravity","model":"gemini-4-neon-high"}'
    [ -z "$output" ]
    rm "$ANTIGRAVITY_FLAG"
    run antigravity_model_args '{"via":"antigravity","model":"gemini-4-neon-high"}'
    [ -z "$output" ]
}

@test "quota_route_account: an Antigravity route launches on the factory account with tier flags" {
    switch_on
    export LACHESIS_CALL_CMD="$TEST_TMP/bin/lachesis-call"
    cat > "$LACHESIS_CALL_CMD" <<'EOF'
#!/usr/bin/env bash
echo '{"via":"antigravity","model":"gemini-3.8-flash-medium","trial":true,"reason":"trial"}'
EOF
    chmod +x "$LACHESIS_CALL_CMD"
    unset _QUOTA_PAUSE_SH
    # shellcheck source=../lib/quota-pause.sh
    source "$BATS_TEST_DIRNAME/../lib/quota-pause.sh"
    lachesis_call() { "$LACHESIS_CALL_CMD" "$@"; }
    ARCHON_RUN_AS=archon QUOTA_RUN_KIND=triage quota_route_account issue-pickup
    [ "$QUOTA_ACCOUNT" = factory ]
    [ "${QUOTA_MODEL_ARGS[*]}" = "--model small=antigravity/gemini-3.8-flash-medium --model medium=antigravity/gemini-3.8-flash-medium --model large=antigravity/gemini-3.8-flash-medium" ]
}

@test "quota_route_account: an Antigravity route with the switch off launches nothing" {
    export LACHESIS_CALL_CMD="$TEST_TMP/bin/lachesis-call"
    printf '#!/usr/bin/env bash\necho %s\n' "'{\"via\":\"antigravity\",\"model\":\"gemini-3.8-flash-medium\"}'" > "$LACHESIS_CALL_CMD"
    chmod +x "$LACHESIS_CALL_CMD"
    unset _QUOTA_PAUSE_SH
    source "$BATS_TEST_DIRNAME/../lib/quota-pause.sh"
    lachesis_call() { "$LACHESIS_CALL_CMD" "$@"; }
    run quota_route_account issue-pickup
    [ "$status" -eq 1 ]
    [[ "$output" == *"off here"* ]]
}

@test "quota: switch off reports nothing" {
    antigravity_quota_report
    [ ! -e "$LACHESIS_CALLS" ]
}

@test "quota: reads /usage and reports every group's weekly and five-hour limits" {
    switch_on
    run antigravity_quota_report
    [ "$status" -eq 0 ]
    [[ "$output" == *"quota reported: Gemini Models weekly 80.5%, Gemini Models 5h 68.4%"* ]]
    args=$(sed -n 's/^report_antigravity_fuel //p' "$LACHESIS_CALLS")
    [ "$(jq '.buckets | length' <<<"$args")" -eq 4 ]
    [ "$(jq -c '.buckets[0]' <<<"$args")" = '{"group":"Gemini Models","window":"weekly","resets_at":"2026-12-13T07:39:29Z","remaining_percent":80.5}' ]
    [ "$(jq '.buckets[2].remaining_percent' <<<"$args")" = 100 ]
}

@test "quota: reports at most once per interval" {
    switch_on
    antigravity_quota_report
    antigravity_quota_report
    [ "$(wc -l < "$LACHESIS_CALLS")" -eq 1 ]
    echo $(( $(date +%s) - 14401 )) > "$ANTIGRAVITY_STATE_DIR/quota-reported"
    antigravity_quota_report
    [ "$(wc -l < "$LACHESIS_CALLS")" -eq 2 ]
}

@test "quota: a failing /usage is logged, reports nothing, and does not fail the caller" {
    switch_on
    touch "$TEST_TMP/usage-broken"
    run antigravity_quota_report
    [ "$status" -eq 0 ]
    [[ "$output" == *"quota read failed: error: quota unavailable"* ]]
    [ ! -e "$LACHESIS_CALLS" ]
}

@test "quota: an answer without buckets reports nothing" {
    switch_on
    echo '{"status":"SUCCESS","response":"usage"}' > "$TEST_TMP/empty.json"
    AGY_USAGE_FIXTURE="$TEST_TMP/empty.json" run antigravity_quota_report
    [[ "$output" == *"gave no quota buckets"* ]]
    [ ! -e "$LACHESIS_CALLS" ]
}

@test "a secret or email in the login error is redacted in the public issue and its comment" {
    local detail="error: owner@example.com refused ya29.a0AfH6SMBexample"
    antigravity_failed "$detail"
    grep -q '^error: \[redacted\] refused \[redacted\]$' "$GH_CALLS"
    printf '[{"number":9,"title":"%s"}]' "$(antigravity_issue_title)" > "$GH_ISSUES"
    rm "$ANTIGRAVITY_STATE_DIR/login.alerted"
    antigravity_failed "$detail"
    grep -q '^issue comment 9 .*`error: \[redacted\] refused \[redacted\]`' "$GH_CALLS"
    ! grep -q 'owner@example\|ya29' "$GH_CALLS"
}
