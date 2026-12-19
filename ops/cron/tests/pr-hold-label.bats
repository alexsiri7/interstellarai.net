#!/usr/bin/env bats
# End-to-end tests for pr-maintenance-cron.sh and pr-review-cron.sh: the
# `hold` label convention (a PR labeled `hold` is never flipped to ready,
# merged, handed to archon-pr-maintenance, or reviewed), the squash merge
# message, and the review/merge race.
#
# Runs the real scripts end to end against a temp project tree with `gh` and
# `archon` stubbed. The stubs live in $HOME/.local/bin under a temp HOME: the
# scripts prepend $HOME/.local/bin ahead of /usr/local/bin, where a real
# archon may be installed, so this is the one place a stub reliably wins. The
# gh stub answers `pr list` with $GH_PR_LIST (applying the script's own --jq
# filter), `pr view --json state` with MERGED for the numbers in
# $GH_MERGED_PRS and OPEN otherwise, any other `pr view` with $GH_PR_VIEW,
# `pr diff` with the file list $GH_PR_DIFF, `api .../issues/<n>/comments` with
# $GH_COMMENTS_<n> (default none), failing the --name-only listing when
# $GH_PR_DIFF_FAILS is set, failing the comments read when $GH_COMMENTS_FAIL
# is set,
# fails `pr merge --auto` when
# $GH_MERGE_AUTO_FAILS is set, and records every invocation. The archon stub
# lists $ARCHON_RUNNING_RUNS as the running runs, fails the paused listing when
# $ARCHON_PAUSED_FAILS is set, and records every invocation.
#
# Run: npx bats@1.11.0 ops/cron/tests/pr-hold-label.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TMPDIR/hold-label-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"

    # Fresh HOME: throttle state and pr-review state start empty.
    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/base/proj/.git"
    export BASE_DIR="$T/base"
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo "proj" > "$ARCHON_PROJECTS_FILE"

    export STUB_GH_ARGV="$T/gh-argv"
    export STUB_ARCHON_ARGV="$T/archon-argv"
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"

    # What `gh pr view --json title,body` answers with. Phase 1 refuses to
    # merge when this comes back empty, so every merge test needs it set.
    export GH_PR_VIEW='{"title":"stub title","body":"stub body","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'

    # Set to make `gh pr merge --auto` fail, so the non---auto fallback runs.
    export GH_MERGE_AUTO_FAILS=""

    # Set to make `gh pr diff --name-only` fail (runas_merge_blocked's read).
    export GH_PR_DIFF_FAILS=""

    # Set to make `gh api .../issues/<n>/comments` fail (a review-report read).
    export GH_COMMENTS_FAIL=""

    # Space-separated PR numbers `gh pr view <n> --json state` reads as MERGED.
    export GH_MERGED_PRS=""

    # The `runs` array `archon workflow runs --status running` answers with.
    export ARCHON_RUNNING_RUNS="[]"

    # Set to make `archon workflow runs --status paused` fail, leaving the
    # tick's run snapshot incomplete.
    export ARCHON_PAUSED_FAILS=""

    # The real token predicate, so no test re-declares what lib/ci-skip.sh owns.
    unset _ARCHON_CI_SKIP_SH
    source "$CRON_DIR/lib/ci-skip.sh"

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GH_ARGV"
if [ -n "$GH_MERGE_AUTO_FAILS" ] && [ "$1 $2" = "pr merge" ]; then
  case "$*" in *--auto*) exit 1 ;; esac
fi
if [ "$1 $2" = "pr list" ]; then
  jqf="" prev=""
  for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
  if [ -n "$jqf" ]; then printf '%s' "$GH_PR_LIST" | jq -r "$jqf"; else printf '%s' "$GH_PR_LIST"; fi
fi
if [ "$1 $2" = "pr view" ]; then
  case "$*" in
    *"--json state"*)
      state=OPEN
      case " $GH_MERGED_PRS " in *" $3 "*) state=MERGED ;; esac
      case " $GH_CLOSED_PRS " in *" $3 "*) state=CLOSED ;; esac
      jqf="" prev=""
      for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
      printf '{"state":"%s"}' "$state" | jq -r "${jqf:-.}" ;;
    *) printf '%s' "$GH_PR_VIEW" ;;
  esac
fi
if [ "$1 $2" = "pr diff" ]; then
  if [ -n "$GH_PR_DIFF_FAILS" ] && [[ " $* " == *" --name-only "* ]]; then
    exit 1
  fi
  printf '%s\n' "${GH_PR_DIFF:-}"
