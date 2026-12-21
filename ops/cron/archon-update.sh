#!/usr/bin/env bash
# archon-update.sh — weekly Archon engine upgrade, run from cron:
#   0 3 * * 0 <repo>/ops/cron/archon-update.sh >> ~/.local/state/archon-cron/logs/archon-update.log 2>&1
#   3-59/10 * * * * <repo>/ops/cron/archon-update.sh --retry-deferred >> ~/.local/state/archon-cron/logs/archon-update.log 2>&1
#
# The engine is the fork checkout at $ARCHON_LIVE_DIR (/mnt/ext-fast/archon,
# branch upstream-sync-<version>: the upstream release tag plus the factory's
# own commits — model pins, fork-safe --repo pins, bundled workflow tweaks).
# `archon` on PATH is a symlink into that checkout and archon-serve.service
# runs the server out of it, so "upgrading" is: merge the newest upstream
# release tag into the fork branch, prove the merge, then point the live
# checkout at it and restart the service. Every step of that is what the
# 0.10.1 cutover did by hand (ops/cron/ARCHON-0.10-CUTOVER.md), done weekly.
#
#   1. decide: `git describe --tags --abbrev=0` in the live checkout is the
#      base release; `git ls-remote --tags upstream` (semver-sorted, final
#      releases only, no pre-releases) is the newest one. No fetch, nothing
#      written anywhere, so a no-op week touches the live repo not at all.
#      Every run first closes the issues of tags older than the live one
#      (step 3) that are still open. Nothing newer → log "current vX", status
#      ok/noop, exit 0.
#   2. guard: exit 0 (status deferred, last_ok left alone so a permanent
#      deferral goes stale in check_archon_update) while any archon run is
#      `running` (lib/archon-active-runs.sh, plus a pgrep for the CLI) or the
#      run listing cannot be read. Paused runs are durable waits the server
#      resumes on its own after a restart, so they do not block.
#      A deferred run is retried by the --retry-deferred tick every 10
#      minutes until it stops deferring; any other --retry-deferred
#      invocation exits before loading secrets, touching nothing.
#   3. worktree: the one fetch into the live repo is the release tag itself
#      (`git fetch --no-tags upstream refs/tags/<tag>:refs/tags/<tag>`: one ref
#      plus its objects, no working file changes). Then
#      `git worktree add -b upstream-sync-<version> $ARCHON_WORKTREE_BASE/archon-update-<tag> <live branch>`
#      and `git merge --no-edit <tag>`. Conflicts → merge aborted, worktree and
#      branch removed, ntfy with the file list, one GitHub issue per tag on
#      $ARCHON_UPDATE_ISSUE_REPO (alexsiri7/interstellarai.net, labelled
#      manual-review so the factory leaves it alone; marker
#      archon-update-issue-<tag>; filing it closes the older tags' issues as
#      superseded), status failed.
#      Adopting a hand-resolved merge: when $ARCHON_UPDATE_ORIGIN_REMOTE already
#      has upstream-sync-<version> and that branch contains both the tag and the
#      live HEAD, the worktree is made from it and the merge is skipped (log
#      "adopting ..."); steps 4-5 then run unchanged, and the push is a no-op
#      unless step 4 adds a bun.lock commit. So a conflicting week is finished by
#      resolving the merge anywhere, pushing it to the fork under that name, and
#      running this script (or waiting for Sunday). A fork branch that does not
#      contain both fails the run (step `adopt`) rather than being merged over,
#      and so does one this script already rolled back (marker
#      archon-update-rolled-back-<tag> holds its sha): push a fixed commit, or
#      delete the branch on the fork to go back to merging.
#   4. prove it, in the worktree: `bun install` (bun.lock committed if the
#      merge left it stale), `bun run type-check`, the test suite, bundled
#      defaults regenerated and committed (`bun run generate:bundled`, the
#      follow-up the last merge needed by hand), then `validate workflows`
#      with the WORKTREE's CLI (`bun <worktree>/packages/cli/src/cli.ts`) for
#      the archon repo itself and every project in archon-projects.txt.
#      Validation is judged against a baseline taken with the LIVE CLI on the
#      same directories, because one pre-existing error is known
#      (archon-smart-pr-review's missing .archon/mcp/ntfy.json): only a
#      workflow that errors under the new engine and not under the old one
#      fails the run. Any failure → ntfy + issue as in 3, the worktree is KEPT
#      for inspection (the message says where), status failed.
#      Validation also checks presence: every workflow in
#      $ARCHON_UPDATE_REQUIRED_WORKFLOWS (the ones the ops crons launch) that the
#      live CLI lists in a directory must still be listed by the new one. A
#      release that stops shipping a workflow (v0.12.0 dropped the legacy
#      defaults) otherwise passes, because a missing workflow has no errors.
#      Tests are judged against a baseline the same way, but only when they
#      fail: the same command then runs on the pristine release tag (a detached
#      worktree, $ARCHON_WORKTREE_BASE/archon-update-<tag>-pristine, removed
#      after), and only a named test that fails under the merge and passes on
#      the tag fails the run. A step that fails with no named test failure is
#      never excused. (v0.14.0 ships 10 tests that fail on this host as released.)
#      The test suite is `bun --filter '*' test '' && bun test --timeout 30000 ./scripts/`
#      (the trailing '' is the match-everything selector explained below), the
#      serial form of package.json's `test` script: `bun run test` adds
#      --parallel, which on this box turns 5 s per-test timeouts into red
#      (2026-09-19: 5 fail parallel, 8766 pass / 0 fail serial, 1m40 + 2s).
#      Type-check is another minute. The whole run is well under ten minutes.
#   5. swap: push the branch to $ARCHON_UPDATE_ORIGIN_REMOTE (the fork), drop
#      the worktree (git refuses to check out a branch that is checked out
#      elsewhere; the branch and its commits stay), record the live branch and
#      sha in archon-update-previous, then in the live checkout:
#      `git checkout upstream-sync-<version>`, `bun install --frozen-lockfile`,
#      `systemctl --user restart archon-serve.service`, and up to
#      ARCHON_UPDATE_HEALTH_TIMEOUT s for GET $ARCHON_UPDATE_HEALTH_URL → 200
#      and `archon --version` naming the new tag. Then the forge check: every
#      plugin in $ARCHON_UPDATE_REQUIRED_PLUGINS is updated (added when not
#      installed yet) at the new tag for the user whose engine runs the factory
#      (the archon user under ARCHON_RUN_AS=archon), and the engine's read-only
#      archon-forge-check workflow runs in $ARCHON_UPDATE_SMOKE_DIR: its forge
#      node is the one every ship run starts with (#342: v0.14.0 answered
#      healthy, but with no forge plugin for the archon user every ship run
#      failed there for ~33h). Health or the forge check failing → roll back:
#      checkout the recorded branch, `bun install --frozen-lockfile`, restart,
#      re-check health (after a forge failure also re-pin the plugins at the
#      old tag, best effort); ntfy "rolled back", status failed
#      (health-rolled-back / forge-rolled-back). The pushed branch is left on
#      the fork for a human, and the next run refuses to re-push over it.
#      Success → ntfy "Archon updated vX → vY", status ok/updated, and every
#      older tag's open issue is closed as superseded.
#      Naming: the fork's sync branches are upstream-sync-<version without v>
#      (upstream-sync-0.10 was hand-made; this script makes upstream-sync-0.11.0
#      etc.). Live is never fast-forwarded in place: the old branch stays as
#      the rollback target and the new one is what `git branch --show-current`
#      reports, so `git describe` and the branch name agree.
#
# Status: $STATE_DIR/archon-update-status in the system-maintenance-status
# shape (last_run, last_run_status=ok|failed, last_run_failed=<step>, last_ok)
# plus outcome=noop|deferred|updated|failed, current=, latest=, worktree=.
# pipeline-health-cron.sh (check_archon_update) ntfys once when it reads
# `failed` or no ok run in 8 days. One flock so two ticks cannot overlap.
#
# Overrides (tests): ARCHON_LIVE_DIR, ARCHON_WORKTREE_BASE,
# ARCHON_UPDATE_STATE_DIR, ARCHON_UPDATE_UPSTREAM_REMOTE (upstream),
# ARCHON_UPDATE_ORIGIN_REMOTE (origin), ARCHON_UPDATE_ISSUE_REPO,
# ARCHON_UPDATE_SERVICE, ARCHON_UPDATE_HEALTH_URL, ARCHON_UPDATE_HEALTH_TIMEOUT,
# ARCHON_UPDATE_VALIDATE_DIRS (space-separated; default: every existing
# $ARCHON_UPDATE_PROJECT_ROOT/<project> from archon-projects.txt),
# ARCHON_UPDATE_PROJECT_ROOT (/mnt/ext-fast), ARCHON_UPDATE_REQUIRED_WORKFLOWS
# (space-separated), ARCHON_UPDATE_REQUIRED_PLUGINS (space-separated),
# ARCHON_UPDATE_SMOKE_DIR, ARCHON_UPDATE_SMOKE_TIMEOUT, ARCHON_HOME_DIR,
# ARCHON_UPDATE_ISSUE_LABEL, ARCHON_CRON_LOG_DIR,
# ARCHON_CRON_SECRETS / ARCHON_CRON_DOPPLER_TOKEN (lib/secrets.sh).

