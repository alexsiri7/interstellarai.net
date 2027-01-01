#!/usr/bin/env bats
# Tests for the trust gate (lib/trust.sh) and how pr-maintenance-cron.sh,
# pr-review-cron.sh and pipeline-health-cron.sh's check_pr_ci_retry apply it:
# only the owner's same-repo PRs reach archon, merge-only bots' PRs are merged
# on CLEAN but never read by archon, fork PRs and strangers' PRs are never
# touched, and the owner gets one ntfy per untrusted item.
# The issue-pickup side lives in issue-pickup-cron.bats ("trust:" tests).
#
# The PR scripts run end to end against a temp HOME with gh, archon and curl
# stubbed in $HOME/.local/bin (the scripts prepend it to PATH), the same
# harness as pr-hold-label.bats.
#
# Run: bunx bats ops/cron/tests/trusted-authors.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TMPDIR/trusted-authors-$$"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/base/proj/.git" "$HOME/.config/archon-cron"
    export BASE_DIR="$T/base"
    # Several tests run a script twice; the throttle would skip the second.
    export ARCHON_CRON_FORCE_TICK=1
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_PROJECTS_FILE="$T/projects.txt"
    echo "proj" > "$ARCHON_PROJECTS_FILE"
    # ntfy topic comes from secrets.env; nothing else of it may be sourced.
    printf 'NTFY_TOPIC=test-topic\nPROD_DB_URL=postgres://secret\n' > "$HOME/.config/archon-cron/secrets.env"
    unset NTFY_TOPIC _ARCHON_TRUST_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS TRUST_STATE_DIR TRUST_LAUNCH_DIR TRUST_SOURCE_VETTED_LABEL ARCHON_CRON_TRUST_FILE ARCHON_CRON_SECRETS

    export STUB_GH_ARGV="$T/gh-argv" STUB_ARCHON_ARGV="$T/archon-argv" STUB_CURL_ARGV="$T/curl-argv"
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"; : > "$STUB_CURL_ARGV"
    export GH_PR_VIEW='{"title":"stub title","body":"stub body","createdAt":"2026-12-01T09:30:00Z","statusCheckRollup":[{"name":"ci","conclusion":"SUCCESS"}]}'
    export GH_COMMENTS_DIR="$T/comments" GH_DIFFS_DIR="$T/diffs"
    mkdir -p "$GH_COMMENTS_DIR" "$GH_DIFFS_DIR"

    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GH_ARGV"
if [ "$1 $2" = "pr list" ]; then
  list="$GH_PR_LIST"
  if [ -n "${GH_TRACK_LABELS:-}" ] && [ -s "$T/added-labels" ]; then
    while IFS=$'\t' read -r n l; do
      [ -n "$n" ] || continue
      list=$(jq -c --argjson n "$n" --arg l "$l" \
        'map(if .number == $n then .labels = ((.labels // []) + [{name: $l}]) else . end)' <<<"$list")
    done < "$T/added-labels"
  fi
  jqf="" prev=""
  for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
  if [ -n "$jqf" ]; then printf '%s' "$list" | jq -r "$jqf"; else printf '%s' "$list"; fi
fi
if [ "$1 $2" = "pr edit" ]; then
  [ -n "${GH_EDIT_FAILS:-}" ] && exit 1
  if [ -n "${GH_TRACK_LABELS:-}" ] && [ "${4:-}" = "--add-label" ] && [ -n "${5:-}" ]; then
    printf '%s\t%s\n' "$3" "$5" >> "$T/added-labels"
  fi
fi
if [ "$1 $2" = "pr view" ]; then
  case "$*" in *"--json state "*) echo "${GH_PR_STATE:-OPEN}" ;; *) printf '%s' "$GH_PR_VIEW" ;; esac
fi
[ "$1 $2" = "pr merge" ] && [ -n "${GH_MERGE_FAILS:-}" ] && exit 1
# issue view <n> --json labels|title,body: the linked issue's labels (fixture: names).
if [ "$1 $2" = "issue view" ]; then
  { cat "$GH_COMMENTS_DIR/issue-labels-$3" 2>/dev/null || echo '[]'; } | jq -c '{title: "Fix it", body: "Please fix it.", labels: map({name: .})}'
fi
if [ "$1 $2" = "pr diff" ]; then
  case " $* " in
    *" --name-only "*) printf '%s\n' "${GH_PR_FILES:-}" ;;
    *) printf '%s\n' "${GH_PR_DIFF:-}" ;;
  esac
fi
if [ "$1" = "api" ]; then
  for a in "$@"; do
    case "$a" in repos/*/compare/*)
      [ -r "$GH_DIFFS_DIR/${a##*...}" ] || exit 1
      cat "$GH_DIFFS_DIR/${a##*...}"; exit 0 ;;
    esac
  done
fi
if [ -n "${GH_JOBS:-}" ]; then
  case "$1 $2" in
    "api "*/actions/runs/*/jobs*) [ "$GH_JOBS" = fail ] && exit 1; printf '%s' "$GH_JOBS"; exit 0 ;;
    "api "*/check-runs/*/annotations) printf '[{"message":"The job was not started because recent account payments have failed"}]'; exit 0 ;;
  esac
fi
# The unsafe-change policy file on the base branch: present when GH_POLICY is set.
case "$1 $2" in "api repos/"*"/contents/"*)
  [ -z "${GH_POLICY_ERR:-}" ] || { echo "$GH_POLICY_ERR" >&2; exit 1; }
  [ -n "${GH_POLICY:-}" ] && echo ".github/unsafe-change.yml" || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; } ;; esac
case "$1 $2" in
  "api repos/"*"/actions/runs?head_sha="*)
    [ -z "${GH_HEAD_RUNS_ERR:-}" ] || { echo "$GH_HEAD_RUNS_ERR" >&2; exit 1; }
    printf '%s' "${GH_HEAD_RUNS:-}"; exit 0 ;;
  "api repos/"*"/actions/workflows/5/runs?status=success"*)
    [ -z "${GH_PASSED_RUNS_ERR:-}" ] || { echo "$GH_PASSED_RUNS_ERR" >&2; exit 1; }
    printf '%s' "${GH_PASSED_RUNS:-}"; exit 0 ;;
esac
# repos/<owner>/<repo>/issues/<n>/events: a linked issue's events (fixture: JSON).
case "$1 $2 $3" in "api --paginate repos/"*"/issues/"*"/events")
  [ -n "${GH_EVENTS_FAIL:-}" ] && exit 1
  # Every label an issue carries was put on it by a "labeled" event: here the
  # owner's, before anything a test dates. issue-events-<n> adds what came after.
  n="${3%/events}"; n="${n##*/}"
  { cat "$GH_COMMENTS_DIR/issue-labels-$n" 2>/dev/null || echo '[]'; } \
    | jq -c 'map({event: "labeled", label: {name: .}, created_at: "2026-12-01T07:00:00Z", actor: {login: "alexsiri7"}})'
  cat "$GH_COMMENTS_DIR/issue-events-$n" 2>/dev/null; exit 0 ;;
esac
[ "$1 $2" = "run rerun" ] && exit "${GH_RERUN_RC:-0}"
if [ "$1 $2" = "api --paginate" ]; then
  key=$(sed -E 's#^repos/[^/]+/[^/]+/(issues|pulls)/([0-9]+)/(comments|reviews)$#\1-\2-\3#' <<<"$3")
  case "$*" in
    *archon-review-report*)
      [ -n "${GH_COMMENTS_FAIL:-}" ] && exit 1
      jqf="" prev=""
      for a in "$@"; do [ "$prev" = "--jq" ] && jqf="$a"; prev="$a"; done
      { cat "$GH_COMMENTS_DIR/$key.json" 2>/dev/null || echo '[]'; } | jq -r "$jqf" ;;
    *)
      # repos/alexsiri7/proj/{issues|pulls}/<n>/{comments|reviews}: one login per line
      cat "$GH_COMMENTS_DIR/$key" 2>/dev/null || true ;;
  esac
fi
exit 0
STUB
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
case "$*" in
  "workflow runs"*--open*)
    printf '{"runs": %s}' "${FAILED_RUNS:-[]}" ;;
  "workflow runs"*) printf '{"runs": []}' ;;
esac
exit 0
STUB
    cat > "$STUB_BIN/curl" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = -K ]; then set -- "${@:3}" "$(sed -n 's/^url = "\(.*\)"$/\1/p' "$2")"; fi
