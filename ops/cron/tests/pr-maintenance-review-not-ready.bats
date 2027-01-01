#!/usr/bin/env bats
# Tests for pr-maintenance-cron.sh's review-not-ready marks: a draft PR on an
# archon branch whose run finished (none running, paused or failed holds the
# branch) and whose latest trusted review report says not ready is marked
# review-not-ready for lib/deadlines.sh, anchored to the report's updated_at
# with the review's action in the reason (2026-10-26: punland #50 replan, #51
# needs_human; #610: maintenance rebases do not reset the clock). For Phase 0,
# which leaves a green draft its latest review calls not ready a draft (#597).
# And for archon_branch_active_run in lib/archon-active-runs.sh.
#
# Same harness as pr-maintenance-review-retry.bats: the real script end to
# end, with `gh` and `archon` stubbed in $HOME/.local/bin under a temp HOME.
# The gh stub applies the caller's --jq to a JSON fixture per endpoint, so the
# trust check and the report read see the same comments. DEADLINE_NOW drives
# the clock.
#
# Run: npx bats@1.13.0 ops/cron/tests/pr-maintenance-review-not-ready.bats

bats_require_minimum_version 1.5.0

H=3600
T0=1800000000

setup() {
    export T="$BATS_TMPDIR/review-not-ready-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/base/proj/.git" "$HOME/.config/archon-cron"
    export BASE_DIR="$T/base"
    export ARCHON_CRON_FORCE_TICK=1
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo "proj" > "$ARCHON_PROJECTS_FILE"
    printf 'NTFY_TOPIC=test-topic\n' > "$HOME/.config/archon-cron/secrets.env"
    unset NTFY_TOPIC _ARCHON_TRUST_SH _ARCHON_DEADLINES_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS TRUST_STATE_DIR ARCHON_CRON_TRUST_FILE ARCHON_CRON_SECRETS DEADLINE_STATE_DIR

    export STUB_GH_ARGV="$T/gh-argv" STUB_ARCHON_ARGV="$T/archon-argv"
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    export GH_COMMENTS_DIR="$T/comments"
    mkdir -p "$GH_COMMENTS_DIR"
    export ARCHON_OPEN_RUNS='{"runs": [], "total": 0}'
    export ARCHON_LIVE_RUNS='{"runs": [], "total": 0}'
    export ARCHON_PAUSED_RUNS='{"runs": [], "total": 0}'

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GH_ARGV"
case "$1 $2" in "api repos/"*"/contents/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac   # no unsafe-change policy
if [ "$1 $2" = "pr list" ]; then printf '%s' "$GH_PR_LIST"; fi
if [ "$1 $2" = "pr view" ]; then printf '{"title":"t","body":"%s","statusCheckRollup":[]}' "${GH_PR_BODY:-b}"; fi
[ "$1 $2" = "issue view" ] && printf '{"labels":[]}'
if [ "$1 $2" = "api --paginate" ]; then
  [ -n "${GH_COMMENTS_FAIL:-}" ] && exit 1
  key=$(sed -E 's#^repos/[^/]+/[^/]+/(issues|pulls)/([0-9]+)/(comments|reviews)$#\1-\2-\3#' <<<"$3")
  json=$(cat "$GH_COMMENTS_DIR/$key.json" 2>/dev/null || echo '[]')
  if [ "$4" = "--jq" ]; then printf '%s' "$json" | jq -r "$5"; else printf '%s' "$json"; fi
fi
exit 0
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
if [ "$1 $2" = "workflow runs" ]; then
  case " $* " in
    *" --open "*) printf '%s' "$ARCHON_OPEN_RUNS" ;;
    *" --status running "*) printf '%s' "$ARCHON_LIVE_RUNS" ;;
    *" --status paused "*) printf '%s' "$ARCHON_PAUSED_RUNS" ;;
    *) printf '{"runs": [], "total": 0}' ;;
  esac
fi
exit 0
STUB
    printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_BIN/curl"
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/archon" "$STUB_BIN/curl"
    export PATH="$STUB_BIN:$PATH"
    D="$HOME/.archon/state/deadlines"
}

teardown() {
    rm -rf "$T"
}