set -uo pipefail

# cron's PATH is /usr/bin:/bin; bun, gh and the archon symlink are user-level
# installs under $HOME. /usr/local/bin (a second archon lives there) goes
# last, so a test harness that redirects HOME and prepends its stubs wins.
export PATH="$HOME/.bun/bin:$HOME/.local/bin:$PATH:/usr/local/bin"
# Workflows hang silently from inside Claude Code without CLAUDECODE=0.
export CLAUDECODE=0 ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1

LOG_TAG="[archon-update]"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
STATE_DIR="${ARCHON_UPDATE_STATE_DIR:-$HOME/.archon/pipeline-health-state}"
LOG_DIR="${ARCHON_CRON_LOG_DIR:-$HOME/.local/state/archon-cron/logs}"
STATUS_FILE="$STATE_DIR/archon-update-status"
PREVIOUS_FILE="$STATE_DIR/archon-update-previous"
LOCK_FILE="$STATE_DIR/archon-update.lock"
ISSUE_MARKER_PREFIX="$STATE_DIR/archon-update-issue-"

LIVE_DIR="${ARCHON_LIVE_DIR:-/mnt/ext-fast/archon}"
WORKTREE_BASE="${ARCHON_WORKTREE_BASE:-/mnt/ext-fast/archon-playground}"
UPSTREAM="${ARCHON_UPDATE_UPSTREAM_REMOTE:-upstream}"
ORIGIN="${ARCHON_UPDATE_ORIGIN_REMOTE:-origin}"
# Issues are disabled on the fork (alexsiri7/Archon); file on the ops repo,
# under a human-intent label (lib/human-labels.sh) so triage never takes it.
ISSUE_REPO="${ARCHON_UPDATE_ISSUE_REPO:-alexsiri7/interstellarai.net}"
ISSUE_LABEL="${ARCHON_UPDATE_ISSUE_LABEL-manual-review}"
SERVICE="${ARCHON_UPDATE_SERVICE:-archon-serve.service}"
HEALTH_URL="${ARCHON_UPDATE_HEALTH_URL:-http://127.0.0.1:3090/}"
HEALTH_TIMEOUT="${ARCHON_UPDATE_HEALTH_TIMEOUT:-60}"
PROJECT_ROOT="${ARCHON_UPDATE_PROJECT_ROOT:-/mnt/ext-fast}"
# What the ops crons launch (issue-pickup, pr-review, pr-maintenance,
# pipeline-health, sweep-audits), archon-user/install.sh + verify.sh run, and
# archon-update's own forge check.
REQUIRED_WORKFLOWS="${ARCHON_UPDATE_REQUIRED_WORKFLOWS-archon-ship archon-ship-block archon-review archon-triage-issue archon-pr-maintenance archon-assist archon-architect-sweep archon-security-audit archon-test-audit archon-clean-code-audit archon-requirements-audit archon-forge-check}"
# The plugins the bundled workflows need, installed at the engine's tag: from
# v0.14.0 the engine reaches GitHub only through forge-github (#339).
REQUIRED_PLUGINS="${ARCHON_UPDATE_REQUIRED_PLUGINS-coleam00/Archon/plugins/forge-github}"
# Required workflows upstream retired, with what replaces each for the factory:
# v0.15.0 folded archon-ship-block into archon-ship (lib/ship-workflow.sh picks
# whichever the engine ships) and replaced archon-forge-check with the
# `archon forge check` command (forge_ready). One of these missing under the new
# engine is no regression when the new tree no longer ships it.
RETIRED_WORKFLOWS="${ARCHON_UPDATE_RETIRED_WORKFLOWS-archon-ship-block archon-forge-check}"
# The provider the factory's runs default to (archon-user install.sh writes
# DEFAULT_AI_ASSISTANT=claude for the archon user). Validation runs with it, as
# the factory does: without it every workflow that names no provider errors
# "No default provider" under both engines, and a release's new workflows
# read as regressions (v0.18.0's archon-build, archon-build-pick).
VALIDATE_DEFAULT_ASSISTANT="${ARCHON_UPDATE_DEFAULT_ASSISTANT-claude}"
SMOKE_DIR="${ARCHON_UPDATE_SMOKE_DIR:-$PROJECT_ROOT/interstellarai.net}"
SMOKE_TIMEOUT="${ARCHON_UPDATE_SMOKE_TIMEOUT:-300}"
ARCHON_USER_HOME="${ARCHON_HOME_DIR:-/mnt/ext-fast/archon-home}"
RUNBOOK="ops/cron/ARCHON-0.10-CUTOVER.md and the 'Archon auto-update' section of ops/cron/README.md (interstellarai.net)"

# --retry-deferred (the 10-minute crontab line): run only while the last run
# deferred; anything else is a silent no-op before secrets, lock or log.
RETRY_DEFERRED=""
if [ "${1:-}" = --retry-deferred ]; then
    RETRY_DEFERRED=1
    [ "$(grep -s '^outcome=' "$STATUS_FILE" | cut -d= -f2)" = deferred ] || exit 0
fi

# shellcheck source=lib/secrets.sh
source "$SCRIPT_DIR/lib/secrets.sh"
secrets_load NTFY_TOPIC
: "${NTFY_TOPIC:?NTFY_TOPIC not set — add it to Doppler factory/prd}"

# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
# shellcheck source=lib/archon-active-runs.sh
source "$SCRIPT_DIR/lib/archon-active-runs.sh"

log() { echo "$LOG_TAG $(date '+%Y-%m-%d %H:%M:%S') $*"; }

notify() {
    local title="$1" msg="$2" priority="${3:-default}" tags="${4:-robot}"
    if ! curl -s --fail -o /dev/null --max-time 20 \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" \
        -d "$msg" "ntfy.sh/$NTFY_TOPIC" 2>/dev/null; then
        log "WARNING: ntfy undelivered: $title"
    fi
}

# --- state -----------------------------------------------------------------
CURRENT=""; LATEST=""; TAG=""; BRANCH=""; WORKTREE=""; LIVE_BRANCH=""; LIVE_SHA=""
WORKTREE_KEPT=""   # set when a failed run leaves the worktree for inspection

# write_status <ok|failed> <outcome> [failed_step]
# `last_ok` moves only on ok/noop/updated: a deferred run did nothing, so a
# week of deferrals goes stale in check_archon_update like a missing run.
write_status() {
    local run_status="$1" outcome="$2" failed_step="${3:-}"
    local now last_ok
    now=$(date +%s)
    last_ok=$(grep -s '^last_ok=' "$STATUS_FILE" | cut -d= -f2 || true)
    if [ "$run_status" = ok ] && [ "$outcome" != deferred ]; then last_ok="$now"; fi
    {
        echo "last_run=$now"
        echo "last_run_status=$run_status"
        echo "last_run_failed=$failed_step"
        echo "last_ok=${last_ok:-0}"
        echo "outcome=$outcome"
        echo "current=$CURRENT"
        echo "latest=$LATEST"
        echo "worktree=$WORKTREE_KEPT"
    } > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"
}

# file_issue <title> <body>: one issue per tag; the marker holds its URL.
# With $TAG's issue open, the older tags' issues are moot: closed as superseded.
file_issue() {
    local title="$1" body="$2" marker="$ISSUE_MARKER_PREFIX$TAG" url
    if [ -f "$marker" ]; then
        url=$(cat "$marker")
        log "issue for $TAG already filed: $url"
        close_superseded_by_issue "$url"
        return 0
    fi
    local -a label=()
    if [ -n "$ISSUE_LABEL" ]; then
        gh label create "$ISSUE_LABEL" --repo "$ISSUE_REPO" --color B60205 \
            --description "Factory escalation — needs human attention" --force >/dev/null 2>&1 || true
        label=(--label "$ISSUE_LABEL")
    fi
    if url=$(gh issue create --repo "$ISSUE_REPO" --title "$title" --body "$body" "${label[@]}" 2>&1); then
        printf '%s\n' "$url" > "$marker"
        log "filed $url"
        close_superseded_by_issue "$url"
    else
        log "WARNING: gh issue create failed: $url"
    fi
}

close_superseded_by_issue() {
    close_superseded_issues "$TAG" "superseded by #${1##*/}: the next sync goes from $CURRENT straight to $TAG"
}

