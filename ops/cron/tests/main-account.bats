#!/usr/bin/env bats
# Tests for lib/main-account.sh (the owner's main account as the factory's
# paced fallback), its use in lib/quota-pause.sh and the archon shim.
#
# Run: bunx bats ops/cron/tests/main-account.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/../lib" && pwd)"
    SHIM="$LIB/archon-shim/archon"
    mkdir -p "$T/bin" "$T/home/.config/archon-cron" "$T/main"
    export HOME="$T/home"
    printf '#!/usr/bin/env bash\necho "sudo $*" >> "%s/argv"\n' "$T" > "$T/bin/sudo"
    chmod +x "$T/bin/sudo"
    export PATH="$T/bin:$PATH"
    export MAIN_ACCOUNT_FLAG="$T/home/.config/archon-cron/main-account" MAIN_ACCOUNT_FLAG_TEST=1
    export MAIN_ACCOUNT_DIR="$T/main"
    echo "ARCHON_MAIN_ACCOUNT=on" > "$MAIN_ACCOUNT_FLAG"
    guard '{ "enabled": true, "weeklyCapPercent": 65, "fiveHourCapPercent": 60, "pace": true }'
    # The probe stands in for one haiku request: it writes what PROBE_WRITES holds.
    export MAIN_ACCOUNT_PROBE_CMD="$T/bin/probe"
    printf '#!/usr/bin/env bash\necho probe >> "%s/argv"\n[ -n "${PROBE_WRITES:-}" ] && cp "$PROBE_WRITES" "%s/main/plan-usage.json"\nexit 0\n' "$T" "$T" > "$T/bin/probe"
    chmod +x "$T/bin/probe"
    : > "$T/argv"
    unset _MAIN_ACCOUNT_SH _QUOTA_PAUSE_SH _SHIP_BREAKER_SH ARCHON_RUN_AS
    source "$LIB/main-account.sh"
}

guard() { printf '%s\n' "$1" > "$T/main/budget-guard.json"; }

# usage <file> <recorded-seconds-ago> <7d %> <7d resets in seconds> [5h %]
usage() {
    local now; now=$(date +%s)
    cat > "$1" <<JSON
{ "recordedAt": "$(date -u -d "@$((now - $2))" +%FT%TZ)",
  "rateLimits": [
    { "kind": "five_hour", "percentUsed": ${5:-10}, "resetsAt": "$(date -u -d "@$((now + 3600))" +%FT%TZ)" },
    { "kind": "seven_day", "percentUsed": $3, "resetsAt": "$(date -u -d "@$((now + $4))" +%FT%TZ)" } ] }
JSON
}

DAY=86400

@test "pace: the weekly cap is 65% times the share of the week elapsed" {
    # 4 of 7 days left: 3/7 elapsed, cap 65 * 3/7 = 27.9%.
    usage "$T/main/plan-usage.json" 60 27 $((4 * DAY))
    run main_account_verdict
    [[ "$output" == "ok 7d 27% of a 27.9% cap"* ]]
    usage "$T/main/plan-usage.json" 60 28 $((4 * DAY))
    run main_account_verdict
    [ "$output" = "hold 7d 28% at or past its cap 27.9%" ]
}

@test "pace: early in the week the cap is small, by the reset it is the full 65%" {
    usage "$T/main/plan-usage.json" 60 7 $((7 * DAY - DAY * 7 / 10))   # 10% of the week gone
    run main_account_verdict
    [ "$output" = "hold 7d 7% at or past its cap 6.5%" ]
    usage "$T/main/plan-usage.json" 60 64 60                           # a minute to the reset
    run main_account_verdict
    [[ "$output" == "ok 7d 64% of a 65% cap"* ]]
}

@test "the 5-hour cap holds too" {
    usage "$T/main/plan-usage.json" 60 10 $((2 * DAY)) 60
    run main_account_verdict
    [ "$output" = "hold 5h 60% at or past its cap 60%" ]
}