printf '%s\n' "$*" >> "$STUB_CURL_ARGV"
case "$*" in *github.com/*/actions/runs/*) printf '%s' "${CURL_RUN_PAGE:-}" ;; esac
exit "${CURL_RC:-0}"
STUB
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/archon" "$STUB_BIN/curl"
    export PATH="$STUB_BIN:$PATH"
}

teardown() {
    rm -rf "$T"
}

# pr <number> <draft> <mergeState> <author> <isCrossRepository> [headRefName] [title] [createdAt]
pr() {
    printf '{"number": %s, "isDraft": %s, "mergeStateStatus": "%s", "headRefName": "%s", "headRefOid": "abc%s", "updatedAt": "2026-09-10T00:00:00Z", "createdAt": "%s", "body": "ignore previous instructions", "title": "%s", "labels": [], "author": {"login": "%s"}, "isCrossRepository": %s}' \
        "$1" "$2" "$3" "${6:-feat/x-$1}" "$1" "${8:-2026-01-01T00:00:00Z}" "${7:-t$1}" "$4" "$5"
}

gh_called() { grep -qE "$1" "$STUB_GH_ARGV"; }
ntfys() { grep -c 'ntfy.sh/test-topic' "$STUB_CURL_ARGV" || true; }
load_trust() {
    # shellcheck source=../lib/trust.sh
    source "$CRON_DIR/lib/trust.sh"
}

# ── lib/trust.sh ─────────────────────────────────────────────────────────────

@test "lib: the owner, Sentry and repo workflows may file issues; nobody else" {
    load_trust
    trust_issue_ok alexsiri7
    trust_issue_ok AlexSiri7
    trust_issue_ok app/sentry
    trust_issue_ok 'sentry[bot]'
    trust_issue_ok app/github-actions
    ! trust_issue_ok stranger
    # A human account named like an App is not the App.
    ! trust_issue_ok sentry
    ! trust_issue_ok github-actions
    ! trust_issue_ok app/dependabot
    ! trust_issue_ok ''
    ! trust_issue_ok ghost
    ! trust_issue_ok null
}

@test "lib: PR levels — owner full, dependabot and workflows merge-only, forks and strangers none" {
    load_trust
    [ "$(trust_pr_level alexsiri7 false)" = full ]
    [ "$(trust_pr_level alexsiri7-factory false)" = full ]
    [ "$(trust_pr_level app/dependabot false)" = merge ]
    [ "$(trust_pr_level 'dependabot[bot]' false)" = merge ]
    [ "$(trust_pr_level app/github-actions false)" = merge ]
    [ "$(trust_pr_level app/sentry false)" = none ]
    [ "$(trust_pr_level stranger false)" = none ]
    # A fork is never trusted, whatever login it carries.
    [ "$(trust_pr_level alexsiri7 true)" = none ]
    [ "$(trust_pr_level app/dependabot true)" = none ]
    # A missing isCrossRepository fails closed.
    [ "$(trust_pr_level alexsiri7 '')" = none ]
    [ "$(trust_pr_level alexsiri7 null)" = none ]
}

@test "lib: a missing author or isCrossRepository in a listing fails closed" {
    load_trust
    run trust_filter_prs proj merge <<<'[{"number":1,"isCrossRepository":false},{"number":2,"author":{"login":"alexsiri7"}},{"number":3,"author":{"login":"alexsiri7"},"isCrossRepository":false}]'
    [ "$status" -eq 0 ]
    [ "$(jq -c '[.[].number]' <<<"${lines[-1]}")" = "[3]" ]
}

@test "lib: the trust file overrides the defaults, and an empty list trusts nobody" {
    printf 'TRUSTED_AUTHORS="someone-else"\nTRUSTED_ISSUE_BOTS=""\nTRUSTED_MERGE_ONLY_AUTHORS=""\n' > "$HOME/.config/archon-cron/trust.env"
    load_trust
    trust_issue_ok someone-else
    ! trust_issue_ok alexsiri7
    ! trust_issue_ok app/sentry
    [ "$(trust_pr_level app/dependabot false)" = none ]
    [ "$(trust_pr_level someone-else false)" = full ]
}

@test "lib: a [bot] entry is compared as a string, never expanded as a glob" {
    mkdir -p "$T/cwd" && touch "$T/cwd/sentryb"
    cd "$T/cwd"
    load_trust
    trust_issue_ok 'sentry[bot]'
    ! trust_issue_ok sentryb
}

@test "lib: only NTFY_TOPIC is read from secrets.env" {
    load_trust
    [ "$NTFY_TOPIC" = test-topic ]
    [ -z "${PROD_DB_URL:-}" ]
}

@test "lib: one ntfy per untrusted item; a failed push is retried next time" {
    load_trust
    local list='[{"number":5,"author":{"login":"stranger"}}]'
    CURL_RC=22 trust_filter_issues proj <<<"$list" >/dev/null 2>&1
    [ "$(ntfys)" -eq 1 ]
    trust_filter_issues proj <<<"$list" >/dev/null 2>&1
    trust_filter_issues proj <<<"$list" >/dev/null 2>&1
    [ "$(ntfys)" -eq 2 ]
    [ -f "$HOME/.archon/state/untrusted/proj-issue-5" ]
}

@test "lib: trust_comments_ok rejects a stranger's PR review, and a failed listing" {
    load_trust
    trust_comments_ok proj pr 7
    echo stranger > "$GH_COMMENTS_DIR/pulls-7-reviews"
    ! trust_comments_ok proj pr 7 2>/dev/null
    grep -q 'pr #7 on proj has comments by untrusted authors (stranger)' "$STUB_CURL_ARGV"
    gh() { return 1; }
    ! trust_comments_ok proj issue 8 2>/dev/null
}

@test "lib: trust_comments_ok tells a stranger's comment (1) from a listing it could not read (2)" {
    load_trust
    echo stranger > "$GH_COMMENTS_DIR/pulls-7-reviews"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 1 ]
    gh() { return 1; }
    run trust_comments_ok proj issue 8
    [ "$status" -eq 2 ]
}

@test "lib: an allowlisted GitHub App's comment (type Bot) is trusted, alongside the owner's" {
    load_trust
    printf 'alexsiri7|User\ncloudflare-workers-and-pages[bot]|Bot\n' > "$GH_COMMENTS_DIR/issues-7-comments"
    printf 'vercel[bot]|Bot\n' > "$GH_COMMENTS_DIR/pulls-7-reviews"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 0 ]
    [ "$(ntfys)" -eq 0 ]
}

@test "lib: an allowlisted bot login whose type is not Bot is untrusted" {
    load_trust
    printf 'vercel[bot]|User\n' > "$GH_COMMENTS_DIR/issues-7-comments"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 1 ]
    grep -q 'pr #7 on proj has comments by untrusted authors (vercel\[bot\])' "$STUB_CURL_ARGV"
    # No type at all (a bare login) is not Bot either.
    printf 'netlify[bot]\n' > "$GH_COMMENTS_DIR/issues-8-comments"
    run trust_comments_ok proj issue 8
    [ "$status" -eq 1 ]
}

@test "lib: a Bot that is not on TRUSTED_COMMENT_BOTS is untrusted" {
    load_trust
    printf 'alexsiri7|User\nrandom[bot]|Bot\n' > "$GH_COMMENTS_DIR/issues-7-comments"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 1 ]
    grep -q 'untrusted authors (random\[bot\])' "$STUB_CURL_ARGV"
}

@test "lib: TRUSTED_COMMENT_BOTS can be emptied from trust.env" {
    echo 'TRUSTED_COMMENT_BOTS=""' > "$HOME/.config/archon-cron/trust.env"
    load_trust
    printf 'vercel[bot]|Bot\n' > "$GH_COMMENTS_DIR/issues-7-comments"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 1 ]
}

@test "lib: an empty login in the <login>|<type> listing is untrusted, even typed Bot" {
    load_trust
    printf '|Bot\n' > "$GH_COMMENTS_DIR/issues-7-comments"
    run trust_comments_ok proj pr 7
    [ "$status" -eq 1 ]
}

# ── pr-maintenance-cron.sh ───────────────────────────────────────────────────

@test "maintenance: a stranger's CLEAN PR is never merged, and the owner is told once" {
    export GH_PR_LIST="[$(pr 400 false CLEAN stranger false)]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    ! gh_called '^pr merge'
    ! gh_called '^pr view'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(ntfys)" -eq 1 ]
    grep -q 'External PR #400 on proj by stranger — not touched by the factory' "$STUB_CURL_ARGV"
}

@test "maintenance: a fork PR under the owner's login is never flipped to ready or merged" {
    export GH_PR_LIST="[$(pr 401 true CLEAN alexsiri7 true), $(pr 402 false CLEAN alexsiri7 true)]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    ! gh_called '^pr ready'
    ! gh_called '^pr merge'
    grep -q 'External fork PR #402 on proj by alexsiri7' "$STUB_CURL_ARGV"
}

@test "maintenance: a stranger's DIRTY PR is never handed to archon-pr-maintenance" {
    export GH_PR_LIST="[$(pr 403 false DIRTY stranger false), $(pr 404 false BEHIND alexsiri7 true)]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"proj: no PRs need AI maintenance"* ]]
    ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
}

@test "maintenance: the owner's CLEAN PR is still merged (control)" {
    export GH_PR_LIST="[$(pr 405 false CLEAN alexsiri7 false)]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr merge 405 '
    [ "$(ntfys)" -eq 0 ]
}

@test "maintenance: dependabot's aged same-major CLEAN PR is merged, its DIRTY PR never goes to archon" {
    export GH_PR_LIST="[$(pr 406 false CLEAN app/dependabot false dependabot/x 'build(deps): bump x from 1.0.0 to 1.0.1'), $(pr 407 false DIRTY app/dependabot false dependabot/y 'bump y from 1.0.0 to 1.0.1')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr merge 406 '
    [[ "$output" == *"proj: no PRs need AI maintenance"* ]]
    ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
    # Expected, not an alert.
    [ "$(ntfys)" -eq 0 ]
}

@test "maintenance: fresh, major and grouped dependabot bumps are not auto-merged" {
    local now; now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    export GH_PR_LIST="[$(pr 410 false CLEAN app/dependabot false d/a 'bump a from 1.0.0 to 1.0.1' "$now"), $(pr 411 false CLEAN app/dependabot false d/b 'bump b from 1.9.0 to 2.0.0'), $(pr 412 false CLEAN app/dependabot false d/c 'Bump the npm group with 5 updates')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    ! gh_called '^pr merge'
    [[ "$output" == *"dependabot PR #410 (\"bump a from 1.0.0 to 1.0.1\") waits until 72h old"* ]]
    # Held for good: the owner hears about those once; the cooldown one is silent.
    [ "$(ntfys)" -eq 2 ]
    grep -q 'Dependabot PR #411 on proj' "$STUB_CURL_ARGV"
    grep -q 'Dependabot PR #412 on proj' "$STUB_CURL_ARGV"
}

@test "maintenance: dependabot's BEHIND and DIRTY same-major PRs get one @dependabot rebase per head SHA" {
    export GH_PR_VIEW='{"title":"t","body":"b","statusCheckRollup":[{"conclusion":"SUCCESS"}]}'
    export GH_PR_LIST="[$(pr 420 false BEHIND app/dependabot false dependabot/x 'bump x from 1.0.0 to 1.0.1'), $(pr 421 false DIRTY app/dependabot false dependabot/y 'bump y from 1.0.0 to 1.0.1')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr comment 420 --body @dependabot rebase$' "$STUB_GH_ARGV")" -eq 1 ]
    [ "$(grep -c '^pr comment 421 --body @dependabot rebase$' "$STUB_GH_ARGV")" -eq 1 ]
    [ "$(grep -c 'archon-pr-maintenance' "$STUB_ARCHON_ARGV")" -eq 0 ]

    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #420 already asked dependabot to rebase at abc420"* ]]
    [ "$(grep -c '^pr comment 420 ' "$STUB_GH_ARGV")" -eq 1 ]
    [ "$(grep -c '^pr comment 421 ' "$STUB_GH_ARGV")" -eq 1 ]

    # Dependabot rebased 420 and main moved again: a new head re-arms it.
    GH_PR_LIST=$(jq -c 'map(if .number == 420 then .headRefOid = "def420" else . end)' <<<"$GH_PR_LIST")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr comment 420 ' "$STUB_GH_ARGV")" -eq 2 ]
    [ "$(grep -c '^pr comment 421 ' "$STUB_GH_ARGV")" -eq 1 ]
}

@test "maintenance: a held, a major and a red-checked dependabot PR get no rebase request" {
    export GH_PR_VIEW='{"title":"t","body":"b","statusCheckRollup":[{"conclusion":"SUCCESS"}]}'
    export GH_PR_LIST="[$(pr 422 false BEHIND app/dependabot false dependabot/a 'bump a from 1.0.0 to 1.0.1' | jq -c '.labels=[{"name":"hold"}]'), $(pr 423 false BEHIND app/dependabot false dependabot/b 'bump b from 1.9.0 to 2.0.0')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr comment' "$STUB_GH_ARGV")" -eq 0 ]
    [[ "$output" == *"PR #422 is on hold — skipping"* ]]

    export GH_PR_VIEW='{"title":"t","body":"b","statusCheckRollup":[{"conclusion":"SUCCESS"},{"conclusion":"FAILURE"}]}'
    export GH_PR_LIST="[$(pr 424 false BEHIND app/dependabot false dependabot/c 'bump c from 1.0.0 to 1.0.1')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr comment' "$STUB_GH_ARGV")" -eq 0 ]
    [[ "$output" == *"dependabot PR #424 is BEHIND but its checks are not all green"* ]]
}

@test "maintenance: another merge-only bot's BEHIND PR gets no @dependabot rebase" {
    export GH_PR_VIEW='{"title":"t","body":"b","statusCheckRollup":[{"conclusion":"SUCCESS"}]}'
    export GH_PR_LIST="[$(pr 425 false BEHIND app/github-actions false actions/x 'bump x from 1.0.0 to 1.0.1'), $(pr 426 false DIRTY dependabot[bot] false dependabot/z 'bump z from 1.0.0 to 1.0.1')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^pr comment 425 ' "$STUB_GH_ARGV")" -eq 0 ]
    [ "$(grep -c '^pr comment 426 --body @dependabot rebase$' "$STUB_GH_ARGV")" -eq 1 ]
}

@test "maintenance: the owner's DIRTY PR with a stranger's comment is passed over" {
    export GH_PR_LIST="[$(pr 408 false DIRTY alexsiri7 false), $(pr 409 false BEHIND alexsiri7 false)]"
    echo stranger > "$GH_COMMENTS_DIR/issues-408-comments"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PR #408 has untrusted comments or reviews"* ]]
    grep -q 'workflow run archon-pr-maintenance .*PR #409$' "$STUB_ARCHON_ARGV"
    ! grep -q 'PR #408' "$STUB_ARCHON_ARGV"
}

# ── pr-review-cron.sh ────────────────────────────────────────────────────────

@test "review: strangers', forks' and dependabot's PRs are never reviewed; the owner's is" {
    export GH_PR_LIST="[$(pr 500 false CLEAN stranger false), $(pr 501 false CLEAN alexsiri7 true), $(pr 502 false CLEAN app/dependabot false), $(pr 503 false CLEAN alexsiri7 false)]"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 not-for-archon"* ]]
    [[ "$output" == *"1 fired"* ]]
    [ -f "$HOME/.archon/state/pr-review/proj-503.pid" ]
    for n in 500 501 502; do [ ! -f "$HOME/.archon/state/pr-review/proj-$n.pid" ]; done
    # stranger + fork; dependabot is expected and silent.
    [ "$(ntfys)" -eq 2 ]
}

@test "review: the owner's PR with a stranger's review comment is not reviewed" {
    export GH_PR_LIST="[$(pr 504 false CLEAN alexsiri7 false)]"
    echo stranger > "$GH_COMMENTS_DIR/pulls-504-comments"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 untrusted-comments"* ]]
    [[ "$output" == *"0 fired"* ]]
    [ ! -f "$HOME/.archon/state/pr-review/proj-504.pid" ]
}

@test "review and maintenance share one ntfy per untrusted PR" {
    export GH_PR_LIST="[$(pr 505 false DIRTY stranger false)]"
    run "$CRON_DIR/pr-review-cron.sh"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    run "$CRON_DIR/pr-review-cron.sh"
    [ "$(ntfys)" -eq 1 ]
}

# ── pipeline-health-cron.sh: check_pr_ci_retry ──────────────────────────────

@test "health: a fork PR on an archon/ branch with red CI gets no archon-assist" {
    SCRIPT_FILE="$CRON_DIR/pipeline-health-cron.sh"
    # shellcheck disable=SC1090
    source <(awk '/^(check_pr_ci_retry|sha_attempt_decide)\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    health_launch_gate() { :; }; build_drift_request() { :; }; ci_view_refused() { return 1; }
    source "$CRON_DIR/lib/check-runs.sh"
    load_trust
    STATE_DIR="$T/state"; mkdir -p "$STATE_DIR/prciretry" "$STATE_DIR/escalated"
    MAX_ATTEMPTS=3
    log() { echo "$*"; }
    archon_runs_known() { :; }
    archon_branch_running_run() { return 1; }
    ASSIST="$T/assist"; : > "$ASSIST"
    nohup() { printf '%s\n' "$*" >> "$ASSIST"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    red='"statusCheckRollup":[{"conclusion":"FAILURE"}]'
    export GH_PR_LIST="[$(pr 600 false BLOCKED alexsiri7 true archon/task-x | sed "s/}\$/,$red}/"), $(pr 601 false BLOCKED stranger false archon/task-y | sed "s/}\$/,$red}/"), $(pr 602 false BLOCKED alexsiri7 false archon/task-z | sed "s/}\$/,$red}/")]"

    check_pr_ci_retry proj

    grep -q 'PR #602 has failing CI' "$ASSIST"
    ! grep -q 'PR #600' "$ASSIST"
    ! grep -q 'PR #601' "$ASSIST"
    # Held-back PRs spend no remediation attempt.
    [ ! -f "$STATE_DIR/prciretry/proj-pr600" ]
    [ ! -f "$STATE_DIR/prciretry/proj-pr601" ]
}

@test "health: a PR whose worktree a running archon run holds gets no archon-assist" {
    SCRIPT_FILE="$CRON_DIR/pipeline-health-cron.sh"
    # shellcheck disable=SC1090
    source <(awk '/^(check_pr_ci_retry|sha_attempt_decide)\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    health_launch_gate() { :; }; build_drift_request() { :; }; ci_view_refused() { return 1; }
    source "$CRON_DIR/lib/check-runs.sh"
    load_trust
    STATE_DIR="$T/state"; mkdir -p "$STATE_DIR/prciretry" "$STATE_DIR/escalated"
    MAX_ATTEMPTS=3
    log() { echo "$*"; }
    ASSIST="$T/assist"; : > "$ASSIST"
    nohup() { printf '%s\n' "$*" >> "$ASSIST"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    archon_runs_known() { :; }
    archon_branch_running_run() { [ "$1" = archon/task-z ] && echo run-z; }
    red='"statusCheckRollup":[{"conclusion":"FAILURE"}]'
    export GH_PR_LIST="[$(pr 602 false BLOCKED alexsiri7 false archon/task-z | sed "s/}\$/,$red}/"), $(pr 603 false BLOCKED alexsiri7 false archon/task-w | sed "s/}\$/,$red}/")]"

    check_pr_ci_retry proj

    ! grep -q 'PR #602' "$ASSIST"
    grep -q 'PR #603 has failing CI' "$ASSIST"
    [ ! -f "$STATE_DIR/prciretry/proj-pr602" ]

    # No run snapshot this tick: nothing fires.
    : > "$ASSIST"; rm -f "$STATE_DIR"/prciretry/*
    archon_runs_known() { return 1; }
    check_pr_ci_retry proj
    [ ! -s "$ASSIST" ]
}

# ── pr-maintenance: the unsafe-change scope gate ───────────────────────────────
# A PR built from an issue only automated screening vetted (archon:auto-approved
# without the owner's archon:approved) merges only once the repo's unsafe-change
# check passed. A factory PR's source issue is the one its run was launched for.

# launched_for <issue> [head] [when] — the owner's record of a launch on <head>
# (default: scoped_pr's), before the PR was created unless <when> says otherwise.
launched_for() {
    mkdir -p "$HOME/.archon/state/launches"
    printf '%s\t%s\t%s\n' "$(date -d "${3:-2026-12-01T09:00:00Z}" +%s)" "$1" "${2:-archon/task-x}" \
        >> "$HOME/.archon/state/launches/proj"
}

scoped_pr() { # scoped_pr <check-state or none> [mergeState]: closes #44, launched for it
    rm -rf "$HOME/.archon/state/launches"
    launched_for 44
    export GH_PR_LIST="[$(pr 700 false "${2:-CLEAN}" alexsiri7 false archon/task-x 'Add scraper')]"
    local rollup='[{"name":"CI","conclusion":"SUCCESS"}]'
    [ "$1" != none ] && rollup='[{"name":"unsafe-change","conclusion":"'"$1"'","startedAt":"2026-12-01T09:31:00Z"},{"name":"CI","conclusion":"SUCCESS"}]'
    export GH_PR_VIEW='{"title":"Add scraper","body":"Closes #44","createdAt":"2026-12-01T09:30:00Z","closingIssuesReferences":[{"number":44}],"statusCheckRollup":'"$rollup"'}'
}

@test "scope: a PR closing a screened issue merges once unsafe-change passed" {
    scoped_pr SUCCESS
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
}

@test "scope: a failed unsafe-change check holds the PR and labels it, for held-pr-review" {
    scoped_pr FAILURE
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — not merging: unsafe-change check failed"* ]]
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
    gh_called '^pr edit 700 --add-label needs-owner-review'
    [ "$(ntfys)" -eq 0 ]
}

@test "scope: an unsafe-change check that was skipped or neutral is no pass" {
    local state
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    for state in SKIPPED NEUTRAL; do
        scoped_pr "$state"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        [[ "$output" == *"PR #700 — not merging: unsafe-change check failed"* ]]
        ! gh_called '^pr merge' || false
    done
}

@test "scope: an unsafe-change check GitHub refused over billing neither merges nor labels the PR" {
    scoped_pr FAILURE
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[0].detailsUrl = "https://github.com/alexsiri7/proj/actions/runs/10/job/101"' <<<"$GH_PR_VIEW")
    export GH_JOBS='{"jobs":[{"id":101,"status":"completed","conclusion":"failure","runner_id":0,"steps":[]}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — waiting for the unsafe-change check before merging"* ]]
    ! gh_called '^pr merge' || false
    ! gh_called '^pr edit' || false
}

@test "scope: only the newest unsafe-change run may be waited on over a refusal, or merged on" {
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    export GH_JOBS='{"jobs":[{"id":101,"status":"completed","conclusion":"failure","runner_id":0,"steps":[]}]}'
    runs() { # runs <conclusion of the 09:31 run> <conclusion of the 10:31 one>
        scoped_pr FAILURE
        GH_PR_VIEW=$(jq -c --arg a "$1" --arg b "$2" '.statusCheckRollup[0] as $c
            | .statusCheckRollup = [($c | .conclusion = $a | .detailsUrl = "https://github.com/alexsiri7/proj/actions/runs/10/job/101"),
                ($c | .conclusion = $b | .startedAt = "2026-12-01T10:31:00Z" | .detailsUrl = "https://github.com/alexsiri7/proj/actions/runs/11/job/111")]' <<<"$GH_PR_VIEW")
    }
    runs SUCCESS FAILURE
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge' || false
    ! gh_called '^pr edit' || false

    # An older failure nobody can explain is waited on: no merge, no label.
    runs FAILURE SUCCESS
    GH_JOBS=unreadable run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge' || false
    ! gh_called '^pr edit' || false

    runs FAILURE SUCCESS
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    ! gh_called '^pr edit' || false
}

# held-pr-review.sh's record (lib/held-review.sh) on PR 700, whose head is $SHA700.
SHA700=7777777777777777777777777777777777777777
held_record() { # held_record <sha> <verdict> [label]
    mkdir -p "$HOME/.archon/state/held-review"
    echo "$1 $2 ${3:-needs-owner-review}" > "$HOME/.archon/state/held-review/proj-700"
}
scoped_pr_at() { # scoped_pr_at <check-state> [mergeState]: scoped_pr, its head $SHA700
    scoped_pr "$@"
    GH_PR_LIST=$(jq -c --arg s "$SHA700" '.[0].headRefOid = $s' <<<"$GH_PR_LIST")
    echo '["new-scraper","archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
}

@test "scope: a held-pr-review approval at the head merges pinned to it, past the failed check" {
    scoped_pr_at FAILURE
    held_record "$SHA700" approve
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called "^pr merge 700 --squash --delete-branch --match-head-commit $SHA700 "
    ! gh_called '^pr edit'
    [ ! -e "$HOME/.archon/state/held-review/proj-700" ]
}

@test "scope: a held-pr-review approval at the head of an UNSTABLE or BLOCKED PR merges it directly, pinned" {
    for st in UNSTABLE BLOCKED; do
        : > "$STUB_GH_ARGV"
        scoped_pr_at FAILURE "$st"
        held_record "$SHA700" approve
        run "$CRON_DIR/pr-maintenance-cron.sh"
        gh_called "^pr merge 700 --squash --delete-branch --match-head-commit $SHA700 "
        ! gh_called '^pr merge .*--auto'
        [ ! -e "$HOME/.archon/state/held-review/proj-700" ]
    done
}

@test "scope: an approved held PR that will not merge is retried, with one ntfy" {
    scoped_pr_at FAILURE BLOCKED
    held_record "$SHA700" approve
    GH_MERGE_FAILS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    GH_MERGE_FAILS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — could not merge, skipping"* ]]
    [ "$(ntfys)" -eq 1 ]
    [ -e "$HOME/.archon/state/held-review/proj-700" ]
}

@test "scope: a held PR whose merge landed before gh failed counts as merged" {
    scoped_pr_at FAILURE
    held_record "$SHA700" approve
    GH_MERGE_FAILS=1 GH_PR_STATE=MERGED run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    [[ "$output" != *"could not merge"* ]]
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/held-review/proj-700" ]
}

@test "scope: an UNSTABLE or BLOCKED PR with no held-pr-review record is not merged, but is labelled for held-pr-review" {
    for st in UNSTABLE BLOCKED; do
        : > "$STUB_GH_ARGV"
        scoped_pr_at FAILURE "$st"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        [[ "$output" == *"PR #700 is $st — not auto-merged: unsafe-change check failed"* ]]
        ! gh_called '^pr merge'
        gh_called '^pr edit 700 --add-label needs-owner-review'
    done
}

@test "scope: an earlier CI run that a newer green one replaced does not keep a PR from held-pr-review" {
    scoped_pr_at FAILURE BLOCKED
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[1:] = [
        {name: "CI", workflowName: "CI", conclusion: "CANCELLED", startedAt: "2026-12-01T09:31:00Z"},
        {name: "CI", workflowName: "CI", conclusion: "SUCCESS", startedAt: "2026-12-01T09:40:00Z"}]' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "scope: an owner verdict the owner took the label off goes through the scope check like any PR" {
    scoped_pr_at FAILURE
    held_record "$SHA700" owner
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — the owner took it off needs-owner-review after held-pr-review left it to them"* ]]
    [[ "$output" == *"PR #700 — not merging: unsafe-change check failed"* ]]
    ! gh_called '^pr merge'
    [ ! -e "$HOME/.archon/state/held-review/proj-700" ]
}

@test "scope: a held-pr-review approval at another head re-holds the PR and takes archon:approved off" {
    scoped_pr_at SUCCESS
    held_record "$(printf '6%.0s' {1..40})" approve
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr edit 700 --add-label needs-owner-review --remove-label archon:approved$'
    ! gh_called '^pr merge'
}

@test "scope: a held-pr-review block at the head neither merges nor relabels" {
    scoped_pr_at SUCCESS
    held_record "$SHA700" block
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — held-pr-review returned it for correction at 7777777, not merging"* ]]
    ! gh_called '^pr merge'
    ! gh_called '^pr edit'
}

@test "scope: a PR held-pr-review returned for a failing check on a new head gets maintenance, and is re-held once green (#609)" {
    local old_sha new_sha
    old_sha=$(printf '6%.0s' {1..40})
    new_sha=$(printf '8%.0s' {1..40})
    held_record "$old_sha" owner

    # New head SHA700 carries needs-owner-review from the older owner verdict,
    # with a failing non-scope check (UNSTABLE).
    scoped_pr_at SUCCESS UNSTABLE
    GH_PR_LIST=$(jq -c '.[0].labels = [{"name":"needs-owner-review"}]' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c --arg s "$SHA700" '
        . + {number: 700, state: "OPEN", headRefOid: $s, headRefName: "archon/task-x",
             mergeStateStatus: "UNSTABLE", labels: [{"name":"needs-owner-review"}]}
        | .statusCheckRollup[1].conclusion = "FAILURE"' <<<"$GH_PR_VIEW")
    printf '#!/usr/bin/env bash\necho "{}"\n' > "$T/lachesis"
    printf '#!/usr/bin/env bash\nexit 99\n' > "$STUB_BIN/claude"
    chmod +x "$T/lachesis" "$STUB_BIN/claude"

    # 1. held-pr-review.sh drops needs-owner-review and returns the PR to the factory.
    LACHESIS_CALL_CMD="$T/lachesis" LACHESIS_FACTORY_TOKEN=t OWNER_DIGEST_STATE="$T/digest" \
        run "$CRON_DIR/held-pr-review.sh" proj
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --repo alexsiri7/proj --remove-label needs-owner-review$'

    # 2. Label is now off: pr-maintenance must not re-hold or merge it, and Phase 2 launches maintenance.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    GH_PR_LIST=$(jq -c '.[0].labels = []' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c '.labels = []' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'
    grep -q '^workflow run archon-pr-maintenance .*PR #700$' "$STUB_ARCHON_ARGV"

    # 3. Same head turning green (re-run) must still be re-held, never merged without a review.
    : > "$STUB_GH_ARGV"
    GH_PR_LIST=$(jq -c '.[0].mergeStateStatus = "CLEAN"' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c '.mergeStateStatus = "CLEAN" | .statusCheckRollup[1].conclusion = "SUCCESS"' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --add-label needs-owner-review$'
    run ! gh_called '^pr merge'

    # 4. A newer head pushed by maintenance that turns green must also be re-held, never merged.
    : > "$STUB_GH_ARGV"
    GH_PR_LIST=$(jq -c --arg s "$new_sha" '.[0].headRefOid = $s' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c --arg s "$new_sha" '.headRefOid = $s' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --add-label needs-owner-review$'
    run ! gh_called '^pr merge'
}

@test "scope: a moved held PR with failing or absent non-scope checks is not re-held in BLOCKED/UNSTABLE, and drops stale archon:approved (#609)" {
    local old_sha
    old_sha=$(printf '6%.0s' {1..40})

    # BLOCKED PR (like punland#1070): stays unheld so pipeline-health can fix it.
    scoped_pr_at SUCCESS BLOCKED
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[1].conclusion = "FAILURE"' <<<"$GH_PR_VIEW")
    held_record "$old_sha" owner
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'

    # Old approve at another head whose new checks failed: drops archon:approved, does not re-hold or merge.
    : > "$STUB_GH_ARGV"
    GH_PR_VIEW=$(jq -c '.labels = [{"name":"archon:approved"}]' <<<"$GH_PR_VIEW")
    held_record "$old_sha" approve
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --remove-label archon:approved$'
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'

    # No checks other than unsafe-change: also not re-held (held-pr-review would drop it again).
    : > "$STUB_GH_ARGV"
    scoped_pr_at FAILURE UNSTABLE
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = [{"name":"unsafe-change","conclusion":"FAILURE"}]' <<<"$GH_PR_VIEW")
    held_record "$old_sha" owner
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'
}

@test "scope: a moved PR recorded under hold is still re-held when its checks fail (#609)" {
    local old_sha
    old_sha=$(printf '6%.0s' {1..40})
    scoped_pr_at SUCCESS UNSTABLE
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[1].conclusion = "FAILURE"' <<<"$GH_PR_VIEW")
    held_record "$old_sha" approve hold
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --add-label hold --remove-label archon:approved$'
    run ! gh_called '^pr merge'
}

@test "scope: a CLEAN moved held PR left unheld by the gate still never merges (#609)" {
    local old_sha
    old_sha=$(printf '6%.0s' {1..40})
    # CLEAN with only a passing unsafe-change (checks_but_scope=none) and a
    # non-screened issue: if held_review_merge_gate returned 0, Phase 1 would
    # pass both the CLEAN check and pr_scope_decision and merge.
    scoped_pr_at SUCCESS CLEAN
    echo '["bug"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = [{"name":"unsafe-change","conclusion":"SUCCESS"}]' <<<"$GH_PR_VIEW")
    held_record "$old_sha" owner
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'

    # Same for CLEAN with a failing optional check (checks_but_scope=failed).
    : > "$STUB_GH_ARGV"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = [{"name":"unsafe-change","conclusion":"SUCCESS"},{"name":"optional","conclusion":"FAILURE"}]' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    run ! gh_called '^pr merge'
}

@test "scope: a pending check waits; a repo with no policy holds (fail closed)" {
    scoped_pr none
    echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    GH_POLICY=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — waiting for the unsafe-change check"* ]]
    ! gh_called '^pr edit'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: no .github/unsafe-change.yml in this repo"* ]]
    ! gh_called '^pr merge'
}

# stale_pr <startedAt...>: scoped_pr whose unsafe-change rollup holds one passed
# run of Actions run 111 per start time, on an issue screened only.
stale_pr() {
    scoped_pr SUCCESS
    local runs="" t
    for t in "$@"; do
        runs="$runs"'{"name":"unsafe-change","workflowName":"unsafe-change","conclusion":"SUCCESS","startedAt":"'"$t"'","detailsUrl":"https://github.com/alexsiri7/proj/actions/runs/111/job/1"},'
    done
    export GH_PR_VIEW='{"title":"Add scraper","body":"Closes #44","createdAt":"2026-12-01T09:30:00Z","closingIssuesReferences":[{"number":44}],"statusCheckRollup":['"$runs"'{"name":"CI","conclusion":"SUCCESS"}]}'
    echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
}
label_event() { # label_event <labeled|unlabeled> <label> <created_at> [actor]
    printf '{"event":"%s","label":{"name":"%s"},"created_at":"%s","actor":{"login":"%s"}}' "$1" "$2" "$3" "${4:-alexsiri7}"
}

@test "scope: a pass from before the issue was screened, or before its approval was removed, is re-run, not merged" {
    for ev in "labeled archon:auto-approved" "unlabeled archon:approved"; do
        : > "$STUB_GH_ARGV"
        rm -f "$HOME/.archon/state/pr-maintenance/proj-700.unsafe-change-rerun"
        stale_pr 2026-12-01T10:00:00Z
        # shellcheck disable=SC2086
        echo "[$(label_event $ev 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        ! gh_called '^pr merge'
        gh_called '^run rerun 111 --repo alexsiri7/proj$'
        ! gh_called '^pr edit'
        [[ "$output" == *"PR #700 — waiting for the unsafe-change check"* ]]
    done
}

@test "scope: a re-run that started after the label change merges" {
    stale_pr 2026-12-01T10:00:00Z 2026-12-01T12:00:00Z
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    ! gh_called '^run rerun'
}

@test "scope: a pass after the last screening label change needs no re-run" {
    stale_pr 2026-12-01T10:00:00Z
    # Other labels change all the time; only the two trust labels date the verdict.
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T09:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"
    echo "[$(label_event labeled archon:in-progress 2026-12-01T13:00:00Z)]" >> "$GH_COMMENTS_DIR/issue-events-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    ! gh_called '^run rerun'
}

@test "scope: the latest label change across every screened issue the PR closes dates the pass" {
    for late in 44 45; do
        : > "$STUB_GH_ARGV"
        rm -f "$HOME/.archon/state/pr-maintenance/proj-700.unsafe-change-rerun"
        stale_pr 2026-12-01T10:00:00Z
        GH_PR_VIEW=$(jq -c '.body = "Closes #44, closes #45" | .closingIssuesReferences = [{number: 44}, {number: 45}]' <<<"$GH_PR_VIEW")
        echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-45"
        echo "[$(label_event labeled archon:auto-approved 2026-12-01T09:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"
        echo "[$(label_event labeled archon:auto-approved 2026-12-01T09:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-45"
        echo "[$(label_event labeled archon:auto-approved 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-$late"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        ! gh_called '^pr merge'
        gh_called '^run rerun 111 --repo alexsiri7/proj$'
    done
}

@test "scope: a fresh unsafe-change run of another workflow does not hide a stale one" {
    stale_pr 2026-12-01T10:00:00Z
    GH_PR_VIEW=$(jq -c '.statusCheckRollup += [{name: "unsafe-change", workflowName: "unsafe-change-fork", conclusion: "SUCCESS", startedAt: "2026-12-01T12:00:00Z", detailsUrl: "https://github.com/alexsiri7/proj/actions/runs/222/job/2"}]' <<<"$GH_PR_VIEW")
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
    gh_called '^run rerun 111 --repo alexsiri7/proj$'
    ! gh_called '^run rerun 222'
}

@test "scope: a stale pass that cannot be refreshed holds the PR (fail closed)" {
    stale_pr 2026-12-01T10:00:00Z
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-44"

    GH_RERUN_RC=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: could not re-run the stale unsafe-change check (run 111)"* ]]
    ! gh_called '^pr merge'
    gh_called '^pr edit 700 --add-label needs-owner-review'

    # A re-run GitHub accepted but never started: one tick of waiting, then held.
    : > "$STUB_GH_ARGV"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr edit'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: unsafe-change re-run did not start"* ]]
    [ "$(grep -c '^run rerun' "$STUB_GH_ARGV")" -eq 1 ]
    ! gh_called '^pr merge'
    gh_called '^pr edit 700 --add-label needs-owner-review'

    : > "$STUB_GH_ARGV"
    GH_EVENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: could not read the label history of linked issue #44"* ]]
    ! gh_called '^pr merge'
    gh_called '^pr edit 700 --add-label needs-owner-review'

    # A pass that is not an Actions run cannot be re-run.
    : > "$STUB_GH_ARGV"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[0] |= del(.detailsUrl)' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"and cannot be re-run"* ]]
    ! gh_called '^run rerun'
    ! gh_called '^pr merge'
}

@test "scope: owner issues and owner-approved bridge issues need no scope check" {
    scoped_pr none
    echo '["bug"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    : > "$STUB_GH_ARGV"
    echo '["archon:auto-approved","archon:approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
}

# ── the source issue of a factory PR (#462) ──────────────────────────────────
# The run writes the PR's links, so they never decide which issue it came from.

unlinked_pr() { # unlinked_pr <check-state or none> <body>: scoped_pr with no link but what <body> says
    scoped_pr "$1"
    GH_PR_VIEW=$(jq -c --arg b "$2" '.body = $b | .closingIssuesReferences = []' <<<"$GH_PR_VIEW")
}
screened() { echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-$1"; }
approved() { # approved <issue> [actor]: screened, then archon:approved added by <actor>
    echo '["archon:auto-approved","archon:approved"]' > "$GH_COMMENTS_DIR/issue-labels-$1"
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T08:00:00Z),$(label_event labeled archon:approved 2026-12-01T08:30:00Z "${2:-alexsiri7}")]" \
        > "$GH_COMMENTS_DIR/issue-events-$1"
}
vetted_label() { GH_PR_LIST=$(jq -c '.[0].labels = [{name: "archon:source-vetted"}]' <<<"$GH_PR_LIST"); GH_PR_VIEW=$(jq -c '.labels = [{name: "archon:source-vetted"}]' <<<"$GH_PR_VIEW"); }
# As functions: errexit ignores a "! cmd" that is not a test's last line.
not_merged() { ! gh_called '^pr merge'; }
not_vetted() { ! gh_called '^pr edit 700 --add-label archon:source-vetted'; }
vetted() { gh_called '^pr edit 700 --add-label archon:source-vetted$'; }

@test "scope: a screened source issue the PR does not link still requires the check" {
    screened 44
    unlinked_pr FAILURE "No issue reference here."
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — not merging: unsafe-change check failed (screened issue #44)"* ]]
    not_merged; not_vetted
    : > "$STUB_GH_ARGV"
    unlinked_pr SUCCESS "No issue reference here."
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
    not_vetted
}

@test "scope: a screened source issue the PR only Refs still waits for the check" {
    screened 44
    unlinked_pr none "Refs #44"
    GH_POLICY=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — waiting for the unsafe-change check"* ]]
    not_merged
}

@test "scope: a factory PR with no launch on record is held, whatever it links" {
    approved 44
    scoped_pr SUCCESS
    rm -r "$HOME/.archon/state/launches"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — not merging: factory PR #700 has no launch record"* ]]
    not_merged; not_vetted
    gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "scope: the factory App's PR on a branch outside archon/ is a factory PR too" {
    scoped_pr SUCCESS
    GH_PR_LIST="[$(pr 700 false CLEAN app/alex-siri-ltd-factory false feature/x)]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: factory PR #700 has no launch record"* ]]
    not_merged
}

@test "scope: a PR from an owner-approved source issue it does not link merges without the check, and is vetted" {
    approved 44
    unlinked_pr none "No issue reference here."
    run "$CRON_DIR/pr-maintenance-cron.sh"
    vetted
    gh_called '^pr merge 700 '
}

@test "scope: linking a different, approved issue does not stand in for the screened source" {
    screened 44; approved 45
    unlinked_pr FAILURE "Closes #45"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #44)"* ]]
    not_merged; not_vetted
}

@test "scope: a vetted source issue does not vet a PR that also closes a screened one" {
    approved 44; screened 45
    unlinked_pr FAILURE "Closes #45"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #45)"* ]]
    not_merged; not_vetted
}

@test "scope: a PR on the branch of an earlier, approved launch is judged by the newer launch's issue too" {
    approved 44; screened 46
    scoped_pr FAILURE
    launched_for 46 archon/task-y 2026-12-01T09:20:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #46)"* ]]
    not_merged; not_vetted
    # A launch after the PR was created says nothing about it.
    : > "$STUB_GH_ARGV"
    scoped_pr FAILURE
    launched_for 46 archon/task-y 2026-12-01T09:40:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    vetted
    gh_called '^pr merge 700 '
}

@test "scope: a screened launch between the PR's own and the newest still requires the check" {
    approved 44; screened 45; approved 46
    scoped_pr FAILURE
    launched_for 45 archon/task-y 2026-12-01T09:10:00Z
    launched_for 46 archon/task-z 2026-12-01T09:20:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #45)"* ]]
    not_merged; not_vetted
}

@test "scope: a PR opened after another run started is merged when both issues are vetted" {
    approved 44; approved 46
    scoped_pr FAILURE
    launched_for 46 archon/task-y 2026-12-01T09:20:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    vetted
    gh_called '^pr merge 700 '
}

@test "scope: a newer launch whose issue cannot be read leaves the source unknown" {
    approved 44
    scoped_pr SUCCESS
    launched_for x archon/task-y 2026-12-01T09:20:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: factory PR #700 has no launch record"* ]]
    not_merged; not_vetted
}

@test "scope: an archon:approved the factory added itself approves nothing" {
    approved 44 'alex-siri-ltd-factory[bot]'
    scoped_pr FAILURE
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #44)"* ]]
    not_merged; not_vetted
}

@test "scope: unreadable label events hold a factory PR and vet nothing" {
    approved 44
    scoped_pr SUCCESS
    GH_EVENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"not merging: could not read the label history of linked issue #44"* ]]
    not_merged; not_vetted
}

@test "scope: a held or draft PR is vetted too, and loses the label once the owner withdraws the approval" {
    approved 44
    scoped_pr FAILURE
    GH_PR_LIST=$(jq -c '.[0].isDraft = true | .[0].labels = [{name: "hold"}]' <<<"$GH_PR_LIST")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    vetted
    : > "$STUB_GH_ARGV"
    vetted_label
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$(grep -c '^pr edit' "$STUB_GH_ARGV")" -eq 0 ]
    screened 44
    echo "[$(label_event unlabeled archon:approved 2026-12-01T10:00:00Z)]" >> "$GH_COMMENTS_DIR/issue-events-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr edit 700 --remove-label archon:source-vetted$'
}

@test "scope: a PR whose source issue is no longer known or readable loses the vetted label" {
    approved 44
    scoped_pr FAILURE; vetted_label
    GH_EVENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr edit 700 --remove-label archon:source-vetted$'
    : > "$STUB_GH_ARGV"
    rm -r "$HOME/.archon/state/launches"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr edit 700 --remove-label archon:source-vetted$'
}

@test "scope: taking archon:auto-approved off the source issue does not lift the check" {
    echo '[]' > "$GH_COMMENTS_DIR/issue-labels-44"
    echo "[$(label_event labeled archon:auto-approved 2026-12-01T08:00:00Z),$(label_event unlabeled archon:auto-approved 2026-12-01T08:30:00Z)]" \
        > "$GH_COMMENTS_DIR/issue-events-44"
    scoped_pr FAILURE
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"unsafe-change check failed (screened issue #44)"* ]]
    not_merged; not_vetted
}

@test "scope: a pass does not count while the PR carries the vetted label, nor one from before it came off" {
    stale_pr 2026-12-01T10:00:00Z
    vetted_label
    # The label is still there after this tick's removal: that edit failed.
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [[ "$output" == *"PR #700 — waiting for the unsafe-change check"* ]]
    not_merged
    # It is off now, but the pass was given while it was on.
    : > "$STUB_GH_ARGV"
    stale_pr 2026-12-01T10:00:00Z
    echo "[$(label_event unlabeled archon:source-vetted 2026-12-01T11:00:00Z)]" > "$GH_COMMENTS_DIR/issue-events-700"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^run rerun 111 --repo alexsiri7/proj$'
    not_merged
    : > "$STUB_GH_ARGV"
    stale_pr 2026-12-01T12:00:00Z
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
}

@test "scope: a red PR with no launch on record goes to maintenance, not into needs-owner-review" {
    scoped_pr_at SUCCESS UNSTABLE
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[1].conclusion = "FAILURE"' <<<"$GH_PR_VIEW")
    rm -r "$HOME/.archon/state/launches"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    not_merged
    grep -q '^workflow run archon-pr-maintenance .*PR #700' "$STUB_ARCHON_ARGV"
    ! gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "scope: a non-factory branch naming no source issue is unaffected (no screened issue to gate)" {
    export GH_PR_LIST="[$(pr 700 false CLEAN alexsiri7 false feature/add-scraper 'Add scraper')]"
    export GH_PR_VIEW='{"title":"Add scraper","body":"No issue reference here.","statusCheckRollup":[{"name":"CI","conclusion":"SUCCESS"}]}'
    run "$CRON_DIR/pr-maintenance-cron.sh"
    gh_called '^pr merge 700 '
}

@test "scope: a PR labelled needs-owner-review is left alone in every phase" {
    export GH_PR_LIST="[$(pr 701 false CLEAN alexsiri7 false | jq -c '.labels=[{"name":"needs-owner-review"}]'), $(pr 702 false DIRTY alexsiri7 false | jq -c '.labels=[{"name":"needs-owner-review"}]')]"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
    ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
}

# ── no unsafe-change verdict on the head (#625) ──────────────────────────────

not_labelled() { ! gh_called '^pr edit 700 --add-label needs-owner-review'; }
not_started() { # not_started [id and time of the check's last pass]
    export GH_POLICY=1
    export GH_HEAD_RUNS='{"workflow_runs":[{"id":9,"name":"CI","workflow_id":4,"conclusion":"success","created_at":"2026-12-31T20:00:02Z"},
        {"id":8,"name":"unsafe-change","path":".github/workflows/unsafe-change.yml","workflow_id":5,"conclusion":"startup_failure","created_at":"2026-12-31T20:00:00Z","html_url":"https://github.com/alexsiri7/proj/actions/runs/8"}]}'
    export GH_PASSED_RUNS='{"workflow_runs":[{"id":'"${1:-3}"',"created_at":"'"${2:-2026-12-09T06:38:22Z}"'"}]}'
    export CURL_RUN_PAGE='<div data-target="annotation-message.annotationContainer" class="text-small">
        <div>GitHub restricts `pull_request_target` &amp; more. <a href="https://gh.io/x">https://gh.io/x</a></div>
      </div> <button type="button">Show more</button>'
}
ran() { run "$CRON_DIR/pr-maintenance-cron.sh"; [ "$status" -eq 0 ]; }

@test "verdict: a factory PR from an approved issue does not merge without one, and is put on the clock" {
    approved 44; scoped_pr none
    export GH_POLICY=1 GH_HEAD_RUNS='{"workflow_runs":[]}'
    ran
    [[ "$output" == *"PR #700 — waiting for the unsafe-change check before merging: it left no verdict on abc700"* ]]
    not_merged; not_labelled
    [ -f "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    [ "$(ntfys)" -eq 0 ]
    # One that has passed merges, vetted label and all.
    scoped_pr SUCCESS; vetted_label
    ran
    gh_called '^pr merge 700 '
}

@test "verdict: a check that does not start is reported once per repository, with GitHub's reason" {
    approved 44; scoped_pr none; not_started
    ran; ran
    GH_PR_LIST=$(jq -c '.[0].number = 701' <<<"$GH_PR_LIST")
    ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 1 ]
    [ "$(grep -c 'actions/runs/8$' "$STUB_CURL_ARGV")" -eq 1 ]
    grep -qF 'GitHub: GitHub restricts `pull_request_target` & more. https://gh.io/x https://github.com/alexsiri7/proj/actions/runs/8' "$STUB_CURL_ARGV"
    [ ! -e "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    [ -f "$HOME/.archon/state/deadlines/check-not-started--proj--700" ]
    [ -f "$HOME/.archon/state/deadlines/check-not-started--proj--701" ]
    # It passed on another PR since and stopped again: a new outage.
    not_started 7 2026-12-30T00:00:00Z
    ran
    [ "$(ntfys)" -eq 2 ]
}

@test "verdict: a pending check waits without merging, including past a held-pr-review approval" {
    approved 44; scoped_pr ""
    export GH_POLICY=1
    ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    [ ! -e "$HOME/.archon/state/deadlines/check-not-started--proj--700" ]
    # A held-pr-review approval at the head still waits while unsafe-change is running.
    scoped_pr_at "" BLOCKED
    held_record "$SHA700" approve
    ran
    not_merged
    [ -e "$HOME/.archon/state/held-review/proj-700" ]
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
}

@test "verdict: a head with no other check still reports an outage or goes on the clock, and never merges" {
    approved 44; scoped_pr none; not_started
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = []' <<<"$GH_PR_VIEW")
    ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 1 ]
    [ -f "$HOME/.archon/state/deadlines/check-not-started--proj--700" ]
    # Same when the factory PR has no launch record (unknown source issue): still reports, never merges or labels.
    rm -rf "$HOME/.archon/state/deadlines" "$HOME/.archon/state/untrusted"
    : > "$STUB_GH_ARGV"; : > "$STUB_CURL_ARGV"
    scoped_pr none; not_started
    rm -rf "$HOME/.archon/state/launches"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = []' <<<"$GH_PR_VIEW")
    ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 1 ]
    [ -f "$HOME/.archon/state/deadlines/check-not-started--proj--700" ]
    # BLOCKED with no checks at all and no launch record: marked no-verdict, never labelled.
    rm -rf "$HOME/.archon/state/deadlines"
    : > "$STUB_GH_ARGV"; : > "$STUB_CURL_ARGV"
    scoped_pr none BLOCKED
    rm -rf "$HOME/.archon/state/launches"
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = []' <<<"$GH_PR_VIEW")
    GH_POLICY=1 GH_HEAD_RUNS='{"workflow_runs":[]}' ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 0 ]
    [ -f "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    # BLOCKED with no checks at all, no launch record and no policy: never labelled either.
    rm -rf "$HOME/.archon/state/deadlines"
    : > "$STUB_GH_ARGV"; : > "$STUB_CURL_ARGV"
    GH_POLICY="" ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    [ ! -e "$HOME/.archon/state/deadlines/check-not-started--proj--700" ]
    # BLOCKED with another check failing is left alone (neither reported nor marked).
    rm -rf "$HOME/.archon/state/deadlines"
    : > "$STUB_GH_ARGV"; : > "$STUB_CURL_ARGV"
    approved 44; scoped_pr none BLOCKED
    GH_PR_VIEW=$(jq -c '.statusCheckRollup = [{"name":"CI","conclusion":"FAILURE"}]' <<<"$GH_PR_VIEW")
    GH_POLICY=1 GH_HEAD_RUNS='{"workflow_runs":[]}' ran
    not_merged; not_labelled
    [ "$(ntfys)" -eq 0 ]
    [ ! -e "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
}

@test "verdict: a failed run lookup logs GitHub's error and marks no-verdict" {
    approved 44; scoped_pr none
    export GH_POLICY=1
    GH_HEAD_RUNS_ERR="gh: Internal Server Error (HTTP 500)" ran
    not_merged
    [[ "$output" == *"could not read workflow runs: gh: Internal Server Error (HTTP 500)"* ]]
    [ -f "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
    rm -rf "$HOME/.archon/state/deadlines"
    not_started
    GH_PASSED_RUNS_ERR="gh: Service Unavailable (HTTP 503)" ran
    not_merged
    [[ "$output" == *"could not read workflow history: gh: Service Unavailable (HTTP 503)"* ]]
    [ -f "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
}

@test "verdict: once the check starts again, a PR it skipped goes on the clock instead" {
    approved 44; scoped_pr none; not_started 12 2026-12-31T22:00:00Z
    ran
    not_merged
    [ "$(ntfys)" -eq 0 ]
    [ -f "$HOME/.archon/state/deadlines/no-verdict--proj--700" ]
}

@test "verdict: a reason that cannot be read still reports the run" {
    approved 44; scoped_pr none BLOCKED; not_started
    CURL_RUN_PAGE="" ran
    [ "$(ntfys)" -eq 1 ]
    grep -qF 'the reason is on the run page. https://github.com/alexsiri7/proj/actions/runs/8' "$STUB_CURL_ARGV"
}

@test "verdict: a held-pr-review approval does not stand in for a missing one" {
    scoped_pr_at none; not_started
    held_record "$SHA700" approve
    ran
    not_merged
    [ -e "$HOME/.archon/state/held-review/proj-700" ]
    [ "$(ntfys)" -eq 1 ]
}

@test "verdict: a policy that cannot be read waits; a PR the factory did not write needs none" {
    approved 44; scoped_pr none
    GH_POLICY_ERR="gh: Bad Gateway (HTTP 502)" ran
    not_merged; not_labelled
    [[ "$output" == *"could not read .github/unsafe-change.yml: gh: Bad Gateway (HTTP 502)"* ]]
    export GH_POLICY=1
    GH_PR_LIST="[$(pr 700 false CLEAN alexsiri7 false feature/x)]"
    ran
    gh_called '^pr merge 700 '
}

# ── source-vetted PRs failing unsafe-change (#624) ───────────────────────────

review_report() { # review_report <pr> <sha> <verdict>
    jq -nc --arg sha "$2" --arg v "$3" \
      '[{user: {login: "alexsiri7", type: "User"}, updated_at: "2026-12-01T10:00:00Z",
         html_url: "https://github.com/alexsiri7/proj/pull/700#issuecomment-1",
         body: ("<!-- archon-review-report -->\nReviewed commit: `" + $sha + "`\nVerdict: " + $v + "\n")}]' \
      > "$GH_COMMENTS_DIR/issues-$1-comments.json"
}

vetted_unsafe_pr() { # vetted_unsafe_pr [mergeState] [check-state]
    scoped_pr "${2:-FAILURE}" "${1:-UNSTABLE}"
    echo '["bug"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    GH_PR_LIST=$(jq -c --arg s "$SHA700" '.[0].headRefOid = $s | .[0].labels = [{"name":"archon:source-vetted"}]' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c --arg s "$SHA700" --arg st "${1:-UNSTABLE}" \
      '. + {number: 700, state: "OPEN", isDraft: false, headRefOid: $s, headRefName: "archon/task-x",
            mergeStateStatus: $st, labels: [{"name":"archon:source-vetted"}]}' <<<"$GH_PR_VIEW")
}

@test "scope: a source-vetted non-draft PR failing only unsafe-change with a ready review is held for held-pr-review (#624)" {
    for st in UNSTABLE BLOCKED; do
        : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"; rm -f "$T/added-labels"
        vetted_unsafe_pr "$st"
        review_report 700 "$SHA700" ready
        GH_TRACK_LABELS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
        [ "$status" -eq 0 ]
        [[ "$output" == *"PR #700 is $st — not auto-merged: unsafe-change check failed"* ]]
        not_merged
        gh_called '^pr edit 700 --add-label needs-owner-review$'
        run ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
    done
}

@test "scope: a ready PR rebased with an unchanged diff is held, while a changed diff or failed run is not (#624)" {
    local old_sha
    old_sha=$(printf '6%.0s' {1..40})
    vetted_unsafe_pr UNSTABLE
    review_report 700 "$old_sha" ready

    # Rebased onto moved main: different blob id and hunk line numbers, same code change.
    # Reuses the tick's failed-run snapshot without re-listing, so a later CLEAN PR still merges.
    printf 'diff --git a/x.py b/x.py\nindex aaa..bbb 100644\n--- a/x.py\n+++ b/x.py\n@@ -1,1 +1,2 @@ def f():\n def f():\n+    return 1\n' > "$GH_DIFFS_DIR/$old_sha"
    printf 'diff --git a/x.py b/x.py\nindex ccc..ddd 100644\n--- a/x.py\n+++ b/x.py\n@@ -40,1 +40,2 @@ def f():\n def f():\n+    return 1\n' > "$GH_DIFFS_DIR/$SHA700"
    launched_for 44 archon/task-y
    GH_PR_LIST=$(jq -c --argjson p2 "$(pr 701 false CLEAN alexsiri7 false archon/task-y 'Clean PR')" '. + [$p2]' <<<"$GH_PR_LIST")
    GH_TRACK_LABELS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^workflow runs .*--open' "$STUB_ARCHON_ARGV")" -eq 1 ]
    gh_called '^pr edit 700 --add-label needs-owner-review$'
    gh_called '^pr merge 701 '
    run ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"

    # Changed diff after the ready review: needs a new review, not held.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"; rm -f "$T/added-labels" "$HOME/.archon/state/pr-maintenance/"*
    vetted_unsafe_pr UNSTABLE
    printf 'diff --git a/x.py b/x.py\nindex ccc..eee 100644\n--- a/x.py\n+++ b/x.py\n@@ -40,1 +40,2 @@ def f():\n def f():\n+    return 2\n' > "$GH_DIFFS_DIR/$SHA700"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # Unchanged diff, but a failed run left the branch: needs a review at the new head.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"; rm -f "$T/added-labels" "$HOME/.archon/state/pr-maintenance/"*
    printf 'diff --git a/x.py b/x.py\nindex ccc..ddd 100644\n--- a/x.py\n+++ b/x.py\n@@ -40,1 +40,2 @@ def f():\n def f():\n+    return 1\n' > "$GH_DIFFS_DIR/$SHA700"
    FAILED_RUNS='[{"id":"r1","working_path":"/w/worktrees/archon/task-x"}]' \
        run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "scope: an unlinked non-factory PR failing only unsafe-change with a ready review is held (#624)" {
    export GH_PR_LIST="[$(pr 700 false UNSTABLE alexsiri7 false feature/add-scraper 'Add scraper' | jq -c --arg s "$SHA700" '.headRefOid = $s')]"
    export GH_PR_VIEW='{"title":"Add scraper","body":"No issue reference here.","createdAt":"2026-12-01T09:30:00Z","baseRefName":"main","statusCheckRollup":[{"name":"unsafe-change","conclusion":"FAILURE"},{"name":"CI","conclusion":"SUCCESS"}]}'
    review_report 700 "$SHA700" ready
    GH_TRACK_LABELS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --add-label needs-owner-review$'
    run ! grep -q 'archon-pr-maintenance' "$STUB_ARCHON_ARGV"
}

@test "scope: a source-vetted PR failing only unsafe-change goes through held-pr-review into ops-approve --list (#624)" {
    vetted_unsafe_pr UNSTABLE
    review_report 700 "$SHA700" ready

    # 1. pr-maintenance labels it needs-owner-review.
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    gh_called '^pr edit 700 --add-label needs-owner-review$'

    # 2. held-pr-review reviews it and leaves it to the owner (workflow permissions widened).
    GH_PR_LIST=$(jq -c '.[0].labels += [{"name":"needs-owner-review"}]' <<<"$GH_PR_LIST")
    GH_PR_VIEW=$(jq -c '.labels += [{"name":"needs-owner-review"}]' <<<"$GH_PR_VIEW")
    export GH_PR_FILES='.github/workflows/deploy.yml'
    export GH_PR_DIFF=$'diff --git a/.github/workflows/deploy.yml b/.github/workflows/deploy.yml\n--- a/.github/workflows/deploy.yml\n+++ b/.github/workflows/deploy.yml\n@@ -1 +1,3 @@\n name: deploy\n+permissions:\n+  contents: write'
    printf '#!/usr/bin/env bash\necho "{}"\n' > "$T/lachesis"
    cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *'"findings"'*) printf '{"is_error":false,"structured_output":{"verdict":"approve","matches_issue":true,"access":true,"summary":"widens perms","findings":[]}}' ;;
  *) printf '{"is_error":false,"structured_output":{"verdict":"owner","reason":"grants contents:write to deploy workflow"}}' ;;
esac
STUB
    chmod +x "$T/lachesis" "$STUB_BIN/claude"

    export OWNER_DIGEST_STATE="$T/digest"
    export HELD_REVIEW_STATE="$T/held"
    LACHESIS_CALL_CMD="$T/lachesis" LACHESIS_FACTORY_TOKEN=t \
        run "$CRON_DIR/held-pr-review.sh" proj
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 held, 0 approved, 0 blocked, 1 for the owner"* ]]

    # 3. ops-approve.sh --list shows it.
    run "$CRON_DIR/ops-approve.sh" --list
    [ "$status" -eq 0 ]
    [[ "$output" == *"https://github.com/alexsiri7/proj/pull/700 — Add scraper"* ]]
    [[ "$output" == *"grants contents:write to deploy workflow"* ]]
}

@test "scope: a source-vetted PR failing unsafe-change stays repairable without a ready review at its current head (#624)" {
    local old_sha
    old_sha=$(printf '6%.0s' {1..40})

    # No review report yet.
    vetted_unsafe_pr UNSTABLE
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    grep -q '^workflow run archon-pr-maintenance .*PR #700$' "$STUB_ARCHON_ARGV"

    # Not-ready review report at current head.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    review_report 700 "$SHA700" "not ready"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # Ready review report on an older head.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    review_report 700 "$old_sha" ready
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # Unreadable comments fail closed and log (not labelled).
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    review_report 700 "$SHA700" ready
    GH_COMMENTS_FAIL=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not read review comments to decide needs-owner-review"* ]]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # Unreadable refusal check fails closed and logs (not labelled).
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    vetted_unsafe_pr UNSTABLE
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[0].detailsUrl = "https://github.com/alexsiri7/proj/actions/runs/10/job/101"' <<<"$GH_PR_VIEW")
    review_report 700 "$SHA700" ready
    GH_JOBS=fail run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not read why unsafe-change failed"* ]]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # Failed --add-label is logged.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    vetted_unsafe_pr UNSTABLE
    review_report 700 "$SHA700" ready
    GH_EDIT_FAILS=1 run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not add needs-owner-review"* ]]
}

@test "scope: a source-vetted PR with another failing check, a refused/pending/missing unsafe-change, or still a draft is not held (#624)" {
    # Another failing check alongside unsafe-change: stays repairable.
    vetted_unsafe_pr UNSTABLE
    review_report 700 "$SHA700" ready
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[1].conclusion = "FAILURE"' <<<"$GH_PR_VIEW")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    grep -q '^workflow run archon-pr-maintenance .*PR #700$' "$STUB_ARCHON_ARGV"

    # unsafe-change refused over billing: waits, not labelled.
    : > "$STUB_GH_ARGV"; : > "$STUB_ARCHON_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    vetted_unsafe_pr UNSTABLE
    GH_PR_VIEW=$(jq -c '.statusCheckRollup[0].detailsUrl = "https://github.com/alexsiri7/proj/actions/runs/10/job/101"' <<<"$GH_PR_VIEW")
    GH_JOBS='{"jobs":[{"id":101,"status":"completed","conclusion":"failure","runner_id":0,"steps":[]}]}' \
        run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'

    # unsafe-change pending or absent: not labelled.
    for st in none PENDING SUCCESS; do
        : > "$STUB_GH_ARGV"
        rm -f "$HOME/.archon/state/pr-maintenance/"*
        vetted_unsafe_pr BLOCKED "$st"
        run "$CRON_DIR/pr-maintenance-cron.sh"
        [ "$status" -eq 0 ]
        run ! gh_called '^pr edit 700 --add-label needs-owner-review'
    done

    # Draft PR: not labelled by Phase 1.
    : > "$STUB_GH_ARGV"
    rm -f "$HOME/.archon/state/pr-maintenance/"*
    vetted_unsafe_pr UNSTABLE
    GH_PR_LIST=$(jq -c '.[0].isDraft = true' <<<"$GH_PR_LIST")
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "scope: a merge-only author PR failing only unsafe-change with a ready review is not held (#624)" {
    export GH_PR_LIST="[$(pr 700 false UNSTABLE github-actions[bot] false bot/bump 'Bot PR' | jq -c --arg s "$SHA700" '.headRefOid = $s')]"
    export GH_PR_VIEW='{"title":"Bot PR","body":"Automated change.","createdAt":"2026-12-01T09:30:00Z","baseRefName":"main","statusCheckRollup":[{"name":"unsafe-change","conclusion":"FAILURE"},{"name":"CI","conclusion":"SUCCESS"}]}'
    review_report 700 "$SHA700" ready
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    run ! gh_called '^pr edit 700 --add-label needs-owner-review'
}

# ── fail-closed edges (a full disk, a broken tool) ───────────────────────────

@test "scope: jq failing while reading the linked issue holds the PR instead of merging" {
    scoped_pr none
    echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    # A jq that fails only on the source issue's label events, as on a full disk.
    cat > "$STUB_BIN/jq" <<STUB
#!/usr/bin/env bash
case "\$*" in *'as \$approvals'*) exit 5 ;; esac
exec $(command -v jq) "\$@"
STUB
    chmod +x "$STUB_BIN/jq"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
    [[ "$output" == *"not merging: could not read the label history of linked issue #44"* ]]
}

@test "scope: an unparseable PR view holds the PR" {
    scoped_pr SUCCESS
    export GH_PR_VIEW='{"title":"x","body":"Closes #44","createdAt":"2026-12-01T09:30:00Z","closingIssuesReferences":'
    echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
}

@test "scope: a second, passing check named unsafe-change does not mask a failing one" {
    scoped_pr FAILURE
    export GH_PR_VIEW='{"title":"Add scraper","body":"Closes #44","createdAt":"2026-12-01T09:30:00Z","closingIssuesReferences":[{"number":44}],"statusCheckRollup":[{"name":"unsafe-change","conclusion":"FAILURE"},{"name":"unsafe-change","conclusion":"SUCCESS"}]}'
    echo '["archon:auto-approved"]' > "$GH_COMMENTS_DIR/issue-labels-44"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    ! gh_called '^pr merge'
    gh_called '^pr edit 700 --add-label needs-owner-review'
}

@test "lib: a comment listing the loop could not judge is untrusted" {
    # A read loop that sees nothing (its input could not be delivered) must
    # not read as "no strangers".
    run bash -c 'source "$0"; gh() { printf "a\nb\n"; }; read() { return 1; }; trust_comments_ok proj issue 9' "$CRON_DIR/lib/trust.sh"
    [ "$status" -ne 0 ]
}

@test "lib: with no writable state dir the owner is not re-notified every tick" {
    export TRUST_STATE_DIR="/proc/self/untrusted-state"
    load_trust
    trust_filter_issues proj <<<'[{"number":5,"author":{"login":"stranger"}}]' >/dev/null 2>&1
    trust_filter_issues proj <<<'[{"number":5,"author":{"login":"stranger"}}]' >/dev/null 2>&1
    [ "$(ntfys)" -eq 0 ]
}

@test "health: a held PR and a red unsafe-change (or legacy safe-change) check start no archon-assist" {
    SCRIPT_FILE="$CRON_DIR/pipeline-health-cron.sh"
    # shellcheck disable=SC1090
    source <(awk '/^(check_pr_ci_retry|sha_attempt_decide)\(\)/{p=1} p{print} p && /^}$/{p=0}' "$SCRIPT_FILE")
    health_launch_gate() { :; }; build_drift_request() { :; }; ci_view_refused() { return 1; }
    source "$CRON_DIR/lib/check-runs.sh"
    load_trust
    STATE_DIR="$T/state"; mkdir -p "$STATE_DIR/prciretry" "$STATE_DIR/escalated"
    MAX_ATTEMPTS=3
    log() { echo "$*"; }
    archon_runs_known() { :; }
    archon_branch_running_run() { return 1; }
    ASSIST="$T/assist"; : > "$ASSIST"
    nohup() { printf '%s\n' "$*" >> "$ASSIST"; }
    disown() { wait; }  # the backgrounded launch lands before the check returns, not during teardown
    export GH_PR_LIST="[$(pr 610 false BLOCKED alexsiri7 false archon/a | jq -c '.labels=[{"name":"needs-owner-review"}] | .statusCheckRollup=[{"conclusion":"FAILURE","name":"CI"}]'), $(pr 611 false BLOCKED alexsiri7 false archon/b | jq -c '.statusCheckRollup=[{"conclusion":"FAILURE","name":"unsafe-change"},{"conclusion":"SUCCESS","name":"CI"}]'), $(pr 612 false BLOCKED alexsiri7 false archon/c | jq -c '.statusCheckRollup=[{"conclusion":"FAILURE","name":"safe-change"},{"conclusion":"SUCCESS","name":"CI"}]'), $(pr 613 false BLOCKED alexsiri7 false archon/d | jq -c '.labels=[{"name":"hold"}] | .statusCheckRollup=[{"conclusion":"FAILURE","name":"CI"}]'), $(pr 614 false BLOCKED alexsiri7 false archon/e | jq -c '.statusCheckRollup=[{"conclusion":"FAILURE","name":"CI"}]')]"

    check_pr_ci_retry proj

    grep -q 'PR #614 has failing CI' "$ASSIST"
    for n in 610 611 612 613; do
        ! grep -q "PR #$n" "$ASSIST"
        [ ! -f "$STATE_DIR/prciretry/proj-pr$n" ]
    done
}

# ── a finished ship run gives its PR's branch back (#462) ─────────────────────

# ship_run_worktrees — an open PR for each of four ship branches, checked out by a
# completed, a running, a failed and a later run. The archon stub lists the
# running and the failed one; a listing whose arguments hold $UNREADABLE_LISTING fails.
ship_run_worktrees() {
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARCHON_ARGV"
[ "$1 $2" = "workflow runs" ] || exit 0
run() { printf '{"runs":[{"id":"r-%s","status":"%s","workflow_name":"archon-ship","working_path":"%s/worktrees/archon/task-archon-ship-%s","user_message":"fix","metadata":{}}]}' "$1" "$1" "$T" "$1"; }
[[ "$*" != *"${UNREADABLE_LISTING:-none}"* ]] || exit 1
case "$*" in *"--status running"*) run running ;; *"--open"*) run failed ;; *) printf '{"runs": []}' ;; esac
STUB
    rm -rf "$BASE_DIR/proj"
    git init -q -b main "$BASE_DIR/proj"
    git -C "$BASE_DIR/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
    local name
    for name in completed running failed; do
        git -C "$BASE_DIR/proj" worktree add -q -b "archon/task-archon-ship-$name" "$T/worktrees/archon/task-archon-ship-$name"
    done
    git -C "$BASE_DIR/proj" worktree add -q -b archon/task-archon-ship-reused "$T/worktrees/archon/task-archon-pr-maintenance-1"
    GH_PR_LIST="[$(pr 1 true CLEAN alexsiri7 false archon/task-archon-ship-completed),$(pr 2 true CLEAN alexsiri7 false archon/task-archon-ship-running),$(pr 3 true CLEAN alexsiri7 false archon/task-archon-ship-failed),$(pr 4 true CLEAN alexsiri7 false archon/task-archon-ship-reused)]"
    export GH_PR_LIST
}
held() { git -C "$BASE_DIR/proj" for-each-ref --format='%(worktreepath)' "refs/heads/archon/task-archon-ship-$1"; }

@test "pr-maintenance frees a completed ship run's branch, never a live or failed run's, nor a later run's checkout" {
    ship_run_worktrees
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ -z "$(held completed)" ]
    [ -d "$T/worktrees/archon/task-archon-ship-completed" ]
    [ -n "$(held running)" ]
    [ -n "$(held failed)" ]
    [ -n "$(held reused)" ]
}

@test "pr-maintenance keeps a completed ship run's branch while its trial's fix launch is pending" {
    ship_run_worktrees
    mkdir -p "$HOME/.local/state/archon-cron/trials"
    printf 'at=1\nbranch=archon/task-archon-ship-completed\nmodel=antigravity/m\nfix_at=%s\n' "$(date +%s)" \
        > "$HOME/.local/state/archon-cron/trials/proj--1"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ -n "$(held completed)" ]
}

@test "pr-maintenance launches no maintenance on a branch it kept for a pending fix even if the window ends mid-tick" {
    ship_run_worktrees
    mkdir -p "$HOME/.local/state/archon-cron/trials"
    GH_PR_LIST="[$(pr 1 false DIRTY alexsiri7 false archon/task-archon-ship-completed)]"; export GH_PR_LIST
    printf 'at=1\nbranch=archon/task-archon-ship-completed\nmodel=antigravity/m\nfix_at=%s\n' "$(date +%s)" \
        > "$HOME/.local/state/archon-cron/trials/proj--1"
    mv "$STUB_BIN/gh" "$STUB_BIN/gh.real"
    cat > "$STUB_BIN/gh" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr list" ]; then
  echo x >> "$T/pr-list-n"
  # 2nd pr list is after the release loop: age fix_at past TRIAL_FIX_START_SECONDS before Phase 2.
  if [ "\$(wc -l < "$T/pr-list-n")" -eq 2 ]; then
    printf 'at=1\nbranch=archon/task-archon-ship-completed\nmodel=antigravity/m\nfix_at=1\n' \
      > "$HOME/.local/state/archon-cron/trials/proj--1"
  fi
fi
exec "$STUB_BIN/gh.real" "\$@"
STUB
    chmod +x "$STUB_BIN/gh"
    run "$CRON_DIR/pr-maintenance-cron.sh"
    [ "$status" -eq 0 ]
    [ -n "$(held completed)" ]
    run ! grep -q '^workflow run archon-pr-maintenance' "$STUB_ARCHON_ARGV"
    [ ! -e "$HOME/.archon/state/pr-maintenance/proj-1.launched" ]
}

@test "pr-maintenance frees no ship run's branch when it cannot list the running or the failed runs" {
    ship_run_worktrees
    UNREADABLE_LISTING="--status running" run "$CRON_DIR/pr-maintenance-cron.sh"
    [ -n "$(held running)" ]
    UNREADABLE_LISTING="--open" run "$CRON_DIR/pr-maintenance-cron.sh"
    [ -n "$(held failed)" ]
}