# close_superseded_issues <tag> <comment>: close every issue filed for a tag
# older than <tag> with <comment>. The marker goes only once the close
# succeeds, so a failed close is retried by the next call: every run sweeps
# the tags older than the live one, but one at or above it waits for the
# newer tag's next escalation (file_issue) or its landing.
close_superseded_issues() {
    local newer="$1" comment="$2" marker old_tag old_url out
    for marker in "$ISSUE_MARKER_PREFIX"v*; do
        [ -f "$marker" ] || continue
        old_tag="${marker#"$ISSUE_MARKER_PREFIX"}"
        [ "$old_tag" != "$newer" ] || continue
        [ "$(printf '%s\n%s\n' "$old_tag" "$newer" | sort -V | tail -n 1)" = "$newer" ] || continue
        old_url=$(cat "$marker")
        if out=$(gh issue close "$old_url" --repo "$ISSUE_REPO" --reason "not planned" --comment "$comment" 2>&1); then
            rm -f "$marker"
            log "closed $old_url ($old_tag) as superseded by $newer"
        else
            log "WARNING: could not close $old_url ($old_tag) as superseded — marker kept for a retry: $out"
        fi
    done
}

# fail_run <step> <summary> <detail>: log, status, ntfy, issue, exit 1.
fail_run() {
    local step="$1" summary="$2" detail="$3" where=""
    log "ERROR: $step — $summary"
    write_status failed failed "$step"
    [ -n "$WORKTREE_KEPT" ] && where=" Worktree kept for inspection: $WORKTREE_KEPT (branch $BRANCH)."
    notify "Archon update FAILED: $step" \
        "$summary.$where See $LOG_DIR/archon-update.log on $(hostname)." \
        high warning
    file_issue "Upstream $TAG $summary" \
        "$(printf '%s\n\n%s\n\n%s\n\nRunbook: %s\nLog: %s/archon-update.log on %s\n' \
            "archon-update.sh could not bring $LIVE_DIR from $CURRENT to $TAG: $summary." \
            "$detail" \
            "${WORKTREE_KEPT:+Worktree kept: $WORKTREE_KEPT (branch $BRANCH).}" \
            "$RUNBOOK" "$LOG_DIR" "$(hostname)")"
    log "=== archon update FAILED: $step ==="
    exit 1
}

# run_step <name> <dir> <cmd...>: run one command with its output in
# $LOG_DIR/archon-update-<tag>-<name>.log; log rc and duration, and on failure
# the last lines of that output.
STEP_LOG=""
run_step() {
    local name="$1" dir="$2"; shift 2
    local t0 rc
    STEP_LOG="$LOG_DIR/archon-update-${TAG}-${name}.log"
    log "+ [$name] $* (in $dir)"
    t0=$(date +%s)
    (cd "$dir" && "$@") > "$STEP_LOG" 2>&1; rc=$?
    log "  [$name] exit $rc after $(( $(date +%s) - t0 ))s — $STEP_LOG"
    if [ "$rc" -ne 0 ]; then tail -n 20 "$STEP_LOG" | sed 's/^/    /'; fi
    return "$rc"
}

# step_tail: last 30 lines of the current step's raw log, indented. When
# EXCUSED_NAMED_FAILURES names failures a baseline run already excused (see
# baseline_tests), their own "(fail) <name>" lines are dropped first — the
# issue already names only the genuinely new regressions, and re-including an
# excused failure's own text here would re-leak it back into the issue body.
# Each raw line is normalized the same way test_failures() builds the excused
# names (leading whitespace and the trailing timing dropped) before the
# excused-set lookup, so a new failure whose name merely starts with an
# excused name's text — a longer, unrelated "(fail) ..." entry — keeps its own
# line instead of being dropped by an unanchored substring match.
step_tail() {
    echo "STEP_TAIL_ENTER excused_empty=$([ -z "$EXCUSED_NAMED_FAILURES" ] && echo yes || echo no)" >&2
    if [ -n "$EXCUSED_NAMED_FAILURES" ]; then
        echo "STEP_TAIL_DEBUG: STEP_LOG=[$STEP_LOG] exists=$([ -f "$STEP_LOG" ] && echo yes || echo no) size=$(wc -c < "$STEP_LOG" 2>/dev/null) excused=[$EXCUSED_NAMED_FAILURES]" >&2
        awk -v excused="$EXCUSED_NAMED_FAILURES" '
            BEGIN { n = split(excused, list, "\n"); for (i = 1; i <= n; i++) seen[list[i]] = 1 }
            { norm = $0
              sub(/^[[:space:]]+/, "", norm)
              sub(/ \[[0-9.]+m?s\]$/, "", norm)
              if (!(norm in seen)) print }
        ' "$STEP_LOG" | tail -n 30 | sed 's/^/    /'
        echo "STEP_TAIL_AWK_DONE rc=$?" >&2
    else
        tail -n 30 "$STEP_LOG" 2>/dev/null | sed 's/^/    /'
    fi
    echo "STEP_TAIL_EXIT" >&2
}

# test_failures <log>: the named failures of a bun test log — "(fail) <name>"
# lines with the package prefix kept and the timing dropped — sorted, unique.
test_failures() {
    grep -E '\(fail\) ' "$1" 2>/dev/null | sed -E 's/^[[:space:]]+//; s/ \[[0-9.]+m?s\]$//' | sort -u
}