draft() { # draft <number> <branch> [sha] [labels-json] — an owner draft, BLOCKED (never Phase 0/1)
    printf '{"number": %s, "isDraft": true, "mergeStateStatus": "BLOCKED", "headRefName": "%s", "headRefOid": "%s", "body": "Refs #30", "labels": %s, "author": {"login": "alexsiri7"}, "isCrossRepository": false, "title": "t", "createdAt": "2026-10-20T00:00:00Z"}' \
        "$1" "$2" "${3:-sha$1}" "${4:-[]}"
}

report() { # report <login> <updated_at> <verdict line> <ready/action line> — one review-report comment
    jq -nc --arg u "$1" --arg at "$2" --arg v "$3" --arg a "$4" \
      '{user: {login: $u, type: "User"}, created_at: "2026-10-26T00:00:00Z", updated_at: $at,
        html_url: "https://github.com/alexsiri7/proj/pull/1#issuecomment-1",
        body: ("<!-- archon-review-report -->\nReviewed commit: `x`\n" + $v + "\n\n# Review report\n\n## 1. Verdict\n\n" + $a + "\n")}'
}
comments() { # comments <number> <comment-json>... — the PR's issue comments
    printf '[%s]' "$(IFS=,; echo "${*:2}")" > "$GH_COMMENTS_DIR/issues-$1-comments.json"
}

live_run() { # live_run <status> <branch> — a run snapshot row that holds <branch>
    printf '{"runs": [{"id": "run-live", "workflow_name": "archon-ship-block", "status": "%s", "user_message": "fix #30", "working_path": "/w/archon/worktrees/proj/%s", "metadata": {"wait": {"resumeAt": "2099-01-01T00:00:00Z"}}}], "total": 1}' "$1" "$2"
}

iso() { date -u -d "@$((T0 + $1))" +%FT%TZ; } # iso <seconds after T0>
tick() { DEADLINE_NOW=$((T0 + $1)) run "$CRON_DIR/pr-maintenance-cron.sh"; } # tick <seconds after T0>
marked() { [ -f "$D/$1--proj--$2" ]; }
field() { awk -v k="$3" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$D/$1--proj--$2"; }
reason() { field "$1" "$2" reason; }

# escalate <seconds after T0> — run pipeline-health's deadline_escalate against
# the marks pr-maintenance wrote, recording ntfys in $T/notified and salvage
# launches in $STUB_ARCHON_ARGV.
escalate() {
    DEADLINE_NOW=$((T0 + $1)) DEADLINE_STATE_DIR="$D" LOG_DIR="$T/logs" \
    CRON_DIR="$CRON_DIR" T="$T" bash -c '
        mkdir -p "$LOG_DIR"
        log() { echo "$*" >> "$T/escalate.log"; }
        notify_checked() { printf "%s|%s\n" "$1" "$2" >> "$T/notified"; }
        quota_may_launch() { return 0; }
        gh_factory_may_launch() { return 0; }
        trust_comments_ok() { return 0; }
        archon_runs_known() { return 0; }
        archon_branch_running_run() { return 1; }
        source "$CRON_DIR/lib/deadlines.sh"
        deadline_escalate
    '
    # _deadline_launch runs archon in a detached subshell; let a fast stub finish.
    sleep 0.1
}

NEEDS_HUMAN() { report alexsiri7 "${1:-2026-10-26T21:11:13Z}" "Verdict: not ready" "**ready: false** — **action: needs_human**"; }

# ── positive ─────────────────────────────────────────────────────────────────

@test "a finished draft its review left not ready is marked review-not-ready with the action and review time" {
    export GH_PR_LIST="[$(draft 51 archon/task-archon-ship-block-1)]"
    comments 51 "$(NEEDS_HUMAN "$(iso 0)")"
    tick 0
    marked review-not-ready 51
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]
    [ "$(reason review-not-ready 51)" = "draft left not ready by its review (action: needs_human)" ]
    grep -q '^branch=archon/task-archon-ship-block-1$' "$D/review-not-ready--proj--51"
    grep -q '^sha=sha51$' "$D/review-not-ready--proj--51"
    [[ "$output" == *"draft PR #51 — its run finished, its review says not ready (action: needs_human)"* ]]
    tick $((6 * H))
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]
}

