#!/usr/bin/env bats
# Tests for lib/deadlines.sh: the clock on parked factory work (marks, the 12h
# batched ntfy, the 24h archon-assist salvage and its gates) and the per-repo
# stall detector that ops/bin/pipeline-status shows in red.
#
# The library is sourced directly with its collaborators stubbed as shell
# functions (log, notify_checked, gh, the quota / factory-identity / trust /
# run-snapshot gates); `archon` is an executable stub, since the salvage
# launches it under nohup. DEADLINE_NOW drives the clock.
#
# Run: npx bats@1.13.0 ops/cron/tests/deadlines.bats

bats_require_minimum_version 1.5.0

setup() {
    T="$BATS_TMPDIR/deadlines-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    mkdir -p "$T/bin" "$T/base/proj/.git" "$T/base/other/.git" "$T/base/interstellarai.net/.git" "$T/logs"
    export DEADLINE_STATE_DIR="$T/deadlines" STALL_STATE_DIR="$T/stalled"
    export BASE_DIR="$T/base" LOG_DIR="$T/logs"
    unset _ARCHON_DEADLINES_SH DEADLINE_NOW ARCHON_RUNAS_PROTECTED_REPOS DEADLINE_SALVAGE_MAX
    : > "$T/log"; : > "$T/notified"; : > "$T/gh-calls"
    export ARCHON_ARGV="$T/archon-argv"; : > "$ARCHON_ARGV"
    cat > "$T/bin/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARCHON_ARGV"
STUB
    chmod +x "$T/bin/archon"
    export PATH="$T/bin:$PATH"

    # shellcheck source=../lib/archon-active-runs.sh
    source "$CRON_DIR/lib/archon-active-runs.sh"
    log() { echo "$*" >> "$T/log"; }
    notify_checked() { printf '%s|%s\n' "$1" "$2" >> "$T/notified"; return "${NOTIFY_RC:-0}"; }
    quota_may_launch() { return "${QUOTA_RC:-0}"; }
    gh_factory_may_launch() { return "${FACTORY_RC:-0}"; }
    trust_comments_ok() { return "${TRUST_RC:-0}"; }
    archon_runs_known() { return "${RUNS_KNOWN_RC:-0}"; }
    archon_branch_running_run() { [ -n "${RUNNING_BRANCH:-}" ] && [ "$1" = "$RUNNING_BRANCH" ] && echo live-1; }
    trust_filter_prs() { cat; }
    # gh pr list --state merged → $T/merged (a count); --state open → $T/open.json;
    # gh pr comment → recorded.
    gh() {
        echo "$*" >> "$T/gh-calls"
        case "$*" in
            *"--state merged"*) [ -n "${GH_FAIL:-}" ] && return 1; cat "$T/merged" ;;
            *"--state open"*) [ -n "${GH_FAIL:-}" ] && return 1; cat "$T/open.json" ;;
            "pr comment"*) return "${GH_COMMENT_RC:-0}" ;;
        esac
    }
    # shellcheck source=../lib/deadlines.sh
    source "$CRON_DIR/lib/deadlines.sh"
    H=3600
    T0=1800000000
}

teardown() {
    rm -rf "$T"
}

at() { export DEADLINE_NOW=$((T0 + $1)); }        # at <seconds after T0>
item() { echo "$DEADLINE_STATE_DIR/$1"; }
field() { deadline_get "$(item "$1")" "$2"; }
salvages() { grep -c 'workflow run archon-assist' "$ARCHON_ARGV" || true; }
ntfys() { grep -c '' "$T/notified" || true; }
# keep <kind> <project> <num> <sha> <branch> <reason> <until-hours>: mark it every 30 min up to then
keep() {
    local h="${7}" s=0
    while [ "$s" -le $((h * H)) ]; do at "$s"; deadline_mark "$1" "$2" "$3" "$4" "$5" "$6"; s=$((s + 1800)); done
}

# ── marks ────────────────────────────────────────────────────────────────────

