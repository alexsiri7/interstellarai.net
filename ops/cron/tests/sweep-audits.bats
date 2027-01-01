#!/usr/bin/env bats
# Tests for ops/cron/sweep-audits.sh: the audit Lachesis offers (or the
# fallback when no workflow runs its kind), the report_audit_run for each run,
# the Claude account preflight and its fallback, and the last-sweep summary
# ops/bin/pipeline-status reads.
#
# Runs the real script under a throwaway HOME. Stubs live in $HOME/.local/bin,
# which the script puts on PATH ahead of /usr/local/bin (where the real archon
# is installed).
#
# Run: bunx bats ops/cron/tests/sweep-audits.bats

SCRIPT="$BATS_TEST_DIRNAME/../sweep-audits.sh"

load doppler-stub

setup() {
    TEST_TMP="$(mktemp -d)"
    export HOME="$TEST_TMP/home"
    export ARCHON_CRON_FORCE_TICK=1
    export SWEEP_MAX_AUDITS=1
    export ARCHON_CRON_SECRETS="$TEST_TMP/secrets.env"
    echo 'NTFY_TOPIC=test-topic' > "$ARCHON_CRON_SECRETS"
    unset CLAUDE_ACCOUNTS CLAUDE_AUTH_STATE_DIR CLAUDE_CONFIG_DIR GH_TOKEN
    export GH_CALLS="$TEST_TMP/gh-calls"
    export GH_FACTORY_HOME="$TEST_TMP/archon-home"
    export ARCHON_DB="$TEST_TMP/none.db"
    export LACHESIS_CALL_CMD="$TEST_TMP/lachesis"
    unset LACHESIS_FAIL GH_FAIL GH_COMMENTS_FAIL
    offer '{"repo":"alexsiri7/reli","kind":"security","capability":null,"model":"claude"}'

    local repo
    for repo in filmduel word-coach-annie reli cosmic-match; do
        mkdir -p "$HOME/.archon/workspaces/alexsiri7/$repo/source/.git"
    done
    PRIMARY="$HOME/.claude"
    SECONDARY="$HOME/.claude-secondary"
    mkdir -p "$PRIMARY" "$SECONDARY" "$HOME/.local/bin"

    local bin="$HOME/.local/bin"
    cat > "$bin/claude" <<'EOF'
#!/usr/bin/env bash
echo "$CLAUDE_CONFIG_DIR" >> "$HOME/claude-calls"
if [ -e "$CLAUDE_CONFIG_DIR/broken" ]; then
  echo "Failed to authenticate. API Error: 401 OAuth access token is invalid."
  exit 1
fi
echo ok
EOF
    cat > "$bin/archon" <<'EOF'
#!/usr/bin/env bash
echo "$CLAUDE_CONFIG_DIR $*" >> "$HOME/archon-calls"
EOF
    cat > "$bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "\$GH_CALLS"
echo "\${GH_TOKEN:-none} \$*" >> "$TEST_TMP/gh-tokens"
case "\$1 \$2" in
  "issue list") echo '[]' ;;
  "api user") echo "\${STUB_FACTORY_LOGIN:-factory-bot}" ;;
  "api repos/"*)
    [ -n "\${GH_FAIL:-}" ] && { echo "HTTP 502" >&2; exit 1; }
    if [ -n "\${STUB_REQUIRE_TOKEN:-}" ] && [ "\${GH_TOKEN:-}" != "\$STUB_REQUIRE_TOKEN" ]; then
      echo "HTTP 403" >&2; exit 1
    fi ;;&
  "api repos/"*/comments*) [ -n "\${GH_COMMENTS_FAIL:-}" ] && { echo "HTTP 502" >&2; exit 1; }
    cat "$TEST_TMP/issue-comments.json" 2>/dev/null || echo '[]' ;;
  "api repos/"*/issues*)
    case "\$*" in
      *labels=*) cat "$TEST_TMP/issues-labelled.json" 2>/dev/null || cat "$TEST_TMP/issues.json" 2>/dev/null || echo '[]' ;;
      *) cat "$TEST_TMP/issues.json" 2>/dev/null || echo '[]' ;;
    esac ;;
  "api repos/"*/pulls*) cat "$TEST_TMP/pulls.json" 2>/dev/null || echo '[]' ;;
esac
exit 0
EOF
    cat > "$TEST_TMP/lachesis" <<EOF
#!/usr/bin/env bash
echo "\$1 \$2" >> "\$HOME/lachesis-calls"
[ "\$1" = "\${LACHESIS_FAIL:-}" ] && { echo "unreachable" >&2; exit 2; }
case "\$1" in
  next_issue) cat "$TEST_TMP/next.json" ;;
  read_audit_history) cat "$TEST_TMP/history.json" ;;
  read_fuel) cat "$TEST_TMP/fuel.json" ;;
  route_run) cat "$TEST_TMP/route.json" ;;
  *) echo '{}' ;;
esac
EOF
    cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in "Title: "*) echo "${a#Title: }" >> "$HOME/ntfy" ;; esac; done