# unnamed_failure_count <log>: failures bun counted in its own per-package "N
# fail" summary line(s) that have no matching "(fail) <name>" line — a crashed
# import, a top-level throw, anything bun reports via a "# Unhandled error
# between tests" marker instead of a named test, is already added into that
# package's own "N fail" tally by bun itself (confirmed against real bun
# 1.4.3), so summing "N fail" across every package summary and subtracting
# the named count already accounts for every MARKED crash — no
# "# Unhandled error between tests" marker is added on top of that, which
# would double-count the same crash.
# The gap that sum alone misses is a crash with no marker at all: bun's
# `--filter` orchestrator prints "<pkg>: Exited with code N" for every
# package that exits non-zero, marked crash or not, so on its own it can't
# tell a redundant trailer (same crash the "N fail" sum already has, via its
# marker) from a genuinely uncounted one (no marker for that package at all —
# a missing script, a config error, or a sibling test group within the
# package's own runner that crashed without reaching that package's final
# tally). Only the latter is additional: an "Exited with code" line is counted
# iff its package printed no "# Unhandled error between tests" marker at all.
# Never negative: an unrelated named failure must not offset a crash.
unnamed_failure_count() {
    local named total unmarked_exits
    named=$(test_failures "$1" | grep -c .)
    total=$(grep -oE '[0-9]+ fail$' "$1" 2>/dev/null | awk '{s+=$1} END{print s+0}')
    unmarked_exits=$(awk '
        NR == FNR {
            if ($0 ~ /: # Unhandled error between tests$/) { split($0, a, ":"); marker[a[1]] = 1 }
            next
        }
        /^[^:]+: Exited with code [1-9][0-9]*$/ {
            split($0, a, ":"); if (!(a[1] in marker)) n++
        }
        END { print n+0 }
    ' "$1" "$1" 2>/dev/null)
    total=$(( total + ${unmarked_exits:-0} ))
    [ "$total" -ge "$named" ] || total=$named
    echo $(( total - named ))
}

# tree_relative <root>: stdin with every "<root>/" replaced by "<tree>/", sorted.
# A crash's identity quotes the file it failed in by absolute path, and the
# merge and pristine trees are different checkouts (archon-update-<tag> and
# archon-update-<tag>-pristine), so the same crash in the same file must
# compare equal across them (v0.18.0: both sides' `archon:script` import
# errors in .archon/workflows/sdlc/.shared/ read as "2 new").
tree_relative() {
    awk -v r="$1/" '
        r != "/" { while ((i = index($0, r)) > 0) $0 = substr($0, 1, i - 1) "<tree>/" substr($0, i + length(r)) }
        { print }
    ' | sort
}

# unnamed_failure_packages <log>: one identity per unnamed failure — richer
# than a bare package name, so the merge-vs-pristine regression decision
# (comm -13, in baseline_tests) does not cancel a new crash in a package
# against an unrelated, already-known, non-reproducing crash in that SAME
# package. A "# Unhandled error between tests" crash is paired with the
# "error: ..." line that names it — NOT the literal next line: real bun always
# prints a "---" separator (then source context) right after the marker, so
# the search scans forward for the first "error: " line, crossing into a later
# crash's own marker (re-pairing from there) if one never appears. The
# test-scripts step's unprefixed form of the same marker is paired the same
# way, under the implicit identity "scripts" (no --filter wrapper there, so no
# package prefix at all). A package that exited non-zero with NO test-group
# ("◀ <pkg> ...") line at all is kept whole ("<pkg>: Exited with code N") —
# that is the only remaining use of that trailer as an identity. Once a
# package has at least one group, bun prints this same trailer for every
# package that exits non-zero, named failure or not (confirmed against real
# bun 1.4.3), so a package's own pristine-matched named failure already
# produces an identical trailer there too — matching on it would cancel a
# genuinely new, markerless crash sharing the package with that named
# failure. That case is instead caught by crash_group_regressions() below,
# which compares how many of a package's groups actually finished: a raw
# process.exit() during a group leaves that group's own "Ran N tests..." line
# unprinted, even though the parent still logs its "◀" line once the child
# exits, any code.
unnamed_failure_packages() {
    {
        awk '
            /: # Unhandled error between tests$/ {
                line = $0; n = 0
                while (n < 30) {
                    if ((getline nxt) <= 0) { print line; next }
                    n++
                    if (nxt ~ /error: /) { print line " :: " nxt; next }
                    if (nxt ~ /: # Unhandled error between tests$/) { print line; line = nxt; n = 0; continue }
                }
                print line
            }
        ' "$1" 2>/dev/null
        awk '
            /^# Unhandled error between tests$/ {
                line = $0; n = 0
                while (n < 30) {
                    if ((getline nxt) <= 0) { print "scripts: " line; next }
                    n++
                    if (nxt ~ /^error: /) { print "scripts: " line " :: " nxt; next }
                    if (nxt ~ /^# Unhandled error between tests$/) { print "scripts: " line; line = nxt; n = 0; continue }
                }
                print "scripts: " line
            }
        ' "$1" 2>/dev/null
        awk '
            /: ◀ / { n = index($0, ":"); has_groups[substr($0, 1, n - 1)] = 1 }
            /^[^:]+: Exited with code [1-9][0-9]*$/ {
                n = index($0, ":"); pending[substr($0, 1, n - 1)] = $0
            }
            END { for (p in pending) if (!(p in has_groups)) print pending[p] }
        ' "$1" 2>/dev/null
    } | sort -u
}

# crash_group_counts <log>: "<crashed> <pkg>" per package with at least one
# test group — crashed is how many of that package's groups printed a "◀
# <pkg> ..." completion (upstream's package-tests.ts prints this from the
# parent once a group's child process exits, any code — confirmed against
# real package-tests.ts at v0.14.0) with no matching "<pkg>: Ran N tests
# across M files." of its own. A marked crash ("# Unhandled error between
# tests") still finishes its group and prints both the marker and the Ran
# line (confirmed against real bun 1.4.3), so it is never counted here — its
# identity comes from unnamed_failure_packages' marker pairing instead, one
# incident one identity. Only a group whose process died with no trace at
# all (a raw process.exit(), a segfault) leaves its "◀" unpaired.
crash_group_counts() {
    awk '
        /: ◀ / { n = index($0, ":"); groups[substr($0, 1, n - 1)]++ }
        /: Ran [0-9]+ tests? across [0-9]+ files?\./ { n = index($0, ":"); ran[substr($0, 1, n - 1)]++ }
        END { for (p in groups) { c = groups[p] - ran[p]; if (c < 0) c = 0; print c, p } }
    ' "$1" 2>/dev/null
}

# crash_group_regressions <merged_log> <pristine_log>: packages whose
# crash_group_counts() is higher under the merge than pristine already had,
# one per line. A markerless crashed group carries nothing to pair on beyond
# the package it is in, so a per-package count is the best available signal:
# a package whose pristine run already had one such crashed group is not
# re-flagged for having exactly one again, only for having MORE than
# pristine did.
crash_group_regressions() {
    awk '
        # crash_group_counts prints "<count> <pkg>", and <pkg> itself can
        # contain a space (e.g. "@archon/cli test"), so split only on the
        # first one — a plain $1/$2 split would truncate it there.
        {
            sp = index($0, " "); count = substr($0, 1, sp - 1); pkg = substr($0, sp + 1)
        }
        NR == FNR { merge[pkg] = count; next }
        { pristine[pkg] = count }
        END {
            for (p in merge) {
                before = (p in pristine) ? pristine[p] : 0
                if (merge[p] > before) print p
            }
        }
    ' <(crash_group_counts "$1") <(crash_group_counts "$2") | sort
}

# fork_test_delta <worktree> <tag>: per package, the test files the fork's own
# commits add minus those they remove relative to <tag>, as "<pkg> test <n>"
# lines in group_counts' key form (the package's package.json name, then the
# script name). A fork that carries its own tests (credential-endpoint.test.ts
# in @archon/core, v0.18.0) runs that many more groups than pristine; this is
# the only difference expected_group_counts excuses.
fork_test_delta() {
    local wt="$1" tag="$2" dir n name
    git -C "$wt" diff --no-renames --name-status "$tag" HEAD -- packages 2>/dev/null \
        | awk -F'\t' '($1 == "A" || $1 == "D") && $2 ~ /^packages\/[^\/]+\/.*([._])(test|spec)[._][^\/]*$/ {
            split($2, a, "/"); d[a[2]] += ($1 == "A") ? 1 : -1
          }
          END { for (k in d) if (d[k] != 0) print k, d[k] }' \
        | while read -r dir n; do
            name=$(jq -r '.name // empty' "$wt/packages/$dir/package.json" 2>/dev/null)
            [ -n "$name" ] && echo "$name test $n"
        done
}

# expected_group_counts <pristine_log> <worktree> <tag>: group_counts of the
# pristine run, each package moved by fork_test_delta — what the merge must
# match. Sorted like group_counts. Only packages the pristine log ran are
# moved: the test-scripts step's log has no package groups at all, so a fork
# test file under packages/ must not invent one there (v0.18.0: "@archon/core
# test 1" expected from scripts/, "1 new").
expected_group_counts() {
    {
        group_counts "$1" | sed 's/^/G /'
        fork_test_delta "$2" "$3" | sed 's/^/D /'
    } | awk '
        { key = $2 " " $3; if ($1 == "G") g[key] = $4; else d[key] += $4 }
        END { for (k in g) print k, g[k] + d[k] }
    ' | sort
}

# group_counts <log>: how many test groups each package in a `--filter '*'
# test` log ran to completion, one "<count> <package>" line per package,
# sorted by package. Upstream's own per-package runner (package-tests.ts)
# prints one "◀ <pkg> <file> <secs>s" line per completed group and, on a full
# run (no explicit file/group selectors), stops admitting any later group once
# one has failed — which the `test` step's command and its pristine rerun both
# avoid by always passing one (empty, match-everything) selector, putting the
# runner in its "requested" mode, which finishes every group regardless of
# failures. A mismatch here now means the merge and pristine trees genuinely
# discover a different number of test files for a package (added/removed/
# renamed tests), not a truncated run — the two sides are still compared
# merge-vs-pristine, as a second guard against relying on that alone.
# A group counts as run when it printed either its "◀" line or its own "Ran"
# summary: interleaved output can drop one "◀" line from a log whose every
# group reported Ran (v0.14.0 pristine, 2026-11-22), which must not read as
# a different number of groups.
group_counts() {
    awk '
        /: ◀ / { n = index($0, ":"); done_[substr($0, 1, n - 1)]++ }
        /: Ran [0-9]+ tests? across [0-9]+ files?\./ { n = index($0, ":"); ran[substr($0, 1, n - 1)]++ }
        END {
            for (p in done_) { c = done_[p]; if (ran[p] > c) c = ran[p]; print p, c }
            for (p in ran) if (!(p in done_)) print p, ran[p]
        }
    ' "$1" 2>/dev/null | sort
}

# baseline_tests <step> <cmd...>: called after test step <step> failed under the
# merge. Runs the same command on the pristine release tag (a detached worktree,
# $PRISTINE, made once per run) and succeeds when every named failure under the
# merge also fails there — upstream's own tests that do not pass on this host
# (v0.14.0: 4 CLI integration and 6 OpenCode runtime tests) — and the merge
# introduces no new unnamed failure (a crash sharing the step with a named
# failure that happens to match pristine must not hide the crash). A step that
# failed with no named failure at all (a crash, a timeout) is never excused,
# and neither is one where the two sides ran a different number of test groups
# for the same package: some group ran on only one side, so a regression in a
# group the other side never reached would go uncompared. Leaves the merge's
# log in STEP_LOG and the failures new under the merge in TEST_REGRESSIONS;
# PRISTINE_BUILD_FAILED is set if pristine itself could not be built, in which
# case TEST_REGRESSIONS stays empty since nothing was compared.
PRISTINE=""
TEST_REGRESSIONS=""
PRISTINE_BUILD_FAILED=""
EXCUSED_NAMED_FAILURES=""
baseline_tests() {
    local step="$1"; shift
    local merged_log="$STEP_LOG" pristine_log after before after_unnamed before_unnamed new_unnamed new_unnamed_pkgs new_crashed_pkgs
    TEST_REGRESSIONS=""
    PRISTINE_BUILD_FAILED=""
    EXCUSED_NAMED_FAILURES=""
    after=$(test_failures "$merged_log")
    [ -n "$after" ] || return 1
    if [ -z "$PRISTINE" ]; then
        PRISTINE="$WORKTREE_BASE/archon-update-$TAG-pristine"
        git -C "$LIVE_DIR" worktree remove --force "$PRISTINE" 2>/dev/null || rm -rf "$PRISTINE"
        git -C "$LIVE_DIR" worktree prune 2>/dev/null || true
        if ! run_step pristine-checkout "$LIVE_DIR" git worktree add -q --detach "$PRISTINE" "$TAG" \
            || ! run_step pristine-install "$PRISTINE" bun install; then
            PRISTINE_BUILD_FAILED="$STEP_LOG"; STEP_LOG="$merged_log"; return 1
        fi
    fi
    run_step "$step-pristine" "$PRISTINE" "$@"
    pristine_log="$STEP_LOG"
    before=$(test_failures "$pristine_log")
    after_unnamed=$(unnamed_failure_count "$merged_log")
    before_unnamed=$(unnamed_failure_count "$pristine_log")
    STEP_LOG="$merged_log"
    TEST_REGRESSIONS=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' || true)
    EXCUSED_NAMED_FAILURES=$(comm -12 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep -v '^$' || true)
    echo "BASELINE_DEBUG before=[$before] after=[$after] TEST_REGRESSIONS=[$TEST_REGRESSIONS] EXCUSED_NAMED_FAILURES=[$EXCUSED_NAMED_FAILURES]" >&2
    new_unnamed=$(comm -13 <(unnamed_failure_packages "$pristine_log" | tree_relative "$PRISTINE") \
        <(unnamed_failure_packages "$merged_log" | tree_relative "$WORKTREE") | grep -v '^$' || true)
    if [ -n "$new_unnamed" ]; then
        new_unnamed_pkgs=$(printf '%s\n' "$new_unnamed" | sed -E 's/^([^:]+):.*$/\1/' | sort -u)
        TEST_REGRESSIONS="${TEST_REGRESSIONS:+$TEST_REGRESSIONS$'\n'}<unnamed failure(s) under the merge not on pristine $TAG in $(printf '%s' "$new_unnamed_pkgs" | tr '\n' ' ') — see $merged_log>"
    fi
    new_crashed_pkgs=$(crash_group_regressions "$merged_log" "$pristine_log")
    if [ -n "$new_crashed_pkgs" ]; then
        TEST_REGRESSIONS="${TEST_REGRESSIONS:+$TEST_REGRESSIONS$'\n'}<unnamed failure(s) under the merge not on pristine $TAG in $(printf '%s' "$new_crashed_pkgs" | tr '\n' ' ') — see $merged_log>"
    fi
    if [ "$(group_counts "$merged_log")" != "$(expected_group_counts "$pristine_log" "$WORKTREE" "$TAG")" ]; then
        TEST_REGRESSIONS="${TEST_REGRESSIONS:+$TEST_REGRESSIONS$'\n'}<not every test group ran on both sides — merge $merged_log vs pristine $pristine_log>"
    fi
    if [ "$step" = "test-scripts" ] && scripts_log_truncated "$merged_log"; then
        TEST_REGRESSIONS="${TEST_REGRESSIONS:+$TEST_REGRESSIONS$'\n'}<test-scripts exited before its closing summary under the merge — a crash after a named failure, never excused — see $merged_log>"
    fi
    log "$step: $(printf '%s\n' "$after" | grep -c .) named + $after_unnamed unnamed failure(s) under the merge, $(printf '%s\n' "$before" | grep -c .) named + $before_unnamed unnamed on pristine $TAG, $(printf '%s\n' "$TEST_REGRESSIONS" | grep -c .) new"
    [ -z "$TEST_REGRESSIONS" ] && { log "$step: every failure also fails on pristine $TAG — not a regression"; return 0; }
    return 1
}

# scripts_log_truncated <log>: true when a test-scripts log (plain `bun
# test`, no --filter wrapper, so no per-package line to key crash detection
# on the way crash_group_counts does for the `test` step) ends before bun's
# own closing "Ran N tests across M files." line. Real bun always prints that
# line once its own process reaches completion, marked-crash failures
# included (confirmed against bun 1.4.3) — its absence means a raw
# process.exit() or segfault killed the process itself, silently skipping
# every test file after that point. Nothing ran there to compare against
# pristine, so this is never excused by a baseline match, even when every
# named failure reached before the crash matches pristine (see
# baseline_tests, invariant: an unnamed failure sharing a step with a
# pristine-matched named failure must not hide the crash).
scripts_log_truncated() {
    [ -s "$1" ] && ! grep -qE '^Ran [0-9]+ tests? across [0-9]+ files?\.' "$1" 2>/dev/null
}

drop_pristine() {
    [ -n "$PRISTINE" ] || return 0
    git -C "$LIVE_DIR" worktree remove --force "$PRISTINE" 2>/dev/null || rm -rf "$PRISTINE"
    git -C "$LIVE_DIR" worktree prune 2>/dev/null || true
    PRISTINE=""
}

# test_fail_detail: the issue text for a failed test step — the regressions when a
# baseline ran, else every failure, then the log's tail.
test_fail_detail() {
    if [ -n "$TEST_REGRESSIONS" ]; then
        printf 'Failing under the merge and not on pristine %s:\n\n' "$TAG"
        printf '%s\n' "$TEST_REGRESSIONS" | head -n 40 | sed 's/^/    /'
    else
        if [ -n "$PRISTINE_BUILD_FAILED" ]; then
            printf 'Could not build pristine %s to compare against — see %s. Every current failure, not yet compared to pristine:\n\n' \
                "$TAG" "$PRISTINE_BUILD_FAILED"
        fi
        test_failures "$STEP_LOG" | head -n 40 | sed 's/^/    /'
    fi
    echo "TEST_FAIL_DETAIL_BEFORE_STEP_TAIL" >&2
    step_tail
    echo "TEST_FAIL_DETAIL_AFTER_STEP_TAIL" >&2
}

# Newest final release tag on the upstream remote: vX.Y.Z only, semver order.
latest_release_tag() {
    git -C "$LIVE_DIR" ls-remote --tags "$UPSTREAM" 2>/dev/null \
        | sed -n 's|.*[[:space:]]refs/tags/||p' | grep -v '\^{}$' \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1
}

# validate_errors <cli...> -- <dir>: names of workflows `validate workflows`
# reports with ERRORS, one per line; the line "!no-results" when the CLI
# produced no Results: line at all (crashed, unknown flag, ...).
validate_errors() {
    local -a cli=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do cli+=("$1"); shift; done
    shift
    local dir="$1" out
    out=$(cd "$dir" && DEFAULT_AI_ASSISTANT="$VALIDATE_DEFAULT_ASSISTANT" LOG_LEVEL=silent "${cli[@]}" validate workflows --cwd "$dir" 2>&1)
    printf '%s\n' "$out" | grep -q '^Results: ' || { echo '!no-results'; printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /' >&2; }
    # Presence: a required workflow this CLI does not list at all, as
    # "!missing:<name>". Compared before/after like the errors, so one missing
    # under both engines is not new.
    local listed w
    listed=$(printf '%s\n' "$out" | sed -nE 's/^  ([^ ]+) +(ok|WARNINGS|ERRORS)$/\1/p')
    {
        printf '%s\n' "$out" | sed -nE 's/^  ([^ ]+) +ERRORS$/\1/p'
        for w in $REQUIRED_WORKFLOWS; do
            printf '%s\n' "$listed" | grep -qxF -- "$w" || echo "!missing:$w"
        done
    } | LC_ALL=C sort -u
}

# retired_ok <tree>: stdin's validation regressions without "!missing:<name>"
# for a RETIRED_WORKFLOWS name <tree> no longer ships (no <name>.yaml under
# its .archon/workflows): the factory already uses its replacement.
retired_ok() {
    local tree="$1" line w
    while IFS= read -r line; do
        case "$line" in
            '!missing:'*)
                w="${line#!missing:}"
                if [[ " $RETIRED_WORKFLOWS " == *" $w "* ]] \
                        && [ -z "$(find "$tree/.archon/workflows" -name "$w.yaml" -print -quit 2>/dev/null)" ]; then
                    continue
                fi ;;
        esac
        printf '%s\n' "$line"
    done
}

validate_dirs() {
    if [ -n "${ARCHON_UPDATE_VALIDATE_DIRS:-}" ]; then
        printf '%s\n' "$ARCHON_UPDATE_VALIDATE_DIRS" | tr ' ' '\n'
        return
    fi
    local -a projects=()
    load_archon_projects projects
    local p
    for p in "${projects[@]}"; do
        [ -d "$PROJECT_ROOT/$p/.git" ] && echo "$PROJECT_ROOT/$p"
    done
}

health_ok() {  # <expected tag>: HTTP 200 on the server and the CLI naming the tag
    local code version
    code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$HEALTH_URL" 2>/dev/null) || code="000"
    [ "$code" = "200" ] || return 1
    version=$(archon --version 2>/dev/null | head -n 1) || version=""
    case "$version" in *"$1"*) return 0 ;; esac
    return 1
}