@test "the replan and correct actions are read through markdown bold and backticks" {
    export GH_PR_LIST="[$(draft 50 archon/task-a), $(draft 52 archon/task-b)]"
    comments 50 "$(report alexsiri7 2026-10-26T18:49:36Z "Verdict: not ready" "**ready: false** — **action: replan**.")"
    comments 52 "$(report alexsiri7 2026-10-26T18:49:36Z "Verdict: not ready" 'ready: false, `action: correct`')"
    tick 0; tick $((6 * H))
    [[ "$(reason review-not-ready 50)" == *"(action: replan)"* ]]
    [[ "$(reason review-not-ready 52)" == *"(action: correct)"* ]]
}

# findings <action> <why> <findings text> — a not-ready report body in the shape reviews write
findings() {
    jq -nc --arg a "$1" --arg w "$2" --arg f "$3" \
      '{user: {login: "alexsiri7", type: "User"}, updated_at: "2026-10-26T00:00:00Z", html_url: "u",
        body: ("<!-- archon-review-report -->\nReviewed commit: `x`\nVerdict: not ready\n\n## 1. Verdict\n\n**Not ready. Action: `" + $a + "`.** " + $w + "\n\n## 5. Findings\n\n" + $f + "\n\n## 6. Disposition\n\nNone.\n")}'
}

@test "a draft with only the browser check open is marked so; one with anything else open is not" {
    local none=$'### Blocking\n\nNone.\n\n### Notes\n\n- **R1** a note' tool="The ux lens had no browser tool on this host."
    local either="The selected ux lens could not exercise the app (no playwright-cli or agent-browser on this host)."
    export GH_PR_LIST="[$(for n in 51 52 53 54 55 56 57; do draft $n archon/task-$n; [ $n = 57 ] || printf ,; done)]"
    comments 51 "$(findings ask "$tool" "$none")"
    comments 52 "$(findings ask "$tool" "No blocking findings.")"
    comments 53 "$(findings ask "$tool" $'### Blocking\n\n- **R1** it drops the row\n\n### Notes\n\nNone.')"
    comments 54 "$(findings ask "Someone must choose the price." "$none")"
    comments 55 "$(findings correct "$tool" "$none")"
    comments 56 "$(findings ask "$either" "$none")"
    comments 57 "$(findings ask "$either" $'### Blocking\n\n- **R1** it drops the row')"
    tick 0
    [ "$(reason review-not-ready 51)" = "draft left not ready by its review (action: ask), only the browser check is open" ]
    [ "$(reason review-not-ready 52)" = "$(reason review-not-ready 51)" ]
    [ "$(reason review-not-ready 53)" = "draft left not ready by its review (action: ask)" ]
    [ "$(reason review-not-ready 56)" = "$(reason review-not-ready 51)" ]
    [ "$(reason review-not-ready 57)" = "$(reason review-not-ready 53)" ]
    [ "$(reason review-not-ready 54)" = "draft left not ready by its review (action: ask)" ]
    [ "$(reason review-not-ready 55)" = "draft left not ready by its review (action: correct)" ]
}

@test "a second open point in the verdict or an unfinished lens is not browser-only" {
    local none="None, blocking or note." tool="The ux lens had no browser tool on this host."
    local table=$'\n\n## 8. Review coverage\n\n| Lens | Selected | State | Result |\n| --- | --- | --- | --- |\n| code | yes | completed | no findings |\n| ux | yes | completed, app not exercised | no browser tool |\n| docs | no | skipped | not selected |'
    export GH_PR_LIST="[$(for n in 51 52 53 54 55; do draft $n archon/task-$n; [ $n = 55 ] || printf ,; done)]"
    comments 51 "$(findings ask "$tool" "$none$table")"
    comments 52 "$(findings ask "$tool" "$none$table"$'\n| errors | yes | failed, no report | none |')"
    comments 53 "$(findings ask "$tool The dev-site report the PR names could not be read." "$none$table")"
    comments 54 "$(findings ask "$tool"$'\n\nA person has to do two things:' "$none$table")"
    comments 55 "$(findings ask "$tool"$'\n\nAlso needed before merge: the owner\'s approval of the wording.' "$none$table")"
    tick 0
    [ "$(reason review-not-ready 51)" = "draft left not ready by its review (action: ask), only the browser check is open" ]
    local n
    for n in 52 53 54 55; do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask)" ]
    done
}

