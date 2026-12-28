#!/usr/bin/env bats
# Tests for pr-maintenance-cron.sh closing a factory PR whose review found that
# main already carries its fix (#575), with lib/superseded.sh and
# lib/check-runs.sh's main_checks_green. The fixture is PR #539: DIRTY, action
# ask, issue #538 done by #540 (1289e24).
#
# Same harness as pr-maintenance-review-not-ready.bats: the real script end to
# end, with `gh`, `archon` and `claude` stubbed in $HOME/.local/bin under a temp
# HOME. The gh stub answers from JSON files under $G, one per object, and
# applies the caller's --jq; a missing file fails the read.
#
# Run: npx bats@1.13.0 ops/cron/tests/pr-maintenance-superseded.bats

bats_require_minimum_version 1.5.0

BRANCH=archon/task-archon-ship-69620620
HEAD_SHA=d08e9bf0614a9fc8f6fd95519019c03d4982de07
FIX_SHA=1289e243839dd244fb48ac8ca95c0256d431406a

setup() {
    export T="$BATS_TMPDIR/superseded-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

    export HOME="$T/home" G="$T/gh"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$G" "$T/base/proj/.git"
    export BASE_DIR="$T/base" ARCHON_CRON_FORCE_TICK=1
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot" ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo "proj" > "$ARCHON_PROJECTS_FILE"
    unset NTFY_TOPIC TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS TRUST_STATE_DIR TRUST_LAUNCH_DIR ARCHON_CRON_TRUST_FILE ARCHON_CRON_SECRETS DEADLINE_STATE_DIR
    export ARCHON_LIVE_RUNS='{"runs": [], "total": 0}'
    : > "$T/gh-argv"; : > "$T/archon-argv"; : > "$T/claude-argv"

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/gh-argv"
case "$1 $2" in
  "pr list") jq -s 'map(select(.state == "OPEN"))' "$G/pr-539.json"; exit ;;
  "pr view") file="pr-$3" ;;
  "pr close")
    [ -z "${GH_CLOSE_FAIL:-}" ] || exit 1
    jq '.state = "CLOSED"' "$G/pr-$3.json" > "$G/new" && mv "$G/new" "$G/pr-$3.json"; exit ;;
  "issue view") file="issue-${3//\//_}" ;;
  "api graphql") file=main-checks ;;
  "api --paginate")
    case "$3" in */issues/539/comments) file=comments ;; *) file=empty ;; esac ;;
  "api repos/"*) file=$(sed -E 's#^repos/alexsiri7/proj/##; s#/#_#g' <<<"$2") ;;
  *) exit 0 ;;
esac
[ -f "$G/$file.json" ] || exit 1
filter=.
while [ $# -gt 0 ]; do [ "$1" != --jq ] || filter="$2"; shift; done
jq -r "$filter" "$G/$file.json"
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/archon-argv"
case " $* " in
  *" --status running "*) printf '%s' "$ARCHON_LIVE_RUNS" ;;
  *" runs "*) printf '{"runs": [], "total": 0}' ;;
esac
STUB
    # Answers $T/claude-answer; $T/during-read, if any, runs meanwhile.
    cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/claude-argv"