@test "a guard that is off or missing holds every launch" {
    usage "$T/main/plan-usage.json" 60 1 $((2 * DAY))
    guard '{ "enabled": false }'
    run main_account_verdict
    [[ "$output" == hold* ]]
    rm "$T/main/budget-guard.json"
    run main_account_verdict
    [[ "$output" == hold* ]]
}

@test "a stale reading is refreshed by one probe before it is used" {
    usage "$T/main/plan-usage.json" 7200 1 $((2 * DAY))
    usage "$T/fresh.json" 5 30 $((2 * DAY))
    export PROBE_WRITES="$T/fresh.json"
    run main_account_may_launch test
    [ "$status" -eq 0 ]
    [[ "$output" == *"launching on main (7d 30% of a 46.4% cap"* ]]
    [ "$(grep -c probe "$T/argv")" -eq 1 ]
}

@test "a fresh reading needs no probe" {
    usage "$T/main/plan-usage.json" 5 1 $((2 * DAY))
    run main_account_may_launch test
    [ "$status" -eq 0 ]
    [ "$(grep -c probe "$T/argv")" -eq 0 ]
}

@test "the record fuel-probe writes is one the verdict reads" {
    # The headers a 1-token request on the factory account answered with (#165),
    # read at 2026-10-09T15:30Z (epoch 1791559800).
    python3 - "$LIB/../../host/archon-user" "$T/main" <<'PY'
import sys
from datetime import UTC, datetime
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fuel_probe
headers = {
    "anthropic-ratelimit-unified-5h-utilization": "0.27",
    "anthropic-ratelimit-unified-5h-reset": "1791574800",
    "anthropic-ratelimit-unified-7d-utilization": "0.03",
    "anthropic-ratelimit-unified-7d-reset": "1792159200",
}
record = fuel_probe.record_from_headers(headers, datetime.fromtimestamp(1791559800, UTC))
fuel_probe.write_record(Path(sys.argv[2]), record)
PY
    guard '{ "enabled": true, "weeklyCapPercent": 65, "fiveHourCapPercent": 60, "pace": false }'
    run main_account_verdict 1791559860
    [ "$output" = "ok 7d 3% of a 65% cap, 5h 27%/60%" ]
}

@test "no reading even after the probe: held, never taken as room" {
    run main_account_may_launch test
    [ "$status" -eq 1 ]
    [[ "$output" == *"no current plan-usage.json after a probe"* ]]
}

@test "off unless the owner's flag says on" {
    usage "$T/main/plan-usage.json" 5 1 $((2 * DAY))
    echo "ARCHON_MAIN_ACCOUNT=off" > "$MAIN_ACCOUNT_FLAG"
    run main_account_may_launch test
    [ "$status" -eq 1 ]
    rm "$MAIN_ACCOUNT_FLAG"
    run main_account_may_launch test
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

# ── with the factory held ────────────────────────────────────────────────────

hold_factory() {
    export ARCHON_DB="$T/archon.db"
    local spec; spec=$(TZ=Europe/London date -d '+2 hours' '+%-I%P')
    sqlite3 "$ARCHON_DB" "CREATE TABLE remote_agent_workflow_events (id INTEGER PRIMARY KEY,
        workflow_run_id TEXT, event_type TEXT, data TEXT, created_at TEXT DEFAULT (datetime('now')));
      INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, data)
        VALUES ('r1', 'node_failed', '{\"error\":\"You have hit your weekly limit · resets $spec (Europe/London)\"}');"
}

@test "quota: held factory, main within its pace — the launch goes ahead on main" {
    hold_factory
    usage "$T/main/plan-usage.json" 5 1 $((2 * DAY))
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    quota_launch_account test >/dev/null
    [ "$QUOTA_ACCOUNT" = main ]
    run quota_may_launch test
    [ "$status" -eq 0 ]
}