# coverage <table or text> — a Review coverage section to end a findings text with
coverage() { printf '\n\n## 8. Review coverage\n\n%s' "$1"; }

# browser_only_drafts <findings text>... — one browser-only candidate draft per
# argument, numbered from 51, then one tick
browser_only_drafts() {
    local n=51 drafts="" text
    for text in "$@"; do
        drafts+="${drafts:+,}$(draft $n archon/task-$n)"
        comments $n "$(findings ask "The ux lens had no browser tool on this host." "$text")"
        n=$((n + 1))
    done
    export GH_PR_LIST="[$drafts]"
    tick 0
}

@test "a decision or approval as the only second open point is not browser-only" {
    local point
    local -a texts=()
    for point in "The wording waits for approval of the owner." "It needs the owner's approval." \
        "It needs sign-off." "The owner has to decide the price." "A decision on the price is open." \
        "Someone must choose the price." "Someone must approve the wording."; do
        texts+=("None."$'\n\n## 1. Verdict\n\n'"$point")
    done
    browser_only_drafts "${texts[@]}"
    local n
    for n in 51 52 53 54 55 56 57; do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask)" ]
    done
}

@test "coverage columns are found by name in each layout reviews write" {
    local ux="completed, app not exercised (no browser tool)"
    browser_only_drafts \
        "None.$(coverage "| Lens | State | Result |
|---|---|---|
| code | completed | ok |
| tests | skipped (not selected) | - |
| docs | not selected | - |
| errors | skipped | - |
| ux | $ux | - |")" \
        "None.$(coverage "| Lens | Selected | Engine state | Result |
| --- | --- | --- | --- |
| code | yes (prior blocker) | completed | ok |
| docs | no (route) | skipped by route | - |
| ux | yes | $ux | - |")" \
        "None.$(coverage "Continuation review.

| Lens | Why it ran | State | Result |
| --- | --- | --- | --- |
| code | always | completed | ok |
| ux | screen change | $ux | - |

Not run: the full suite.

| Lens | State | Result |
| --- | --- | --- |
| docs | completed | ok |")"
    local n
    for n in 51 52 53; do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask), only the browser check is open" ]
    done
}

@test "an unfinished lens in any coverage layout, or coverage that cannot be read, is not browser-only" {
    browser_only_drafts \
        "None.$(coverage "| Lens | State | Result |
|---|---|---|
| errors | failed | none |")" \
        "None.$(coverage "| Lens | Why it ran | State | Result |
|---|---|---|---|
| errors | completed | failed | none |")" \
        "None.$(coverage "| Lens | Selected | State | Result |
|---|---|---|---|
| errors | yes (reran for R1) | failed | none |")" \
        "None.$(coverage "| Lens | Selected | State | Result |
|---|---|---|---|
| errors | yes | completed, but incomplete | none |")" \
        "None.$(coverage "| Lens | Selected | State | Result |
|---|---|---|---|
| errors | prior blocker | completed | none |")" \
        "None.$(coverage "- errors: failed, no report")" \
        "None.$(coverage "The errors lens failed.")" \
        "None.$(coverage "| Lens | Result |
|---|---|
| errors | failed |")" \
        "None.$(coverage "| Lens | State |
|---|---|
| code | completed |

| Lens | Result |
|---|---|
| errors | failed |")" \
        "None.$(coverage "- errors: failed")"
    local n
    for n in 51 52 53 54 55 56 57 58 59 60; do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask)" ]
    done
}

@test "unreadable coverage that ends the report is not browser-only" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" \
        $'Action: ask. The ux lens had no browser tool.\n\n## Findings\n\nNone.\n\n## Review coverage\n\n- errors: failed')"
    tick 0
    [ "$(reason review-not-ready 51)" = "draft left not ready by its review (action: ask)" ]
}

# Each case below is rejected by one condition of report_browser_only alone, so
# loosening that condition fails here (PR #621 review, R9).

