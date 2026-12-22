#!/usr/bin/env bats
# Unit tests for check_host_wide_failures in ops/cron/pipeline-health-cron.sh:
# the ship runs lib/ship-breaker.sh reads as host-wide reach a person once per
# signature, as one manual-review issue + ntfy (#342).
#
# Run: bunx bats ops/cron/tests/pipeline-health-host-wide.bats

setup() {
    export T="$BATS_TMPDIR/host-wide-$$"
    export STATE_DIR="$T/state"
    mkdir -p "$T/bin" "$STATE_DIR"
    export ARCHON_DB="$T/archon.db"
    sqlite3 "$ARCHON_DB" "
      CREATE TABLE remote_agent_codebases (id TEXT PRIMARY KEY, name TEXT);
      CREATE TABLE remote_agent_workflow_runs (id TEXT PRIMARY KEY, codebase_id TEXT,
        workflow_name TEXT, user_message TEXT, status TEXT, started_at TEXT);
      CREATE TABLE remote_agent_workflow_events (id INTEGER PRIMARY KEY,
        workflow_run_id TEXT, event_type TEXT, step_name TEXT, data TEXT,
        created_at TEXT DEFAULT (datetime('now')));
      INSERT INTO remote_agent_codebases VALUES
        ('cb1', 'alexsiri7/reli'), ('cb2', 'alexsiri7/kith'), ('cb3', 'alexsiri7/zoomies');"

    export GH_ARGV="$T/gh-argv" GH_CREATE_RC=0
    cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_ARGV"
case "$1 $2" in
  "issue create")
    [ "$GH_CREATE_RC" = 0 ] || exit "$GH_CREATE_RC"
    echo "https://github.com/alexsiri7/interstellarai.net/issues/$((400 + $(grep -c '^issue create' "$GH_ARGV")))" ;;
esac
STUB
    chmod +x "$T/bin/gh"
    export PATH="$T/bin:$PATH"

    export NTFY_LOG="$T/ntfy"
    log() { echo "$*"; }
    notify() { echo "$1 | $2" >> "$NTFY_LOG"; }
    SYSTEM_MAINT_REPO="alexsiri7/interstellarai.net"

    unset _SHIP_BREAKER_SH
    LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/../lib" && pwd)"
    # shellcheck source=../lib/ship-breaker.sh
    source "$LIB/ship-breaker.sh"
    # shellcheck source=../lib/markdown.sh
    source "$LIB/markdown.sh"
    SCRIPT_FILE="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/pipeline-health-cron.sh"
    # shellcheck disable=SC1090
    source <(awk '/^check_host_wide_failures\(\)/{p=1} /^escalate_host_wide_failure\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
}

teardown() {
    rm -rf "$T"
}

FORGE_ERR="forge-check: github.com/REPO: forge metadata failed: no forge plugin claims github.com"

# fail_at <run-id> <codebase> <issue> <minutes ago> — a ship run that failed at
# its forge node, the repo's name in the error.
fail_at() {
    local name
    name=$(sqlite3 "$ARCHON_DB" "SELECT name FROM remote_agent_codebases WHERE id = '$2';")
    sqlite3 "$ARCHON_DB" "INSERT INTO remote_agent_workflow_runs VALUES
      ('$1', '$2', 'archon-ship', 'fix #$3', 'failed', datetime('now', '-$4 minutes'));
      INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, step_name, data, created_at)
      VALUES ('$1', 'node_failed', 'forge', json_object('error', '${FORGE_ERR//REPO/$name}'), datetime('now', '-$4 minutes'));"
}

outage() {
    fail_at a cb1 11 50
    fail_at b cb2 22 40
    fail_at c cb3 33 30
    fail_at d cb1 12 20
}

markers() { find "$STATE_DIR" -name 'host-wide-failure-*' | wc -l; }