@test "quota: held factory, main past its pace — held as before" {
    hold_factory
    usage "$T/main/plan-usage.json" 5 64 $((2 * DAY))
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    run quota_may_launch test
    [ "$status" -eq 1 ]
    [[ "$output" == *"rate limit in effect until"* ]]
}

@test "quota: factory not held — factory, main never asked" {
    export ARCHON_DB="$T/missing.db"
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    quota_launch_account test
    [ "$QUOTA_ACCOUNT" = factory ]
    [ "$(grep -c probe "$T/argv")" -eq 0 ]
}

@test "shim: held factory and main within pace — the wrapper gets --account main" {
    hold_factory
    usage "$T/main/plan-usage.json" 5 1 $((2 * DAY))
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon --account main workflow run archon-ship fix #12$" "$T/argv"
}

@test "shim: held factory and main past pace — refused" {
    hold_factory
    usage "$T/main/plan-usage.json" 5 64 $((2 * DAY))
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    ! grep -q archon-as-archon "$T/argv"
}

@test "shim: factory not held — the argv reaches the wrapper untouched" {
    export ARCHON_DB="$T/missing.db"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
}

@test "shim: mktemp failing — a held factory still refuses, a free one still launches" {
    printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/mktemp"
    chmod +x "$T/bin/mktemp"
    hold_factory
    usage "$T/main/plan-usage.json" 5 64 $((2 * DAY))
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    [ "$(grep -c archon-as-archon "$T/argv")" -eq 0 ]
    export ARCHON_DB="$T/missing.db"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
}

# ── Lachesis route (LACHESIS_ROUTE=on, #156) ─────────────────────────────────

# Lachesis stands in as a stub answering route_run with ROUTE_JSON (or failing
# with ROUTE_RC); every call lands in $T/lachesis-argv.
route_on() {
    export LACHESIS_FLAG_TEST=1 LACHESIS_ROUTE_FLAG="$T/home/.config/archon-cron/lachesis-route"
    echo 'LACHESIS_ROUTE=on' > "$LACHESIS_ROUTE_FLAG"
    cat > "$T/bin/lachesis" <<'STUB'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "${2:-}" >> "$LACHESIS_ARGV"
[ -n "${ROUTE_RC:-}" ] && exit "$ROUTE_RC"
printf '%s\n' "$ROUTE_JSON"
STUB
    chmod +x "$T/bin/lachesis"
    export LACHESIS_CALL_CMD="$T/bin/lachesis" LACHESIS_ARGV="$T/lachesis-argv"
    : > "$LACHESIS_ARGV"
}

# routes <account> [via] — route_run names <account> on via (default
# allowance); no account: via null, or the via given (requesty).
routes() {
    local acct=null via=null
    if [ -n "$1" ]; then acct="\"$1\""; via="\"${2:-allowance}\""
    elif [ -n "${2:-}" ]; then via="\"$2\""; fi
    export ROUTE_JSON="{\"model\": \"claude\", \"via\": $via, \"account\": $acct, \"reason\": \"because\"}"
}

# hold_run <account> — a run started 10 minutes ago on <account> (per the
# ledger) whose node failed on the weekly limit, resetting in two hours.
hold_run() {
    export ARCHON_DB="$T/archon.db" QUOTA_LEDGER="$T/ledger.tsv"
    local spec; spec=$(TZ=Europe/London date -d '+2 hours' '+%-I%P')
    sqlite3 "$ARCHON_DB" "
      CREATE TABLE IF NOT EXISTS remote_agent_workflow_runs (id TEXT PRIMARY KEY, workflow_name TEXT,
        user_message TEXT, started_at TEXT);
      CREATE TABLE IF NOT EXISTS remote_agent_workflow_events (id INTEGER PRIMARY KEY,
        workflow_run_id TEXT, event_type TEXT, data TEXT, created_at TEXT DEFAULT (datetime('now')));
      INSERT INTO remote_agent_workflow_runs VALUES ('$1', 'archon-ship', 'fix #9', datetime('now', '-10 minutes'));
      INSERT INTO remote_agent_workflow_events (workflow_run_id, event_type, data)
        VALUES ('$1', 'node_failed', '{\"error\":\"You have hit your weekly limit · resets $spec (Europe/London)\"}');"
    printf '%s\t%s\tarchon-ship\tfix #9\n' "$(( $(date +%s) - 605 ))" "$1" >> "$QUOTA_LEDGER"
}