fi
if [ "$1" = api ]; then
  case "$*" in
    *"/issues/"*"/comments"*)
      [ -n "$GH_COMMENTS_FAIL" ] && exit 1
      n="$*"; n="${n#*/issues/}"; n="${n%%/*}"; comments="GH_COMMENTS_$n"
      jqf="" prev=""
      for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
      printf '%s' "${!comments:-[]}" | jq -r "${jqf:-.}" ;;
  esac
fi
# Linked issues (pr-maintenance's scope gate): owner issues, no labels.
[ "$1 $2" = "issue view" ] && printf '{"labels":[]}'
exit 0
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
[ -n "$ARCHON_ABANDON_FAILS" ] && [ "$1 $2" = "workflow abandon" ] && exit 1
if [ "$1 $2" = "workflow runs" ]; then
  case "$*" in
    *"--status paused"*) [ -n "$ARCHON_PAUSED_FAILS" ] && { printf '{"ok": false, "error": "db locked"}'; exit 1; }
                         printf '{"runs": []}' ;;
    *"--status running"*) printf '{"runs": %s}' "$ARCHON_RUNNING_RUNS" ;;
    *) printf '{"runs": []}' ;;
  esac
fi
exit 0
STUB
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/archon"
    export PATH="$STUB_BIN:$PATH"
}

teardown() {
    rm -rf "$T"
}

pr() { # pr <number> <draft> <mergeState> <labels-json> [head] — an owner, same-repo PR
    printf '{"number": %s, "isDraft": %s, "mergeStateStatus": "%s", "headRefName": "%s", "headRefOid": "abc%s", "updatedAt": "2026-09-10T00:00:00Z", "body": "asset upload", "labels": %s, "author": {"login": "alexsiri7"}, "isCrossRepository": false}' \
        "$1" "$2" "$3" "${5:-feat/x-$1}" "$1" "$4"
}

run_json() { # run_json <id> <workflow> <user_message> — a running run on proj
    printf '{"id": "%s", "workflow_name": "%s", "status": "running", "user_message": "%s", "metadata": {"workflow_source": {"origin": "%s"}}}' \
        "$1" "$2" "$3" "$BASE_DIR/proj"
}

gh_called() { grep -qE "$1" "$STUB_GH_ARGV"; }

merge_argv() { grep -E "^pr merge $1 " "$STUB_GH_ARGV"; }

# pr-review-cron.sh fires archon-review with `nohup ... & disown` and exits
# without waiting, so the stub may not have recorded its argv yet.
review_fired() { # review_fired <pr-number>
    for _ in $(seq 1 100); do grep -q "review PR #$1\$" "$STUB_ARCHON_ARGV" && return 0; sleep 0.05; done
    return 1
}

# ── pr-maintenance-cron.sh ───────────────────────────────────────────────────

@test "maintenance: CLEAN non-draft PR with hold label is not merged" {
    export GH_PR_LIST="[$(pr 299 false CLEAN '[{"name":"hold"}]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #299 is on hold — skipping"* ]]
    ! gh_called '^pr merge'
    ! gh_called '^pr ready'
}

@test "maintenance: CLEAN draft PR with hold label is not flipped to ready" {
    export GH_PR_LIST="[$(pr 299 true CLEAN '[{"name":"hold"}]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #299 is on hold — skipping"* ]]
    ! gh_called '^pr ready'
    ! gh_called '^pr merge'
}

@test "maintenance: CLEAN PRs without hold are still merged (harness control)" {
    export GH_PR_LIST="[$(pr 299 false CLEAN '[{"name":"hold"}]'), $(pr 300 false CLEAN '[{"name":"enhancement"}]'), $(pr 301 true CLEAN '[]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr ready 301'
    gh_called '^pr merge 300 '
    ! gh_called '^pr merge 299'
    [[ "$output" == *"PR #300 is CLEAN — merging directly"* ]]
}

@test "maintenance: DIRTY PR with hold label is not handed to archon-pr-maintenance" {
    export GH_PR_LIST="[$(pr 299 false DIRTY '[{"name":"hold"}]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #299 is on hold — skipping"* ]]
    [[ "$output" == *"proj: no PRs need AI maintenance"* ]]
    # The stub was reached (snapshot listings) but never asked to maintain.
    grep -q '^workflow runs' "$STUB_ARCHON_ARGV"
    ! grep -q 'workflow run archon-pr-maintenance' "$STUB_ARCHON_ARGV"
}