# browser_only <count> — drafts 51 onwards, <count> of them, are marked browser-only
browser_only() {
    local n
    for ((n = 51; n < 51 + $1; n++)); do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask), only the browser check is open" ]
    done
}

# not_browser_only <count> — drafts 51 onwards, <count> of them, are plain asks
not_browser_only() {
    local n
    for ((n = 51; n < 51 + $1; n++)); do
        [ "$(reason review-not-ready $n)" = "draft left not ready by its review (action: ask)" ]
    done
}

@test "without a Selected column only a whole accepted state passes for a lens" {
    local state
    local -a texts=()
    for state in "failed" "not completed" "completed, but incomplete" "not selected, then failed" \
        "skipped" "skipped (budget)" "skipped by timeout" "running" ""; do
        # a bare "skipped" is accepted; with anything before or after it, not
        [ "$state" != skipped ] || state="run skipped"
        texts+=("None.$(coverage "| Lens | State |
|---|---|
| errors | $state |")")
    done
    browser_only_drafts "${texts[@]}"
    not_browser_only "${#texts[@]}"
}

@test "without a Selected column each skipped-by-choice wording passes" {
    local state
    local -a texts=()
    for state in "completed" "not selected" "skipped" "skipped (not selected)" "skipped, not selected" \
        "skipped by route" "skipped by selection"; do
        texts+=("None.$(coverage "| Lens | State |
|---|---|
| errors | $state |")")
    done
    browser_only_drafts "${texts[@]}"
    browser_only "${#texts[@]}"
}

@test "a coverage table whose first column is not Lens is not browser-only, even all completed" {
    browser_only_drafts \
        "None.$(coverage "| Check | State |
|---|---|
| errors | completed |")" \
        "None.$(coverage "| Check | Lens | State |
|---|---|---|
| 1 | errors | completed |")"
    not_browser_only 2
}

@test "each also wording in the verdict is a second open point on its own" {
    local point
    local -a texts=()
    # the first two open a line or a sentence and name no need; the rest do neither
    for point in "Also the price is missing." "The page loads. Also the price is missing." \
        "The price is also needed." "A price is also required." "A price is also owed."; do
        texts+=("None."$'\n\n## 1. Verdict\n\n'"$point")
    done
    browser_only_drafts "${texts[@]}"
    not_browser_only "${#texts[@]}"
}

@test "each verdict wording is a second open point in every form it names" {
    local point
    local -a texts=()
    for point in "There are three things to do." "There are four things to do." "The report could not read." \
        "The report could not be fetched." "The report could not be obtained." \
        "The claim could not be verified." "It needs signoff."; do
        texts+=("None."$'\n\n## 1. Verdict\n\n'"$point")
    done
    browser_only_drafts "${texts[@]}"
    not_browser_only "${#texts[@]}"
}

@test "only a section whose heading ends in Verdict is read for a second open point" {
    browser_only_drafts "None."$'\n\n## Verdict history\n\nAn earlier round needed a decision.'
    browser_only 1
}

@test "only a State column and a whole yes or no in Selected are read as such" {
    local selected
    local -a texts=("None.$(coverage "| Lens | Required state | Result |
|---|---|---|
| errors | completed | none |")")
    for selected in "not yet" "none" "yes (no change since)" "yesterday" "unsure, yes"; do
        # the first three must not pass as "no", nor the last two as "yes"
        local state=failed
        case "$selected" in yesterday | "unsure, yes") state=completed ;; esac
        texts+=("None.$(coverage "| Lens | Selected | State |
|---|---|---|
| errors | $selected | $state |")")
    done
    browser_only_drafts "${texts[@]}"
    not_browser_only "${#texts[@]}"
}

@test "the report has to say the host has no browser tool, in a known wording" {
    local none=$'## Findings\n\nNone.' tool n=51
    local -a tools=("There is no headless browser tool here." "There is neither playwright-cli nor agent-browser here." \
        "Nobody has looked at the screen.")
    export GH_PR_LIST="[$(draft 51 archon/task-51), $(draft 52 archon/task-52), $(draft 53 archon/task-53)]"
    for tool in "${tools[@]}"; do
        comments $n "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "Action: ask. $tool"$'\n\n'"$none")"
        n=$((n + 1))
    done
    tick 0
    browser_only 2
    [ "$(reason review-not-ready 53)" = "draft left not ready by its review (action: ask)" ]
}