cat > "$T/claude-prompt"
[ ! -f "$T/during-read" ] || . "$T/during-read"
[ -f "$T/claude-answer" ] || exit 1
jq -c '{is_error: false, structured_output: .}' "$T/claude-answer"
STUB
    chmod +x "$STUB_BIN"/*
    export PATH="$STUB_BIN:$PATH"

    jq -n --arg h "$HEAD_SHA" --arg b "$BRANCH" '{number: 539, state: "OPEN", isDraft: false, mergeStateStatus: "DIRTY",
      headRefName: $b, headRefOid: $h, baseRefName: "main", isCrossRepository: false, labels: [], title: "t",
      body: "Closes #538", author: {login: "app/alex-siri-ltd-factory"}, createdAt: "2026-12-22T05:33:54Z", statusCheckRollup: [],
      closingIssuesReferences: [{number: 538, url: "https://github.com/alexsiri7/proj/issues/538"}]}' > "$G/pr-539.json"
    jq -n --arg o "$FIX_SHA" '{state: "MERGED", baseRefName: "main", mergeCommit: {oid: $o}}' > "$G/pr-540.json"
    echo '{"state": "CLOSED", "stateReason": "COMPLETED"}' > "$G/issue-538.json"
    jq -n --arg o "$FIX_SHA" '{sha: $o}' > "$G/commits_1289e24.json"
    echo '{"status": "behind"}' > "$G/compare_main...$FIX_SHA.json"
    echo '[]' > "$G/empty.json"
    required ci
    main_checks ci:SUCCESS deploy:FAILURE
    report 2026-12-22T06:00:00Z "$HEAD_SHA"
    answer superseded "#540"
}

teardown() {
    rm -rf "$T"
}

edit() { jq "$2" "$G/$1.json" > "$G/new" && mv "$G/new" "$G/$1.json"; } # edit <object> <jq>
required() { # required <check>... — what main's branch protection requires
    jq -n '{protection: {required_status_checks: {contexts: $ARGS.positional}}}' --args "$@" > "$G/branches_main.json"
}
main_checks() { # main_checks <name>:<conclusion>... — the checks at main's head
    jq -n '{data: {repository: {ref: {target: {oid: "aaaaaaabbbbbbb", statusCheckRollup: {contexts: {pageInfo: {hasNextPage: false},
      nodes: [$ARGS.positional[] | split(":") | {name: .[0], conclusion: .[1], startedAt: "2026-12-22T00:00:00Z", checkSuite: {workflowRun: {workflow: {name: "w"}}}}]}}}}}}}' \
      --args "$@" > "$G/main-checks.json"
}
report() { # report <updated_at> <reviewed sha>
    jq -n --arg at "$1" --arg sha "$2" '[{user: {login: "alexsiri7", type: "User"}, updated_at: $at, html_url: "https://github.com/alexsiri7/proj/pull/539#issuecomment-1",
      body: "<!-- archon-review-report -->\nReviewed commit: `\($sha)`\nVerdict: not ready\n\n**Not ready. Action: `ask`.** main already carries the same fix (#540, `1289e24`)."}]' > "$G/comments.json"
}
answer() { jq -n --arg o "$1" --arg c "$2" '{outcome: $o, carried_by: $c, reason: "r"}' > "$T/claude-answer"; }

tick() { run "$CRON_DIR/pr-maintenance-cron.sh"; [ "$status" -eq 0 ]; }
closes() { grep -c '^pr close' "$T/gh-argv" || true; }
reads() { grep -c '^-p ' "$T/claude-argv" || true; }
maintained() { grep -q '^workflow run archon-pr-maintenance' "$T/archon-argv"; }

@test "a PR whose review found its fix on main is closed, its branch kept, before maintenance is launched" {
    tick
    [ "$(closes)" = 1 ]
    grep -A9 '^pr close 539 ' "$T/gh-argv" > "$T/close"
    grep -q '#540 (1289e24' "$T/close"
    grep -q 'pull/539#issuecomment-1' "$T/close"
    grep -q '#538' "$T/close"
    run ! grep -q -- --delete-branch "$T/gh-argv"
    run ! maintained
    # The read has no tools and sees the report.
    grep -q -- '--tools  --strict-mcp-config' "$T/claude-argv"
    grep -q 'main already carries the same fix' "$T/claude-prompt"
}

@test "the fix named by its commit closes the PR too" {
    answer superseded 1289e24
    tick
    [ "$(closes)" = 1 ]
}

@test "each condition alone keeps the PR open and unread" {
    cp -r "$G" "$T/good"
    n=0
    while IFS= read -r breakage; do
        rm -rf "$G"; cp -r "$T/good" "$G"
        eval "$breakage"
        tick
        [ "$(closes)" = 0 ] || { echo "closed despite: $breakage"; false; }
        [ "$(reads)" = 0 ] || { echo "read despite: $breakage"; false; }
        n=$((n + 1))
    done <<'CASES'
edit pr-539 '.author.login = "alexsiri7" | .headRefName = "fix/x"'
edit pr-539 '.isCrossRepository = true'
edit pr-539 '.labels = [{name: "hold"}]'
edit pr-539 '.labels = [{name: "needs-owner-review"}]'
edit pr-539 '.baseRefName = "release"'
edit pr-539 '.body = "" | .closingIssuesReferences = []'
edit issue-538 '.state = "OPEN" | .stateReason = ""'
edit issue-538 '.stateReason = "NOT_PLANNED"'
rm "$G/issue-538.json"
edit pr-539 '.closingIssuesReferences += [{number: 538, url: "https://github.com/alexsiri7/other/issues/538"}]'
edit pr-539 '.body = "Closes #538, fixes #541"'
main_checks ci:FAILURE
main_checks ci:
main_checks deploy:SUCCESS
required; main_checks ci:SUCCESS deploy:FAILURE
required; main_checks
edit main-checks '.data.repository.ref.target.statusCheckRollup.contexts.pageInfo.hasNextPage = true'
rm "$G/main-checks.json"
rm "$G/branches_main.json"
report 2026-12-22T06:00:00Z 0000000000000000000000000000000000000000
CASES
    [ "$n" = 20 ]
}

@test "the issue the run was launched for must be done too, though the PR does not link it" {
    mkdir -p "$HOME/.archon/state/trust"
    source "$CRON_DIR/lib/trust.sh"
    mkdir -p "$TRUST_LAUNCH_DIR"
    printf '1766300000\t530\t%s\n' "$BRANCH" > "$TRUST_LAUNCH_DIR/proj"
    echo '{"state": "OPEN", "stateReason": ""}' > "$G/issue-530.json"
    tick
    [ "$(closes)" = 0 ]
    echo '{"state": "CLOSED", "stateReason": "COMPLETED"}' > "$G/issue-530.json"
    tick
    [ "$(closes)" = 1 ]
}

@test "the issue of a launch that came between the run and its PR must be done too, or it keeps the PR open and unread" {
    source "$CRON_DIR/lib/trust.sh"
    mkdir -p "$TRUST_LAUNCH_DIR"
    printf '1766300000\t530\t%s\n1766300060\t531\tarchon/task-archon-ship-other\n' "$BRANCH" > "$TRUST_LAUNCH_DIR/proj"
    echo '{"state": "CLOSED", "stateReason": "COMPLETED"}' > "$G/issue-530.json"
    echo '{"state": "OPEN", "stateReason": ""}' > "$G/issue-531.json"
    tick
    [ "$(closes)" = 0 ]
    [ "$(reads)" = 0 ]
    # Launches of other branches only: the PR is judged by what it closes.
    sed -i 1d "$TRUST_LAUNCH_DIR/proj"
    tick
    [ "$(closes)" = 1 ]
}

@test "a launch record that names the branch but no readable issue keeps the PR open and unread" {
    source "$CRON_DIR/lib/trust.sh"
    mkdir -p "$TRUST_LAUNCH_DIR"
    printf '1766300000\tx\t%s\n' "$BRANCH" > "$TRUST_LAUNCH_DIR/proj"
    tick
    [ "$(closes)" = 0 ]
    [ "$(reads)" = 0 ]
}

@test "a repo that requires no checks: closed when all of main's are green" {
    required
    main_checks ci:SUCCESS deploy:SKIPPED
    tick
    [ "$(closes)" = 1 ]
}

@test "a live run on the branch keeps the PR open and unread" {
    ARCHON_LIVE_RUNS=$(jq -nc --arg b "$BRANCH" '{runs: [{id: "r", workflow_name: "archon-assist", status: "running", user_message: "x", working_path: "/w/proj/\($b)", metadata: {}}], total: 1}')
    tick
    [ "$(closes)" = 0 ]
    [ "$(reads)" = 0 ]
}

@test "a head that moves, or a hold put on, during the read keeps the PR open" {
    cp "$G/pr-539.json" "$T/pr"
    for change in '.headRefOid = "new"' '.labels = [{name: "hold"}]'; do
        cp "$T/pr" "$G/pr-539.json"; rm -rf "$HOME/.archon/state/pr-maintenance"; : > "$T/claude-argv"
        printf "jq '%s' \"\$G/pr-539.json\" > \"\$G/new\" && mv \"\$G/new\" \"\$G/pr-539.json\"\n" "$change" > "$T/during-read"
        tick
        [ "$(reads)" = 1 ]
        [ "$(closes)" = 0 ]
    done
}

@test "a report that does not say so: maintained as before, and read again only when rewritten" {
    answer other ""
    tick
    [ "$(closes)" = 0 ]
    maintained
    tick
    [ "$(reads)" = 1 ]
    report 2026-12-22T09:00:00Z "$HEAD_SHA"
    answer superseded "#540"
    tick
    [ "$(reads)" = 2 ]
    [ "$(closes)" = 1 ]
}

@test "a superseded that names neither a PR nor a SHA closes nothing, though main contains it" {
    cp "$G/commits_1289e24.json" "$G/commits_main.json"
    answer superseded main
    tick
    [ "$(reads)" = 1 ]
    [ "$(closes)" = 0 ]
}

@test "a failed read closes nothing and is tried again" {
    rm "$T/claude-answer"
    tick
    [ "$(closes)" = 0 ]
    maintained
    answer superseded "#540"
    tick
    [ "$(closes)" = 1 ]
}

@test "a named PR that is not merged, or a commit main does not contain, closes nothing" {
    edit pr-540 '.state = "OPEN"'
    tick
    [ "$(closes)" = 0 ]
    edit pr-540 '.state = "MERGED"'
    echo '{"status": "diverged"}' > "$G/compare_main...$FIX_SHA.json"
    tick
    [ "$(closes)" = 0 ]
}

@test "a PR reopened at the same head stays open" {
    tick
    [ "$(closes)" = 1 ]
    edit pr-539 '.state = "OPEN"'
    report 2026-12-22T09:00:00Z "$HEAD_SHA"
    tick
    [ "$(closes)" = 1 ]
}

@test "a close that failed is retried next tick without reading the report again" {
    GH_CLOSE_FAIL=1 tick
    [ "$(jq -r .state "$G/pr-539.json")" = OPEN ]
    tick
    [ "$(jq -r .state "$G/pr-539.json")" = CLOSED ]
    [ "$(reads)" = 1 ]
}

@test "shellcheck is clean" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    cd "$CRON_DIR"
    run shellcheck -x lib/superseded.sh lib/check-runs.sh
    [ "$status" -eq 0 ]
}