@test "maintenance: held DIRTY PR is passed over in favour of the next candidate" {
    export GH_PR_LIST="[$(pr 299 false DIRTY '[{"name":"hold"}]'), $(pr 300 false BEHIND '[]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #299 is on hold — skipping"* ]]
    [[ "$output" == *"proj: PR #300 needs maintenance — launching archon"* ]]
    grep -q 'workflow run archon-pr-maintenance .*PR #300$' "$STUB_ARCHON_ARGV"
    ! grep -q 'PR #299' "$STUB_ARCHON_ARGV"
}

@test "maintenance: creates the hold label on each project every tick" {
    export GH_PR_LIST="[]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^label create hold --repo alexsiri7/proj --color 5319E7 --description Do not auto-merge, auto-review or auto-maintain$'
}

# ── squash merge message sanitising (interstellarai.net#76) ──────────────────

@test "maintenance: every merge carries an explicit subject and body, token or not" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW='{"title":"feat: normal change","body":"nothing special","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    # The poisoned token lives in an intermediate commit subject, which neither
    # the title nor the body shows — so the override can never be conditional.
    merge_argv 300 | grep -qF -e '--subject feat: normal change (#300)'
    merge_argv 300 | grep -qF -e '--body nothing special'
}

@test "maintenance: a skip-ci token in the PR title is stripped from the merge subject" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW='{"title":"chore: bump deps [skip ci]","body":"routine","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    merge_argv 300 | grep -qF -- '--subject chore: bump deps (#300)'
    ! merge_argv 300 | grep -qiF -- 'skip ci'
}

@test "maintenance: a skip-ci token in the PR body is stripped from the merge body" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW='{"title":"feat: thing","body":"closes #12 [ci skip]","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    merge_argv 300 | grep -qF -- '--body closes #12'
    ! merge_argv 300 | grep -qiF -- 'ci skip'
}

@test "maintenance: a title that is only a skip-ci token falls back to a generic subject" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW='{"title":"[skip ci]","body":"nothing to see","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    merge_argv 300 | grep -qF -- '--subject Merge pull request #300'
}

@test "maintenance: the fallback merge carries the same sanitized subject and body" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW='{"title":"chore: bump deps [skip ci]","body":"routine [ci skip]","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    export GH_MERGE_AUTO_FAILS=1
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    # --auto is what GitHub honours when checks are still pending; when it is
    # refused the immediate merge is what lands on main, so it needs the same
    # message. Nothing else distinguishes the two lines in the argv log.
    fallback="$(merge_argv 300 | grep -v -- '--auto')"
    [ -n "$fallback" ]
    grep -qF -- '--subject chore: bump deps (#300)' <<<"$fallback"
    grep -qF -- '--body routine' <<<"$fallback"
    ! has_ci_skip_token "$fallback"
}

@test "maintenance: an unreadable title/body defers the merge to the next tick" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_PR_VIEW=""
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #300 — could not read title/body for the merge message, retrying next tick"* ]]
    ! gh_called '^pr merge 300'
}

# ── pr-review-cron.sh ────────────────────────────────────────────────────────

@test "review: non-draft PR with hold label is not reviewed" {
    export GH_PR_LIST="[$(pr 299 false CLEAN '[{"name":"hold"}]'), $(pr 300 false CLEAN '[]')]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #299 is on hold — skipping"* ]]
    [[ "$output" == *"fired archon-review"* ]]
    [[ "$output" == *"1 on-hold, 0 ship-merging, 1 fired"* ]]
    review_fired 300
    run ! grep -q 'review PR #299' "$STUB_ARCHON_ARGV"
    [ ! -f "$HOME/.archon/state/pr-review/proj-299.pid" ]
}

# held-pr-review.sh's record (lib/held-review.sh): "<sha> <verdict> <label>".
held_record() { # held_record <pr> <sha> <verdict> <label>
    mkdir -p "$HOME/.archon/state/held-review"
    echo "$2 $3 $4" > "$HOME/.archon/state/held-review/proj-$1"
}