@test "each opening that says there are no findings passes" {
    browser_only_drafts "Blocking: none." "No open findings." "No finding." "No open blocking findings." \
        "Two lenses ran."$'\n\n### Blocking\n\nNone.'
    browser_only 5
}

@test "findings that do not open by saying there are none are not browser-only" {
    browser_only_drafts \
        "- **R1** the retry returns none." \
        "Nonetheless, R1 stays open." \
        "R1 is open; the other lenses had no findings." \
        "No findingsfile was written." \
        "### Notes"$'\n\nNone.' \
        "No findings from the code lens."$'\n\n### Blocking\n\n- **R1** open' \
        "### Blocking"$'\n\n- **R1** open\n\n## 6. Prior findings\n\n### Blocking\n\nNone.' \
        $'\n## Findings resolved earlier\n\nNone.'
    not_browser_only 8
}

# ── negatives ────────────────────────────────────────────────────────────────

@test "a running run on the branch: not marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)"
    ARCHON_LIVE_RUNS=$(live_run running archon/task-a)
    tick 0; tick $((7 * H))
    ! marked review-not-ready 51
}

@test "a paused run on the branch: not marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)"
    ARCHON_PAUSED_RUNS=$(live_run paused archon/task-a)
    tick 0; tick $((7 * H))
    ! marked review-not-ready 51
}

@test "a failed run's PR is the failed-run kind's, not this one" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)"
    mkdir -p "$T/wt/archon/task-a"
    ARCHON_OPEN_RUNS=$(jq -nc --arg wp "$T/wt/archon/task-a" '{runs: [{id: "run-f", workflow_name: "archon-ship-block", status: "failed", user_message: "fix #30", working_path: $wp, metadata: {error: "Process terminated (SIGTERM)"}}], total: 1}')
    tick 0; tick $((7 * H))
    ! marked review-not-ready 51
}

@test "a ready verdict: not marked; the newest report by updated_at decides" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(report alexsiri7 2026-10-26T20:00:00Z "Verdict: not ready" "ready: false, action: correct")" \
                "$(report alexsiri7 2026-10-26T22:00:00Z "Verdict: ready" "ready: true, the earlier round was ready: false")"
    tick 0; tick $((7 * H))
    ! marked review-not-ready 51
    # The same two, the not-ready one rewritten last.
    comments 51 "$(report alexsiri7 2026-10-26T23:00:00Z "Verdict: not ready" "ready: false, action: correct")" \
                "$(report alexsiri7 2026-10-26T22:00:00Z "Verdict: ready" "ready: true")"
    tick $((8 * H))
    marked review-not-ready 51
}

@test "no review report: not marked; ask, an unknown action or none: marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a), $(draft 52 archon/task-b), $(draft 53 archon/task-c), $(draft 54 archon/task-d)]"
    comments 51 '{"user": {"login": "alexsiri7", "type": "User"}, "updated_at": "2026-10-26T00:00:00Z", "body": "Verdict: not ready"}'
    comments 52 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "action: shrug")"
    comments 53 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" '**Not ready. Action: `ask`.**')"
    comments 54 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "no next step named")"
    tick 0; tick $((7 * H))
    run ! marked review-not-ready 51
    [[ "$(reason review-not-ready 52)" == *"(action: shrug)"* ]]
    [[ "$(reason review-not-ready 53)" == *"(action: ask)"* ]]
    [[ "$(reason review-not-ready 54)" == *"(action: unknown)"* ]]
}