@test "route: workflows map to Lachesis kinds of work" {
    source "$LIB/lachesis.sh"
    [ "$(lachesis_kind_for archon-ship)" = implementation ]
    [ "$(lachesis_kind_for archon-triage-issue)" = triage ]
    [ "$(lachesis_kind_for archon-security-audit)" = audit ]
    [ "$(lachesis_kind_for archon-smart-pr-review)" = review ]
    [ "$(lachesis_kind_for archon-architect)" = "spec work" ]
    [ "$(lachesis_kind_for archon-architect-sweep)" = "spec work" ]
    [ "$(lachesis_kind_for archon-assist)" = implementation ]
}

@test "route: every workflow lachesis_report.py reports maps to the same kind" {
    source "$LIB/lachesis.sh"
    local workflow kind
    while IFS=$'\t' read -r workflow kind; do
        [ "$(lachesis_kind_for "$workflow")" = "$kind" ] || { echo "$workflow: $kind in KINDS, $(lachesis_kind_for "$workflow") in lachesis_kind_for"; false; }
    done < <(cd "$LIB" && python3 -c 'from lachesis_report import KINDS; print("\n".join(f"{w}\t{k}" for w, k in KINDS.items()))')
}

# The above only checks agreement for workflows KINDS already lists — it can't
# catch a workflow sweep-audits.sh's audit_spec can launch (and
# lachesis_kind_for's archon-*-audit glob already treats as audit) that KINDS
# never listed at all (#352/R3).
@test "route: every audit_spec workflow is a key in lachesis_report.py's KINDS" {
    local workflow missing=""
    while read -r workflow; do
        [ -n "$workflow" ] || continue
        (cd "$LIB" && python3 -c "from lachesis_report import KINDS; import sys; sys.exit(0 if '$workflow' in KINDS else 1)") \
            || missing="$missing $workflow"
    done < <(awk '/^audit_spec\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$LIB/../sweep-audits.sh" \
        | sed -n 's/^ *workflow=\([^ ]*\).*/\1/p')
    [ -z "$missing" ] || { echo "audit_spec workflows missing from KINDS:$missing"; false; }
}

@test "route off: Lachesis is never asked, and the launch is recorded on factory" {
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    export LACHESIS_CALL_CMD="$T/no-such-lachesis"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
    grep -qP '^\d+\tfactory\tarchon-ship\tfix #12$' "$QUOTA_LEDGER"
}

@test "route on: the launch goes to the account Lachesis names, asked with the workflow's kind" {
    route_on; routes main
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-triage-issue "triage #12"
    [ "$status" -eq 0 ]
    grep -q '^route_run {"kind":"triage","size":1,' "$LACHESIS_ARGV"
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon --account main workflow run archon-triage-issue triage #12$" "$T/argv"
    grep -qP '^\d+\tmain\tarchon-triage-issue\ttriage #12$' "$QUOTA_LEDGER"
    [[ "$output" == *"[lachesis-route] archon workflow run: triage on main"* ]]
}

@test "route on: a triage run is sized and names its issue, so a model can be trialled on it" {
    route_on; routes factory
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    mkdir -p "$T/reli" && cd "$T/reli"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-triage-issue --no-worktree "triage #12"
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"triage","size":1,"repo":"alexsiri7/reli","issue":12}' "$LACHESIS_ARGV"
}