wait_healthy() {  # <expected tag>: poll up to HEALTH_TIMEOUT s
    local deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
    while :; do
        health_ok "$1" && return 0
        [ "$(date +%s)" -ge "$deadline" ] && return 1
        sleep 2
    done
}

# swap_live <branch-or-sha> <expected tag>: checkout, install, restart, health.
swap_live() {
    local target="$1" expect="$2"
    if ! run_step "checkout-${expect}" "$LIVE_DIR" git checkout -q "$target"; then return 1; fi
    if ! run_step "install-live-${expect}" "$LIVE_DIR" bun install --frozen-lockfile; then return 1; fi
    if runas_archon; then log "+ sudo -n systemctl restart $SERVICE (runs as archon)"; else log "+ systemctl --user restart $SERVICE"; fi
    if ! runas_serve_restart "$SERVICE"; then log "  restart failed"; return 1; fi
    if wait_healthy "$expect"; then
        log "  healthy: $HEALTH_URL → 200, $(archon --version 2>/dev/null | head -n 1)"
        return 0
    fi
    log "  not healthy after ${HEALTH_TIMEOUT}s: HTTP $(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$HEALTH_URL" 2>/dev/null || echo 000), $(archon --version 2>/dev/null | head -n 1 || echo 'archon --version failed')"
    return 1
}