@test "a not-ready review, then a rebase: notice at 12h and salvage at 24h after the review" {
    export GH_PR_LIST="[$(draft 51 archon/task-a sha-reviewed)]"
    comments 51 "$(report alexsiri7 "$(iso 0)" "Verdict: not ready" '**Not ready. Action: `ask`.**')"
    tick 0
    marked review-not-ready 51
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]

    # Maintenance rebases onto main: new head SHA does not reset the clock.
    export GH_PR_LIST="[$(draft 51 archon/task-a sha-rebased-1)]"
    tick $((10 * H))
    marked review-not-ready 51
    [ "$(field review-not-ready 51 sha)" = sha-rebased-1 ]
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]

    tick $((11 * H)); escalate $((11 * H))
    [ ! -s "$T/notified" ]
    run ! grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"

    tick $((12 * H)); escalate $((12 * H))
    grep -q 'proj review-not-ready #51, 12h: .*(action: ask)' "$T/notified"
    run ! grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"

    # Another rebase an hour before the 24h deadline still does not delay salvage.
    export GH_PR_LIST="[$(draft 51 archon/task-a sha-rebased-2)]"
    tick $((23 * H)); escalate $((23 * H))
    run ! grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"

    tick $((24 * H)); escalate $((24 * H))
    for _ in 1 2 3 4 5; do grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV" && break; sleep 0.2; done
    grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"
    [ "$(field review-not-ready 51 salvaged)" = sha-rebased-2 ]
}

@test "a skip while a run holds the branch past 6h still counts from the review" {
    export GH_PR_LIST="[$(draft 51 archon/task-a sha-old)]"
    comments 51 "$(NEEDS_HUMAN "$(iso 0)")"
    tick 0
    marked review-not-ready 51

    # An active run holds the branch past the 6h window and past 12h: stale, so
    # nothing is sent or launched while held.
    ARCHON_LIVE_RUNS=$(live_run running archon/task-a) tick $((1 * H))
    escalate $((13 * H))
    [ ! -s "$T/notified" ]
    run ! grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"

    # Run finishes with a rebased head; the age still counts from the review.
    export GH_PR_LIST="[$(draft 51 archon/task-a sha-after-run)]"
    tick $((14 * H))
    marked review-not-ready 51
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]
    escalate $((14 * H))
    grep -q 'proj review-not-ready #51, 14h:' "$T/notified"

    tick $((24 * H)); escalate $((24 * H))
    for _ in 1 2 3 4 5; do grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV" && break; sleep 0.2; done
    grep -q 'workflow run archon-assist' "$STUB_ARCHON_ARGV"
    [ "$(field review-not-ready 51 salvaged)" = sha-after-run ]
}

@test "a newer not-ready review moves first_seen to the newer review" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN "$(iso 0)")"
    tick 0
    [ "$(field review-not-ready 51 first_seen)" = "$T0" ]

    comments 51 "$(NEEDS_HUMAN "$(iso $((10 * H)))")"
    tick $((11 * H))
    [ "$(field review-not-ready 51 first_seen)" = $((T0 + 10 * H)) ]
}

@test "untrusted comments: marked untrusted, never review-not-ready; a stranger's report is not read" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)" '{"user": {"login": "stranger", "type": "User"}, "updated_at": "2026-10-26T20:00:00Z", "body": "hi"}'
    tick 0; tick $((7 * H))
    ! marked review-not-ready 51
    marked untrusted 51
    # A stranger's newer "report" saying not ready does not count; the trusted
    # one under it says ready.
    rm -rf "$D"
    export GH_PR_LIST="[$(draft 52 archon/task-b)]"
    comments 52 "$(report stranger 2026-10-27T00:00:00Z "Verdict: not ready" "action: correct")" \
                "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: ready" "ready: true")"
    tick $((8 * H)); tick $((15 * H))
    ! marked review-not-ready 52
}

@test "unreadable comments: nothing marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)"
    GH_COMMENTS_FAIL=1 tick 0
    [ -z "$(ls -A "$D" 2>/dev/null)" ]
}

@test "hold, a non-archon branch or a non-draft: not marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a sha51 '[{"name": "hold"}]'), $(draft 52 feat/x), $(draft 53 archon/task-c | sed 's/"isDraft": true/"isDraft": false/')]"
    comments 51 "$(NEEDS_HUMAN)"; comments 52 "$(NEEDS_HUMAN)"; comments 53 "$(NEEDS_HUMAN)"
    tick 0; tick $((7 * H))
    [ -z "$(ls -A "$D" 2>/dev/null)" ]
}