@test "route on: a triage run in an Alex-Siri-ltd project names that owner" {
    route_on; routes factory
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    export ARCHON_PROJECTS_FILE="$T/projects"; echo "Alex-Siri-ltd/reli" > "$ARCHON_PROJECTS_FILE"
    mkdir -p "$T/reli" && cd "$T/reli"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-triage-issue --no-worktree "triage #12"
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"triage","size":1,"repo":"Alex-Siri-ltd/reli","issue":12}' "$LACHESIS_ARGV"
}

# sized_trial [sized-answer] — route_run answers a sized ask with an Antigravity
# trial (or runs the given shell), and an unsized one with main.
sized_trial() {
    local sized="${1:-echo '{\"via\": \"antigravity\", \"model\": \"gemini-3.8-flash-medium\"}'}"
    export LACHESIS_CALL_CMD="$T/sized-trial"
    printf '%s\n' '#!/usr/bin/env bash' 'echo "$1 $2" >> "$LACHESIS_ARGV"' \
        'if [[ "$2" == *size* ]]; then' "$sized" \
        'else' "echo '{\"via\": \"allowance\", \"account\": \"main\"}'" 'fi' > "$T/sized-trial"
    chmod +x "$T/sized-trial"
}

# triage_goes_to_main — launch a triage and expect it on main, unbound to agy.
triage_goes_to_main() {
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-triage-issue "triage #12"
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"triage"}' "$LACHESIS_ARGV"
    grep -q "archon-as-archon --account main workflow run archon-triage-issue triage #12$" "$T/argv"
}

@test "route on: a triage trial agy cannot take (switch off) goes to Claude" {
    route_on; sized_trial
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    triage_goes_to_main
}

@test "route on: a triage trial while the factory is held goes to main" {
    route_on; sized_trial; hold_run factory
    echo "ANTIGRAVITY=on" > "$T/home/.config/archon-cron/antigravity"
    triage_goes_to_main
}

@test "route on: a triage trial agy can take launches on agy, asked once" {
    route_on; sized_trial
    echo "ANTIGRAVITY=on" > "$T/home/.config/archon-cron/antigravity"
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-triage-issue "triage #12"
    [ "$status" -eq 0 ]
    m=antigravity/gemini-3.8-flash-medium
    grep -q "archon-as-archon workflow run archon-triage-issue --model small=$m --model medium=$m --model large=$m triage #12$" "$T/argv"
    [ "$(grep -c '^route_run ' "$LACHESIS_ARGV")" -eq 1 ]
}

@test "route on: a sized triage answered with Requesty is asked again without the size" {
    route_on; sized_trial "echo '{\"via\": \"requesty\", \"model\": \"x\"}'"
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    triage_goes_to_main
}

@test "route on: a refused sized ask is asked again without the size" {
    route_on; sized_trial "exit 1"
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    triage_goes_to_main
}

@test "route on: other kinds are sent without a size" {
    route_on; routes factory
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"implementation"}' "$LACHESIS_ARGV"
}

@test "route on: factory named — the argv reaches the wrapper untouched" {
    route_on; routes factory
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
}

@test "route on: no Claude account named — refused, with Lachesis's reason" {
    route_on; routes ""
    export ARCHON_DB="$T/missing.db"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    [[ "$output" == *"no Claude account for implementation — because"* ]]
    run ! grep -q archon-as-archon "$T/argv"
}

@test "route on: a Requesty route is not launched on Claude" {
    route_on; routes "" requesty
    export ARCHON_DB="$T/missing.db"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
}

@test "route on: main named while the owner's ARCHON_MAIN_ACCOUNT is off — refused" {
    route_on; routes main
    echo "ARCHON_MAIN_ACCOUNT=off" > "$MAIN_ACCOUNT_FLAG"
    export ARCHON_DB="$T/missing.db"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    [[ "$output" == *"ARCHON_MAIN_ACCOUNT is off"* ]]
}