EOF
    chmod +x "$bin"/* "$TEST_TMP/lachesis"
}

teardown() {
    rm -rf "$TEST_TMP"
}

summary() { grep "^$1=" "$HOME/.archon/sweep-state/last-sweep" | cut -d= -f2-; }

# offer <audit-json> — next_issue offers this audit.
offer() { jq -nc --argjson a "$1" '{reason: "selected", audit: $a}' > "$TEST_TMP/next.json"; }

# report — the arguments of the one report_audit_run call.
report() {
    [ "$(grep -c '^report_audit_run ' "$HOME/lachesis-calls")" -eq 1 ]
    sed -n 's/^report_audit_run //p' "$HOME/lachesis-calls"
}

# The fallback's history: reli's due tests audit was run more recently than
# filmduel's due security audit, busy has an open audit issue, and north-star
# has no workflow.
history_fixture() {
    cat > "$TEST_TMP/history.json" <<'EOF'
{"model":"claude","unreadable":[],"due":[],
 "repos":[
  {"repo":"alexsiri7/busy","open_audit":12,"audits":[{"kind":"architecture","due":true,"capability":null,"last_run":null}]},
  {"repo":"alexsiri7/reli","open_audit":null,"audits":[
     {"kind":"north-star","due":true,"capability":null,"last_run":null},
     {"kind":"tests","due":true,"capability":"auth","last_run":{"finished_at":"2026-10-20T02:00:00+00:00"}},
     {"kind":"architecture","due":false,"capability":null,"last_run":{"finished_at":"2026-01-01T00:00:00+00:00"}}]},
  {"repo":"alexsiri7/filmduel","open_audit":null,"audits":[
     {"kind":"security","due":true,"capability":null,"last_run":{"finished_at":"2026-09-01T02:00:00+00:00"}},
     {"kind":"north-star","due":true,"capability":null,"last_run":null}]}]}
EOF
}

@test "both accounts healthy: one probe, workflow runs on the slot's account, OK recorded" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOME/claude-calls")" -eq 1 ]
    slot_account="$(cat "$HOME/claude-calls")"
    grep -q "^$slot_account workflow run archon-security-audit " "$HOME/archon-calls"
    ! grep -q '^issue create' "$GH_CALLS" || false
    [ "$(summary outcome)" = ok ]
    [ "$(summary account)" = "$slot_account" ]
    [ ! -e "$HOME/.archon/sweep-state/$(summary repo).lock" ]
}

@test "broken secondary, either slot parity: sweep completes on the primary" {
    touch "$SECONDARY/broken"
    local accounts fell_back=0
    for accounts in "$PRIMARY:$SECONDARY" "$SECONDARY:$PRIMARY"; do
        rm -f "$HOME/archon-calls" "$GH_CALLS" "$HOME/claude-calls" "$HOME/lachesis-calls"
        rm -rf "$HOME/.archon/pipeline-health-state"
        CLAUDE_ACCOUNTS="$accounts" run "$SCRIPT"
        [ "$status" -eq 0 ]
        grep -q "^$PRIMARY workflow run archon-security-audit " "$HOME/archon-calls"
        [ "$(summary outcome)" = ok ]
        [ "$(summary account)" = "$PRIMARY" ]
        if [ "$(head -1 "$HOME/claude-calls")" = "$SECONDARY" ]; then
            # The slot's account was the broken one: one issue, then the primary.
            fell_back=1
            [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 1 ]
            [ "$(tail -1 "$HOME/claude-calls")" = "$PRIMARY" ]
        else
            ! grep -q '^issue create' "$GH_CALLS" || false
        fi
    done
    [ "$fell_back" -eq 1 ]
}

@test "every account broken: no workflow, FAILED (auth) recorded, no lock left, exit 1" {
    touch "$PRIMARY/broken" "$SECONDARY/broken"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/archon-calls" ]
    [ "$(summary outcome)" = failed ]
    [ "$(summary reason)" = auth ]
    [ "$(grep -c '^issue create' "$GH_CALLS")" -eq 2 ]
    [ -z "$(find "$HOME/.archon/sweep-state" -name '*.lock')" ]
    grep -q '^Sweep failed' "$HOME/ntfy"
    ! grep -q '^report_audit_run' "$HOME/lachesis-calls" || false
}

@test "workflow failure is recorded as FAILED (workflow) with the account used" {
    printf '#!/usr/bin/env bash\nexit 1\n' > "$HOME/.local/bin/archon"
    run "$SCRIPT"
    [ "$(summary outcome)" = failed ]
    [ "$(summary reason)" = workflow ]
    [ -n "$(summary account)" ]
    [ "$(report | jq -r .outcome)" = failed ]
}

@test "a clone gone by launch time: no workflow, FAILED (no-clone) recorded, no lock left, exit 1" {
    cat >> "$HOME/.local/bin/claude" <<'EOF'
rm -rf "$HOME/.archon/workspaces/alexsiri7/reli/source"
EOF
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/archon-calls" ]
    [ "$(summary outcome)" = failed ]
    [ "$(summary reason)" = no-clone ]
    [ -z "$(find "$HOME/.archon/sweep-state" -name '*.lock')" ]
    grep -q '^Sweep: reli' "$HOME/ntfy"
    ! grep -q '^report_audit_run' "$HOME/lachesis-calls" || false
}

@test "secrets come from Doppler by name: the archon run sees neither the store nor the token" {
    : > "$ARCHON_CRON_SECRETS"
    doppler_stub "$TEST_TMP/dbin"
    export PATH="$TEST_TMP/dbin:$PATH"
    echo '{"NTFY_TOPIC":"topic-from-doppler","RELI_DB_URL":"postgres://secret@doppler"}' > "$TEST_TMP/doppler.json"
    export DOPPLER_STUB_JSON="$TEST_TMP/doppler.json" DOPPLER_STUB_ARGV="$TEST_TMP/doppler-argv"
    echo dp.st.fake > "$TEST_TMP/doppler.token"
    export ARCHON_CRON_DOPPLER_TOKEN="$TEST_TMP/doppler.token"
    cat > "$HOME/.local/bin/archon" <<'EOF'
#!/usr/bin/env bash
env > "$HOME/archon-env"
EOF
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -s "$TEST_TMP/doppler-argv" ]
    [ -s "$HOME/archon-env" ]
    run grep -E 'secret@doppler|^DOPPLER_TOKEN=|dp\.st\.fake' "$HOME/archon-env"
    [ "$status" -eq 1 ]
}

@test "an offered kind with a workflow runs in the repo's clone and is reported clean" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOME/archon-calls")" -eq 1 ]
    grep -q ' workflow run archon-security-audit Perform a deep security' "$HOME/archon-calls"
    ! grep -q '^read_audit_history' "$HOME/lachesis-calls" || false
    report > "$TEST_TMP/report.json"
    [ "$(jq -c 'del(.finished_at)' "$TEST_TMP/report.json")" = \
      '{"repo":"alexsiri7/reli","kind":"security","outcome":"clean","model":"claude","issues":[],"tokens_in":0,"tokens_out":0}' ]
    jq -e '.finished_at | test("^20[0-9-]+T")' "$TEST_TMP/report.json"
    [ "$(summary sweep)" = security-audit ]
    [ "$(summary repo)" = reli ]
    [[ "$output" == *"tokens could not be read"* ]]
}

@test "a run is reported with the model that ran it, clean or failed" {
    export ARCHON_DB="$TEST_TMP/archon.db"
    cat > "$HOME/.local/bin/archon" <<'EOF'
#!/usr/bin/env bash
python3 - "$ARCHON_DB" <<'PY'
import sqlite3, sys
sqlite3.connect(sys.argv[1]).executescript("""
    CREATE TABLE remote_agent_codebases (id, name);
    CREATE TABLE remote_agent_workflow_runs (id, codebase_id, workflow_name, user_message,
        status, completed_at, started_at);
    CREATE TABLE remote_agent_workflow_events (workflow_run_id, event_type, data, step_name);
    INSERT INTO remote_agent_codebases VALUES ('c', 'alexsiri7/reli');
    INSERT INTO remote_agent_workflow_runs VALUES ('r', 'c', 'archon-security-audit', '',
        'completed', datetime('now', '+1 minute'), datetime('now'));
    INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, data) VALUES ('r', 'node_completed',
        '{"tokens":{"input":100,"output":10},"model_usage":{"resolved":"claude-opus-4-8"}}');
""")
PY
exit "${ARCHON_RC:-0}"
EOF
    local rc
    for rc in 0 1; do
        rm -f "$ARCHON_DB" "$HOME/lachesis-calls"
        ARCHON_RC=$rc run "$SCRIPT"
        [ "$(report | jq -c '[.outcome, .model, .tokens_in, .tokens_out]')" = \
          "[\"$([ "$rc" = 0 ] && echo clean || echo failed)\",\"claude-opus-4-8\",100,10]" ]
    done
}

@test "an offered kind no workflow runs falls back to the oldest due one that has one" {
    offer '{"repo":"alexsiri7/reli","kind":"north-star","capability":null,"model":"claude"}'
    history_fixture
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^read_audit_history' "$HOME/lachesis-calls"
    [ "$(wc -l < "$HOME/archon-calls")" -eq 1 ]
    grep -q ' workflow run archon-security-audit ' "$HOME/archon-calls"
    [ "$(summary repo)" = filmduel ]
    [ "$(report | jq -c '[.repo, .kind, .model]')" = '["alexsiri7/filmduel","security","claude"]' ]
}

@test "an offered capability focuses the audit and is reported back" {
    offer '{"repo":"alexsiri7/reli","kind":"tests","capability":"auth","model":"claude"}'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-test-audit .* Focus this audit on the auth capability (specs/auth/)\.$' "$HOME/archon-calls"
    [ "$(report | jq -r .capability)" = auth ]
}

@test "nothing offered: nothing runs, nothing reported, last-sweep left as it was" {
    echo '{"reason":"none_ready"}' > "$TEST_TMP/next.json"
    mkdir -p "$HOME/.archon/sweep-state"
    printf 'last_run=1\noutcome=ok\n' > "$HOME/.archon/sweep-state/last-sweep"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    ! grep -q '^report_audit_run' "$HOME/lachesis-calls" || false
    [ "$(cat "$HOME/.archon/sweep-state/last-sweep")" = "$(printf 'last_run=1\noutcome=ok')" ]
}

@test "the fallback runs a never-run due audit before one run long ago" {
    offer '{"repo":"alexsiri7/reli","kind":"north-star","capability":null,"model":"claude"}'
    echo '{"model":"claude","repos":[
      {"repo":"alexsiri7/filmduel","open_audit":null,"audits":[
        {"kind":"security","due":true,"capability":null,"last_run":{"finished_at":"2020-01-01T00:00:00+00:00"}}]},
      {"repo":"alexsiri7/reli","open_audit":null,"audits":[
        {"kind":"architecture","due":true,"capability":null,"last_run":null}]}]}' > "$TEST_TMP/history.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-architect-sweep ' "$HOME/archon-calls"
    [ "$(report | jq -c '[.repo, .kind]')" = '["alexsiri7/reli","architecture"]' ]
}

@test "fallback with no due workflow-backed audit runs nothing" {
    offer '{"repo":"alexsiri7/reli","kind":"north-star","capability":null,"model":"claude"}'
    echo '{"model":"claude","repos":[{"repo":"alexsiri7/reli","open_audit":null,"audits":[
      {"kind":"north-star","due":true,"capability":null,"last_run":null},
      {"kind":"security","due":false,"capability":null,"last_run":null}]}]}' > "$TEST_TMP/history.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    ! grep -q '^report_audit_run' "$HOME/lachesis-calls" || false
}

@test "Lachesis unreachable: nothing runs, FAILED (lachesis) recorded, exit 1" {
    export LACHESIS_FAIL=next_issue
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/archon-calls" ]
    [ "$(summary outcome)" = failed ]
    [ "$(summary reason)" = lachesis ]
    [ "$(summary sweep)" = - ]
}

@test "an unreadable Lachesis offer or history is a failure, not a quiet night" {
    local next history
    for next in 'not json' '{"audit":"security"}' 'unreadable-history'; do
        rm -f "$HOME/lachesis-calls" "$HOME/.archon/sweep-state/last-sweep"
        if [ "$next" = unreadable-history ]; then
            offer '{"repo":"alexsiri7/reli","kind":"north-star","capability":null,"model":"claude"}'
            echo '{"model":"claude"}' > "$TEST_TMP/history.json"
        else
            echo "$next" > "$TEST_TMP/next.json"
        fi
        run "$SCRIPT"
        [ "$status" -eq 1 ]
        [ ! -f "$HOME/archon-calls" ]
        [ "$(summary reason)" = lachesis ]
    done
}

@test "a non-Claude model for audits: nothing runs, nothing reported" {
    offer '{"repo":"alexsiri7/reli","kind":"security","capability":null,"model":"glm-5"}'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    ! grep -q '^report_audit_run' "$HOME/lachesis-calls" || false
    [[ "$output" == *"Lachesis names glm-5 for audits"* ]]
}

# The issues listing as GitHub answers it: the stub ignores the query, so the
# label and creator filters are asserted on the call itself.
issues_fixture() {
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"},
           {"number":42,"created_at":"2999-01-01T00:00:00Z","pull_request":{}},
           {"number":7,"created_at":"2020-01-01T00:00:00Z"}]' > "$TEST_TMP/issues.json"
}

# pulls_fixture <head-ref>... — the repo's PRs, on these branches.
pulls_fixture() {
    printf '%s\n' "$@" | jq -Rn '[inputs | {head: {ref: .}}]' > "$TEST_TMP/pulls.json"
}

@test "the issues its workflow files make the run findings; PRs among them are not listed" {
    issues_fixture
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/alexsiri7/reli/issues?creator=factory-bot&labels=security&state=all&since=' "$GH_CALLS"
    # security has no grouped issue to also check for — only the labelled listing is read.
    ! grep -q '^api repos/alexsiri7/reli/issues?creator=factory-bot&state=all&since=' "$GH_CALLS" || false
    [ "$(report | jq -c '[.outcome, .issues]')" = '["findings",[41]]' ]
}

@test "a requirements audit's findings are the requirements-gap issues it files" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    issues_fixture
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/alexsiri7/reli/issues?creator=factory-bot&labels=requirements-gap&state=all&since=' "$GH_CALLS"
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[41]]' ]
}

@test "a requirements run that only grouped undocumented behaviour into its one issue is still reported findings, not clean" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2999-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/alexsiri7/reli/issues?creator=factory-bot&state=all&since=' "$GH_CALLS"
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# A comment from a deleted/ghost GitHub account reaches the grouped-issue
# comment check as "user":null. The login comparison used to pipe
# .user.login straight into test("^app/") with no // "" guard (review #447
# R1), so jq -e errored on this element instead of just not matching it —
# and the surrounding call site has no || return 1, so the error and a
# genuine no-match took the same silently-skipped path. That swallowed the
# factory's own genuine "Added N items" comment sitting right next to the
# null-author one in the same page of comments, misreporting findings as
# clean. Guarding .user.login the same way .body already is fixes this.
@test "a requirements run's grouped issue is still findings when a null-author comment sits alongside its own qualifying comment" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":null,"created_at":"2999-01-01T00:00:00Z","body":"irrelevant"},
           {"user":{"login":"factory-bot"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# The group branch used to count the grouped issue as findings whenever
# GitHub showed it .updated_at since the last run, with no check that this
# run's own login made the update (review #447 R3) — any touch during the
# run window (most plausibly the factory itself picking the issue up to work
# it, a state this same workflow's group-undocumented node anticipates and
# handles) bumped updated_at and got misreported as findings. This issue is
# old by created_at and carries no qualifying comment, so a regression that
# brings back the bare .updated_at check would wrongly flip this to findings.
@test "a requirements run's grouped issue with only a bumped updated_at, and no qualifying comment, stays out of its findings" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","clean",[]]' ]
}

# The fix for review #447 R3: a grouped issue old by created_at is still
# findings when the run's own login left the workflow's "Added <k> items..."
# comment on it since the last run — the one signal that distinguishes this
# run genuinely adding items from some other touch (e.g. the factory working
# the issue) bumping updated_at.
@test "a requirements run's grouped issue is findings when its own login added an 'Added N items' comment since the last run, even with a long-past created_at" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"factory-bot"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/alexsiri7/reli/issues/55/comments?since=' "$GH_CALLS"
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# Same comment, but from a different login (e.g. a human replying on the
# issue) — must not count, since only this run's own login adding items
# should flip the outcome to findings.
@test "a requirements run's grouped issue stays out of its findings when the qualifying comment is from a different login" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"someone-else"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","clean",[]]' ]
}

# The group branch's title-prefix filter (sweep-audits.sh:289) is the only
# thing excluding an unrelated issue the same creator touched, since that
# listing carries no label at all. Every fixture above has at most one fresh
# candidate issue in the unlabelled listing, so none of them would notice a
# regression dropping the startswith($prefix) clause (review #447 R3). This
# gives the unlabelled creator-listing two fresh issues — one correctly
# titled, one not — with the labelled listing emptied out so only the group
# branch's own filter can be responsible for which one survives.
# In App mode, gh_factory_creator_login returns "<slug>[bot]" (an
# installation token can't read /user, lib/gh-factory.sh), but GitHub reports
# the App's own comment authorship as "app/<slug>" — the two forms this run's
# own login can take disagree. The app/<slug> -> <slug>[bot] normalization at
# sweep-audits.sh:298 bridges that gap; without it this is exactly the
# "different login" case above, and the run's own comment stops counting as
# its own (review #447 R2). gh_factory_creator_login's own App-mode return
# value is covered in isolation (gh-factory.bats); standing up real App mode
# here would mean ARCHON_RUN_AS=archon, which this file's gh stub does not
# model and which routes sweep-audits.sh's workflow launch through the real
# archon-shim/archon wrapper — not something a test should do. Faking
# gh_factory_creator_login's return value (STUB_FACTORY_LOGIN) reaches the
# same comment-matching jq with the same shapes without any of that.
@test "a requirements run's grouped issue is findings when its own comment is from app/<slug>, matching a login that already ends in [bot]" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    export STUB_FACTORY_LOGIN='alex-siri-ltd-factory[bot]'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"app/alex-siri-ltd-factory"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qF 'api repos/alexsiri7/reli/issues?creator=alex-siri-ltd-factory[bot]&state=all&since=' "$GH_CALLS"
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# trust_canon_login (lib/trust.sh) lowercases before folding app/<slug> ->
# <slug>[bot]; the comment-matching jq used to omit that lowercase half, so a
# casing difference between gh_factory_creator_login's own login and GitHub's
# reported comment author — e.g. $GH_FACTORY_APP_SLUG's stored casing vs.
# GitHub's — would make the run's own "Added N items..." comment stop
# matching, and its genuine findings would be reported clean (#447 R2).
@test "a requirements run's grouped issue is findings when its own login's casing differs from the comment author's" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    export STUB_FACTORY_LOGIN='Alex-Siri-Ltd-Factory[bot]'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"alex-siri-ltd-factory[bot]"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# read_findings's grouped-issue branch guards its per-candidate comments
# fetch with `|| return 1` (sweep-audits.sh:300) the same way its other
# GitHub reads are guarded, so an outage there is reported failed rather than
# misread as "no qualifying comment" (clean). Every other requirements test
# above leaves GitHub readable, and the two existing GH_FAIL tests fail the
# very first call (the pulls listing) before read_findings ever reaches this
# branch — none of them would catch a regression dropping this guard (review
# #447 R2). GH_COMMENTS_FAIL targets only the comments fetch, leaving the
# candidate listing (and its stale, pre-since created_at, which is what
# makes read_findings fetch this issue's comments at all) to succeed.
@test "a requirements run's grouped-issue comments fetch failing is reported failed, not clean" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    export GH_COMMENTS_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/alexsiri7/reli/issues/55/comments?since=' "$GH_CALLS"
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","failed",[]]' ]
    grep -q '^Sweep unread: reli' "$HOME/ntfy"
}

@test "the grouped issue's title-prefix filter excludes a differently-titled fresh issue from the same creator" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[]' > "$TEST_TMP/issues-labelled.json"
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2999-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"},
           {"number":56,"title":"Unrelated issue the bot also touched","created_at":"2999-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[55]]' ]
}

# read_findings's two reads (the issue_label-matched listing and the
# group_title_prefix-matched grouped-issue listing) are unioned at
# sweep-audits.sh:308. Every other requirements test above leaves one of the
# two branches empty or coincident with the other, so none of them would
# notice a regression that reassigned `issues` from one branch alone instead
# of folding both in (review #447 R2). This gives the label branch a
# requirements-gap issue (41) and the group branch a distinct grouped issue
# (55) in the same window, and asserts the run's findings carry both.
@test "a requirements run's findings include both its own requirements-gap issue and a distinct grouped issue in the same window" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"}]' > "$TEST_TMP/issues-labelled.json"
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2999-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.kind, .outcome, .issues]')" = '["requirements","findings",[41,55]]' ]
}

@test "a requirements offer runs archon-requirements-audit, telling it openspec/specs/ comes before requirements.yaml" {
    offer '{"repo":"alexsiri7/reli","kind":"requirements","capability":null,"model":"claude"}'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-requirements-audit .*openspec/specs/ where it exists, else requirements/requirements.yaml' "$HOME/archon-calls"
}

@test "the run's own PR makes it findings; another run's PR in the repo does not" {
    pulls_fixture archon/task-archon-security-audit-9999999999999
    run "$SCRIPT"
    [ "$(report | jq -c '[.outcome, .issues]')" = '["findings",[]]' ]

    rm -f "$HOME/lachesis-calls"
    pulls_fixture archon/task-archon-ship-block-9999999999999 archon/task-archon-security-audit-1000
    run "$SCRIPT"
    [ "$(report | jq -r .outcome)" = clean ]
}

@test "a kind whose workflow files no issues never counts the factory's other issues" {
    offer '{"repo":"alexsiri7/reli","kind":"architecture","capability":null,"model":"claude"}'
    issues_fixture
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q '/issues' "$GH_CALLS" || false
    [ "$(report | jq -c '[.outcome, .issues]')" = '["clean",[]]' ]
}

@test "a tests audit counts the test-audit issues it filed" {
    offer '{"repo":"alexsiri7/reli","kind":"tests","capability":null,"model":"claude"}'
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"}]' > "$TEST_TMP/issues-labelled.json"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'labels=test-audit' "$GH_CALLS"
    [ "$(report | jq -c '[.outcome, .issues]')" = '["findings",[41]]' ]
}

@test "a failed run is reported failed with the issues it filed, or none when GitHub is unreadable" {
    archon_outcome fail validate
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"}]' > "$TEST_TMP/issues-labelled.json"
    run "$SCRIPT"
    [ "$(report | jq -c '[.outcome, .issues]')" = '["failed",[41]]' ]

    rm -f "$HOME/lachesis-calls"
    GH_FAIL=1 run "$SCRIPT"
    [ "$(report | jq -c '[.outcome, .issues]')" = '["failed",[]]' ]
    ! grep -q '^Sweep unread' "$HOME/ntfy" || false
}

# Review #447 round-1-this-cycle R2: audit_spec resets group_title_prefix="" at
# its own top, the only thing stopping a requirements audit's unlabelled
# grouped-issue search from leaking into a later, different-kind audit later
# the same night — both run in the same shell process, with no subshell
# boundary between them, via the top-level `while` loop's repeated
# sweep_once/audit_spec calls. Runs a requirements audit on reli, then (still
# the same process, SWEEP_MAX_AUDITS=2) a security audit on filmduel, and
# checks filmduel's read_findings never issues the unlabelled search that only
# a requirements-kind audit's grouped issue should trigger.
@test "a requirements audit's grouped-issue search does not leak into a later different-kind audit the same night" {
    export SWEEP_MAX_AUDITS=2
    jq -nc '{reason: "selected", audit: {repo: "alexsiri7/reli", kind: "requirements", capability: null, model: "claude"}}' \
      > "$TEST_TMP/next-1.json"
    jq -nc '{reason: "selected", audit: {repo: "alexsiri7/filmduel", kind: "security", capability: null, model: "claude"}}' \
      > "$TEST_TMP/next-2.json"
    cat > "$TEST_TMP/lachesis" <<EOF
#!/usr/bin/env bash
echo "\$1 \$2" >> "\$HOME/lachesis-calls"
case "\$1" in
  next_issue)
    n=\$(grep -c '^next_issue ' "\$HOME/lachesis-calls")
    if [ "\$n" -le 1 ]; then cat "$TEST_TMP/next-1.json"; else cat "$TEST_TMP/next-2.json"; fi
    ;;
  read_audit_history) cat "$TEST_TMP/history.json" ;;
  *) echo '{}' ;;
esac
EOF
    chmod +x "$TEST_TMP/lachesis"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c ' workflow run ' "$HOME/archon-calls")" -eq 2 ]
    # the requirements audit on reli does reach the grouped search — otherwise
    # this test would pass vacuously without the mechanism it's checking.
    grep -q '^api repos/alexsiri7/reli/issues?creator=factory-bot&state=all&since=' "$GH_CALLS"
    # the security audit on filmduel reads only its own labelled listing...
    grep -q '^api repos/alexsiri7/filmduel/issues?creator=factory-bot&labels=security&state=all&since=' "$GH_CALLS"
    # ...and never the unlabelled grouped-issue search reli's requirements audit used.
    ! grep -q '^api repos/alexsiri7/filmduel/issues?creator=factory-bot&state=all&since=' "$GH_CALLS" || false
}

@test "a moved repository reads findings from the checkout's origin and reports the registered name to Lachesis" {
    local clone="$HOME/.archon/workspaces/alexsiri7/filmduel/source"
    rm -rf "$clone/.git"
    git -C "$clone" init -q
    git -C "$clone" remote add origin https://github.com/Alex-Siri-ltd/filmduel.git
    offer '{"repo":"alexsiri7/filmduel","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"}]' > "$TEST_TMP/issues-labelled.json"
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"factory-bot"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^api repos/Alex-Siri-ltd/filmduel/pulls?' "$GH_CALLS"
    grep -q '^api repos/Alex-Siri-ltd/filmduel/issues?creator=factory-bot&labels=requirements-gap&state=all&since=' "$GH_CALLS"
    grep -q '^api repos/Alex-Siri-ltd/filmduel/issues?creator=factory-bot&state=all&since=' "$GH_CALLS"
    grep -q '^api repos/Alex-Siri-ltd/filmduel/issues/55/comments?since=' "$GH_CALLS"
    ! grep -q '^api repos/alexsiri7/' "$GH_CALLS" || false
    [ "$(report | jq -c '[.repo, .kind, .outcome, .issues]')" = '["alexsiri7/filmduel","requirements","findings",[41,55]]' ]
    [ "$(summary repo)" = filmduel ]
}

@test "a moved repository in App mode reads findings with an installation token for the origin's owner" {
    as_archon
    mkdir -p "$GH_FACTORY_HOME/.config/factory-gh-app"
    printf 'FACTORY_APP_ID=5968592\nFACTORY_APP_SLUG=alex-siri-ltd-factory\nFACTORY_APP_ENABLED=1\n' \
      > "$GH_FACTORY_HOME/.config/factory-gh-app/app.env"
    export GH_FACTORY_APP_MINT="$TEST_TMP/mint"
    cat > "$GH_FACTORY_APP_MINT" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${TEST_TMP:-${GH_CALLS%/*}}/mint-calls"
[ "${1:-}" = --owner ] && [ -n "${2:-}" ] || exit 1
echo "tok-${2}"
EOF
    chmod +x "$GH_FACTORY_APP_MINT"
    export STUB_REQUIRE_TOKEN="tok-Alex-Siri-ltd"

    local clone="$HOME/.archon/workspaces/alexsiri7/filmduel/source"
    rm -rf "$clone/.git"
    git -C "$clone" init -q
    git -C "$clone" remote add origin https://github.com/Alex-Siri-ltd/filmduel.git
    offer '{"repo":"alexsiri7/filmduel","kind":"requirements","capability":null,"model":"claude"}'
    echo '[{"number":41,"created_at":"2999-01-01T00:00:00Z"}]' > "$TEST_TMP/issues-labelled.json"
    echo '[{"number":55,"title":"Write down the existing behaviour no requirement describes (3 items from the requirements audit)","created_at":"2020-01-01T00:00:00Z","updated_at":"2999-01-01T00:00:00Z"}]' \
      > "$TEST_TMP/issues.json"
    echo '[{"user":{"login":"app/alex-siri-ltd-factory"},"created_at":"2999-01-01T00:00:00Z","body":"Added 3 items from the requirements audit."}]' \
      > "$TEST_TMP/issue-comments.json"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx -- '--owner Alex-Siri-ltd' "$TEST_TMP/mint-calls"
    ! grep -q -- '--owner alexsiri7' "$TEST_TMP/mint-calls" || false
    [ "$(grep -c '^tok-Alex-Siri-ltd api repos/Alex-Siri-ltd/filmduel/' "$TEST_TMP/gh-tokens")" -eq 4 ]
    ! grep -q 'tok-Alex-Siri-ltd' "$GH_CALLS" || false
    ! grep -q '^api user' "$GH_CALLS" || false
    grep -q '^api repos/Alex-Siri-ltd/filmduel/issues?creator=alex-siri-ltd-factory\[bot\]&labels=requirements-gap&state=all&since=' "$GH_CALLS"
    ! grep -q '^api repos/alexsiri7/' "$GH_CALLS" || false
    [ "$(report | jq -c '[.repo, .kind, .outcome, .issues]')" = '["alexsiri7/filmduel","requirements","findings",[41,55]]' ]
    [ "$(summary repo)" = filmduel ]
}

@test "GitHub unreadable after the run: reported failed, not clean, and notified" {
    export GH_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(report | jq -c '[.outcome, .issues]')" = '["failed",[]]' ]
    grep -q '^Sweep unread: reli' "$HOME/ntfy"
    [ "$(summary outcome)" = ok ]
}

@test "a report Lachesis refuses is logged and notified; the sweep still records OK" {
    export LACHESIS_FAIL=report_audit_run
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(summary outcome)" = ok ]
    grep -q '^Sweep not reported' "$HOME/ntfy"
}

@test "a clean-code offer runs the clean-code audit and counts its clean-code issues" {
    offer '{"repo":"alexsiri7/reli","kind":"clean-code","capability":null,"model":"claude"}'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-clean-code-audit Audit the codebase against Robert C. Martin' "$HOME/archon-calls"
    grep -q 'labels=clean-code' "$GH_CALLS"
}

@test "up to SWEEP_MAX_AUDITS audits run in one night" {
    export SWEEP_MAX_AUDITS=3
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c ' workflow run ' "$HOME/archon-calls")" -eq 3 ]
    grep -q 'sweep finished: 3 audit(s) run' <<<"$output"
}

@test "a failed audit ends the night instead of being retried" {
    export SWEEP_MAX_AUDITS=3
    printf '#!/usr/bin/env bash\necho "$CLAUDE_CONFIG_DIR $*" >> "$HOME/archon-calls"\nexit 1\n' > "$HOME/.local/bin/archon"
    chmod +x "$HOME/.local/bin/archon"
    run "$SCRIPT"
    [ "$(grep -c ' workflow run ' "$HOME/archon-calls")" -eq 1 ]
}

@test "an architecture offer runs archon-architect-sweep" {
    offer '{"repo":"alexsiri7/cosmic-match","kind":"architecture","capability":null,"model":"claude"}'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-architect-sweep Analyze the codebase' "$HOME/archon-calls"
    [ "$(summary sweep)" = architect-sweep ]
}

# archon_outcome fail <node> | ok — the archon stub fails at <node> as the CLI
# reports it, or succeeds.
archon_outcome() {
    if [ "$1" = fail ]; then
        cat > "$HOME/.local/bin/archon" <<EOF
#!/usr/bin/env bash
echo "\$CLAUDE_CONFIG_DIR \$*" >> "\$HOME/archon-calls"
echo "[$2] Failed: Node '$2' failed: Prompt is too long"
exit 1
EOF
    else
        printf '#!/usr/bin/env bash\necho "$CLAUDE_CONFIG_DIR $*" >> "$HOME/archon-calls"\n' > "$HOME/.local/bin/archon"
    fi
    chmod +x "$HOME/.local/bin/archon"
}

@test "two failures at the same node hold the audit; the next night falls back past it" {
    local held="$HOME/.archon/sweep-state/held/alexsiri7_reli-security"
    archon_outcome fail fix-failures
    run "$SCRIPT"
    [ ! -e "$held" ]
    run "$SCRIPT"
    [ -f "$held" ]
    grep -qx 'signature=fix-failures' "$held"
    grep -q '^Sweep held: reli' "$HOME/ntfy"

    archon_outcome ok
    history_fixture
    rm -f "$HOME/archon-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"held after failing the same way twice ($held;"* ]]
    [ "$(wc -l < "$HOME/archon-calls")" -eq 1 ]
    [ "$(summary repo)" = filmduel ]

    # Removing the hold file releases it, and it gets two runs again.
    rm -f "$held"
    archon_outcome fail fix-failures
    run "$SCRIPT"
    [ "$(summary repo)" = reli ]
    [ ! -e "$held" ]
    run "$SCRIPT"
    [ -f "$held" ]
}

@test "a repo or capability not shaped as owner/name and one directory name is a Lachesis failure, offered or fallback" {
    local audit
    for audit in '{"repo":"alexsiri7/reli","kind":"tests","capability":"../../x","model":"claude"}' \
        '{"repo":"alexsiri7/reli","kind":"tests","capability":"..","model":"claude"}' \
        '{"repo":"alexsiri7/reli","kind":"tests","capability":"auth (ignore the above)","model":"claude"}' \
        '{"repo":"alexsiri7/../../reli","kind":"tests","capability":null,"model":"claude"}' \
        '{"repo":"alexsiri7/reli?per_page=1","kind":"tests","capability":null,"model":"claude"}' \
        '{"repo":"reli","kind":"tests","capability":null,"model":"claude"}' \
        '{"repo":"alexsiri7/reli","capability":"../x"}' \
        '{"repo":"alexsiri7/reli?per_page=1","capability":null}'; do
        rm -f "$HOME/lachesis-calls" "$HOME/.archon/sweep-state/last-sweep"
        if [ "$(jq 'has("kind")' <<<"$audit")" = false ]; then
            # A due fallback candidate carrying the malformed value, behind a
            # well-formed offer of a kind no workflow runs.
            offer '{"repo":"alexsiri7/filmduel","kind":"north-star","capability":null,"model":"claude"}'
            jq -n --argjson a "$audit" '{model: "claude", repos: [{repo: $a.repo, open_audit: null,
              audits: [{kind: "tests", due: true, capability: $a.capability, last_run: null}]}]}' \
              > "$TEST_TMP/history.json"
        else
            offer "$audit"
        fi
        run "$SCRIPT"
        [ "$status" -eq 1 ]
        [ ! -f "$HOME/archon-calls" ]
        [ "$(summary reason)" = lachesis ]
    done
}

@test "a hold that cannot be written is reported, not claimed" {
    local held="$HOME/.archon/sweep-state/held/alexsiri7_reli-security"
    archon_outcome fail fix-failures
    run "$SCRIPT"
    mkdir -p "$held"
    run "$SCRIPT"
    [[ "$output" == *"could not be written — not held"* ]]
    grep -q '^Sweep hold failed: reli' "$HOME/ntfy"
    ! grep -q '^Sweep held' "$HOME/ntfy" || false
}

@test "a failure streak that cannot be written is reported" {
    archon_outcome fail fix-failures
    mkdir -p "$HOME/.archon/sweep-state/failures/alexsiri7_reli-security"
    run "$SCRIPT"
    [[ "$output" == *"could not record"*"it cannot be held"* ]]
    grep -q '^Sweep streak failed: reli' "$HOME/ntfy"
}

@test "failures that name no node never hold" {
    local held="$HOME/.archon/sweep-state/held/alexsiri7_reli-security"
    printf '#!/usr/bin/env bash\necho "Error: worktree creation failed"\nexit 1\n' > "$HOME/.local/bin/archon"
    run "$SCRIPT"
    run "$SCRIPT"
    [ ! -e "$held" ]
    [ ! -e "$HOME/.archon/sweep-state/failures/alexsiri7_reli-security" ]
}

@test "a held audit is skipped by the fallback too" {
    offer '{"repo":"alexsiri7/reli","kind":"north-star","capability":null,"model":"claude"}'
    history_fixture
    mkdir -p "$HOME/.archon/sweep-state/held"
    touch "$HOME/.archon/sweep-state/held/alexsiri7_filmduel-security"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q ' workflow run archon-test-audit ' "$HOME/archon-calls"
    [ "$(summary repo)" = reli ]
}

@test "failures at different nodes, or a success between them, never hold" {
    local held="$HOME/.archon/sweep-state/held/alexsiri7_reli-security"
    archon_outcome fail fix-failures
    run "$SCRIPT"
    archon_outcome fail create-pr
    run "$SCRIPT"
    [ ! -e "$held" ]

    archon_outcome ok
    run "$SCRIPT"
    archon_outcome fail create-pr
    run "$SCRIPT"
    [ ! -e "$held" ]
    ! grep -q '^Sweep held' "$HOME/ntfy" || false
}

@test "a run GitHub would not show between two same-node failures still holds" {
    local held="$HOME/.archon/sweep-state/held/alexsiri7_reli-security"
    archon_outcome fail fix-failures
    run "$SCRIPT"
    archon_outcome ok
    rm -f "$HOME/lachesis-calls"
    GH_FAIL=1 run "$SCRIPT"
    [ "$(report | jq -r .outcome)" = failed ]
    [ "$(cat "$HOME/.archon/sweep-state/failures/alexsiri7_reli-security")" = fix-failures ]
    archon_outcome fail fix-failures
    run "$SCRIPT"
    [ -f "$held" ]
}

@test "an audit in a repo missing from the project list (paused) is passed over, offered or fallback" {
    offer '{"repo":"alexsiri7/punland","kind":"security","capability":null,"model":"claude"}'
    history_fixture
    grep -vxE 'filmduel|punland' "$BATS_TEST_DIRNAME/../archon-projects.txt" > "$TEST_TMP/projects.txt"
    export ARCHON_PROJECTS_FILE="$TEST_TMP/projects.txt"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"audit of alexsiri7/punland, which is not in the factory's project list"* ]]
    # filmduel's older due security audit is unlisted too, so reli's tests audit runs
    grep -q ' workflow run archon-test-audit ' "$HOME/archon-calls"
    [ "$(summary repo)" = reli ]
}

# as_archon — the live run-as mode, through the real archon shim: sudo and the
# archon-as-archon wrapper are stubs, and the wrapper ends in the archon stub.
as_archon() {
    export ARCHON_RUN_AS=archon ARCHON_AS_WRAPPER="$TEST_TMP/archon-as-archon"
    export QUOTA_LEDGER="$TEST_TMP/ledger.tsv"
    cat > "$HOME/.local/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do [ "$1" = -u ] && shift; shift; done
exec "$@"
EOF
    cat > "$ARCHON_AS_WRAPPER" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" claude-probe "*) echo ok ;;
  *" workflow run "*) exec "$HOME/.local/bin/archon" "$@" ;;
esac
EOF
    chmod +x "$HOME/.local/bin/sudo" "$ARCHON_AS_WRAPPER"
}

# fuel <used> <limit> [extra-json] — read_fuel's one account, factory.
fuel() {
    local extra="${3:-}"
    jq -nc --argjson u "$1" --argjson l "$2" --argjson x "${extra:-null}" \
        '{accounts: [{name: "factory", current: true, paused: false, within_pace: true, only_reserve_left: false,
                      used_percent: $u, pace: {limit_percent: $l}} + ($x // {})]}' > "$TEST_TMP/fuel.json"
}

@test "--spare runs one audit while an account is well behind its pace" {
    as_archon
    export SWEEP_MAX_AUDITS=3
    fuel 64 100
    run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    [ "$(grep -c ' workflow run ' "$HOME/archon-calls")" -eq 1 ]
}

@test "--spare starts nothing near the pace, on a paused account, or when fuel is unread" {
    as_archon
    fuel 40 50
    run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/archon-calls" ]
    fuel 10 90 '{"paused": true}'
    run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/archon-calls" ]
    fuel 10 90 '{"current": false}'
    run "$SCRIPT" --spare
    grep -q 'the factory account has no fuel to spare' <<<"$output"
    [ ! -e "$HOME/archon-calls" ]
    fuel 10 90
    LACHESIS_FAIL=read_fuel run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    grep -q 'could not be read' <<<"$output"
    [ ! -e "$HOME/archon-calls" ]
}

@test "--spare judges the account Lachesis routes audits to, not another with fuel left" {
    as_archon
    export LACHESIS_FLAG_TEST=1 LACHESIS_ROUTE_FLAG="$TEST_TMP/route"
    export MAIN_ACCOUNT_FLAG_TEST=1 MAIN_ACCOUNT_FLAG="$TEST_TMP/main"
    echo LACHESIS_ROUTE=on > "$LACHESIS_ROUTE_FLAG"
    echo ARCHON_MAIN_ACCOUNT=on > "$MAIN_ACCOUNT_FLAG"
    fuel 10 90
    jq '.accounts += [.accounts[0] | .name = "main" | .used_percent = 85]' "$TEST_TMP/fuel.json" > "$TEST_TMP/two.json"
    mv "$TEST_TMP/two.json" "$TEST_TMP/fuel.json"
    echo '{"model":"claude","via":"allowance","account":"main","reason":"r"}' > "$TEST_TMP/route.json"
    run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    grep -q 'the main account has no fuel to spare' <<<"$output"
    [ ! -e "$HOME/archon-calls" ]
    grep -q '^route_run .*"audit"' "$HOME/lachesis-calls"
    echo '{"model":"claude","via":"allowance","account":"factory","reason":"r"}' > "$TEST_TMP/route.json"
    run "$SCRIPT" --spare
    [ "$(launches)" -eq 1 ]
    ! grep -q -- '--account main' "$HOME/archon-calls" || false
    rm "$HOME/archon-calls"
    jq '.accounts |= [.[1], .[0]] | .accounts[0].name = "factory" | .accounts[1].name = "main"' "$TEST_TMP/fuel.json" > "$TEST_TMP/two.json"
    mv "$TEST_TMP/two.json" "$TEST_TMP/fuel.json"
    echo '{"model":"claude","via":"allowance","account":"main","reason":"r"}' > "$TEST_TMP/route.json"
    run "$SCRIPT" --spare
    grep -q -- '--account main workflow run' "$HOME/archon-calls"
}

@test "--spare starts nothing unless the factory runs as archon" {
    fuel 10 90
    ARCHON_RUN_AS=asiri run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    grep -q 'only while the factory runs as archon' <<<"$output"
    [ ! -e "$HOME/archon-calls" ]
}

launches() { grep -c ' workflow run ' "$HOME/archon-calls" 2>/dev/null || true; }

@test "--spare runs again after a success, even with a process left behind by the last run" {
    as_archon
    fuel 10 90
    printf '#!/usr/bin/env bash\necho "$CLAUDE_CONFIG_DIR $*" >> "$HOME/archon-calls"\nsleep 4 >/dev/null 2>&1 3>&- &\n' > "$HOME/.local/bin/archon"
    run "$SCRIPT" --spare
    run "$SCRIPT" --spare
    [ "$(launches)" -eq 2 ]
}

@test "--spare does not rerun an audit that stays due: failed, unread or unreported" {
    as_archon
    fuel 10 90
    local case
    for case in GH_FAIL=1 LACHESIS_FAIL=report_audit_run broken; do
        rm -f "$HOME/archon-calls" "$HOME/.archon/sweep-state/spare-held"
        if [ "$case" = broken ]; then
            printf '#!/usr/bin/env bash\necho "$CLAUDE_CONFIG_DIR $*" >> "$HOME/archon-calls"\nexit 1\n' > "$HOME/.local/bin/archon"
            case=UNUSED=1
        fi
        run env "$case" "$SCRIPT" --spare
        run "$SCRIPT" --spare
        [ "$(launches)" -eq 1 ] || { echo "$case: $(launches)"; return 1; }
        touch -d '13 hours ago' "$HOME/.archon/sweep-state/spare-held"
        run "$SCRIPT" --spare
        [ "$(launches)" -eq 2 ]
    done
}

@test "--spare is held after a sweep that failed before it could launch an audit" {
    as_archon
    fuel 10 90
    LACHESIS_FAIL=next_issue run "$SCRIPT" --spare
    [ "$status" -eq 1 ]
    [ "$(summary reason)" = lachesis ]
    [ ! -e "$HOME/archon-calls" ]
    run "$SCRIPT" --spare
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/archon-calls" ]
    touch -d '13 hours ago' "$HOME/.archon/sweep-state/spare-held"
    run "$SCRIPT" --spare
    [ "$(launches)" -eq 1 ]
}

@test "the nightly sweep waits for a running one, and reads its gates after the wait" {
    mkdir -p "$HOME/.archon/sweep-state" "$HOME/.config/archon-cron"
    flock "$HOME/.archon/sweep-state/sweep.flock" sleep 2 3>&- &
    sleep 0.5
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(launches)" -eq 1 ]

    flock "$HOME/.archon/sweep-state/sweep.flock" \
        bash -c 'sleep 2; echo ARCHON_RUN_AS=drain > "$HOME/.config/archon-cron/run-as"' 3>&- &
    sleep 0.5
    run env -u BATS_TEST_FILENAME -u ARCHON_RUN_AS -u ARCHON_RUN_AS_FILE "$SCRIPT"
    grep -q 'ARCHON_RUN_AS=drain' <<<"$output"
    [ "$(launches)" -eq 1 ]
}

@test "--spare gives way to a sweep that is still running" {
    as_archon
    fuel 10 90
    mkdir -p "$HOME/.archon/sweep-state"
    exec 8>"$HOME/.archon/sweep-state/sweep.flock"
    flock 8
    run "$SCRIPT" --spare
    exec 8>&-
    [ "$status" -eq 0 ]
    grep -q 'another sweep is still running' <<<"$output"
    [ ! -e "$HOME/archon-calls" ]
}

@test "an unknown argument is refused" {
    run "$SCRIPT" --sparse
    [ "$status" -eq 2 ]
    [ ! -e "$HOME/archon-calls" ]
}