@test "no run snapshot this tick: nothing marked" {
    export GH_PR_LIST="[$(draft 51 archon/task-a)]"
    comments 51 "$(NEEDS_HUMAN)"
    ARCHON_PAUSED_RUNS='{"ok": false, "error": "db locked"}' tick 0
    ! marked review-not-ready 51
}

# ── Phase 0: promotion ───────────────────────────────────────────────────────

green() { draft "$@" | sed 's/"BLOCKED"/"CLEAN"/'; } # green <draft args> — a CLEAN draft
readied() { grep -qx "pr ready $1" "$STUB_GH_ARGV"; }
at_head() { jq -c --arg s "$1" '.body |= sub("`x`"; "`" + $s + "`")'; } # a report's reviewed commit

@test "green draft: not ready with any action is marked, not promoted; ready or unreviewed is promoted" {
    export GH_PR_LIST="[$(green 61 archon/task-a), $(green 62 archon/task-b), $(green 63 archon/task-c), $(green 64 archon/task-d)]"
    comments 61 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" 'Action: `ask`' | at_head sha61)"
    comments 62 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "action: shrug" | at_head sha62)"
    comments 63 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: ready" "action: none" | at_head sha63)"
    tick 0; tick $((6 * H))
    run ! readied 61
    run ! readied 62
    readied 63
    readied 64
    [[ "$(reason review-not-ready 61)" == *"(action: ask)"* ]]
    [[ "$(reason review-not-ready 62)" == *"(action: shrug)"* ]]
}

@test "green draft: not ready on an earlier head still holds it; a newer ready report releases it" {
    export GH_PR_LIST="[$(green 61 archon/task-a sha-new)]"
    comments 61 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "action: correct" | at_head sha-old)"
    tick 0
    run ! readied 61
    comments 61 "$(report alexsiri7 2026-10-26T01:00:00Z "Verdict: ready" "action: none" | at_head sha-new)"
    tick $H
    readied 61
}

@test "green draft: a later comment that only mentions the report marker neither releases nor unmarks it" {
    export GH_PR_LIST="[$(green 61 archon/task-a)]"
    comments 61 "$(report alexsiri7 2026-10-26T00:00:00Z "Verdict: not ready" "action: replan" | at_head sha61)" \
      "$(jq -nc '{user: {login: "alexsiri7", type: "User"}, updated_at: "2026-10-27T00:00:00Z", html_url: "https://github.com/alexsiri7/proj/pull/61#issuecomment-2",
          body: "Pushed a fix for the latest review report (`<!-- archon-review-report -->`, round 2, verdict: not ready / replan):\n\n- **R1**: fixed."}')"
    tick 0; tick $((6 * H))
    run ! readied 61
    [[ "$(reason review-not-ready 61)" == *"(action: replan)"* ]]
}

@test "green draft: a stated merge precondition gets hold even when its review is not ready" {
    export GH_PR_LIST="[$(green 61 archon/task-a)]"
    comments 61 "$(NEEDS_HUMAN)"
    GH_PR_BODY="Do not merge until the secret exists." tick 0
    grep -qx "pr edit 61 --add-label hold" "$STUB_GH_ARGV"
    run ! readied 61
}

@test "green draft: unreadable comments hold it for that tick only" {
    export GH_PR_LIST="[$(green 61 archon/task-a)]"
    GH_COMMENTS_FAIL=1 tick 0
    run ! readied 61
    tick $H
    readied 61
}

# ── archon_branch_active_run (lib/archon-active-runs.sh) ─────────────────────

@test "archon_branch_active_run matches running and paused runs by worktree tail" {
    printf 'archon-ship-block\trunning\t/o\tm\trun-1\t\t0\t0\t/w/proj/archon/task-a\t\t\n' > "$ARCHON_RUNS_SNAPSHOT"
    printf 'archon-ship-block\tpaused\t/o\tm\trun-2\twait\t0\t0\t/w/proj/archon/task-b\t\t\n' >> "$ARCHON_RUNS_SNAPSHOT"
    run bash -c 'source "$0"; archon_branch_active_run archon/task-a; archon_branch_active_run archon/task-b; archon_branch_active_run archon/task-c || echo none' "$CRON_DIR/lib/archon-active-runs.sh"
    [ "$output" = $'run-1\nrun-2\nnone' ]
}