# plugin_cli <args...>: `archon plugin <args>` for the user whose engine runs
# the factory. The archon user's wrapper has no `plugin` verb, so under
# ARCHON_RUN_AS=archon this runs as archon directly, with the confinement the
# wrapper gives its verbs (no_new_privs, a fresh environment) and archon's own
# PATH: its archon is the live checkout's CLI. A plugin install runs the
# plugin's code as archon.
plugin_cli() {
    if runas_archon; then
        timeout "$SMOKE_TIMEOUT" sudo -n -u "$ARCHON_AS_USER" setpriv --no-new-privs -- env -i \
            HOME="$ARCHON_USER_HOME" USER="$ARCHON_AS_USER" LOGNAME="$ARCHON_AS_USER" LANG=C.UTF-8 \
            PATH="$ARCHON_USER_HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin" archon plugin "$@"
    else
        timeout "$SMOKE_TIMEOUT" archon plugin "$@"
    fi
}

# ensure_plugins <tag>: every REQUIRED_PLUGINS id at <tag>. `update` refuses a
# plugin that is not installed and `add` one that is, so a refused update
# naming that is retried as an add. On failure STEP_LOG is the first failed
# plugin's log, whatever the later plugins did.
ensure_plugins() {
    local tag="$1" id failed_log=""
    for id in $REQUIRED_PLUGINS; do
        run_step "plugin-${id##*/}-$tag" / plugin_cli update "$id@$tag" && continue
        grep -q 'is not installed' "$STEP_LOG" \
            && run_step "plugin-${id##*/}-$tag-add" / plugin_cli add "$id@$tag" && continue
        [ -n "$failed_log" ] || failed_log="$STEP_LOG"
    done
    [ -z "$failed_log" ] && return 0
    STEP_LOG="$failed_log"
    return 1
}