@test "a mark keeps first_seen, notified and salvaged, and moves last_seen and sha" {
    at 0; deadline_mark failed-run proj 7 sha1 archon/task-a "left by failed run r1"
    at $((2 * H)); deadline_mark failed-run proj 7 sha2 archon/task-a "left by failed run r1"
    [ "$(field failed-run--proj--7 first_seen)" = "$T0" ]
    [ "$(field failed-run--proj--7 last_seen)" = $((T0 + 2 * H)) ]
    [ "$(field failed-run--proj--7 sha)" = sha2 ]
    [ "$(field failed-run--proj--7 notified)" = 0 ]
}

@test "a mark with an explicit since sets first_seen, preserves notified and salvaged, and survives pruning" {
    local rev=$((T0 - 6 * H))
    at 0; deadline_mark review-not-ready proj 51 sha1 archon/task-a "r" "$rev"
    [ "$(field review-not-ready--proj--51 first_seen)" = "$rev" ]
    # Non-numeric since falls back to the existing first_seen.
    at $((1 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "r" "not-an-epoch"
    [ "$(field review-not-ready--proj--51 first_seen)" = "$rev" ]
    # Escalation records notified; a later mark with the same since keeps it.
    at $((9 * H)); deadline_mark review-not-ready proj 51 sha2 archon/task-a "r" "$rev"
    deadline_escalate
    [ "$(field review-not-ready--proj--51 notified)" = $((T0 + 9 * H)) ]
    at $((10 * H)); deadline_mark review-not-ready proj 51 sha3 archon/task-a "r" "$rev"
    [ "$(field review-not-ready--proj--51 first_seen)" = "$rev" ]
    [ "$(field review-not-ready--proj--51 notified)" = $((T0 + 9 * H)) ]
    # A newer explicit since updates first_seen.
    local rev2=$((T0 + 10 * H))
    at $((11 * H)); deadline_mark review-not-ready proj 51 sha3 archon/task-a "r" "$rev2"
    [ "$(field review-not-ready--proj--51 first_seen)" = "$rev2" ]
    # Pruned after 30 days unseen; a later mark with since restores first_seen.
    at $((11 * H + 30 * 24 * H)); deadline_escalate
    [ ! -e "$(item review-not-ready--proj--51)" ]
    at $((12 * H + 30 * 24 * H)); deadline_mark review-not-ready proj 51 sha3 archon/task-a "r" "$rev2"
    [ "$(field review-not-ready--proj--51 first_seen)" = "$rev2" ]
}

@test "unknown kinds and malformed numbers or projects are not marked" {
    at 0
    deadline_mark bogus proj 7 s b r
    deadline_mark failed-run proj abc s b r
    deadline_mark failed-run 'p/../x' 7 s b r
    [ -z "$(ls -A "$DEADLINE_STATE_DIR" 2>/dev/null)" ]
}

@test "a reason with newlines stays one line" {
    at 0; deadline_mark untrusted proj 7 s b $'two\nlines'
    [ "$(field untrusted--proj--7 reason)" = "two lines" ]
}

# ── 12h ntfy ─────────────────────────────────────────────────────────────────

@test "nothing is sent before 12h" {
    keep failed-run proj 7 s1 b "r" 11
    deadline_escalate
    [ "$(ntfys)" -eq 0 ]
}

@test "after 12h one batched ntfy names every parked item, at most once a day" {
    keep failed-run proj 7 s1 archon/task-a "left by failed archon run r1" 13
    keep untrusted other 9 s2 feat/x "untrusted comments or reviews" 13
    deadline_escalate
    [ "$(ntfys)" -eq 2 ]   # one title|body record, body is two lines
    grep -q '^Factory: 2 item(s) parked over 12h|' "$T/notified"
    grep -q 'proj failed-run #7, 13h: left by failed archon run r1 https://github.com/alexsiri7/proj/pull/7' "$T/notified"
    grep -q 'other untrusted #9, 13h: untrusted comments or reviews https://github.com/alexsiri7/other/pull/9' "$T/notified"
    : > "$T/notified"
    at $((20 * H)); deadline_mark failed-run proj 7 s1 archon/task-a r; deadline_mark untrusted other 9 s2 feat/x r
    deadline_escalate
    [ "$(ntfys)" -eq 0 ]
    keep failed-run proj 7 s1 archon/task-a r 37
    deadline_escalate
    grep -q '^Factory: 1 item(s) parked over 12h|' "$T/notified"
}

@test "a failed ntfy is retried next tick" {
    keep needs-author proj 3 - "" "waiting on its author: x" 12
    NOTIFY_RC=1 deadline_escalate
    [ "$(field needs-author--proj--3 notified)" = 0 ]
    : > "$T/notified"
    deadline_escalate
    grep -q 'proj needs-author #3, 12h: waiting on its author: x https://github.com/alexsiri7/proj/issues/3' "$T/notified"
    [ "$(field needs-author--proj--3 notified)" = "$DEADLINE_NOW" ]
}

@test "an item no cron saw this past hour is not chased, and is pruned after 6h" {
    keep failed-run proj 7 s1 b r 13
    at $((15 * H)); deadline_escalate
    [ "$(ntfys)" -eq 0 ]
    [ -f "$(item failed-run--proj--7)" ]
    at $((20 * H)); deadline_escalate
    [ ! -e "$(item failed-run--proj--7)" ]
    grep -q 'deadline: failed-run proj #7 not seen for 7h — resolved' "$T/log"
}

# ── 24h salvage ──────────────────────────────────────────────────────────────

@test "a failed-run PR parked 24h gets one archon-assist salvage per head sha, recorded first" {
    keep failed-run proj 7 s1 archon/task-a "left by failed archon run r1, out of review retries (2/2)" 24
    deadline_escalate
    [ "$(salvages)" -eq 1 ]
    [ "$(field failed-run--proj--7 salvaged)" = s1 ]
    grep -q '^workflow run archon-assist PR #7 on alexsiri7/proj has been parked for over 24 hours: left by failed archon run r1, out of review retries (2/2)' "$ARCHON_ARGV"
    grep -q 'merge it only if your own review of it passes' "$ARCHON_ARGV"
    grep -q 'leave one clear comment' "$ARCHON_ARGV"
    grep -q 'Never write to, migrate or delete production data' "$ARCHON_ARGV"
    at $((25 * H)); deadline_mark failed-run proj 7 s1 archon/task-a r; deadline_escalate
    [ "$(salvages)" -eq 1 ]
    # The salvage pushed: the new head waits 24h from the last salvage (the
    # first may still be running), on the same clock.
    at $((26 * H)); deadline_mark failed-run proj 7 s2 archon/task-a r; deadline_escalate
    [ "$(salvages)" -eq 1 ]
    grep -q 'salvaged 2h ago, next one no sooner than 24h after it' "$T/log"
    at $((48 * H)); deadline_mark failed-run proj 7 s2 archon/task-a r; deadline_escalate
    [ "$(salvages)" -eq 2 ]
    [ "$(field failed-run--proj--7 salvaged)" = s2 ]
    [ "$(field failed-run--proj--7 first_seen)" = "$T0" ]
}

@test "a trusted needs-author issue is salvaged once, with the issue prompt" {
    keep needs-author proj 3 - "" "waiting on its author: x" 24
    deadline_escalate
    at $((30 * H)); deadline_mark needs-author proj 3 - "" r; deadline_escalate
    [ "$(salvages)" -eq 1 ]
    grep -q 'Issue #3 on alexsiri7/proj has waited over 24 hours for an answer from its author' "$ARCHON_ARGV"
}

@test "pipeline-health check_deadlines: the owner's weekly question is not a needs-author deadline" {
    # shellcheck disable=SC1090
    source <(awk '/^check_deadlines\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON_DIR/pipeline-health-cron.sh")
    trust_filter_issues() { cat; }
    stall_check() { :; }
    deadline_escalate() { :; }
    declare -A CI_REFUSED_PROJECTS=()
    REPOS=(proj)
    at 0
    echo '[{"number": 3, "title": "Fix it", "labels": [{"name": "needs-author"}]},
           {"number": 4, "title": "Owner review: 1 PRs waiting", "labels": [{"name": "needs-author"}, {"name": "owner-digest"}]}]' > "$T/open.json"
    check_deadlines
    [ -f "$(item needs-author--proj--3)" ]
    [ ! -e "$(item needs-author--proj--4)" ]
}

@test "untrusted and no-verdict items get the ntfy only, never a salvage or a comment" {
    keep untrusted proj 7 s1 b "untrusted comments or reviews" 30
    keep no-verdict proj 8 s2 archon/task-a "no unsafe-change check on its head" 30
    deadline_escalate
    [ "$(salvages)" -eq 0 ]
    ! grep -q 'pr comment' "$T/gh-calls"
    grep -q 'untrusted #7' "$T/notified"
    grep -q 'no-verdict #8' "$T/notified"
}

@test "check-not-started parks a PR without a 12h ntfy or salvage, and prunes once unseen" {
    keep check-not-started proj 10 s1 archon/task-a "unsafe-change workflow did not start" 30
    deadline_parked proj 10
    deadline_escalate
    [ "$(salvages)" -eq 0 ]
    ! grep -q '#10' "$T/notified"
    ! grep -q 'pr comment' "$T/gh-calls"
    [ -f "$(item check-not-started--proj--10)" ]
    at $((37 * H))
    deadline_escalate
    [ ! -e "$(item check-not-started--proj--10)" ]
    ! deadline_parked proj 10
}

@test "an ops PR in the owner's queue gets no ntfy and no comment here" {
    export OWNER_DIGEST_STATE="$T/digest"; mkdir -p "$T/digest/pending"
    : > "$T/digest/pending/interstellarai.net-215"
    keep ops-merge interstellarai.net 215 s1 feat/x "touches ops/cron/x.sh" 30
    deadline_escalate
    ! grep -q 'pr comment' "$T/gh-calls"
    ! grep -q '#215' "$T/notified"
}

@test "an ops PR gets one comment per head sha, never a salvage" {
    keep ops-merge interstellarai.net 215 s1 feat/x "touches ops/cron/x.sh — needs a human merge" 24
    deadline_escalate
    deadline_escalate
    [ "$(grep -c '^pr comment 215 --repo alexsiri7/interstellarai.net' "$T/gh-calls")" -eq 1 ]
    [ "$(salvages)" -eq 0 ]
}

@test "a failed comment on an ops PR is retried" {
    keep ops-merge interstellarai.net 215 s1 feat/x r 24
    GH_COMMENT_RC=1 deadline_escalate
    [ -z "$(field ops-merge--interstellarai.net--215 salvaged)" ]
    deadline_escalate
    [ "$(field ops-merge--interstellarai.net--215 salvaged)" = s1 ]
}

@test "a failed-run PR on a protected repo is never salvaged" {
    keep failed-run interstellarai.net 9 s1 archon/task-a r 30
    deadline_escalate
    [ "$(salvages)" -eq 0 ]
    grep -q 'failed-run #9' "$T/notified"
}

@test "the quota hold, a blocked factory identity, a missing snapshot or a live run hold the salvage and spend nothing" {
    keep failed-run proj 7 s1 archon/task-a r 24
    QUOTA_RC=1 deadline_escalate
    grep -q 'due for salvage — held: Claude rate limit in effect' "$T/log"
    FACTORY_RC=1 deadline_escalate
    grep -q 'due for salvage — held: factory GitHub identity blocked' "$T/log"
    RUNS_KNOWN_RC=1 deadline_escalate
    grep -q 'due for salvage — no archon run snapshot this tick' "$T/log"
    RUNNING_BRANCH=archon/task-a deadline_escalate
    grep -q 'due for salvage — a running archon run holds archon/task-a' "$T/log"
    [ "$(salvages)" -eq 0 ]
    [ -z "$(field failed-run--proj--7 salvaged)" ]
}

@test "untrusted or unreadable comments at launch time mean ntfy only" {
    keep failed-run proj 7 s1 b r 24
    keep needs-author proj 3 - "" r 24
    TRUST_RC=1 deadline_escalate
    TRUST_RC=2 deadline_escalate
    [ "$(salvages)" -eq 0 ]
    [ "$(grep -c 'comments untrusted or unreadable, ntfy only' "$T/log")" -eq 4 ]
}

@test "a trial's PR is salvaged by a fix run of its own model, never by archon-assist" {
    trial_fix_run() { [ "$2" = b1 ] || return 1; TRIAL_FIX_RUN=(archon-deliver --adopt r1 "PR #$3"); }
    trial_fix_started() { echo "$1 $2" >> "$T/fix-started"; }
    keep review-not-ready proj 1 s b1 r 24
    deadline_escalate
    for _ in 1 2 3 4 5; do [ -s "$ARCHON_ARGV" ] && break; sleep 0.2; done
    grep -qx 'workflow run archon-deliver --adopt r1 PR #1' "$ARCHON_ARGV"
    [ "$(salvages)" -eq 0 ]
    grep -qx 'proj b1' "$T/fix-started"
}

@test "a trial's salvage whose fix run never started is refunded and launched again before 24h" {
    trial_fix_run() { [ "$2" = b1 ] || return 1; TRIAL_FIX_RUN=(archon-deliver --adopt r1 "PR #$3"); }
    trial_fix_started() { echo "$1 $2" >> "$T/fix-started"; }
    trial_fix_lost() { [ "${LOST:-0}" = 1 ]; }
    keep review-not-ready proj 1 s1 b1 r 24
    deadline_escalate
    for _ in 1 2 3 4 5; do [ -s "$ARCHON_ARGV" ] && break; sleep 0.2; done
    [ "$(grep -c '^workflow run archon-deliver' "$ARCHON_ARGV")" -eq 1 ]
    [ "$(field review-not-ready--proj--1 salvaged_at)" = $((T0 + 24 * H)) ]

    at $((25 * H)); deadline_mark review-not-ready proj 1 s1 b1 r
    LOST=0 deadline_escalate
    [ "$(grep -c '^workflow run archon-deliver' "$ARCHON_ARGV")" -eq 1 ]

    LOST=1 deadline_escalate
    for _ in 1 2 3 4 5; do [ "$(grep -c '^workflow run archon-deliver' "$ARCHON_ARGV")" -ge 2 ] && break; sleep 0.2; done
    [ "$(grep -c '^workflow run archon-deliver' "$ARCHON_ARGV")" -eq 2 ]
    [ "$(field review-not-ready--proj--1 salvaged_at)" = $((T0 + 25 * H)) ]
}

@test "at most DEADLINE_SALVAGE_MAX salvages per tick" {
    keep failed-run proj 1 s b1 r 24
    keep failed-run proj 2 s b2 r 24
    keep failed-run proj 3 s b3 r 24
    deadline_escalate
    [ "$(salvages)" -eq 2 ]
    grep -q 'already launched this tick' "$T/log"
    deadline_escalate
    [ "$(salvages)" -eq 3 ]
}

# ── stall detector ───────────────────────────────────────────────────────────

open_pr() { # open_pr <number> <createdAt> [label]
    jq -nc --argjson n "$1" --arg c "$2" --arg l "${3:-}" \
      '{number: $n, createdAt: $c, labels: (if $l == "" then [] else [{name: $l}] end)}'
}

@test "open work older than 24h and nothing merged in 24h is a stall, ntfy once, cleared on recovery" {
    at 0
    echo 0 > "$T/merged"
    echo "[$(open_pr 5 2020-01-01T00:00:00Z)]" > "$T/open.json"
    stall_check proj
    [ -f "$STALL_STATE_DIR/proj" ]
    grep -q '^Factory stalled: proj|proj: 1 open PR(s) older than 24h and none merged in 24h' "$T/notified"
    grep -q 'merged:>=' "$T/gh-calls"
    stall_check proj
    [ "$(ntfys)" -eq 1 ]
    [[ "$(stall_note proj)" == "STALLED: 1 open PR(s), 0 merged in 24h (since "* ]]
    echo 1 > "$T/merged"
    stall_check proj
    [ ! -e "$STALL_STATE_DIR/proj" ]
    [ -z "$(stall_note proj)" ]
}

@test "hold, needs-owner-review and young PRs are not open work" {
    at 0
    echo 0 > "$T/merged"
    local young; young=$(date -u -d "@$((T0 - 3600))" '+%Y-%m-%dT%H:%M:%SZ')
    echo "[$(open_pr 5 2020-01-01T00:00:00Z hold), $(open_pr 6 2020-01-01T00:00:00Z needs-owner-review), $(open_pr 7 "$young")]" > "$T/open.json"
    stall_check proj
    [ ! -e "$STALL_STATE_DIR/proj" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "a stall ntfy that fails is retried, and the marker is written anyway" {
    at 0
    echo 0 > "$T/merged"
    echo "[$(open_pr 5 2020-01-01T00:00:00Z)]" > "$T/open.json"
    NOTIFY_RC=1 stall_check proj
    [ -f "$STALL_STATE_DIR/proj" ]
    [ "$(deadline_get "$STALL_STATE_DIR/proj" notified)" = 0 ]
    stall_check proj
    [ "$(deadline_get "$STALL_STATE_DIR/proj" notified)" = "$DEADLINE_NOW" ]
}

@test "a GitHub read that fails changes nothing" {
    at 0
    mkdir -p "$STALL_STATE_DIR"; printf 'since=1\nopen=2\nnotified=1\n' > "$STALL_STATE_DIR/proj"
    GH_FAIL=1 stall_check proj
    [ -f "$STALL_STATE_DIR/proj" ]
    grep -q 'stall: proj — could not count merged PRs, skipping' "$T/log"
}

@test "stall_check and check_deadlines read a moved repo at the owner its clone names" {
    rm -rf "$BASE_DIR/proj"
    git init -q "$BASE_DIR/proj"
    git -C "$BASE_DIR/proj" remote add origin https://github.com/Alex-Siri-ltd/proj.git
    at 0
    echo "[$(open_pr 5 2020-01-01T00:00:00Z)]" > "$T/open.json"
    gh() {
        echo "$*" >> "$T/gh-calls"
        case "$*" in
            *"--state merged"*) [[ " $* " == *" --repo Alex-Siri-ltd/proj "* ]] && echo 1 || echo 0 ;;
            *"--label needs-author"*)
                [[ " $* " == *" --repo Alex-Siri-ltd/proj "* ]] \
                    && echo '[{"number": 3, "title": "Need answer", "labels": [{"name": "needs-author"}]}]' \
                    || echo '[]' ;;
            *"--state open"*) cat "$T/open.json" ;;
        esac
    }

    stall_check proj
    [ ! -e "$STALL_STATE_DIR/proj" ]
    grep -q -- 'pr list --repo Alex-Siri-ltd/proj --state merged' "$T/gh-calls"

    # DEADLINE_OWNER still overrides the clone origin.
    [ "$(DEADLINE_OWNER=custom _deadline_repo proj)" = "custom/proj" ]

    # check_deadlines lists needs-author at the current owner too.
    # shellcheck disable=SC1090
    source <(awk '/^check_deadlines\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON_DIR/pipeline-health-cron.sh")
    trust_filter_issues() { cat; }
    stall_check() { :; }
    deadline_escalate() { :; }
    declare -A CI_REFUSED_PROJECTS=()
    REPOS=(proj)
    check_deadlines
    [ -f "$(item needs-author--proj--3)" ]
    grep -q -- 'issue list --repo Alex-Siri-ltd/proj --state open --label needs-author' "$T/gh-calls"
}

@test "pipeline-status shows a stalled repo in red" {
    grep -q 'source "$SCRIPT_DIR/../cron/lib/deadlines.sh"' "$CRON_DIR/../bin/pipeline-status"
    grep -q 'stall=$(stall_note "$REPO")' "$CRON_DIR/../bin/pipeline-status"
}

# ── review-not-ready (marked by pr-maintenance) ──────────────────────────────

RNR="draft left not ready by its review (action: needs_human), head b446757 unchanged 7h"

@test "review-not-ready: the 12h ntfy carries the review's action" {
    keep review-not-ready proj 51 s1 archon/task-a "$RNR" 12
    deadline_escalate
    grep -q "proj review-not-ready #51, 12h: draft left not ready by its review (action: needs_human), head b446757 unchanged 7h https://github.com/alexsiri7/proj/pull/51" "$T/notified"
    [ "$(salvages)" -eq 0 ]
}

@test "review-not-ready: one salvage at 24h per head sha and per 24h, with its own prompt" {
    keep review-not-ready proj 51 s1 archon/task-a "$RNR" 24
    deadline_escalate
    [ "$(salvages)" -eq 1 ]
    [ "$(field review-not-ready--proj--51 salvaged)" = s1 ]
    grep -q '^workflow run archon-assist PR #51 on alexsiri7/proj is a draft whose archon review left it not ready (draft left not ready by its review (action: needs_human)' "$ARCHON_ARGV"
    grep -q 'Read its latest review report: the newest PR comment with <!-- archon-review-report --> at the start of one of its first three lines' "$ARCHON_ARGV"
    grep -q 'fix every finding that report leaves open' "$ARCHON_ARGV"
    grep -q 'only reflects a limit of the factory itself' "$ARCHON_ARGV"
    grep -q 'commit the artifacts (screenshots, logs, reports) to the branch and link them' "$ARCHON_ARGV"
    grep -q 'if this host has a headless browser' "$ARCHON_ARGV"
    grep -q 'Never resolve a finding by weakening, skipping or deleting tests or assertions' "$ARCHON_ARGV"
    grep -q 'If your own review passes and every check is green, mark the PR ready, squash-merge it' "$ARCHON_ARGV"
    grep -q 'remove the archon:in-progress label from that issue' "$ARCHON_ARGV"
    grep -q 'Never write to, migrate or delete production data. Do not touch ops/ or .github/.' "$ARCHON_ARGV"
    # Not the shared tail, whose "change nothing else" would forbid the relabel,
    # and never claiming no run has touched the branch since the review.
    run ! grep -q 'change nothing else' "$ARCHON_ARGV"
    run ! grep -q 'no run has touched it since' "$ARCHON_ARGV"
    at $((30 * H)); deadline_mark review-not-ready proj 51 s1 archon/task-a "$RNR"; deadline_escalate
    [ "$(salvages)" -eq 1 ]
    at $((40 * H)); deadline_mark review-not-ready proj 51 s2 archon/task-a "$RNR"; deadline_escalate
    [ "$(salvages)" -eq 1 ]
    at $((48 * H)); deadline_mark review-not-ready proj 51 s2 archon/task-a "$RNR"; deadline_escalate
    [ "$(salvages)" -eq 2 ]
}

@test "review-not-ready: a gap past 6h keeps ntfy and salvage history across expiry" {
    at $((12 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "$RNR" "$T0"
    deadline_escalate
    [ "$(ntfys)" -eq 1 ]
    [ "$(salvages)" -eq 0 ]

    # Unseen >6h after ntfy: stale record is not escalated, and re-marking does not re-ntfy.
    at $((19 * H)); deadline_escalate
    [ "$(ntfys)" -eq 1 ]
    at $((20 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "$RNR" "$T0"
    deadline_escalate
    [ "$(ntfys)" -eq 1 ]

    # Salvage at 24h on sha1, then an 8h gap (>6h) with escalate running in between.
    at $((24 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "$RNR" "$T0"
    deadline_escalate
    for _ in 1 2 3 4 5; do [ "$(salvages)" -ge 1 ] && break; sleep 0.1; done
    [ "$(salvages)" -eq 1 ]
    at $((31 * H)); deadline_escalate
    sleep 0.1
    [ "$(salvages)" -eq 1 ]
    [ "$(ntfys)" -eq 1 ]

    # Re-marked at 32h on the same SHA: neither a second salvage nor a second ntfy.
    at $((32 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "$RNR" "$T0"
    deadline_escalate
    sleep 0.1
    [ "$(salvages)" -eq 1 ]
    [ "$(ntfys)" -eq 1 ]

    # Re-marked at 32h on a new SHA: still no second salvage within 24h of the first.
    at $((32 * H)); deadline_mark review-not-ready proj 51 sha2 archon/task-a "$RNR" "$T0"
    deadline_escalate
    sleep 0.1
    [ "$(salvages)" -eq 1 ]

    # Unseen >24h after both the salvage and the last ntfy (<30d): still not
    # pruned, not escalated while stale, and re-marking the same SHA does not
    # launch a second salvage; a new SHA does.
    at $((60 * H)); deadline_escalate
    sleep 0.1
    [ "$(salvages)" -eq 1 ]
    [ "$(ntfys)" -eq 1 ]
    at $((61 * H)); deadline_mark review-not-ready proj 51 sha1 archon/task-a "$RNR" "$T0"
    deadline_escalate
    sleep 0.2
    [ "$(salvages)" -eq 1 ]
    [ "$(field review-not-ready--proj--51 salvaged_at)" = $((T0 + 24 * H)) ]
    at $((61 * H)); deadline_mark review-not-ready proj 51 sha2 archon/task-a "$RNR" "$T0"
    deadline_escalate
    for _ in 1 2 3 4 5; do [ "$(salvages)" -ge 2 ] && break; sleep 0.1; done
    [ "$(salvages)" -eq 2 ]

    # Eventually pruned after 30 days unseen.
    at $((61 * H + 30 * 24 * H)); deadline_escalate
    [ ! -e "$(item review-not-ready--proj--51)" ]
}

@test "review-not-ready: the salvage is held by quota, factory identity, untrusted comments and protected repos" {
    keep review-not-ready proj 51 s1 archon/task-a "$RNR" 24
    keep review-not-ready interstellarai.net 9 s1 archon/task-b "$RNR" 24
    QUOTA_RC=1 deadline_escalate
    FACTORY_RC=1 deadline_escalate
    TRUST_RC=1 deadline_escalate
    RUNNING_BRANCH=archon/task-a deadline_escalate
    [ "$(salvages)" -eq 0 ]
    grep -q 'review-not-ready proj #51 due for salvage — held: Claude rate limit in effect' "$T/log"
    grep -q 'review-not-ready proj #51 due for salvage — held: factory GitHub identity blocked' "$T/log"
    grep -q 'review-not-ready proj #51 due for salvage — comments untrusted or unreadable, ntfy only' "$T/log"
    grep -q 'review-not-ready proj #51 due for salvage — a running archon run holds archon/task-a' "$T/log"
    deadline_escalate
    [ "$(salvages)" -eq 1 ]
    ! grep -q 'interstellarai.net' "$ARCHON_ARGV"
}

@test "deadline_kind_note lists a repo's current review-not-ready PRs with action and age" {
    keep review-not-ready proj 51 s1 b "$RNR" 13
    at $((13 * H)); deadline_mark review-not-ready proj 50 s1 b "draft left not ready by its review (action: replan), head x unchanged 6h"
    [ "$(deadline_kind_note proj review-not-ready)" = "#50 (replan, 0h) #51 (needs_human, 13h)" ]
    [ -z "$(deadline_kind_note other review-not-ready)" ]
    # Not seen this past hour: not shown.
    at $((15 * H))
    [ -z "$(deadline_kind_note proj review-not-ready)" ]
}

@test "pipeline-status shows review-not-ready PRs" {
    grep -q 'not_ready=$(deadline_kind_note "$REPO" review-not-ready)' "$CRON_DIR/../bin/pipeline-status"
}
