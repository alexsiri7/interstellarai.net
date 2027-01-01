#!/usr/bin/env bats
# Tests for lachesis-report.sh: the wrapper that turns the owner's main-account
# flag (lib/main-account.sh) into ARCHON_MAIN_ACCOUNT, the only gate
# lib/lachesis_report.py reads before it may probe main's fuel.
#
# Run: bunx bats ops/cron/tests/lachesis-report.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/lachesis-report.sh"
    export HOME="$T/home"
    mkdir -p "$HOME/.local/bin" "$HOME/.config/archon-cron"
    # lachesis-report.sh puts $HOME/.local/bin first on PATH, so this python3
    # stands in for lib/lachesis_report.py and records what it was handed.
    printf '#!/usr/bin/env bash\necho "ARCHON_MAIN_ACCOUNT=${ARCHON_MAIN_ACCOUNT:-unset} args=$*" > "%s/seen"\n' "$T" \
        > "$HOME/.local/bin/python3"
    chmod +x "$HOME/.local/bin/python3"
    export ARCHON_CRON_SECRETS="$T/no-secrets.env"
    export MAIN_ACCOUNT_FLAG="$HOME/.config/archon-cron/main-account" MAIN_ACCOUNT_FLAG_TEST=1
    unset _MAIN_ACCOUNT_SH ARCHON_MAIN_ACCOUNT
}

@test "flag on: lachesis_report.py runs with ARCHON_MAIN_ACCOUNT=on" {
    echo "ARCHON_MAIN_ACCOUNT=on" > "$MAIN_ACCOUNT_FLAG"
    run "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    grep -q '^ARCHON_MAIN_ACCOUNT=on ' "$T/seen"
    grep -q 'args=.*--dry-run' "$T/seen"
}

@test "flag off: ARCHON_MAIN_ACCOUNT=off" {
    echo "ARCHON_MAIN_ACCOUNT=off" > "$MAIN_ACCOUNT_FLAG"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^ARCHON_MAIN_ACCOUNT=off ' "$T/seen"
}

@test "no flag file: main is never probed (off)" {
    rm -f "$MAIN_ACCOUNT_FLAG"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^ARCHON_MAIN_ACCOUNT=off ' "$T/seen"
}

@test "an inherited ARCHON_MAIN_ACCOUNT=on cannot override the owner's flag" {
    echo "ARCHON_MAIN_ACCOUNT=off" > "$MAIN_ACCOUNT_FLAG"
    ARCHON_MAIN_ACCOUNT=on run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^ARCHON_MAIN_ACCOUNT=off ' "$T/seen"
}

# The real lachesis_report.py, over one failed triage that archon records as
# alexsiri7/filmduel. The caller writes $ARCHON_PROJECTS_FILE.
failed_triage_of_filmduel() {
    rm "$HOME/.local/bin/python3"
    export ARCHON_PROJECTS_FILE="$T/projects" ARCHON_DB="$T/archon.db"
    export LACHESIS_REPORT_STATE="$T/state.json" LACHESIS_FUEL_SOURCES="factory=$T/none"
    export LACHESIS_RUN_LEDGER="$T/no-runs" LACHESIS_MODEL_LEDGER="$T/no-models"
    echo '{"since": "2026-10-01 00:00:00"}' > "$LACHESIS_REPORT_STATE"
    sqlite3 "$ARCHON_DB" "
        CREATE TABLE remote_agent_codebases (id TEXT, name TEXT);
        CREATE TABLE remote_agent_workflow_runs (id TEXT, codebase_id TEXT, workflow_name TEXT,
            user_message TEXT, status TEXT, completed_at TEXT, started_at TEXT);
        CREATE TABLE remote_agent_workflow_events (workflow_run_id TEXT, event_type TEXT,
            data TEXT, step_name TEXT);
        INSERT INTO remote_agent_codebases VALUES ('c1', 'alexsiri7/filmduel');
        INSERT INTO remote_agent_workflow_runs VALUES ('r1', 'c1', 'archon-triage-issue',
            'triage #6', 'failed', '2026-10-06 10:00:00', '2026-10-06 09:00:00');
        INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_completed',
            json_object('tokens', json_object('input', 1), 'model_usage', json_object('resolved', 'm')), 'plan');"
}

@test "a moved project's run is reported under the owner the list names" {
    failed_triage_of_filmduel
    echo "Alex-Siri-ltd/filmduel" > "$ARCHON_PROJECTS_FILE"
    run "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    grep -q '^would call report_usage {"repo": "Alex-Siri-ltd/filmduel"' <<<"$output"
    grep -q '^would call report_run_outcome {"repo": "Alex-Siri-ltd/filmduel"' <<<"$output"
}

@test "a line that cannot be read does not stop the report" {
    failed_triage_of_filmduel
    printf '%s\n' 'punland/ paused' 'Alex-Siri-ltd/kith/' $'word-coach\r' \
        'Alex-Siri-ltd/filmduel' > "$ARCHON_PROJECTS_FILE"
    run "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    grep -q '^would call report_usage {"repo": "Alex-Siri-ltd/filmduel"' <<<"$output"
    grep -q '^would call report_run_outcome {"repo": "Alex-Siri-ltd/filmduel"' <<<"$output"
}

@test "a line naming no repository of an owner leaves archon's name" {
    failed_triage_of_filmduel
    for line in someone/filmduel https://github.com/alexsiri7/filmduel; do
        printf '%s\n' "$line" alexsiri7/filmduel > "$ARCHON_PROJECTS_FILE"
        run "$SCRIPT" --dry-run
        [ "$status" -eq 0 ]
        grep -q '^would call report_usage {"repo": "alexsiri7/filmduel"' <<<"$output"
        grep -q '^would call report_run_outcome {"repo": "alexsiri7/filmduel"' <<<"$output"
    done
}