# forge_ready <tag>: the plugins at <tag>, then archon-forge-check, the read-only
# workflow whose one node is the forge check every ship run starts with: a
# forge metadata read and a pr.view, with the env and credentials a cron
# launch gets. ARCHON_QUOTA_OVERRIDE: it spends no Claude tokens, so a quota
# hold must not fail a good engine.
forge_ready() {
    local how
    ensure_plugins "$1" || return 1
    if [ -n "$(find "$LIVE_DIR/.archon/workflows" -name archon-forge-check.yaml -print -quit 2>/dev/null)" ]; then
        how=archon-forge-check
        run_step smoke-forge "$SMOKE_DIR" env ARCHON_QUOTA_OVERRIDE=1 timeout "$SMOKE_TIMEOUT" \
            archon workflow run archon-forge-check --cwd "$SMOKE_DIR" "archon-update $1: forge smoke check" || return 1
    else
        # v0.15+: the check is a command. Under ARCHON_RUN_AS=archon `archon` is the
        # shim, and the wrapper's forge-check verb holds the request.
        how="archon forge check"
        if runas_archon; then
            run_step smoke-forge "$SMOKE_DIR" timeout "$SMOKE_TIMEOUT" archon forge-check --cwd "$SMOKE_DIR" || return 1
        else
            # "remote" is a git remote URL in v0.15+, not a remote name (forge.md).
            local url
            url=$(git -C "$SMOKE_DIR" remote get-url origin 2>/dev/null) \
                && [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
                || { log "ERROR: origin of $SMOKE_DIR is not a plain https://github.com/<owner>/<repo> URL"; return 1; }
            run_step smoke-forge "$SMOKE_DIR" timeout "$SMOKE_TIMEOUT" archon forge check --json \
                --data "{\"remote\":\"$url\",\"operations\":[\"pr.view\",\"pr.create\",\"pr.merge\"]}" || return 1
        fi
    fi
    log "forge: $REQUIRED_PLUGINS at $1 and $how in $SMOKE_DIR passed"
}

# ---------------------------------------------------------------------------
mkdir -p "$STATE_DIR" "$LOG_DIR"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "another archon-update run holds $LOCK_FILE — exiting"
    exit 0
fi
log "=== archon update start${RETRY_DEFERRED:+ (retrying a deferred update)} ==="

if [ ! -d "$LIVE_DIR/.git" ] || ! git -C "$LIVE_DIR" remote get-url "$UPSTREAM" >/dev/null 2>&1; then
    log "ERROR: $LIVE_DIR is not a git checkout with a '$UPSTREAM' remote"
    write_status failed failed live-checkout
    notify "Archon update FAILED: live-checkout" "$LIVE_DIR is not a git checkout with a '$UPSTREAM' remote. See $LOG_DIR/archon-update.log." high warning
    exit 1
fi

# --- 1. decide --------------------------------------------------------------
CURRENT=$(git -C "$LIVE_DIR" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null) || CURRENT=""
LIVE_SHA=$(git -C "$LIVE_DIR" rev-parse HEAD 2>/dev/null)
LIVE_BRANCH=$(git -C "$LIVE_DIR" branch --show-current 2>/dev/null)
if [ -z "$CURRENT" ]; then
    log "ERROR: no release tag in the history of $LIVE_DIR HEAD ($LIVE_SHA)"
    write_status failed failed current-tag
    notify "Archon update FAILED: current-tag" "git describe found no vX.Y.Z tag in $LIVE_DIR's history. See $LOG_DIR/archon-update.log." high warning
    exit 1
fi
LATEST=$(latest_release_tag)
if [ -z "$LATEST" ]; then
    log "ERROR: could not list release tags on $UPSTREAM ($(git -C "$LIVE_DIR" remote get-url "$UPSTREAM"))"
    write_status failed failed upstream-tags
    notify "Archon update FAILED: upstream-tags" "git ls-remote --tags $UPSTREAM returned no vX.Y.Z tags. See $LOG_DIR/archon-update.log." high warning
    exit 1
fi
log "live: $LIVE_DIR at $LIVE_SHA (${LIVE_BRANCH:-detached}), base release $CURRENT; upstream newest release $LATEST"
close_superseded_issues "$CURRENT" "superseded: Archon is already on $CURRENT"
if [ "$(printf '%s\n%s\n' "$CURRENT" "$LATEST" | sort -V | tail -n 1)" = "$CURRENT" ]; then
    log "current $CURRENT — nothing to do"
    write_status ok noop
    log "=== archon update done (no-op) ==="
    exit 0
fi
TAG="$LATEST"
BRANCH="upstream-sync-${TAG#v}"
WORKTREE="$WORKTREE_BASE/archon-update-$TAG"
log "update available: $CURRENT → $TAG (branch $BRANCH, worktree $WORKTREE)"

# --- 2. guard ---------------------------------------------------------------
archon_runs_snapshot
if ! archon_runs_known; then
    log "cannot list archon runs this tick — deferring the update"
    write_status ok deferred
    exit 0
fi
running=$(awk -F'\t' '$2 == "running" { print $1 " (" $3 ")" }' "$ARCHON_RUNS_SNAPSHOT" | tr '\n' ' ')
paused=$(awk -F'\t' '$2 == "paused"' "$ARCHON_RUNS_SNAPSHOT" | grep -c '' || true)
if [ -n "$running" ]; then
    log "archon run(s) active: $running— deferring the update"
    write_status ok deferred
    exit 0
fi
if pgrep -f 'archon workflow run|cli\.ts workflow run' >/dev/null 2>&1; then
    log "an 'archon workflow run' process is alive — deferring the update"
    write_status ok deferred
    exit 0
fi
[ "${paused:-0}" -gt 0 ] && log "$paused paused run(s) — durable waits, the restarted server resumes them"

# --- 3. worktree + merge -------------------------------------------------------
if [ -z "$LIVE_BRANCH" ]; then
    log "ERROR: $LIVE_DIR is detached at $LIVE_SHA — refusing to branch from it"
    write_status failed failed live-detached
    notify "Archon update FAILED: live-detached" "$LIVE_DIR is detached at $LIVE_SHA; put it back on its upstream-sync-* branch. See $LOG_DIR/archon-update.log." high warning
    exit 1
fi
if [ "$LIVE_BRANCH" = "$BRANCH" ]; then
    log "ERROR: $LIVE_DIR is on $BRANCH but describes as $CURRENT — a previous swap did not finish?"
    write_status failed failed live-branch
    notify "Archon update FAILED: live-branch" "$LIVE_DIR is already on $BRANCH but its base release is $CURRENT. See $LOG_DIR/archon-update.log." high warning
    exit 1
fi
log "+ git fetch --no-tags $UPSTREAM refs/tags/$TAG:refs/tags/$TAG"
if ! git -C "$LIVE_DIR" fetch -q --no-tags "$UPSTREAM" "refs/tags/$TAG:refs/tags/$TAG" 2>&1 | sed 's/^/    /'; then
    fail_run fetch-tag "could not fetch tag $TAG from $UPSTREAM" "git fetch --no-tags $UPSTREAM refs/tags/$TAG:refs/tags/$TAG failed in $LIVE_DIR."
fi
# Leftovers of an earlier attempt at the same tag (a kept worktree, or the
# branch after a rollback): start clean, the branch is machine-made.
if [ -d "$WORKTREE" ]; then
    log "removing leftover worktree $WORKTREE from an earlier attempt"
    git -C "$LIVE_DIR" worktree remove --force "$WORKTREE" 2>/dev/null || rm -rf "$WORKTREE"
fi
git -C "$LIVE_DIR" worktree prune 2>/dev/null || true
if git -C "$LIVE_DIR" show-ref --verify --quiet "refs/heads/$BRANCH"; then
    log "deleting leftover local branch $BRANCH from an earlier attempt"
    git -C "$LIVE_DIR" branch -q -D "$BRANCH" 2>&1 | sed 's/^/    /'
fi
mkdir -p "$WORKTREE_BASE"

# A hand-resolved merge pushed to the fork as $BRANCH is adopted instead of
# re-merged (header, step 3). The fetch writes one remote-tracking ref.
ROLLED_BACK_FILE="$STATE_DIR/archon-update-rolled-back-$TAG"
ADOPT_SHA=""
remote_sha=$(git -C "$LIVE_DIR" ls-remote --heads "$ORIGIN" "refs/heads/$BRANCH" 2>/dev/null | awk 'NR == 1 { print $1 }')
if [ -n "$remote_sha" ]; then
    if [ "$(cat "$ROLLED_BACK_FILE" 2>/dev/null)" = "$remote_sha" ]; then
        fail_run adopt "$ORIGIN/$BRANCH is the build that was rolled back" \
            "$ORIGIN/$BRANCH is still at $remote_sha, which failed the health or forge check after the swap and was rolled back. Push a fixed commit to $BRANCH on $ORIGIN, or delete that branch there to go back to merging $TAG."
    fi
    log "+ git fetch --no-tags $ORIGIN refs/heads/$BRANCH:refs/remotes/$ORIGIN/$BRANCH"
    if ! git -C "$LIVE_DIR" fetch -q --no-tags "$ORIGIN" "+refs/heads/$BRANCH:refs/remotes/$ORIGIN/$BRANCH" 2>&1 | sed 's/^/    /'; then
        fail_run adopt "could not fetch $BRANCH from $ORIGIN" "git fetch $ORIGIN refs/heads/$BRANCH failed in $LIVE_DIR."
    fi
    if ! git -C "$LIVE_DIR" merge-base --is-ancestor "$TAG" "$remote_sha" 2>/dev/null \
        || ! git -C "$LIVE_DIR" merge-base --is-ancestor "$LIVE_SHA" "$remote_sha" 2>/dev/null; then
        fail_run adopt "$ORIGIN/$BRANCH exists but does not contain both $TAG and the live HEAD" \
            "$ORIGIN/$BRANCH ($remote_sha) must descend from $TAG and from $LIVE_BRANCH ($LIVE_SHA) to be adopted. Merge $LIVE_BRANCH into it, or delete it on $ORIGIN to go back to merging $TAG."
    fi
    ADOPT_SHA="$remote_sha"
fi

if [ -n "$ADOPT_SHA" ]; then
    log "adopting the hand-resolved $ORIGIN/$BRANCH at $ADOPT_SHA (contains $TAG and $LIVE_SHA) — merge skipped"
    log "+ git worktree add -b $BRANCH $WORKTREE $ADOPT_SHA"
    if ! git -C "$LIVE_DIR" worktree add -q -b "$BRANCH" "$WORKTREE" "$ADOPT_SHA" 2>&1 | sed 's/^/    /'; then
        fail_run worktree "could not create worktree $WORKTREE" "git worktree add -b $BRANCH $WORKTREE $ADOPT_SHA failed."
    fi
else
log "+ git worktree add -b $BRANCH $WORKTREE $LIVE_BRANCH"
if ! git -C "$LIVE_DIR" worktree add -q -b "$BRANCH" "$WORKTREE" "$LIVE_BRANCH" 2>&1 | sed 's/^/    /'; then
    fail_run worktree "could not create worktree $WORKTREE" "git worktree add -b $BRANCH $WORKTREE $LIVE_BRANCH failed."
fi

log "+ git merge --no-edit $TAG (in $WORKTREE)"
if ! git -C "$WORKTREE" merge --no-edit "$TAG" > "$LOG_DIR/archon-update-$TAG-merge.log" 2>&1; then
    conflicts=$(git -C "$WORKTREE" diff --name-only --diff-filter=U 2>/dev/null)
    tail -n 20 "$LOG_DIR/archon-update-$TAG-merge.log" | sed 's/^/    /'
    git -C "$WORKTREE" merge --abort 2>/dev/null || true
    git -C "$LIVE_DIR" worktree remove --force "$WORKTREE" 2>/dev/null || rm -rf "$WORKTREE"
    git -C "$LIVE_DIR" branch -q -D "$BRANCH" 2>/dev/null || true
    log "conflicting files: $(printf '%s' "$conflicts" | tr '\n' ' ')"
    # shellcheck disable=SC2016  # the ``` fences are issue markdown, not shell
    fail_run merge "merge conflicts" \
        "$(printf 'Conflicting files:\n\n```\n%s\n```\n\nResolve by hand, push the result to the fork under the same branch name, then run ops/cron/archon-update.sh (or wait for Sunday): it adopts %s/%s instead of merging again and does the rest (prove, push, swap, health, rollback).\n\n```\ncd %s && git worktree add -b %s <dir> %s\ncd <dir> && git merge %s   # resolve, commit\nbun install && bun run type-check && git push -u %s %s\ngit -C %s worktree remove <dir> && git -C %s branch -D %s\n```' \
            "${conflicts:-(none listed — see the merge log)}" "$ORIGIN" "$BRANCH" "$LIVE_DIR" "$BRANCH" "$LIVE_BRANCH" "$TAG" "$ORIGIN" "$BRANCH" "$LIVE_DIR" "$LIVE_DIR" "$BRANCH")"
fi
log "merged $TAG into $BRANCH: $(git -C "$WORKTREE" rev-parse --short HEAD)"
fi

# --- 4. prove it ---------------------------------------------------------------
WORKTREE_KEPT="$WORKTREE"
if ! run_step install "$WORKTREE" bun install; then
    fail_run bun-install "bun install failed after the merge" "$(step_tail)"
fi
if [ -n "$(git -C "$WORKTREE" status --porcelain -- bun.lock 2>/dev/null)" ]; then
    git -C "$WORKTREE" add bun.lock
    git -C "$WORKTREE" commit -q -m "chore: refresh bun.lock after merging $TAG" 2>&1 | sed 's/^/    /'
    log "bun.lock changed by bun install — committed"
fi
if ! run_step type-check "$WORKTREE" bun run type-check; then
    fail_run type-check "bun run type-check failed" "$(step_tail)"
fi
# The trailing '' is a match-everything selector forwarded to every package's
# test script (package-tests.ts): it puts the runner in "requested" mode, which
# runs every test group to completion instead of stopping at the first failing
# group the way a selector-less full run does. Without it, a failure early in
# a package's group order would hide every later group from both this run and
# the pristine rerun below, so a real regression in one of those later groups
# would never show up in either log to compare.
if ! run_step test "$WORKTREE" bun --filter '*' test '' && ! baseline_tests test bun --filter '*' test ''; then
    drop_pristine
    fail_run test "package tests failed" "$(test_fail_detail)"
fi
# --timeout: from v0.12.0 nine scripts/ tests drive the TypeScript compiler and take
# 5.5-6.5 s each on this box, so bun's 5 s default fails them (they pass at 30 s;
# pristine v0.12.1 fails the same nine at 5 s).
if ! run_step test-scripts "$WORKTREE" bun test --timeout 30000 ./scripts/ \
    && ! baseline_tests test-scripts bun test --timeout 30000 ./scripts/; then
    drop_pristine
    fail_run test-scripts "scripts/ tests failed" "$(test_fail_detail)"
fi
drop_pristine
# EXCUSED_NAMED_FAILURES is scoped to the test/test-scripts steps above —
# both have now either passed or excused every named failure (any
# non-excused failure already exited via fail_run, above). Clearing it here,
# not inside drop_pristine itself, matters: drop_pristine also runs ahead of
# fail_run's own test_fail_detail() in the two branches above, and clearing
# it there would blank the step's own excused-failure filtering before
# test_fail_detail ever reads it. A later step's own step_tail
# (generate-bundled, push, the forge-check rollback) must never filter its
# raw log through these two steps' excused names.
EXCUSED_NAMED_FAILURES=""
if grep -q '"generate:bundled"' "$WORKTREE/package.json" 2>/dev/null; then
    if ! run_step generate-bundled "$WORKTREE" bun run generate:bundled; then
        fail_run generate-bundled "bun run generate:bundled failed" "$(step_tail)"
    fi
    # -u: tracked files only; the test suite leaves untracked scratch behind.
    if [ -n "$(git -C "$WORKTREE" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
        git -C "$WORKTREE" add -u
        git -C "$WORKTREE" commit -q -m "post-merge: regenerate bundled defaults for $TAG" 2>&1 | sed 's/^/    /'
        log "bundled defaults changed — committed $(git -C "$WORKTREE" rev-parse --short HEAD)"
    else
        log "bundled defaults unchanged"
    fi
else
    log "no generate:bundled script in package.json — skipped"
fi

new_cli=(bun "$WORKTREE/packages/cli/src/cli.ts")
# The baseline is the live engine's static check. Under ARCHON_RUN_AS=archon
# plain `archon` is the factory user's wrapper, which only knows project roots
# (and maps them to its own clones), so read the live checkout directly here —
# as asiri, exactly what `archon` resolved to before the cutover.
live_cli=(archon)
runas_archon && live_cli=(bun "$LIVE_DIR/packages/cli/src/cli.ts")
regressions=""
while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    before=$(validate_errors "${live_cli[@]}" -- "$dir" 2>/dev/null)
    after=$(validate_errors "${new_cli[@]}" -- "$dir")
    newly=$(comm -13 <(printf '%s\n' "$before" | sort -u) <(printf '%s\n' "$after" | sort -u) | grep -v '^$' | retired_ok "$WORKTREE" || true)
    log "validate $dir: errors before [$(printf '%s' "$before" | tr '\n' ' ')] after [$(printf '%s' "$after" | tr '\n' ' ')]"
    [ -n "$newly" ] && regressions="$regressions$dir: $(printf '%s' "$newly" | tr '\n' ' ')"$'\n'
done < <(validate_dirs; echo "$WORKTREE")
if [ -n "$regressions" ]; then
    printf '%s' "$regressions" | sed 's/^/    /'
    # shellcheck disable=SC2016
    fail_run validate "workflow validation regressed under $TAG" "$(printf 'Workflows that validate under the live CLI but error under %s:\n\n```\n%s```' "$TAG" "$regressions")"
fi
log "validation: no new errors under $TAG"

# --- 5. swap ------------------------------------------------------------------
if ! run_step push "$WORKTREE" git push -q -u "$ORIGIN" "$BRANCH"; then
    fail_run push "could not push $BRANCH to $ORIGIN (a diverged $BRANCH already there from an earlier attempt?)" "$(step_tail)"
fi
log "pushed $BRANCH to $ORIGIN"
WORKTREE_KEPT=""
git -C "$LIVE_DIR" worktree remove --force "$WORKTREE" 2>/dev/null || rm -rf "$WORKTREE"
git -C "$LIVE_DIR" worktree prune 2>/dev/null || true
printf 'previous_sha=%s\nprevious_branch=%s\nnew_branch=%s\nrecorded=%s\n' \
    "$LIVE_SHA" "$LIVE_BRANCH" "$BRANCH" "$(date +%s)" > "$PREVIOUS_FILE"
log "swapping $LIVE_DIR: $LIVE_BRANCH ($LIVE_SHA) → $BRANCH (rollback record: $PREVIOUS_FILE)"
ROLLBACK_STEP=health
ROLLBACK_WHY="failed the health check after the swap"
ROLLBACK_TITLE="unhealthy after swap, rolled back"
ROLLBACK_DETAIL="archon-update.sh swapped $LIVE_DIR to $BRANCH ($TAG) but $SERVICE did not answer 200 on $HEALTH_URL with \`archon --version\` naming $TAG within ${HEALTH_TIMEOUT}s."
if swap_live "$BRANCH" "$TAG"; then
    if forge_ready "$TAG"; then
        write_status ok updated
        close_superseded_issues "$TAG" "superseded: Archon is now on $TAG"
        notify "Archon updated $CURRENT → $TAG" \
            "$LIVE_DIR is on $BRANCH ($(git -C "$LIVE_DIR" rev-parse --short HEAD)), $SERVICE healthy, forge check passed. Previous: $LIVE_BRANCH @ ${LIVE_SHA:0:12} ($PREVIOUS_FILE)." \
            default rocket
        log "=== archon update done ($CURRENT → $TAG) ==="
        exit 0
    fi
    ROLLBACK_STEP=forge
    ROLLBACK_WHY="could not reach the forge after the swap"
    ROLLBACK_TITLE="forge check failed after swap, rolled back"
    ROLLBACK_DETAIL="$(printf '%s\n\n%s' \
        "archon-update.sh swapped $LIVE_DIR to $BRANCH ($TAG) and $SERVICE answered healthy, but installing $REQUIRED_PLUGINS at $TAG or running archon-forge-check in $SMOKE_DIR failed. The failing step's log, $STEP_LOG on $(hostname):" \
        "$(step_tail)")"
fi

log "ERROR: $BRANCH ${ROLLBACK_WHY} — rolling back to $LIVE_BRANCH ($LIVE_SHA)"
NEW_SHA=$(git -C "$LIVE_DIR" rev-parse "$BRANCH" 2>/dev/null)
[ -n "$NEW_SHA" ] && printf '%s\n' "$NEW_SHA" > "$ROLLED_BACK_FILE"
if swap_live "$LIVE_BRANCH" "$CURRENT" || swap_live "$LIVE_SHA" "$CURRENT"; then
    repin_note=""
    if [ "$ROLLBACK_STEP" = forge ] && ! ensure_plugins "$CURRENT"; then
        repin_note=" Re-pinning $REQUIRED_PLUGINS at $CURRENT failed — see the log."
    fi
    write_status failed failed "${ROLLBACK_STEP}-rolled-back"
    notify "Archon update rolled back" \
        "$TAG ${ROLLBACK_WHY}; $LIVE_DIR is back on $LIVE_BRANCH @ ${LIVE_SHA:0:12} and healthy.${repin_note} Branch $BRANCH stays on $ORIGIN. See $LOG_DIR/archon-update.log." \
        high rewind
    file_issue "Upstream $TAG: ${ROLLBACK_TITLE}" \
        "$(printf '%s\n\n%s\n\nRunbook: %s\nLog: %s/archon-update.log on %s\n' \
            "$ROLLBACK_DETAIL" \
            "Rolled back to $LIVE_BRANCH @ $LIVE_SHA (healthy).${repin_note} The merged branch is pushed to $ORIGIN as $BRANCH for inspection; delete it there before the next automatic attempt, or finish the upgrade by hand." \
            "$RUNBOOK" "$LOG_DIR" "$(hostname)")"
    log "=== archon update FAILED: rolled back to $LIVE_BRANCH ==="
    exit 1
fi
write_status failed failed health-rollback-failed
notify "Archon DOWN: update rollback failed" \
    "$TAG ${ROLLBACK_WHY} and rolling $LIVE_DIR back to $LIVE_BRANCH @ ${LIVE_SHA:0:12} did not come back healthy either. $SERVICE needs a human now. See $LOG_DIR/archon-update.log." \
    urgent rotating_light
log "=== archon update FAILED: rollback did not restore health ==="
exit 1