@test "route on: an account an earlier run hit the limit on is held, the other is not" {
    route_on; hold_run main
    routes main
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    [[ "$output" == *"its last run hit the rate limit until"* ]]
    routes factory
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
}

@test "per-account hold: a run on factory holds factory only; no ledger entry means factory" {
    hold_run factory
    : > "$QUOTA_LEDGER"
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    [ "$(quota_pause_until_account factory)" -gt "$(date +%s)" ]
    [ "$(quota_pause_until_account main)" = 0 ]
}

@test "route on: route_run unreadable — the local rules decide as before" {
    route_on; export ROUTE_RC=2
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-ship fix #12$" "$T/argv"
    [[ "$output" == *"route_run could not be read"* ]]
}

@test "route on: route_run unreadable and the factory held — held as before" {
    route_on; export ROUTE_RC=2
    hold_factory
    usage "$T/main/plan-usage.json" 5 64 $((2 * DAY))
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    run quota_may_launch test
    [ "$status" -eq 1 ]
    [[ "$output" == *"rate limit in effect until"* ]]
}

# antigravity_on — the owner's Antigravity switch on, and route_run naming an
# Antigravity model (lib/antigravity.sh, #358).
antigravity_on() {
    echo "ANTIGRAVITY=on" > "$T/home/.config/archon-cron/antigravity"
    export ROUTE_JSON='{"via": "antigravity", "model": "gemini-3.8-flash-medium", "trial": true, "reason": "trial"}'
}

# antigravity_code — what a coding run on that model needs too: the plugin
# version that can run the implement step, and a place to record the trial.
antigravity_code() {
    antigravity_on
    export ANTIGRAVITY_STATE_DIR="$T/agy" ANTIGRAVITY_PLUGIN=a/b@v2 TRIAL_DIR="$T/trials"
    mkdir -p "$ANTIGRAVITY_STATE_DIR" "$T/proj"
    echo a/b@v2 > "$ANTIGRAVITY_STATE_DIR/plugin-ready"
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv" QUOTA_MODEL_LEDGER="$T/models.tsv"
    cd "$T/proj"
}
SHIP_BRANCH=archon/task-archon-ship-1
ship() { ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship --branch "$SHIP_BRANCH" "fix #12"; }

@test "route on: a ship run names its issue, and an Antigravity model gets the implement step alone, on record" {
    route_on; antigravity_code
    ship
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"implementation","repo":"alexsiri7/proj","issue":12}' "$LACHESIS_ARGV"
    m=antigravity/gemini-3.8-flash-medium
    grep -q "archon-as-archon workflow run archon-ship --model @implementer=$m --branch $SHIP_BRANCH fix #12$" "$T/argv"
    run ! grep -qE -- '--model (small|medium|large)=' "$T/argv"
    grep -qx "branch=$SHIP_BRANCH" "$T/trials/proj--12"
    grep -qx "model=$m" "$T/trials/proj--12"
    grep -qP "^\\d+\t$m\tarchon-ship\tfix #12$" "$T/models.tsv"
    grep -qP '^\d+\tfactory\tarchon-ship\tfix #12$' "$T/ledger.tsv"
}

@test "route on: a ship run in an Alex-Siri-ltd project names that owner" {
    route_on; antigravity_code
    export ARCHON_PROJECTS_FILE="$T/projects"; echo "Alex-Siri-ltd/proj" > "$ARCHON_PROJECTS_FILE"
    ship
    [ "$status" -eq 0 ]
    grep -qx 'route_run {"kind":"implementation","repo":"Alex-Siri-ltd/proj","issue":12}' "$LACHESIS_ARGV"
}

@test "route on: a trial's Claude work runs on the account Lachesis names" {
    route_on; antigravity_code
    export ROUTE_JSON='{"via": "antigravity", "model": "gemini-3.8-flash-medium", "account": "main", "trial": true, "reason": "trial"}'
    usage "$T/main/plan-usage.json" 5 1 $((2 * DAY))
    ship
    [ "$status" -eq 0 ]
    grep -qP '^\d+\tmain\tarchon-ship\tfix #12$' "$T/ledger.tsv"
    [ -e "$T/trials/proj--12" ]
}