@test "review: a PR held-pr-review handed back at this head gets no review; at another head it does" {
    local sha300 sha301
    sha300=$(printf '3%.0s' {1..40}); sha301=$(printf '4%.0s' {1..40})
    held_record 300 "$sha300" block hold
    held_record 301 "$(printf '5%.0s' {1..40})" approve hold
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' | jq -c --arg s "$sha300" '.headRefOid = $s'), $(pr 301 false CLEAN '[]' | jq -c --arg s "$sha301" '.headRefOid = $s')]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #300 — reviewed by held-pr-review at this head, skipping"* ]]
    [[ "$output" == *"1 on-hold, 0 ship-merging, 1 fired"* ]]
    review_fired 301
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
}

@test "maintenance: a PR that moved since held-pr-review handed it back is held again, not merged" {
    held_record 300 "$(printf '3%.0s' {1..40})" block hold
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #300 moved since held-pr-review's block at 3333333 — holding it (hold) for another review"* ]]
    gh_called '^pr edit 300 --add-label hold$'
    ! gh_called '^pr merge'
}

# ── review/merge race (interstellarai.net#71) ────────────────────────────────

@test "review: a CLEAN non-draft archon-ship PR does not get a review fired" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1791575208056)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #300 is a CLEAN archon-ship PR, reviewed by its run and about to merge — skipping"* ]]
    [[ "$output" == *"1 ship-merging, 0 fired"* ]]
    run ! grep -q 'workflow run archon-review' "$STUB_ARCHON_ARGV"
    [ ! -f "$HOME/.archon/state/pr-review/proj-300.pid" ]
}

@test "review: a CLEAN archon-ship PR pushed after a review correction is reviewed (#173)" {
    mkdir -p "$HOME/.archon/state/pr-maintenance"
    # 300 was corrected at an earlier head; 301's correction is still on its head.
    echo "abcold" > "$HOME/.archon/state/pr-maintenance/proj-300.corrected"
    echo "abc301" > "$HOME/.archon/state/pr-maintenance/proj-301.corrected"
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-block-1), $(pr 301 false CLEAN '[]' archon/task-archon-ship-2)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #301 is a CLEAN archon-ship PR"* ]]
    [[ "$output" == *"1 ship-merging, 1 fired"* ]]
    review_fired 300
}

# Under ARCHON_RUN_AS=archon the cron's `archon` is lib/archon-shim/archon,
# which execs `sudo -n -u archon <wrapper> <argv>`; this sudo hands that argv
# to the archon stub. ARCHON_QUOTA_OVERRIDE keeps the shim's quota routing out.
archon_mode() {
    printf '#!/usr/bin/env bash\nshift 4\nexec "%s/archon" "$@"\n' "$STUB_BIN" > "$STUB_BIN/sudo"
    chmod +x "$STUB_BIN/sudo"
    export ARCHON_RUN_AS=archon ARCHON_QUOTA_OVERRIDE=1 ARCHON_RUNAS_PROTECTED_REPOS=proj
}

@test "review: a CLEAN archon-ship PR pr-maintenance will not merge is reviewed once at each head (#464)" {
    archon_mode
    export GH_PR_DIFF="ops/cron/pr-review-cron.sh"
    # 301 was already reviewed at its current head; 300's head (a rebase) was not.
    mkdir -p "$HOME/.archon/state/pr-review"
    echo abc301 > "$HOME/.archon/state/pr-review/proj-301-reviewed.sha"
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1), $(pr 301 false CLEAN '[]' archon/task-archon-ship-2)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 ship-merging, 1 fired"* ]]
    review_fired 300
    run ! grep -q 'review PR #301' "$STUB_ARCHON_ARGV"
    gh_called '^pr diff 300 --repo alexsiri7/proj --name-only$'
}

@test "review: a CLEAN archon-ship PR whose file list cannot be read is not reviewed blind, so as not to race a merge pr-maintenance will do on its own next, successful read (#464 R2)" {
    archon_mode
    export GH_PR_DIFF_FAILS=1
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #300 is a CLEAN archon-ship PR — could not tell whether pr-maintenance will merge it (cannot list the files"*"); not reviewing it blind this tick"* ]]
    [[ "$output" == *"0 ship-merging, 0 fired, 1 merge-status-unknown"* ]]
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
}

@test "review: a CLEAN archon-ship PR pr-maintenance will not merge is not reviewed blind when its review reports cannot be read, so as not to fire a redundant review over one already there (#464 R2)" {
    archon_mode
    export GH_PR_DIFF="ops/cron/pr-review-cron.sh"
    export GH_COMMENTS_FAIL=1
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #300 is a CLEAN archon-ship PR pr-maintenance will not merge (touches"*") — could not read its review reports; not reviewing it blind this tick"* ]]
    [[ "$output" == *"0 ship-merging, 0 fired, 1 merge-status-unknown"* ]]
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
}