@test "a host-wide signature files one manual-review issue and one ntfy, then nothing more" {
    outage
    run check_host_wide_failures
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$GH_ARGV")" -eq 1 ]
    create=$(grep -A 100 '^issue create' "$GH_ARGV")
    [[ "$create" == *"--repo alexsiri7/interstellarai.net --label manual-review --title Host-wide failure: archon-ship runs in 2 repos fail at forge"* ]]
    [[ "$create" == *'**Node**: `forge`'* ]]
    [[ "$create" == *"forge-check: github.com/<repo>: forge metadata failed: no forge plugin claims github.com"* ]]
    [[ "$create" == *"- zoomies #33 ("*" UTC)"$'\n'"- reli #12 ("* ]]
    [[ "$create" != *"kith #22"* ]]      # two repos then: not host-wide yet, still counted
    [[ "$create" == *"<!-- pipeline-health-host-wide: "* ]]
    [ "$(grep -c '' "$NTFY_LOG")" -eq 1 ]
    grep -q '^Host-wide failure: forge | 2 repos'"'"' ship runs fail with: forge-check: github.com/<repo>' "$NTFY_LOG"
    [ "$(markers)" -eq 1 ]
    grep -qx 'https://github.com/alexsiri7/interstellarai.net/issues/401' "$STATE_DIR"/host-wide-failure-*
    key=$(basename "$STATE_DIR"/host-wide-failure-*); key="${key#host-wide-failure-}"
    [[ "$create" == *"<!-- pipeline-health-host-wide: $key -->"* ]]

    fail_at e cb2 23 10
    run check_host_wide_failures
    [ "$(grep -c '^issue create' "$GH_ARGV")" -eq 1 ]
    [ "$(grep -c '' "$NTFY_LOG")" -eq 1 ]
}

@test "an error carrying a fence stays inside a longer fence, and a mention in a run line is inert" {
    # shellcheck disable=SC2016 # backticks are the error's own
    FORGE_ERR='forge-check: github.com/REPO: ``` broke'
    fail_at a cb1 11 50
    fail_at b cb2 22 40
    fail_at c cb3 '33 cc @bob' 30
    fail_at d cb1 12 20
    run check_host_wide_failures
    [ "$status" -eq 0 ]
    create=$(grep -A 100 '^issue create' "$GH_ARGV")
    # shellcheck disable=SC2016
    [[ "$create" == *$'\n````\nforge-check: github.com/<repo>: ``` broke\n````\n'* ]]
    [[ "$create" == *"- zoomies #33 cc @"$'\xe2\x80\x8d'"bob ("* ]]
    [[ "$create" != *"@bob"* ]]
}

@test "an email or Google credential in the error reaches neither the issue, the ntfy nor the log" {
    FORGE_ERR="forge-check: github.com/REPO: refused for someone@example.com using ya29.a0AbCdEfGh"
    outage
    run check_host_wide_failures
    [ "$status" -eq 0 ]
    local masked="refused for [redacted] using [redacted]"
    grep -qF "$masked" "$GH_ARGV"
    grep -qF "$masked" "$NTFY_LOG"
    [[ "$output" == *"$masked"* ]]
    run grep -E 'someone@|ya29' "$GH_ARGV" "$NTFY_LOG" - <<<"$output"
    [ "$status" -eq 1 ]
}

@test "a failed issue create leaves no marker and is retried next tick" {
    outage
    GH_CREATE_RC=1 run check_host_wide_failures
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not file the manual-review issue"* ]]
    [ "$(markers)" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    run check_host_wide_failures
    [ "$(markers)" -eq 1 ]
    [ "$(grep -c '' "$NTFY_LOG")" -eq 1 ]
}

@test "a signature with no host-wide run in the window clears its marker, so a recurrence escalates again" {
    outage
    run check_host_wide_failures
    [ "$(markers)" -eq 1 ]
    sqlite3 "$ARCHON_DB" "UPDATE remote_agent_workflow_runs SET started_at = datetime('now', '-2 days');"
    run check_host_wide_failures
    [[ "$output" == *"host-wide: "*" clear"* ]]
    [ "$(markers)" -eq 0 ]
    sqlite3 "$ARCHON_DB" "DELETE FROM remote_agent_workflow_runs; DELETE FROM remote_agent_workflow_events;"
    outage
    run check_host_wide_failures
    [ "$(grep -c '^issue create' "$GH_ARGV")" -eq 2 ]
}

@test "nothing host-wide: no gh call, no marker" {
    fail_at a cb1 11 50
    fail_at b cb2 22 40
    run check_host_wide_failures
    [ "$status" -eq 0 ]
    [ ! -s "$GH_ARGV" ]
    [ "$(markers)" -eq 0 ]
}

@test "an unreadable run DB is logged and skipped" {
    export ARCHON_DB="$T/missing.db"
    run check_host_wide_failures
    [ "$status" -eq 0 ]
    [[ "$output" == *"host-wide: run DB unreadable — skipped"* ]]
    [ ! -s "$GH_ARGV" ]
}