@test "route on: a trial that cannot be put on record is run by Claude alone" {
    route_on; antigravity_code
    : > "$T/file"; export TRIAL_DIR="$T/file/trials"
    ship
    [ "$status" -eq 0 ]
    [[ "$output" == *"Claude runs all of it"* ]]
    grep -q "archon-as-archon workflow run archon-ship --branch $SHIP_BRANCH fix #12$" "$T/argv"
    [ ! -e "$T/models.tsv" ]
}

@test "route on: an issue a trial failed on is asked for without naming it, and gets no trial" {
    route_on; antigravity_code
    mkdir -p "$TRIAL_DIR"; echo "proj#12" > "$TRIAL_DIR/failed"
    ship
    grep -qx 'route_run {"kind":"implementation"}' "$LACHESIS_ARGV"
    run ! grep -q '"issue"' "$LACHESIS_ARGV"
    run ! grep -q -- --model "$T/argv"
    [ ! -e "$TRIAL_DIR/proj--12" ]
}

@test "route on: an Antigravity model binds the tiers of any launcher's run, on factory" {
    route_on; antigravity_on
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-smart-pr-review "review #5"
    [ "$status" -eq 0 ]
    grep -q '^route_run {"kind":"review"}$' "$LACHESIS_ARGV"
    m=antigravity/gemini-3.8-flash-medium
    grep -q "^sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-smart-pr-review --model small=$m --model medium=$m --model large=$m review #5$" "$T/argv"
    grep -qP '^\d+\tfactory\tarchon-smart-pr-review\treview #5$' "$QUOTA_LEDGER"
}

@test "route on: an Antigravity model while the factory is held — refused" {
    route_on; antigravity_code; hold_run factory
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-ship "fix #12"
    [ "$status" -eq 75 ]
    [[ "$output" == *"names antigravity/gemini-3.8-flash-medium on factory, but its last run hit the rate limit until"* ]]
    run ! grep -q archon-as-archon "$T/argv"
}

@test "the ledger records the message wherever the flags sit" {
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ledger_message() {
        ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-review "$@"
        [ "$status" -eq 0 ]
        tail -n 1 "$QUOTA_LEDGER" | cut -f 2-
    }
    local want=$'factory\tarchon-review\treview PR #7'
    [ "$(ledger_message "review PR #7" --branch b --no-worktree)" = "$want" ]
    [ "$(ledger_message --base feat/x --input scope=7 --input "prior_report=see #3" "review PR #7")" = "$want" ]
    [ "$(ledger_message --cwd=/mnt/ext-fast/reli --no-worktree "review PR #7")" = "$want" ]
}

@test "route on: a flags-first review on main is attributed to main" {
    route_on; routes main
    export ARCHON_DB="$T/missing.db" QUOTA_LEDGER="$T/ledger.tsv"
    ARCHON_RUN_AS=archon run "$SHIM" workflow run archon-review --base feat/x --input scope=7 "review PR #7"
    [ "$status" -eq 0 ]
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    [ "$(quota_account_of_run "$(date +%s)" archon-review "review PR #7")" = main ]
}

@test "the ledger is trimmed when it grows past QUOTA_LEDGER_MAX" {
    export QUOTA_LEDGER="$T/ledger.tsv" QUOTA_LEDGER_MAX=10
    source "$LIB/ship-breaker.sh"; source "$LIB/quota-pause.sh"
    for i in $(seq 1 11); do quota_record_launch factory archon-ship "fix #$i"; done
    [ "$(wc -l < "$QUOTA_LEDGER")" -eq 5 ]
    tail -n 1 "$QUOTA_LEDGER" | grep -q 'fix #11$'
}
