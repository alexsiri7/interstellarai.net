#!/usr/bin/env bats
# google-setup.sh: storing a project's Doppler write token, and what it hands to
# lib/google_setup.py (tested in test_google_setup.py). doppler is a stub.
#
# Run: bunx bats ops/cron/tests/google-setup.bats

setup() {
    CRON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$BATS_TEST_TMPDIR/home" CALLS="$BATS_TEST_TMPDIR/calls"
    export ARCHON_PROJECTS_FILE="$BATS_TEST_TMPDIR/projects.txt" BASE_DIR="$BATS_TEST_TMPDIR"
    mkdir -p "$HOME/.local/bin"
    printf 'gut-tracker\nmoved\n' > "$ARCHON_PROJECTS_FILE"
    TOKEN="$HOME/.config/archon-cron/google-setup/gut-tracker.token"
    cat > "$HOME/.local/bin/doppler" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALLS"
case "$*" in
  *"secrets download"*) [ "$DOPPLER_TOKEN" = good ] && echo '{}' ;;
  "projects --json") printf '%s\n' "${LISTED:-[]}" ;;
  *"tokens create"*) [ -z "${NO_TOKEN:-}" ] && printf 'dp.st.SENTINEL' ;;
esac
STUB
    chmod +x "$HOME/.local/bin/doppler"
}

@test "connect-doppler stores a read/write token for the project's prd, privately and unprinted" {
    run "$CRON/google-setup.sh" --connect-doppler gut-tracker
    [ "$status" -eq 0 ]
    [[ "$output" != *SENTINEL* ]]
    [ "$(cat "$TOKEN")" = dp.st.SENTINEL ]
    [ "$(stat -c %a "$TOKEN")" = 600 ]
    [ "$(stat -c %a "$(dirname "$TOKEN")")" = 700 ]
    grep -qx 'projects create gut-tracker' "$CALLS"
    grep -q -- 'tokens create .*--project gut-tracker --config prd --access read/write' "$CALLS"
}

@test "connect-doppler leaves an existing Doppler project alone" {
    LISTED='[{"id":"gut-tracker","name":"gut-tracker"}]' run "$CRON/google-setup.sh" --connect-doppler gut-tracker
    [ "$status" -eq 0 ]
    run grep -c 'projects create' "$CALLS"
    [ "$output" = 0 ]
}

@test "connect-doppler refuses a repository that is not in the project list" {
    run "$CRON/google-setup.sh" --connect-doppler ../factory
    [ "$status" -eq 1 ]
    [ ! -e "$CALLS" ]
}

@test "connect-doppler keeps a token that works and replaces one that does not" {
    mkdir -p "$(dirname "$TOKEN")"
    echo good > "$TOKEN"
    run "$CRON/google-setup.sh" --connect-doppler gut-tracker
    [ "$(cat "$TOKEN")" = good ]
    echo revoked > "$TOKEN"
    NO_TOKEN=1 run "$CRON/google-setup.sh" --connect-doppler gut-tracker
    [ "$status" -eq 1 ]
    [ "$(cat "$TOKEN")" = revoked ]
    run "$CRON/google-setup.sh" --connect-doppler gut-tracker
    [ "$(cat "$TOKEN")" = dp.st.SENTINEL ]
}

@test "every project is passed with the owner its origin names" {
    git init -q "$BASE_DIR/moved"
    git -C "$BASE_DIR/moved" remote add origin https://github.com/Alex-Siri-ltd/moved.git
    printf '#!/usr/bin/env bash\nshift; echo "$@"\n' > "$HOME/.local/bin/python3"
    chmod +x "$HOME/.local/bin/python3"
    run "$CRON/google-setup.sh" --dry-run
    [ "$status" -eq 0 ]
    [ "$output" = "--dry-run gut-tracker=alexsiri7/gut-tracker moved=Alex-Siri-ltd/moved" ]
}

@test "a run does nothing while another holds the lock" {
    printf '#!/usr/bin/env bash\ntouch "$HOME/ran"\n' > "$HOME/.local/bin/python3"
    chmod +x "$HOME/.local/bin/python3"
    state="$HOME/.local/state/archon-cron/google-setup"
    mkdir -p "$state"
    exec 8>"$state/lock"
    flock -n 8
    run "$CRON/google-setup.sh"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [ ! -e "$HOME/ran" ]
    exec 8>&-
    run "$CRON/google-setup.sh"
    [ -e "$HOME/ran" ]
}

@test "google-setup.sh passes shellcheck" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    run shellcheck -x -P SCRIPTDIR "$CRON/google-setup.sh"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
}