@test "review: a CLEAN archon-ship PR pr-maintenance will not merge is not re-reviewed at a head its report names (#464)" {
    archon_mode
    export GH_PR_DIFF="ops/cron/pr-review-cron.sh"
    # The ship run reported on 300's head; 301's report is on an earlier head.
    report() { # report <reviewed commit>
        jq -nc --arg b "<!-- archon-review-report -->
Reviewed commit: $1
Verdict: ready" '[{"updated_at":"2026-09-10T00:00:00Z","user":{"login":"alex-siri-ltd-factory[bot]","type":"Bot"},"html_url":"u","body":$b}]'
    }
    export GH_COMMENTS_300="$(report abc300)" GH_COMMENTS_301="$(report abcold)"
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1), $(pr 301 false CLEAN '[]' archon/task-archon-ship-2)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 reviewed-at-this-SHA"*"0 ship-merging, 1 fired"* ]]
    review_fired 301
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
}

@test "review: a CLEAN archon-ship PR pr-maintenance will not merge is skipped at a head its report names, whatever its verdict (#464)" {
    archon_mode
    export GH_PR_DIFF="ops/cron/pr-review-cron.sh"
    # 300's report at its current head says not ready; 301's has no verdict
    # line at all. Neither is re-reviewed: the report already names the head.
    report() { # report <reviewed commit> <verdict line>
        jq -nc --arg b "<!-- archon-review-report -->
Reviewed commit: $1
$2" '[{"updated_at":"2026-09-10T00:00:00Z","user":{"login":"alex-siri-ltd-factory[bot]","type":"Bot"},"html_url":"u","body":$b}]'
    }
    export GH_COMMENTS_300="$(report abc300 "Verdict: not ready")" GH_COMMENTS_301="$(report abc301 "")"
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1), $(pr 301 false CLEAN '[]' archon/task-archon-ship-2)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 reviewed-at-this-SHA"*"0 ship-merging, 0 fired"* ]]
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
    run ! grep -q 'review PR #301' "$STUB_ARCHON_ARGV"
}

@test "review: under archon, a CLEAN archon-ship PR pr-maintenance will merge is still skipped (#71)" {
    archon_mode
    export GH_PR_DIFF="src/pages/index.astro"
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]' archon/task-archon-ship-1)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 ship-merging, 0 fired"* ]]
    run ! grep -q 'workflow run archon-review' "$STUB_ARCHON_ARGV"
}

@test "review: archon-ship PRs not yet CLEAN, and CLEAN PRs on other heads, are still reviewed" {
    export GH_PR_LIST="[$(pr 300 false BLOCKED '[]' archon/task-archon-ship-1), $(pr 301 false CLEAN '[]')]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 ship-merging, 2 fired"* ]]
    review_fired 300
    review_fired 301
}

@test "review: archon-review is cut from the PR's head branch" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]'), $(pr 301 false BLOCKED '[]' archon/task-archon-ship-1)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    review_fired 300
    review_fired 301
    grep -qE '^workflow run archon-review --base feat/x-300 .*review PR #300$' "$STUB_ARCHON_ARGV"
    grep -qE '^workflow run archon-review --base archon/task-archon-ship-1 .*review PR #301$' "$STUB_ARCHON_ARGV"
    ! grep -qE '^workflow run .*--(branch|from)( |=)' "$STUB_ARCHON_ARGV"
    [[ "$output" == *"PR #300 — fired archon-review at SHA abc300 from feat/x-300"* ]]
}

@test "review: a review already running as a process for the PR is not fired again" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]'), $(pr 301 false CLEAN '[]')]"
    # A review launched moments ago: a live process, not yet a DB row.
    bash -c 'exec -a "archon workflow run archon-review --base feat/x-300 --cwd $0 review PR #300" sleep 30' \
        "$BASE_DIR/proj" &
    local review_pid=$!
    for _ in $(seq 1 100); do pgrep -f 'review PR #300' >/dev/null && break; sleep 0.05; done
    run "$CRON_DIR/pr-review-cron.sh"
    kill "$review_pid"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 skipped-running, 0 on-hold, 0 ship-merging, 1 fired"* ]]
    review_fired 301
    run ! grep -q 'review PR #300' "$STUB_ARCHON_ARGV"
}

