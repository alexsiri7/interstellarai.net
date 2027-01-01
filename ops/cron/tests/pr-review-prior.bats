#!/usr/bin/env bats
# pr-review-cron.sh with a PR that already has a review report
# (lib/prior-review.sh): skipped when the report covers the head, continued from
# when the head builds on it, reviewed in full otherwise.
#
# Runs the real script against a temp HOME and project tree with `gh` and
# `archon` stubbed (see pr-hold-label.bats for why the stubs live in
# $HOME/.local/bin). The gh stub answers a compare by its last commit:
# $T/diff-<sha> for a diff, $COMPARE_STATUS for its status.
#
# Run: npx bats@1.13.0 ops/cron/tests/pr-review-prior.bats

bats_require_minimum_version 1.5.0

OLD=1111111111111111111111111111111111111111
NEW=2222222222222222222222222222222222222222

setup() {
    export T="$BATS_TMPDIR/prior-review-$$-$BATS_TEST_NUMBER"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$T/home"
    mkdir -p "$HOME/.local/bin" "$T/base/proj/.git" "$T/base/other/.git"
    export BASE_DIR="$T/base" ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo proj > "$ARCHON_PROJECTS_FILE"
    export PRIOR_REVIEW_ARCHON_DIR="$T/archon"
    export ARCHON_ARGV="$T/argv"; : > "$ARCHON_ARGV"
    export COMMENTS='[]' COMPARE_STATUS=ahead FAILED_RUNS='[]'
    GH_PR_LIST="[$(pr 300)]"; export GH_PR_LIST
    diff_at "$OLD" 'return 1'; diff_at "$NEW" 'return 2'

    cat > "$HOME/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
jqf="" prev="" url=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && jqf="$a"
  case "$a" in repos/*) url="$a" ;; esac
  prev="$a"
done
case "$1 $2 $url" in
  "pr list "*) printf '%s' "$GH_PR_LIST" ;;
  "pr view "*) printf '{"state":"OPEN"}' | jq -r "${jqf:-.}" ;;
  *"/issues/300/comments") [ "$COMMENTS" = fail ] && exit 1; printf '%s' "$COMMENTS" | jq -r "$jqf" ;;
  *"/compare/"*) if [ -n "$jqf" ]; then printf '{"status":"%s"}' "$COMPARE_STATUS" | jq -r "$jqf"
                 else cat "$T/diff-${url##*...}"; fi ;;
esac
STUB
    cat > "$HOME/.local/bin/archon" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
case "$*" in
  "workflow runs"*--open*) [ "$FAILED_RUNS" = fail ] && exit 1; printf '{"runs": %s}' "$FAILED_RUNS" ;;
  "workflow runs"*) printf '{"runs": []}' ;;
  *) printf '%s\n' "$*" >> "$ARCHON_ARGV" ;;
esac
STUB
    chmod +x "$HOME/.local/bin/"*
}

teardown() { rm -rf "$T"; }

pr() { # pr <number> — an owner PR at $NEW
    printf '{"number":%s,"isDraft":false,"mergeStateStatus":"BLOCKED","headRefName":"archon/task-archon-ship-%s","baseRefName":"main","headRefOid":"%s","labels":[],"author":{"login":"alexsiri7"},"isCrossRepository":false}' "$1" "$1" "$NEW"
}

diff_at() { # diff_at <sha> <added line> [<blob>] [<hunk start>]
    printf 'diff --git a/x.py b/x.py\nindex %s..bbb 100644\n--- a/x.py\n+++ b/x.py\n@@ -%s,1 +%s,2 @@ def f():\n def f():\n+    %s\n' \
        "${3:-aaa}" "${4:-1}" "${4:-1}" "$2" > "$T/diff-$1"
}

report() { # report <sha> <ready|not ready> [<line 4>] [<login>] — the PR's review comment
    COMMENTS=$(jq -nc --arg l "${4:-alex-siri-ltd-factory[bot]}" --arg b "<!-- archon-review-report -->
Reviewed commit: \`$1\`
Verdict: $2
${3-Contract: open}

# Report" '[{updated_at:"2026-12-01T00:00:00Z",user:{login:$l,type:(if ($l|endswith("[bot]")) then "Bot" else "User" end)},body:$b}]')
}

publish() { # publish <run> <sha> — a report in that run's artifacts
    local d="$T/archon/workspaces/alexsiri7/proj/artifacts/runs/$1/review/published"
    mkdir -p "$d"; echo "$2" > "$d/reviewed-head"; echo r > "$d/report.md"; echo '[]' > "$d/findings.json"
    echo "$d/report.md"
}

# The archon stub drains its stdin, as a real CLI may: the PR rows must survive.
tick() {
    rm -rf "$HOME/.config/archon-cron/state" # throttle.sh: every call is a due tick
    run "$CRON_DIR/pr-review-cron.sh" </dev/null; [ "$status" -eq 0 ]
}

fired() { # the argv of the review fired; the script does not wait for it
    for _ in $(seq 1 100); do grep 'run archon-review' "$ARCHON_ARGV" && return 0; sleep 0.05; done
    return 1
}

fired_full() { local argv; argv=$(fired) && [[ "$argv" == *"scope=300"* && "$argv" != *prior_report* ]]; }

skipped() {
    [[ "$output" == *"0 fired, 1 already-covered"* ]] &&
        [ "$(cat "$HOME/.archon/state/pr-review/proj-300-reviewed.sha")" = "$NEW" ]
}

@test "no report yet: a full review" {
    tick; fired_full
}

@test "a head that builds on the reviewed commit continues from its published report" {
    report "$OLD" "not ready"
    publish run-other 3333333333333333333333333333333333333333
    path=$(publish run-1 "$OLD")
    tick
    argv=$(fired)
    [[ "$argv" == *"--input scope=300 --input prior_report=$path review PR #300" ]]
}

@test "a moved project's report is found under the owner archon recorded it with" {
    echo Alex-Siri-ltd/proj > "$ARCHON_PROJECTS_FILE"
    report "$OLD" "not ready"
    path=$(publish run-1 "$OLD")
    tick
    [[ "$(fired)" == *"--input prior_report=$path "* ]]
}

@test "the report is already on this head: skipped, whatever its verdict" {
    report "$NEW" "ready"; tick; skipped
    rm -rf "$HOME/.archon/state"
    report "$NEW" "not ready"; tick; skipped
}

@test "a skipped head is not looked at again, and a later push is" {
    report "$NEW" "ready"; tick; skipped
    tick; [[ "$output" == *"1 reviewed-at-this-SHA"*"0 fired, 0 already-covered"* ]]
    GH_PR_LIST="${GH_PR_LIST//$NEW/4444444444444444444444444444444444444444}"
    tick; fired_full
}

@test "ready, and only the base moved: skipped" {
    report "$OLD" "ready"
    diff_at "$NEW" 'return 1' ccc 40
    COMPARE_STATUS=diverged
    tick; skipped
}

@test "a change of whitespace alone is a change" {
    report "$OLD" "ready"
    diff_at "$NEW" '    return 1'
    tick; fired_full
}

@test "a binary file in the diff is never judged unchanged" {
    report "$OLD" "ready"
    for s in "$OLD" "$NEW"; do echo 'Binary files a/x and b/x differ' > "$T/diff-$s"; done
    tick; fired_full
}

@test "an unreadable diff is never judged unchanged" {
    report "$OLD" "ready"; rm "$T"/diff-*
    tick; fired_full
}

@test "not ready, and only the base moved: reviewed, or no correction would ever run" {
    report "$OLD" "not ready"; diff_at "$NEW" 'return 1'
    path=$(publish run-1 "$OLD")
    tick; [[ "$(fired)" == *"prior_report=$path"* ]]
}

@test "a PR a failed run left needs a report at its own head: not skipped for an unchanged diff" {
    report "$OLD" "ready"; diff_at "$NEW" 'return 1'
    FAILED_RUNS='[{"id":"r1","working_path":"/w/worktrees/archon/task-archon-ship-300"}]'
    tick; fired_full
}

@test "failed runs that cannot be listed: not skipped for an unchanged diff" {
    report "$OLD" "ready"; diff_at "$NEW" 'return 1'; FAILED_RUNS=fail
    tick; fired_full
}

@test "a rebased head is reviewed in full" {
    report "$OLD" "not ready"; publish run-1 "$OLD"; COMPARE_STATUS=diverged
    tick; fired_full
}

@test "a report archon no longer holds, or without its findings: a full review" {
    report "$OLD" "not ready"
    path=$(publish run-1 "$OLD"); rm "$(dirname "$path")/findings.json"
    tick; fired_full
}

@test "a block report by ops-pr-review or held-pr-review is not continued from" {
    report "$OLD" "not ready" ""; publish run-1 "$OLD"
    tick; fired_full
}

@test "a newer block report, whose marker sits under its heading, beats an older ready report (#471)" {
    source "$CRON_DIR/lib/run-as.sh"; source "$CRON_DIR/lib/trust.sh"
    source "$CRON_DIR/lib/prior-review.sh"
    PATH="$HOME/.local/bin:$PATH"
    for s in ops-pr-review held-pr-review; do
        eval "$(sed -n '/^block_report() {/,/^}/p' "$CRON_DIR/$s.sh")"
        report "$NEW" "ready"
        COMMENTS=$(jq -c --arg b "$(block_report "$NEW" '{"summary":"x","findings":[]}')" \
            '. + [{updated_at:"2026-12-02T00:00:00Z",user:{login:"alexsiri7",type:"User"},body:$b}]' <<<"$COMMENTS")
        run prior_review_stamp proj 300
        [ "$output" = "$NEW not-ready owner" ] || { echo "$s: $output"; return 1; }
    done
}

@test "prose that quotes a stamp is not a report" {
    COMMENTS=$(jq -nc --arg b "Fixed. <!-- archon-review-report -->
Reviewed commit: \`$NEW\`
Verdict: ready" '[{updated_at:"2026-12-01T00:00:00Z",user:{login:"alexsiri7",type:"User"},body:$b}]')
    tick; fired_full
}

@test "every PR of the tick is planned" {
    report "$NEW" "ready"
    GH_PR_LIST="[$(pr 300), $(pr 301)]"
    tick
    [[ "$output" == *"1 fired, 1 already-covered"* ]]
    [[ "$(fired)" == *"scope=301"* ]]
}

@test "a stranger's report counts for nothing" {
    source "$CRON_DIR/lib/run-as.sh"; source "$CRON_DIR/lib/trust.sh"
    source "$CRON_DIR/lib/prior-review.sh"
    PATH="$HOME/.local/bin:$PATH"
    report "$NEW" "ready" "Contract: open" stranger
    run prior_review_stamp proj 300
    [ "$status" -eq 1 ]
    report "$NEW" "ready"
    run prior_review_stamp proj 300
    [ "$output" = "$NEW ready archon" ]
}

@test "prior_review_ready_covers matches exact head or unchanged diff without a failed run (#624)" {
    source "$CRON_DIR/lib/run-as.sh"; source "$CRON_DIR/lib/trust.sh"
    source "$CRON_DIR/lib/archon-active-runs.sh"
    source "$CRON_DIR/lib/prior-review.sh"
    PATH="$HOME/.local/bin:$PATH"

    # Exact head ready report (needs no failed-run snapshot).
    report "$NEW" "ready"
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 0 ]

    # Rebased with unchanged diff fails closed until the caller snapshots failed runs.
    report "$OLD" "ready"
    diff_at "$NEW" 'return 1' ccc 40
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 1 ]

    # With a known empty failed-run snapshot, unchanged diff is covered.
    archon_failed_runs_snapshot </dev/null
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 0 ]

    # Changed diff is not covered.
    diff_at "$NEW" 'return 2'
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 1 ]

    # Unchanged diff with a failed run on the branch is not covered.
    diff_at "$NEW" 'return 1' ccc 40
    FAILED_RUNS='[{"id":"r1","working_path":"/w/worktrees/archon/task-archon-ship-300"}]' \
        archon_failed_runs_snapshot </dev/null
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 1 ]

    # Not-ready report at exact head is not covered.
    report "$NEW" "not ready"
    run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 1 ]

    # Unreadable comments return 2.
    COMMENTS=fail run prior_review_ready_covers proj 300 "$NEW" main archon/task-archon-ship-300
    [ "$status" -eq 2 ]
}