@test "review: a review whose PR has merged is abandoned, one on an open or unmerged closed PR is left" {
    export GH_PR_LIST="[]"
    export GH_MERGED_PRS="1756"
    export GH_CLOSED_PRS="400"
    export ARCHON_RUNNING_RUNS="[$(run_json rev-1756 archon-review 'review PR #1756'), $(run_json rev-300 archon-review 'review PR #300'), $(run_json rev-400 archon-review 'review PR #400'), $(run_json ship-1756 archon-ship 'fix #1756')]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #1756 has merged while a review of it is running or parked — closing the review"* ]]
    [[ "$output" == *"proj: PR #1756 — abandoned review run rev-1756 on the merged PR"* ]]
    grep -qE '^workflow abandon rev-1756 --cwd ' "$STUB_ARCHON_ARGV"
    ! grep -qE '^workflow abandon (rev-300|rev-400|ship-1756)( |$)' "$STUB_ARCHON_ARGV"
    [ "$(grep -c '^pr view 400 ' "$STUB_GH_ARGV")" -eq 1 ]
    # GitHub is asked about review runs only.
    [ "$(grep -c '^pr view 1756 ' "$STUB_GH_ARGV")" -eq 1 ]
}

@test "maintenance: merging a PR with an active review abandons the review" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export ARCHON_RUNNING_RUNS="[$(run_json rev-300 archon-review 'review PR #300'), $(run_json smart-300 archon-smart-pr-review 'PR #300'), $(run_json rev-3000 archon-review 'review PR #3000'), $(run_json ship-300 archon-ship 'fix #300')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr merge 300 '
    [[ "$output" == *"proj: PR #300 — abandoned review run rev-300 on the merged PR"* ]]
    grep -qE '^workflow abandon rev-300 --cwd ' "$STUB_ARCHON_ARGV"
    grep -qE '^workflow abandon smart-300 --cwd ' "$STUB_ARCHON_ARGV"
    ! grep -qE '^workflow abandon rev-3000( |$)' "$STUB_ARCHON_ARGV"
    ! grep -qE '^workflow abandon ship-300( |$)' "$STUB_ARCHON_ARGV"
}

@test "maintenance: merging via the non-auto fallback also abandons the review" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export GH_MERGE_AUTO_FAILS=1
    export ARCHON_RUNNING_RUNS="[$(run_json rev-300 archon-review 'review PR #300')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    merge_argv 300 | grep -v -- '--auto' | grep -q .
    [[ "$output" == *"proj: PR #300 — abandoned review run rev-300 on the merged PR"* ]]
    grep -qE '^workflow abandon rev-300 --cwd ' "$STUB_ARCHON_ARGV"
}

@test "maintenance: a review that cannot be abandoned is logged and the next PR still merges" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]'), $(pr 301 false CLEAN '[]')]"
    export ARCHON_ABANDON_FAILS=1
    export ARCHON_RUNNING_RUNS="[$(run_json rev-300 archon-review 'review PR #300')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: PR #300 — could not abandon review run rev-300 on the merged PR"* ]]
    gh_called '^pr merge 301 '
}

@test "maintenance: a merge on an incomplete run snapshot abandons what it sees and says so" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    export ARCHON_PAUSED_FAILS=1
    export ARCHON_RUNNING_RUNS="[$(run_json rev-300 archon-review 'review PR #300')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr merge 300 '
    [[ "$output" == *"proj: PR #300 — no complete archon run snapshot this tick, a review run on the merged PR may be left running"* ]]
    grep -qE '^workflow abandon rev-300 --cwd ' "$STUB_ARCHON_ARGV"
}

@test "maintenance: a PR that is not merged keeps its review" {
    export GH_PR_LIST="[$(pr 300 false CLEAN '[{"name":"hold"}]')]"
    export ARCHON_RUNNING_RUNS="[$(run_json rev-300 archon-review 'review PR #300')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    ! gh_called '^pr merge 300'
    ! grep -q 'workflow abandon' "$STUB_ARCHON_ARGV"
}

@test "maintenance: a CLEAN PR that reports no CI checks at all is never merged" {
    export GH_PR_VIEW='{"title":"feat: first commit","body":"no CI yet","statusCheckRollup":[]}'
    export GH_PR_LIST="[$(pr 300 false CLEAN '[]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #300 is CLEAN but reports no CI checks — not merging a PR nothing has tested"* ]]
    ! gh_called '^pr merge 300'
}
