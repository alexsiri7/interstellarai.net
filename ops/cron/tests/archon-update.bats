#!/usr/bin/env bats
# End-to-end tests for ops/cron/archon-update.sh against a fixture of real git
# repos — a bare "upstream" with release tags, a bare "origin" (the fork) and
# a "live" clone on upstream-sync-0.10 with one factory commit on top — and
# stubs for bun, archon, systemctl, curl (ntfy + health), gh and pgrep.
#
# Run: bunx bats ops/cron/tests/archon-update.bats

setup() {
    export T="$BATS_TMPDIR/archon-update-$$"
    rm -rf "$T"
    mkdir -p "$T/bin" "$T/state" "$T/logs" "$T/home" "$T/wt" "$T/projects"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    SCRIPT="$CRON_DIR/archon-update.sh"
    export PATH="$T/bin:$PATH"
    export HOME="$T/home"
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
    export GIT_CONFIG_GLOBAL="$T/gitconfig"
    printf '[init]\n\tdefaultBranch = main\n[advice]\n\tdetachedHead = false\n' > "$GIT_CONFIG_GLOBAL"

    export ARCHON_LIVE_DIR="$T/live"
    export ARCHON_WORKTREE_BASE="$T/wt"
    export ARCHON_UPDATE_STATE_DIR="$T/state"
    export ARCHON_CRON_LOG_DIR="$T/logs"
    export ARCHON_CRON_SECRETS="$T/secrets.env"
    echo 'NTFY_TOPIC=test-topic' > "$T/secrets.env"
    export ARCHON_UPDATE_VALIDATE_DIRS="$T/projects/reli"
    export ARCHON_UPDATE_HEALTH_TIMEOUT=4
    export ARCHON_RUNS_SNAPSHOT="$T/runs-snapshot"
    export ARCHON_UPDATE_ISSUE_REPO="alexsiri7/Archon"
    export ARCHON_UPDATE_REQUIRED_WORKFLOWS="archon-architect archon-ship"   # what validate-report lists
    export ARCHON_UPDATE_SMOKE_DIR="$T/projects/reli"

    export NTFY_LOG="$T/ntfy"            # "<title> | <body>" per ntfy
    export BUN_ARGV="$T/bun-argv"        # every bun invocation: "<cwd> :: <args>"
    export GH_ARGV="$T/gh-argv"
    export SYSTEMCTL_ARGV="$T/systemctl-argv"
    export ARCHON_ARGV="$T/archon-argv"  # every archon plugin / workflow run call
    export STUB_TYPECHECK_RC=0
    export STUB_TEST_FAIL=""             # name of a test that fails under the new tree
    export STUB_TEST_FAIL_PRISTINE=""    # name of a test that fails on the pristine release tag
    export STUB_TEST_CRASH=""            # non-empty: an unnamed failure (crash) under the new tree
    export STUB_TEST_CRASH_PRISTINE=""   # non-empty: an unnamed failure (crash) on the pristine release tag
    export STUB_TEST_SILENT_CRASH=""          # non-empty: an unrelated package exits non-zero with no summary at all, under the new tree
    export STUB_TEST_SILENT_CRASH_PRISTINE="" # same, on the pristine release tag
    export STUB_TEST_SAME_PKG_SILENT_CRASH=""          # count: this many groups of the SAME package as STUB_TEST_FAIL/
                                                        # STUB_TEST_CRASH also exit non-zero with no summary of their own,
                                                        # alongside that package's other, normal groups — models some of one
                                                        # package's groups crashing silently while its siblings finish and
                                                        # print their own summaries, under the new tree
    export STUB_TEST_SAME_PKG_SILENT_CRASH_PRISTINE="" # same, on the pristine release tag
    export STUB_TEST_GROUPS=2            # total package-test-runner groups, under the new tree
    export STUB_TEST_GROUPS_PRISTINE=2   # same, on the pristine release tag
    export STUB_TEST_FAIL_GROUP=""          # group index (1-based) STUB_TEST_FAIL occurs in; default: the last group
    export STUB_TEST_FAIL_GROUP_PRISTINE="" # same, for STUB_TEST_FAIL_PRISTINE
    export STUB_TEST_HIDDEN_FAIL=""          # name of a test that only fails in a group after STUB_TEST_FAIL_GROUP — reached
                                              # only when the real archon-update.sh invocation is run in "requested" mode
                                              # (an explicit selector forwarded to package-tests.ts), not on a selector-less
                                              # full run, which stops admitting groups once STUB_TEST_FAIL_GROUP fails
    export STUB_TEST_HIDDEN_FAIL_PRISTINE="" # same, on the pristine release tag
    export STUB_TEST_HIDDEN_FAIL_GROUP=""          # group index (1-based) STUB_TEST_HIDDEN_FAIL occurs in; default: the last group
    export STUB_TEST_HIDDEN_FAIL_GROUP_PRISTINE="" # same, for STUB_TEST_HIDDEN_FAIL_PRISTINE
    export STUB_SCRIPTS_FAIL=""          # name of a scripts/ test that fails under the new tree
    export STUB_SCRIPTS_FAIL_PRISTINE="" # name of a scripts/ test that fails on the pristine release tag
    export STUB_SCRIPTS_CRASH=""          # non-empty: an unnamed failure (crash) in the test-scripts step under the new tree —
                                           # plain `bun test`, with no --filter wrapper and so no package prefix on any line
    export STUB_SCRIPTS_CRASH_PRISTINE="" # same, on the pristine release tag
    export STUB_SCRIPTS_SILENT_CRASH=""          # non-empty: the test-scripts process dies mid-run (process.exit, a segfault)
                                                  # under the new tree, with no marker and no closing "Ran N tests..." summary —
                                                  # every scripts/ file after that point never runs
    export STUB_SCRIPTS_SILENT_CRASH_PRISTINE="" # same, on the pristine release tag
    export STUB_VALIDATE_NEW_ERROR=""    # workflow that errors only under the new CLI
    export STUB_VALIDATE_NEW_DROP=""     # workflow the new CLI no longer lists
    export STUB_GENERATE_CHANGE=0        # 1: generate:bundled rewrites the generated file
    export STUB_GENERATE_FAIL=""         # non-empty: generate:bundled exits 1, printing this text
    export STUB_BUN_LOCK_CHANGE=0        # 1: bun install (unfrozen) rewrites bun.lock
    export STUB_HEALTH_FAIL_VERSION=""   # live VERSION for which the health URL answers 500
    export STUB_FORGE_FAIL_VERSION=""    # live VERSION for which archon-forge-check fails
    export STUB_PLUGIN_NOT_INSTALLED=0   # 1: `archon plugin update` refuses, the plugin is not installed
    export STUB_PLUGIN_UPDATE_FAIL=""    # glob: `archon plugin update <id@tag>` matching it fails outright
    export STUB_ARCHON_RUNNING=""        # workflow_name of a running run in the listing
    export STUB_ARCHON_RUNS_FAIL=0       # 1: the run listing is unreadable
    export STUB_PGREP_HIT=0
    export STUB_GH_CLOSE_FAIL=""         # issue URL whose `gh issue close` fails
    export STUB_PRISTINE_INSTALL_FAIL=0  # 1: `bun install` fails in the pristine worktree only

    write_stubs
    build_repos
}

teardown() {
    rm -rf "$T"
}

write_stubs() {
    # A validate report in the CLI's shape: one pre-existing error, always.
    cat > "$T/bin/validate-report" <<'STUB'
#!/usr/bin/env bash
# $1 = dir, $2 = extra erroring workflow (optional), $3 = workflow not listed (optional)
echo
echo "Validating workflows in $1"
echo
[ "${3:-}" = archon-architect ] || echo "  archon-architect                         ok"
echo "  archon-smart-pr-review                   ERRORS"
echo "    ERROR [mcp] Node 'notify': MCP config file not found: '.archon/mcp/ntfy.json'"
[ -n "${2:-}" ] && printf '  %-40s ERRORS\n    ERROR [schema] stub\n' "$2"
echo "  archon-ship                              ok"
echo
echo "Results: 36 valid, 1 with errors, 8 with warnings"
STUB
    cat > "$T/bin/bun" <<'STUB'
#!/usr/bin/env bash
echo "$PWD :: $*" >> "$BUN_ARGV"
case "$*" in
    "install"|"install --frozen-lockfile")
        case "$PWD" in
            *-pristine) [ "$STUB_PRISTINE_INSTALL_FAIL" = 1 ] && { echo "stub: bun install failed in pristine worktree" >&2; exit 1; } ;;
        esac
        mkdir -p node_modules
        if [ "$STUB_BUN_LOCK_CHANGE" = 1 ] && [ "$*" = "install" ]; then echo "# resolved by stub" >> bun.lock; fi
        exit 0 ;;
    "run type-check")
        echo "@archon/cli type-check: Exited with code $STUB_TYPECHECK_RC"; exit "$STUB_TYPECHECK_RC" ;;
    "--filter * test"|"--filter * test "*)
        # A trailing (possibly empty) extra arg puts the real package-tests.ts in
        # "requested" mode, which runs every group to completion. No extra arg models
        # a selector-less full run, which stops admitting groups once one fails.
        forced=0; case "$*" in "--filter * test "*) forced=1 ;; esac
        # Independent default timings on each side (not one shared literal): two
        # separate process runs essentially never report identical millisecond
        # timings, so a bats case that hard-codes the same one on both sides could
        # pass with or without test_failures()'s timing-strip actually running.
        timing="5000.00ms"; groups="$STUB_TEST_GROUPS"; fail="$STUB_TEST_FAIL"; fail_group="${STUB_TEST_FAIL_GROUP:-$groups}"
        hidden="$STUB_TEST_HIDDEN_FAIL"; hidden_group="${STUB_TEST_HIDDEN_FAIL_GROUP:-$groups}"
        crash="$STUB_TEST_CRASH"; silent="$STUB_TEST_SILENT_CRASH"; same_pkg_silent="$STUB_TEST_SAME_PKG_SILENT_CRASH"
        case "$PWD" in *-pristine)
            timing="6500.00ms"; groups="$STUB_TEST_GROUPS_PRISTINE"; fail="$STUB_TEST_FAIL_PRISTINE"
            fail_group="${STUB_TEST_FAIL_GROUP_PRISTINE:-$groups}"
            hidden="$STUB_TEST_HIDDEN_FAIL_PRISTINE"
            hidden_group="${STUB_TEST_HIDDEN_FAIL_GROUP_PRISTINE:-$groups}"
            crash="$STUB_TEST_CRASH_PRISTINE"; silent="$STUB_TEST_SILENT_CRASH_PRISTINE"
            same_pkg_silent="$STUB_TEST_SAME_PKG_SILENT_CRASH_PRISTINE" ;;
        esac
        print_to="$groups"
        if [ "$forced" = 0 ] && [ -n "$fail" ] && [ "$fail_group" -lt "$print_to" ]; then print_to="$fail_group"; fi
        echo "@archon/cli test: (pass) something [1.00ms]"
        i=1
        while [ "$i" -le "$print_to" ]; do
            echo "@archon/cli test: ◀ @archon/cli group-$i.test.ts 0.1s"
            i=$((i+1))
        done
        nfail=0
        if [ -n "$fail" ] && [ "$fail_group" -le "$print_to" ]; then
            echo "@archon/cli test: (fail) $fail [$timing]"; nfail=$((nfail+1))
        fi
        if [ -n "$hidden" ] && [ "$forced" = 1 ] && [ "$hidden_group" -le "$print_to" ]; then
            echo "@archon/cli test: (fail) $hidden [$timing]"; nfail=$((nfail+1))
        fi
        if [ -n "$crash" ]; then
            # Mirrors real bun 1.4.3: the line right after the marker is always
            # the "---" separator, then source context, THEN the "error: " line
            # — never the error text itself immediately after the marker. A
            # fixture that put "error: $crash" right after the marker (as this
            # one used to) would pass even against code that paired the marker
            # with the literal next line instead of the actual error line.
            echo "@archon/cli test: "
            echo "@archon/cli test: # Unhandled error between tests"
            echo "@archon/cli test: -------------------------------"
            echo "@archon/cli test: 1 | throw new Error(\"...\");"
            echo "@archon/cli test:               ^"
            echo "@archon/cli test: error: $crash"
            echo "@archon/cli test:       at /scratch/crash.test.ts:1:11"
            echo "@archon/cli test: -------------------------------"
            nfail=$((nfail+1))
        fi
        rc=0
        if [ "$nfail" -gt 0 ]; then
            echo "@archon/cli test:  1 pass"; echo "@archon/cli test:  $nfail fail"; rc=1
        else
            echo "@archon/cli test:  2 pass"; echo "@archon/cli test:  0 fail"
        fi
        # package-tests.ts's/bun's own per-process completion line — one per
        # group, printed by that group's own (child) bun test process once it
        # finishes, same as real bun (confirmed against bun 1.4.3: a raw,
        # markerless process.exit() during a test suppresses this line for
        # that one process, even though the parent still logs that group's own
        # "◀" line once the child exits, any code — see the ◀ loop above).
        # same_pkg_silent is a COUNT: that many of this package's groups exit
        # with no completion line of their own, while the rest (and the ◀
        # count, which never changes) are unaffected.
        ran_groups=$((print_to - ${same_pkg_silent:-0}))
        i=1
        while [ "$i" -le "$ran_groups" ]; do
            echo "@archon/cli test: Ran 1 test across 1 file. [1.00ms]"
            i=$((i+1))
        done
        if [ -n "$silent" ]; then
            echo "@archon/providers test: Exited with code 7"
            rc=1
        fi
        if [ -n "$same_pkg_silent" ] && [ "$same_pkg_silent" -gt 0 ]; then
            echo "@archon/cli test: Exited with code 9"
            rc=1
        fi
        exit "$rc" ;;
    "test --timeout 30000 ./scripts/")
        fail="$STUB_SCRIPTS_FAIL"; crash="$STUB_SCRIPTS_CRASH"; silent_crash="$STUB_SCRIPTS_SILENT_CRASH"; timing="5000.00ms"
        case "$PWD" in *-pristine)
            fail="$STUB_SCRIPTS_FAIL_PRISTINE"; crash="$STUB_SCRIPTS_CRASH_PRISTINE"
            silent_crash="$STUB_SCRIPTS_SILENT_CRASH_PRISTINE"; timing="6500.00ms" ;;
        esac
        nfail=0; rc=0
        if [ -n "$fail" ]; then echo "(fail) $fail [$timing]"; nfail=$((nfail+1)); fi
        # A raw process.exit()/segfault mid-run kills the whole bun test
        # process with no marker and no closing summary — every file after
        # this point never runs (confirmed against real bun 1.4.3). Exits
        # right here: nothing below this point is ever printed by real bun
        # either.
        if [ -n "$silent_crash" ]; then exit 1; fi
        # An import-time throw gets no "(fail) <name>" line of its own, but real
        # bun still bumps the final "N fail" tally for it (confirmed against bun
        # 1.4.3: a package with only a crashing file still prints "1 fail"); the
        # marker's next line is always the "---" separator and source context,
        # not the error text, so the error line is emitted a few lines down.
        if [ -n "$crash" ]; then
            echo
            echo "# Unhandled error between tests"
            echo "-------------------------------"
            echo "1 | throw new Error(\"...\");"
            echo "              ^"
            echo "error: $crash"
            echo "      at /scratch/crash.test.ts:1:11"
            echo "-------------------------------"
            nfail=$((nfail+1))
            rc=1
        fi
        if [ "$nfail" -gt 0 ]; then
            echo " $((147 - nfail)) pass"; echo " $nfail fail"; rc=1
        else
            echo " 147 pass"; echo " 0 fail"
        fi
        # bun's own closing summary, printed once the process reaches its own
        # completion — a marked crash above still reaches it (bun catches
        # that one), which is exactly what makes its absence meaningful: only
        # a process death with no trace (the silent_crash case above) skips
        # straight to exit without ever printing this line.
        echo "Ran 147 tests across 3 files."
        exit "$rc" ;;
    "run generate:bundled")
        if [ -n "$STUB_GENERATE_FAIL" ]; then echo "$STUB_GENERATE_FAIL"; exit 1; fi
        [ "$STUB_GENERATE_CHANGE" = 1 ] && echo "// regenerated for $(cat VERSION)" >> packages/workflows/src/defaults/bundled-defaults.generated.ts
        echo "Wrote bundled-defaults.generated.ts"; exit 0 ;;
    */packages/cli/src/cli.ts" validate workflows --cwd "*)
        cli="$1"; wt="${cli%/packages/cli/src/cli.ts}"
        [ -f "$wt/VERSION" ] || { echo "stub: no VERSION in $wt" >&2; exit 2; }
        validate-report "${*##* --cwd }" "$STUB_VALIDATE_NEW_ERROR" "$STUB_VALIDATE_NEW_DROP"; exit 1 ;;
esac
echo "bun stub: unexpected $*" >&2; exit 2
STUB
    cat > "$T/bin/archon" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "--version"|"version") echo "Archon CLI v$(cat "$ARCHON_LIVE_DIR/VERSION")"; echo "  Build: stub"; exit 0 ;;
    "workflow runs --all --status "*)
        if [ "$STUB_ARCHON_RUNS_FAIL" = 1 ]; then echo '{"ok":false,"error":"db locked"}'; exit 1; fi
        st=$(printf '%s\n' "$*" | sed -E 's/.*--status ([a-z]+).*/\1/')
        if [ "$st" = running ] && [ -n "$STUB_ARCHON_RUNNING" ]; then
            printf '{"runs":[{"id":"r1","workflow_name":"%s","status":"running","user_message":"fix #7","metadata":{"workflow_source":{"origin":"/mnt/ext-fast/reli"}}}]}\n' "$STUB_ARCHON_RUNNING"
        else
            echo '{"runs":[]}'
        fi
        exit 0 ;;
    "validate workflows --cwd "*) validate-report "${*##* --cwd }"; exit 1 ;;
    "plugin update "*)
        echo "$*" >> "$ARCHON_ARGV"
        # shellcheck disable=SC2053
        if [ -n "$STUB_PLUGIN_UPDATE_FAIL" ] && [[ "$3" == $STUB_PLUGIN_UPDATE_FAIL ]]; then
            echo "Error: could not fetch $3: network unreachable" >&2; exit 1
        fi
        if [ "$STUB_PLUGIN_NOT_INSTALLED" = 1 ]; then
            echo "Error: ${3%@*} is not installed. Use: archon plugin add ${3%@*}" >&2; exit 1
        fi
        exit 0 ;;
    "plugin add "*) echo "$*" >> "$ARCHON_ARGV"; exit 0 ;;
    "workflow run archon-forge-check "*)
        echo "$* (ARCHON_QUOTA_OVERRIDE=${ARCHON_QUOTA_OVERRIDE:-})" >> "$ARCHON_ARGV"
        if [ "$(cat "$ARCHON_LIVE_DIR/VERSION")" = "$STUB_FORGE_FAIL_VERSION" ]; then
            echo "forge-check: github.com/alexsiri7/reli: forge metadata failed: no forge plugin claims github.com" >&2; exit 1
        fi
        echo "forge-check: ok"; exit 0 ;;
    "forge check --json --data "*)
        echo "$*" >> "$ARCHON_ARGV"
        if [ "$(cat "$ARCHON_LIVE_DIR/VERSION")" = "$STUB_FORGE_FAIL_VERSION" ]; then
            echo '{"ok":false,"error":"no forge plugin claims github.com"}'; exit 1
        fi
        echo '{"ok":true}'; exit 0 ;;
esac
echo "archon stub: unexpected $*" >&2; exit 2
STUB
    cat > "$T/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$SYSTEMCTL_ARGV"
exit 0
STUB
    cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
title=""; body=""; health=0
while [ $# -gt 0 ]; do
    case "$1" in
        -H) case "$2" in Title:*) title="${2#Title: }" ;; esac; shift ;;
        -d) body="$2"; shift ;;
        -w) health=1; shift ;;
    esac
    shift
done
if [ "$health" = 1 ]; then
    v=$(cat "$ARCHON_LIVE_DIR/VERSION" 2>/dev/null)
    if [ -n "$STUB_HEALTH_FAIL_VERSION" ] && [ "$v" = "$STUB_HEALTH_FAIL_VERSION" ]; then printf 500; else printf 200; fi
    exit 0
fi
echo "$title | $body" >> "$NTFY_LOG"
STUB
    cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_ARGV"
[ "$1 $2" = "issue close" ] && [ "$3" = "$STUB_GH_CLOSE_FAIL" ] && { echo "stub: close failed" >&2; exit 1; }
n=$(grep -c '^issue create' "$GH_ARGV")
echo "https://github.com/alexsiri7/Archon/issues/$((100 + n))"
STUB
    cat > "$T/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
[ "$STUB_PGREP_HIT" = 1 ] && { echo 4242; exit 0; }
exit 1
STUB
    chmod +x "$T"/bin/*
}

# upstream.git: main with v0.10.0, v0.10.1. origin.git: the fork. live: a
# clone with remotes upstream + origin, on upstream-sync-0.10 = v0.10.1 plus
# one factory commit (FACTORY.md, a line appended to README.md).
build_repos() {
    git init -q --bare "$T/upstream.git"
    git init -q --bare "$T/origin.git"
    git init -q "$T/seed"
    (
        cd "$T/seed"
        mkdir -p packages/cli/src packages/workflows/src/defaults
        echo "readme v1" > README.md
        echo "node_modules/" > .gitignore
        printf '{\n  "name": "archon",\n  "scripts": {\n    "test": "bun --filter * --parallel test",\n    "type-check": "bun --filter * type-check",\n    "generate:bundled": "bun run scripts/generate-bundled-defaults.ts"\n  }\n}\n' > package.json
        echo "# lock v0.10.0" > bun.lock
        echo "// cli" > packages/cli/src/cli.ts
        mkdir -p .archon/workflows/sdlc/forge-check
        echo "name: archon-forge-check" > .archon/workflows/sdlc/forge-check/archon-forge-check.yaml
        echo "// generated 0.10.0" > packages/workflows/src/defaults/bundled-defaults.generated.ts
        echo "0.10.0" > VERSION
        git add -A && git commit -q -m "Release 0.10.0" && git tag v0.10.0
        echo "0.10.1" > VERSION
        git commit -q -am "Release 0.10.1" && git tag v0.10.1
        git push -q "$T/upstream.git" main --tags
    )
    rm -rf "$T/seed"
    git clone -q "$T/upstream.git" "$T/live"
    (
        cd "$T/live"
        git remote rename origin upstream
        git remote add origin "$T/origin.git"
        git checkout -q -b upstream-sync-0.10
        echo "factory customizations" > FACTORY.md
        echo "factory line" >> README.md
        git add -A && git commit -q -m "carry local factory customizations"
        git push -q -u origin upstream-sync-0.10 2>/dev/null
    )
    git init -q "$T/projects/reli" && (cd "$T/projects/reli" && echo x > f && git add f && git commit -q -m init \
        && git remote add origin https://github.com/alexsiri7/reli.git)
}

# publish_release <version> [conflict]: a new upstream release tag. With
# `conflict`, the release rewrites README.md line 1, which the factory commit
# touches next to.
publish_release() {
    local v="$1" mode="${2:-}"
    rm -rf "$T/rel"
    git clone -q "$T/upstream.git" "$T/rel" 2>/dev/null
    (
        cd "$T/rel"
        echo "$v" > VERSION
        echo "# lock $v" > bun.lock
        echo "- $v" >> CHANGELOG.md
        [ "$mode" = conflict ] && echo "readme v2 ($v)" > README.md
        [ "$mode" = retire-forge-check ] && git rm -q -r .archon/workflows/sdlc/forge-check
        git add -A && git commit -q -m "Release $v" && git tag "v$v"
        git push -q origin main "v$v"
    )
    rm -rf "$T/rel"
}

status_field() { grep "^$1=" "$T/state/archon-update-status" | cut -d= -f2-; }
live_sha() { git -C "$T/live" rev-parse HEAD; }
live_branch() { git -C "$T/live" branch --show-current; }
restarts() { grep -c 'restart archon-serve.service' "$SYSTEMCTL_ARGV" 2>/dev/null || echo 0; }
issues_filed() { grep -c '^issue create' "$GH_ARGV" 2>/dev/null || echo 0; }

# Load one function out of the cron script without executing the script.
load_fn() {
    # shellcheck disable=SC1090
    source <(awk -v fn="$1" '
        $0 ~ "^" fn "\\(\\)" { p = 1 }
        p { print }
        p && /^}$/ { p = 0 }
    ' "$SCRIPT")
}

@test "no newer release (pre-releases ignored): logs the current version, status ok/noop, nothing touched" {
    # a pre-release tag alone must not count
    rm -rf "$T/rel" && git clone -q "$T/upstream.git" "$T/rel" 2>/dev/null
    (cd "$T/rel" && git tag v0.12.0-rc.1 && git push -q origin v0.12.0-rc.1) && rm -rf "$T/rel"
    before=$(live_sha)
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"base release v0.10.1; upstream newest release v0.10.1"* ]]
    [[ "$output" == *"current v0.10.1 — nothing to do"* ]]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field outcome)" = "noop" ]
    [ "$(status_field current)" = "v0.10.1" ]
    [ "$(status_field last_ok)" = "$(status_field last_run)" ]
    [ ! -f "$NTFY_LOG" ]
    [ ! -f "$BUN_ARGV" ]
    [ ! -f "$SYSTEMCTL_ARGV" ]
    [ "$(live_sha)" = "$before" ]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ -z "$(git -C "$T/live" status --porcelain)" ]
    [ "$(git -C "$T/live" tag | wc -l)" -eq 2 ]          # no fetch on a no-op
    [ -z "$(ls -A "$T/wt")" ]
}

@test "newer release, clean merge: proven in a worktree, pushed, live swapped, service healthy, ntfy" {
    publish_release 0.11.0
    export STUB_GENERATE_CHANGE=1 STUB_BUN_LOCK_CHANGE=1
    old_sha=$(live_sha)
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"update available: v0.10.1 → v0.11.0 (branch upstream-sync-0.11.0"* ]]
    wt="$T/wt/archon-update-v0.11.0"
    # every proof step ran in the worktree, in order
    grep -q "^$wt :: install\$" "$BUN_ARGV"
    grep -q "^$wt :: run type-check\$" "$BUN_ARGV"
    grep -q "^$wt :: --filter \* test \$" "$BUN_ARGV"
    grep -q "^$wt :: test --timeout 30000 ./scripts/\$" "$BUN_ARGV"
    grep -q "^$wt :: run generate:bundled\$" "$BUN_ARGV"
    grep -q "^$T/projects/reli :: $wt/packages/cli/src/cli.ts validate workflows --cwd $T/projects/reli\$" "$BUN_ARGV"
    grep -q "^$wt :: $wt/packages/cli/src/cli.ts validate workflows --cwd $wt\$" "$BUN_ARGV"
    [ "$(grep -n 'run type-check' "$BUN_ARGV" | cut -d: -f1)" -lt "$(grep -n 'run generate:bundled' "$BUN_ARGV" | cut -d: -f1)" ]
    # the pre-existing validate error is not a regression
    [[ "$output" == *"validate $T/projects/reli: errors before [archon-smart-pr-review] after [archon-smart-pr-review]"* ]]
    [[ "$output" == *"validation: no new errors under v0.11.0"* ]]
    # branch on the fork, live swapped onto it, factory commit carried, follow-up commits present
    git -C "$T/origin.git" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ "$(cat "$T/live/VERSION")" = "0.11.0" ]
    [ -f "$T/live/FACTORY.md" ]
    [ "$(git -C "$T/live" rev-parse origin/upstream-sync-0.11.0)" = "$(live_sha)" ]
    git -C "$T/live" log --format=%s | grep -q "^Merge tag 'v0.11.0'"
    git -C "$T/live" log --format=%s | grep -q "^chore: refresh bun.lock after merging v0.11.0"
    git -C "$T/live" log --format=%s | grep -q "^post-merge: regenerate bundled defaults for v0.11.0"
    grep -q "regenerated for 0.11.0" "$T/live/packages/workflows/src/defaults/bundled-defaults.generated.ts"
    [ -z "$(git -C "$T/live" status --porcelain)" ]
    [ "$(git -C "$T/live" describe --tags --abbrev=0)" = "v0.11.0" ]
    # live install is frozen; one restart; health polled
    grep -q "^$T/live :: install --frozen-lockfile\$" "$BUN_ARGV"
    [ "$(restarts)" -eq 1 ]
    [[ "$output" == *"healthy: http://127.0.0.1:3090/ → 200, Archon CLI v0.11.0"* ]]
    # the forge check: the plugin at the new tag, then archon-forge-check, past any quota hold
    [ "$(cat "$ARCHON_ARGV")" = "plugin update coleam00/Archon/plugins/forge-github@v0.11.0
workflow run archon-forge-check --cwd $T/projects/reli archon-update v0.11.0: forge smoke check (ARCHON_QUOTA_OVERRIDE=1)" ]
    # rollback record, status, ntfy, worktree gone
    grep -q "^previous_sha=$old_sha\$" "$T/state/archon-update-previous"
    grep -q "^previous_branch=upstream-sync-0.10\$" "$T/state/archon-update-previous"
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field outcome)" = "updated" ]
    [ "$(status_field latest)" = "v0.11.0" ]
    [ "$(grep -c '' "$NTFY_LOG")" -eq 1 ]
    grep -q '^Archon updated v0.10.1 → v0.11.0 |.*archon-serve.service healthy, forge check passed' "$NTFY_LOG"
    [ ! -d "$wt" ]
    [ "$(git -C "$T/live" worktree list | wc -l)" -eq 1 ]
    [ "$(issues_filed)" -eq 0 ]
    # the old branch stays as the rollback target
    git -C "$T/live" show-ref --verify --quiet refs/heads/upstream-sync-0.10

    # and the week after: nothing to do
    rm -f "$NTFY_LOG" "$BUN_ARGV"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"current v0.11.0 — nothing to do"* ]]
    [ ! -f "$NTFY_LOG" ]
}

@test "merge conflict: aborted, worktree removed, ntfy with the files, one issue per tag" {
    unset ARCHON_UPDATE_ISSUE_REPO      # the default: the ops repo (issues are off on the fork)
    publish_release 0.11.0 conflict
    before=$(live_sha)
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"conflicting files: README.md"* ]]
    [ "$(status_field last_run_status)" = "failed" ]
    [ "$(status_field last_run_failed)" = "merge" ]
    [ "$(status_field last_ok)" = "0" ]
    grep -q '^Archon update FAILED: merge | merge conflicts' "$NTFY_LOG"
    [ "$(issues_filed)" -eq 1 ]
    grep -q '^issue create --repo alexsiri7/interstellarai.net --title Upstream v0.11.0 merge conflicts --body ' "$GH_ARGV"
    grep -q -- '--label manual-review$' "$GH_ARGV"
    grep -q '^label create manual-review --repo alexsiri7/interstellarai.net' "$GH_ARGV"
    grep -q 'README.md' "$GH_ARGV"
    grep -q 'it adopts origin/upstream-sync-0.11.0 instead of merging again' "$GH_ARGV"
    grep -q 'ARCHON-0.10-CUTOVER.md' "$GH_ARGV"
    [ "$(cat "$T/state/archon-update-issue-v0.11.0")" = "https://github.com/alexsiri7/Archon/issues/101" ]
    # nothing left behind, live untouched, nothing ran in the worktree
    [ ! -d "$T/wt/archon-update-v0.11.0" ]
    ! git -C "$T/live" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0 || false
    [ "$(live_sha)" = "$before" ]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -f "$BUN_ARGV" ]
    [ ! -f "$SYSTEMCTL_ARGV" ]
    ! git -C "$T/origin.git" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0 || false

    # second run, same tag: ntfy again, no second issue
    rm -f "$NTFY_LOG"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"issue for v0.11.0 already filed: https://github.com/alexsiri7/Archon/issues/101"* ]]
    [ "$(issues_filed)" -eq 1 ]
    grep -q '^Archon update FAILED: merge' "$NTFY_LOG"
}

@test "a newer tag's escalation closes the older tags' open ones as superseded; a failed close keeps its marker" {
    publish_release 0.14.0 conflict
    echo "https://github.com/alexsiri7/Archon/issues/258" > "$T/state/archon-update-issue-v0.13.2"
    echo "https://github.com/alexsiri7/Archon/issues/250" > "$T/state/archon-update-issue-v0.12.9"
    export STUB_GH_CLOSE_FAIL="https://github.com/alexsiri7/Archon/issues/250"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/state/archon-update-issue-v0.14.0")" = "https://github.com/alexsiri7/Archon/issues/101" ]
    grep -qxF 'issue close https://github.com/alexsiri7/Archon/issues/258 --repo alexsiri7/Archon --reason not planned --comment superseded by #101: the next sync goes from v0.10.1 straight to v0.14.0' "$GH_ARGV"
    [ ! -f "$T/state/archon-update-issue-v0.13.2" ]
    grep -q '^issue close https://github.com/alexsiri7/Archon/issues/250 ' "$GH_ARGV"
    [ "$(cat "$T/state/archon-update-issue-v0.12.9")" = "https://github.com/alexsiri7/Archon/issues/250" ]
    [[ "$output" == *"could not close https://github.com/alexsiri7/Archon/issues/250 (v0.12.9) as superseded — marker kept for a retry: stub: close failed"* ]]
    [ "$(grep -c '^issue close' "$GH_ARGV")" -eq 2 ]

    # next run, same tag, close works now: no new issue, the kept marker is retried
    export STUB_GH_CLOSE_FAIL=""
    rm -f "$GH_ARGV"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -q '^issue create' "$GH_ARGV" || false
    grep -qxF 'issue close https://github.com/alexsiri7/Archon/issues/250 --repo alexsiri7/Archon --reason not planned --comment superseded by #101: the next sync goes from v0.10.1 straight to v0.14.0' "$GH_ARGV"
    [ "$(grep -c '^issue close' "$GH_ARGV")" -eq 1 ]
    [ ! -f "$T/state/archon-update-issue-v0.12.9" ]
    [ -f "$T/state/archon-update-issue-v0.14.0" ]
}

@test "landing a tag closes the older tags' open issues; a failed close is retried by the next no-op run" {
    publish_release 0.11.0
    echo "https://github.com/alexsiri7/Archon/issues/250" > "$T/state/archon-update-issue-v0.10.9"
    export STUB_GH_CLOSE_FAIL="https://github.com/alexsiri7/Archon/issues/250"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(status_field outcome)" = "updated" ]
    [ "$(grep -c '^issue create' "$GH_ARGV")" -eq 0 ]
    grep -qxF 'issue close https://github.com/alexsiri7/Archon/issues/250 --repo alexsiri7/Archon --reason not planned --comment superseded: Archon is now on v0.11.0' "$GH_ARGV"
    [ -f "$T/state/archon-update-issue-v0.10.9" ]

    # next run has nothing to update, the close works now
    export STUB_GH_CLOSE_FAIL=""
    rm -f "$GH_ARGV"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(status_field outcome)" = "noop" ]
    grep -qxF 'issue close https://github.com/alexsiri7/Archon/issues/250 --repo alexsiri7/Archon --reason not planned --comment superseded: Archon is already on v0.11.0' "$GH_ARGV"
    [ "$(grep -c '^issue close' "$GH_ARGV")" -eq 1 ]
    [ ! -f "$T/state/archon-update-issue-v0.10.9" ]
}

@test "type-check fails: no push, no swap, worktree kept, ntfy names it, issue filed once" {
    publish_release 0.11.0
    export STUB_TYPECHECK_RC=2
    before=$(live_sha)
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    wt="$T/wt/archon-update-v0.11.0"
    [ -d "$wt" ]
    [ "$(git -C "$wt" branch --show-current)" = "upstream-sync-0.11.0" ]
    [ "$(status_field last_run_failed)" = "type-check" ]
    [ "$(status_field worktree)" = "$wt" ]
    grep -q "^Archon update FAILED: type-check | bun run type-check failed. Worktree kept for inspection: $wt (branch upstream-sync-0.11.0)" "$NTFY_LOG"
    [ "$(issues_filed)" -eq 1 ]
    grep -q -- '--title Upstream v0.11.0 bun run type-check failed' "$GH_ARGV"
    ! grep -q 'test' "$BUN_ARGV" || false               # stopped at the failing step
    ! git -C "$T/origin.git" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0 || false
    [ "$(live_sha)" = "$before" ]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -f "$SYSTEMCTL_ARGV" ]

    # next week, still failing: the leftover worktree and branch are replaced, no second issue
    rm -f "$NTFY_LOG"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"removing leftover worktree $wt"* ]]
    [[ "$output" == *"deleting leftover local branch upstream-sync-0.11.0"* ]]
    [ "$(issues_filed)" -eq 1 ]
    [ -d "$wt" ]
}

@test "a failing test or a new validation error stops before the swap" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="workflowRunCommand > applies the config"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'workflowRunCommand > applies the config' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    ! grep -q 'generate:bundled' "$BUN_ARGV" || false

    export STUB_TEST_FAIL=""
    export STUB_VALIDATE_NEW_ERROR="archon-ship"
    rm -f "$NTFY_LOG" "$BUN_ARGV" "$T/state/archon-update-issue-v0.11.0"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "validate" ]
    [[ "$output" == *"validate $T/projects/reli: errors before [archon-smart-pr-review] after [archon-ship archon-smart-pr-review]"* ]]
    [[ "$output" == *"$T/projects/reli: archon-ship"* ]]
    grep -q '^Archon update FAILED: validate | workflow validation regressed under v0.11.0' "$NTFY_LOG"
    grep -q 'archon-ship' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    ! git -C "$T/origin.git" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0 || false
    [ ! -f "$SYSTEMCTL_ARGV" ]
}

@test "a test that also fails on the pristine release tag is not a regression: proven, swapped" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"test: 1 named + 0 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 0 new"* ]]
    [[ "$output" == *"every failure also fails on pristine v0.11.0"* ]]
    grep -q -- '-pristine :: --filter \* test' "$BUN_ARGV"
    grep -q 'generate:bundled' "$BUN_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
    ! git -C "$T/live" worktree list | grep -q pristine
}

@test "a later step's own failure log is not filtered through an earlier, unrelated step's excused test names" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="widget renders"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    # After step_tail's own normalization (leading whitespace and trailing
    # timing stripped), this later step's raw line is an EXACT match for the
    # excused name "@archon/cli test: (fail) widget renders" that the test
    # step above excused — the one case an unanchored substring check could
    # still wrongly drop even after the reset is in place. A different
    # timing than the excused failure's own ([5000.00ms]) proves this is the
    # later step's own line, not a leftover copy of the earlier one.
    export STUB_GENERATE_FAIL="@archon/cli test: (fail) widget renders [9999.00ms]"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "generate-bundled" ]
    grep -qF "$STUB_GENERATE_FAIL" "$GH_ARGV"
}

@test "a new regression whose name extends an excused failure's name as a prefix keeps its own raw log line" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="renders widget"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_HIDDEN_FAIL="renders widget with extra children"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'Failing under the merge and not on pristine v0.11.0' "$GH_ARGV"
    grep -q 'renders widget with extra children' "$GH_ARGV"
    # step_tail's raw-log tail, appended after the regression list, must keep
    # the new regression's own timed line rather than dropping it as an
    # unanchored substring match of the excused "renders widget" failure.
    grep -q '(fail) renders widget with extra children \[5000.00ms\]' "$GH_ARGV"
    ! grep -q '(fail) renders widget \[5000.00ms\]' "$GH_ARGV" || false
}

@test "a test failing only under the merge still fails, and the issue names only it" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="workflowRunCommand > applies the config"
    export STUB_TEST_FAIL_PRISTINE="some upstream test that fails here"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [[ "$output" == *"test: 1 named + 0 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep -q 'Failing under the merge and not on pristine v0.11.0' "$GH_ARGV"
    grep -q 'workflowRunCommand > applies the config' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
}

@test "scripts/ test failing only under the merge is also judged against pristine, reusing the same pristine worktree" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_SCRIPTS_FAIL="scripts/some-script.test.ts > does the thing"
    export STUB_SCRIPTS_FAIL_PRISTINE="$STUB_SCRIPTS_FAIL"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"test-scripts: 1 named + 0 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 0 new"* ]]
    grep -q -- '-pristine :: test --timeout 30000 ./scripts/' "$BUN_ARGV"
    [ "$(grep -c -- '-pristine :: install' "$BUN_ARGV")" -eq 1 ]
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
}

@test "a scripts/ crash with no --filter package prefix is caught as an unnamed failure, not hidden by a pristine-matched named failure" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_SCRIPTS_FAIL="scripts/some-script.test.ts > does the thing"
    export STUB_SCRIPTS_FAIL_PRISTINE="$STUB_SCRIPTS_FAIL"
    # test-scripts runs plain `bun test`, with no --filter wrapper and so no
    # package prefix at all — a crash there must still be caught even though it
    # cannot carry a package prefix the way the --filter 'test' step's crashes do.
    export STUB_SCRIPTS_CRASH="scripts/crash.test.ts throws at import time"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test-scripts" ]
    [[ "$output" == *"test-scripts: 1 named + 1 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0 in scripts' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
    ! git -C "$T/live" worktree list | grep -q pristine
}

@test "a scripts/ crash that kills the process mid-run is never excused, even though the named failure reached before it matches pristine" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_SCRIPTS_FAIL="scripts/some-script.test.ts > does the thing"
    export STUB_SCRIPTS_FAIL_PRISTINE="$STUB_SCRIPTS_FAIL"
    # A raw process.exit() in a later scripts/ file kills the whole bun
    # process with no marker and no closing "Ran N tests..." summary — every
    # file after the pristine-shared named failure never runs, so a
    # regression hiding in one of those later files would go uncompared
    # unless the step itself is still failed outright.
    export STUB_SCRIPTS_SILENT_CRASH=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test-scripts" ]
    grep -q 'exited before its closing summary under the merge' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
    ! git -C "$T/live" worktree list | grep -q pristine
}

@test "an unnamed failure sharing its step with a pristine-matched named failure is still a regression" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_CRASH="boom at module load"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [[ "$output" == *"test: 1 named + 1 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a whole-step crash with no named failure is never excused and never provisions pristine" {
    publish_release 0.11.0
    export STUB_TEST_CRASH="boom at module load"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
    ! grep -q -- '-pristine ::' "$BUN_ARGV" || false
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    grep -q 'error: boom at module load' "$GH_ARGV"
}

@test "a silent crash in an unrelated package is not hidden by a pristine-matched named failure" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_SILENT_CRASH="boom, no summary printed at all"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [[ "$output" == *"test: 1 named + 1 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a silent crash in one group is caught even though a sibling group of the same package completed and printed its own summary" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    # @archon/cli's own group prints its usual completion line; a second group of
    # the SAME package (@archon/cli) exits non-zero with no summary of its own.
    # The completion line belongs to the first group, not the second, and must
    # not be read as covering it.
    export STUB_TEST_SAME_PKG_SILENT_CRASH=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [[ "$output" == *"test: 1 named + 1 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0 in @archon/cli' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a pre-existing silently-crashed group on pristine is not re-flagged, but one more under the merge still is" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_GROUPS=3
    export STUB_TEST_GROUPS_PRISTINE=3
    # Pristine already has one silently-crashed group (flaky, known); the
    # merge has two. A detector that only asks "did this package crash on
    # pristine at all" would cancel the merge's extra one out — the count,
    # not just the identity, has to go up.
    export STUB_TEST_SAME_PKG_SILENT_CRASH=2
    export STUB_TEST_SAME_PKG_SILENT_CRASH_PRISTINE=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0 in @archon/cli' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a regression hidden behind a shared, earlier-group failure is still caught because every group runs on both sides" {
    publish_release 0.11.0
    export STUB_TEST_GROUPS=5
    export STUB_TEST_GROUPS_PRISTINE=5
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_FAIL_GROUP=2
    export STUB_TEST_FAIL_GROUP_PRISTINE=2
    # On a selector-less full run, upstream's package-tests.ts stops admitting
    # groups once group 2's failure lands, so group 4 — where this regression
    # lives, only under the merge — would never run on either side, and the
    # equal (truncated) group counts would not catch that either. Reached only
    # because the real run always forwards a match-everything selector.
    export STUB_TEST_HIDDEN_FAIL="a regression introduced only under the merge, in a later group"
    export STUB_TEST_HIDDEN_FAIL_GROUP=4
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'Failing under the merge and not on pristine v0.11.0' "$GH_ARGV"
    grep -q 'a regression introduced only under the merge, in a later group' "$GH_ARGV"
    ! grep -q 'trigger CLI durable execution > replays on both hosts' "$GH_ARGV" || false
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ "$(grep -c '◀' "$T/logs/archon-update-v0.11.0-test.log")" -eq 5 ]
    [ "$(grep -c '◀' "$T/logs/archon-update-v0.11.0-test-pristine.log")" -eq 5 ]
}

@test "two distinct new unnamed failures are named on one regression line, counted as one new" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_CRASH="new regression in the parser"
    export STUB_TEST_SILENT_CRASH="new crash introduced only under the merge"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    [[ "$output" == *"test: 1 named + 2 unnamed failure(s) under the merge, 1 named + 0 unnamed on pristine v0.11.0, 1 new"* ]]
    grep 'unnamed failure(s) under the merge not on pristine v0.11.0 in ' "$GH_ARGV" | grep 'new regression in the parser' | grep -q '@archon/providers'
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a new crash in one package is not cancelled out by an unrelated, non-reproducing crash in a different package on pristine" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    # Pristine's only unnamed failure is a crash in @archon/cli (e.g. a flaky,
    # non-reproducing timeout); the merge has none there, but introduces a new,
    # unrelated one in @archon/providers. The scalar counts are equal (1 vs 1)
    # on both sides, which must not cancel this out: identity, not count, decides.
    export STUB_TEST_CRASH_PRISTINE="flaky OpenCode timeout, does not reproduce"
    export STUB_TEST_SILENT_CRASH="new crash introduced only under the merge"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0 in @archon/providers' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "unnamed_failure_packages keeps two distinct crashes in one package as two identities, not one collapsed by re-pairing" {
    # The forward scan for a marker's own "error: " line can cross into a
    # SECOND marker first (two crashes in the same package, the first with
    # no intervening error line before the second fires) — the re-pairing
    # branch exists so the first marker keeps its own, un-paired identity
    # instead of absorbing the second crash's error text. Nothing in the
    # end-to-end fixtures puts two markers in one log (STUB_TEST_CRASH is a
    # single scalar), so this exercises unnamed_failure_packages directly,
    # loaded from the real script, against a synthetic log.
    load_fn unnamed_failure_packages

    local log="$T/two-crashes.log"
    cat > "$log" <<'LOG'
@archon/cli test: (pass) something [1.00ms]
@archon/cli test:
@archon/cli test: # Unhandled error between tests
@archon/cli test: # Unhandled error between tests
@archon/cli test: -------------------------------
@archon/cli test: 1 | throw new Error("...");
@archon/cli test:               ^
@archon/cli test: error: second, distinct crash
@archon/cli test:       at /scratch/crash2.test.ts:1:11
@archon/cli test: -------------------------------
LOG

    run unnamed_failure_packages "$log"
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -c .)" -eq 2 ]
    printf '%s\n' "$output" | grep -qx '@archon/cli test: # Unhandled error between tests'
    printf '%s\n' "$output" | grep -q 'second, distinct crash'
}

@test "a new crash in a package is not cancelled by a different, non-reproducing crash already known in that same package" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    # Both sides crash in the SAME package (@archon/cli, the only package the
    # stub can crash via STUB_TEST_CRASH), but for two unrelated reasons. A
    # package-name-only comparison would see "@archon/cli crashed on both
    # sides" and wrongly cancel this; the crash text itself must disagree.
    export STUB_TEST_CRASH="new regression in the parser"
    export STUB_TEST_CRASH_PRISTINE="flaky OpenCode timeout, does not reproduce"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'unnamed failure(s) under the merge not on pristine v0.11.0 in @archon/cli' "$GH_ARGV"
    grep -q 'new regression in the parser' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "a different number of test groups run on the merge and pristine sides is never excused" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_GROUPS=2
    export STUB_TEST_GROUPS_PRISTINE=5
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'not every test group ran on both sides' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "the fork's own added test files are the one group-count difference excused" {
    publish_release 0.11.0
    (
        cd "$T/live"
        printf '{ "name": "@archon/cli" }\n' > packages/cli/package.json
        echo "// fork test" > packages/cli/src/fork-only.test.ts
        git add -A && git commit -q -m "fork: a test of its own"
        git push -q origin upstream-sync-0.10 2>/dev/null
    )
    export STUB_TEST_FAIL="trigger CLI durable execution > replays on both hosts"
    export STUB_TEST_FAIL_PRISTINE="$STUB_TEST_FAIL"
    export STUB_TEST_GROUPS=3
    export STUB_TEST_GROUPS_PRISTINE=2
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q 'not every test group ran on both sides' "$GH_ARGV" 2>/dev/null || false
    grep -q 'every failure also fails on pristine v0.11.0' "$T/log" 2>/dev/null || printf '%s\n' "$output" | grep -q 'every failure also fails on pristine v0.11.0'
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
}

@test "fork_test_delta counts added minus removed test files per package, by package name" {
    load_fn fork_test_delta
    git init -q "$T/fd" && cd "$T/fd"
    mkdir -p packages/core/src packages/cli/src
    printf '{ "name": "@archon/core" }\n' > packages/core/package.json
    printf '{ "name": "@archon/cli" }\n' > packages/cli/package.json
    echo a > packages/cli/src/gone.test.ts; echo a > packages/cli/src/kept.ts
    git add -A && git commit -q -m base && git tag vX
    echo b > packages/core/src/a.test.ts; echo b > packages/core/src/b.spec.tsx
    echo b > packages/core/src/helper.ts; git rm -q packages/cli/src/gone.test.ts
    git add -A && git commit -q -m fork
    run fork_test_delta "$T/fd" vX
    [ "$(printf '%s\n' "$output" | sort)" = "$(printf '%s\n' '@archon/cli test -1' '@archon/core test 2')" ]
}

@test "expected_group_counts moves only packages the pristine log ran" {
    load_fn group_counts
    load_fn expected_group_counts
    fork_test_delta() { echo "@archon/core test 1"; }
    printf '@archon/cli test: ◀ @archon/cli a.test.ts 0.1s\n' > "$T/pristine.log"
    [ "$(expected_group_counts "$T/pristine.log" /unused vX)" = "@archon/cli test 1" ]
    : > "$T/scripts.log"
    [ -z "$(expected_group_counts "$T/scripts.log" /unused vX)" ]
    printf '@archon/core test: ◀ @archon/core b.test.ts 0.1s\n' >> "$T/pristine.log"
    [ "$(expected_group_counts "$T/pristine.log" /unused vX)" = "$(printf '%s\n' '@archon/cli test 1' '@archon/core test 2')" ]
}

@test "the same crash in the same file compares equal across the merge and pristine checkouts" {
    load_fn tree_relative
    load_fn unnamed_failure_packages
    m=/x/archon-update-v0.18.0; p=/x/archon-update-v0.18.0-pristine
    crash() {
        printf '# Unhandled error between tests\n-------------------------------\n'
        printf "error: Cannot find package 'archon:script' from '%s/.archon/shared/%s.ts'\n" "$1" "$2"
    }
    { crash "$m" issue; crash "$m" labels; } > "$T/merged.log"
    { crash "$p" labels; crash "$p" issue; } > "$T/pristine.log"
    [ -z "$(comm -13 <(unnamed_failure_packages "$T/pristine.log" | tree_relative "$p") \
        <(unnamed_failure_packages "$T/merged.log" | tree_relative "$m"))" ]
    # a crash in another file is still new
    crash "$m" pr >> "$T/merged.log"
    new=$(comm -13 <(unnamed_failure_packages "$T/pristine.log" | tree_relative "$p") \
        <(unnamed_failure_packages "$T/merged.log" | tree_relative "$m"))
    [ "$(printf '%s\n' "$new" | grep -c .)" -eq 1 ]
    [[ "$new" == *"<tree>/.archon/shared/pr.ts"* ]]
}

@test "pristine could not be built: every current failure shown, not excused, worktree is gone" {
    publish_release 0.11.0
    export STUB_TEST_FAIL="workflowRunCommand > applies the config"
    export STUB_PRISTINE_INSTALL_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "test" ]
    grep -q 'Could not build pristine v0.11.0 to compare against' "$GH_ARGV"
    grep -q 'workflowRunCommand > applies the config' "$GH_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ ! -d "$T/wt/archon-update-v0.11.0-pristine" ]
    ! git -C "$T/live" worktree list | grep -q pristine
}

@test "health check fails after the swap: rolled back to the previous sha, ntfy, branch left on the fork" {
    publish_release 0.11.0
    export STUB_HEALTH_FAIL_VERSION=0.11.0
    old_sha=$(live_sha)
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not healthy after 4s: HTTP 500"* ]]
    [[ "$output" == *"rolling back to upstream-sync-0.10 ($old_sha)"* ]]
    [ "$(live_sha)" = "$old_sha" ]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ "$(cat "$T/live/VERSION")" = "0.10.1" ]
    [ "$(restarts)" -eq 2 ]
    [ "$(grep -c "^$T/live :: install --frozen-lockfile\$" "$BUN_ARGV")" -eq 2 ]
    [ "$(status_field last_run_status)" = "failed" ]
    [ "$(status_field last_run_failed)" = "health-rolled-back" ]
    [ ! -f "$ARCHON_ARGV" ]                              # no forge check on an unhealthy engine
    grep -q "^Archon update rolled back | v0.11.0 failed the health check after the swap; $T/live is back on upstream-sync-0.10 @ ${old_sha:0:12} and healthy" "$NTFY_LOG"
    [ "$(issues_filed)" -eq 1 ]
    grep -q -- '--title Upstream v0.11.0: unhealthy after swap, rolled back' "$GH_ARGV"
    git -C "$T/origin.git" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0
    git -C "$T/live" show-ref --verify --quiet refs/heads/upstream-sync-0.11.0
    [ ! -d "$T/wt/archon-update-v0.11.0" ]

    rolled=$(git -C "$T/origin.git" rev-parse refs/heads/upstream-sync-0.11.0)
    [ "$(cat "$T/state/archon-update-rolled-back-v0.11.0")" = "$rolled" ]

    # the next attempt does not adopt the branch it rolled back
    export STUB_HEALTH_FAIL_VERSION=""
    rm -f "$NTFY_LOG" "$SYSTEMCTL_ARGV" "$BUN_ARGV"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "adopt" ]
    [ "$(live_sha)" = "$old_sha" ]
    [ ! -f "$SYSTEMCTL_ARGV" ]
    [ ! -f "$BUN_ARGV" ]
    grep -q '^Archon update FAILED: adopt | origin/upstream-sync-0.11.0 is the build that was rolled back' "$NTFY_LOG"

    # a fixed commit pushed on top is adopted
    rm -rf "$T/fix" && git clone -q -b upstream-sync-0.11.0 "$T/origin.git" "$T/fix" 2>/dev/null
    (cd "$T/fix" && echo fixed > FIX.md && git add FIX.md && git commit -q -m "fix the swap" && git push -q origin upstream-sync-0.11.0)
    rm -f "$NTFY_LOG"
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"adopting the hand-resolved origin/upstream-sync-0.11.0"* ]]
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ -f "$T/live/FIX.md" ]
    [ "$(status_field outcome)" = "updated" ]
}

@test "the forge check fails after a healthy swap: rolled back, plugins re-pinned at the old tag, one issue" {
    publish_release 0.11.0
    export STUB_FORGE_FAIL_VERSION=0.11.0
    old_sha=$(live_sha)
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"upstream-sync-0.11.0 could not reach the forge after the swap — rolling back to upstream-sync-0.10 ($old_sha)"* ]]
    [ "$(live_sha)" = "$old_sha" ]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
    [ "$(cat "$T/live/VERSION")" = "0.10.1" ]
    [ "$(restarts)" -eq 2 ]
    [ "$(status_field last_run_failed)" = "forge-rolled-back" ]
    [ "$(cat "$ARCHON_ARGV")" = "plugin update coleam00/Archon/plugins/forge-github@v0.11.0
workflow run archon-forge-check --cwd $T/projects/reli archon-update v0.11.0: forge smoke check (ARCHON_QUOTA_OVERRIDE=1)
plugin update coleam00/Archon/plugins/forge-github@v0.10.1" ]
    [ "$(grep -c '' "$NTFY_LOG")" -eq 1 ]
    grep -q "^Archon update rolled back | v0.11.0 could not reach the forge after the swap; $T/live is back on upstream-sync-0.10 @ ${old_sha:0:12} and healthy. Branch" "$NTFY_LOG"
    [ "$(issues_filed)" -eq 1 ]
    grep -q -- '--title Upstream v0.11.0: forge check failed after swap, rolled back' "$GH_ARGV"
    grep -q 'forge metadata failed: no forge plugin claims github.com' "$GH_ARGV"
    [ "$(cat "$T/state/archon-update-rolled-back-v0.11.0")" = "$(git -C "$T/origin.git" rev-parse refs/heads/upstream-sync-0.11.0)" ]
}

@test "a re-pin at the old tag that fails after a forge rollback is named in the ntfy and the issue" {
    publish_release 0.11.0
    export STUB_FORGE_FAIL_VERSION=0.11.0 STUB_PLUGIN_UPDATE_FAIL='*@v0.10.1'
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "forge-rolled-back" ]
    grep -q "^Archon update rolled back | .* and healthy. Re-pinning coleam00/Archon/plugins/forge-github at v0.10.1 failed — see the log. Branch" "$NTFY_LOG"
    grep -q "(healthy). Re-pinning coleam00/Archon/plugins/forge-github at v0.10.1 failed — see the log." "$GH_ARGV"
}

@test "with several required plugins, the rollback quotes the plugin that failed, not a later one that passed" {
    publish_release 0.11.0
    export ARCHON_UPDATE_REQUIRED_PLUGINS="coleam00/Archon/plugins/forge-github coleam00/Archon/plugins/other"
    export STUB_PLUGIN_UPDATE_FAIL='*/forge-github@v0.11.0'
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "forge-rolled-back" ]
    grep -q '^plugin update coleam00/Archon/plugins/other@v0.11.0$' "$ARCHON_ARGV"
    [ "$(grep -c '^workflow run archon-forge-check ' "$ARCHON_ARGV")" -eq 0 ]
    grep -q "The failing step's log, $T/logs/archon-update-v0.11.0-plugin-forge-github-v0.11.0.log on" "$GH_ARGV"
    grep -q 'could not fetch coleam00/Archon/plugins/forge-github@v0.11.0: network unreachable' "$GH_ARGV"
}

@test "a required plugin not installed yet is added at the engine's tag" {
    publish_release 0.11.0
    export STUB_PLUGIN_NOT_INSTALLED=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sed -n 1,2p "$ARCHON_ARGV")" = "plugin update coleam00/Archon/plugins/forge-github@v0.11.0
plugin add coleam00/Archon/plugins/forge-github@v0.11.0" ]
    grep -q '^workflow run archon-forge-check ' "$ARCHON_ARGV"
    [ "$(status_field outcome)" = "updated" ]
}

@test "under ARCHON_RUN_AS=archon the plugins are installed as the archon user" {
    publish_release 0.11.0
    export ARCHON_RUN_AS=archon ARCHON_HOME_DIR="$T/archon-home"
    mkdir -p "$T/archon-home/.bun/bin"
    ln -s "$T/bin/archon" "$T/archon-home/.bun/bin/archon"
    # sudo: log the argv, drop -n / -u <user>, then run what the factory user would.
    cat > "$T/bin/sudo" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/sudo-argv"
while :; do
    case "$1" in
        -n) shift ;;
        -u) shift 2 ;;
        *) break ;;
    esac
done
case "$1" in
    */archon-as-archon) shift; exec "$T/bin/archon" "$@" ;;
    # setpriv --no-new-privs -- env -i: run without -i, the stubs read their env
    setpriv) shift 5; exec env "$@" ;;
    /usr/bin/systemctl) shift; echo "$*" >> "$SYSTEMCTL_ARGV"; exit 0 ;;
esac
echo "sudo stub: unexpected $*" >&2; exit 2
STUB
    chmod +x "$T/bin/sudo"
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx -- "-n -u archon setpriv --no-new-privs -- env -i HOME=$T/archon-home USER=archon LOGNAME=archon LANG=C.UTF-8 PATH=$T/archon-home/.bun/bin:/usr/local/bin:/usr/bin:/bin archon plugin update coleam00/Archon/plugins/forge-github@v0.11.0" "$T/sudo-argv"
    grep -q -- "^-n -u archon /usr/local/bin/archon-as-archon workflow run archon-forge-check --cwd $T/projects/reli " "$T/sudo-argv"
    [ "$(status_field outcome)" = "updated" ]
}

@test "conflict resolved by hand and pushed to the fork: adopted, merge skipped, proven, swapped" {
    publish_release 0.11.0 conflict
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "merge" ]
    old_sha=$(live_sha)

    # the resolution, made where the issue says: a worktree of the live repo
    git -C "$T/live" worktree add -q -b upstream-sync-0.11.0 "$T/hand" upstream-sync-0.10
    (
        cd "$T/hand"
        git merge -q v0.11.0 >/dev/null 2>&1 || true
        printf 'readme v2 (0.11.0)\nfactory line\n' > README.md
        git add -A && git commit -q --no-edit
        git push -q -u origin upstream-sync-0.11.0 2>/dev/null
    )
    resolved=$(git -C "$T/hand" rev-parse HEAD)
    # leftovers of the hand resolution in the same names are fine: the branch is on the fork
    git -C "$T/live" worktree remove "$T/hand"

    rm -f "$NTFY_LOG" "$BUN_ARGV"
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"deleting leftover local branch upstream-sync-0.11.0"* ]]
    [[ "$output" == *"adopting the hand-resolved origin/upstream-sync-0.11.0 at $resolved (contains v0.11.0 and $old_sha) — merge skipped"* ]]
    [[ "$output" != *"+ git merge --no-edit"* ]]
    wt="$T/wt/archon-update-v0.11.0"
    grep -q "^$wt :: run type-check\$" "$BUN_ARGV"
    grep -q "^$wt :: --filter \* test \$" "$BUN_ARGV"
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ "$(live_sha)" = "$resolved" ]
    [ "$(git -C "$T/origin.git" rev-parse refs/heads/upstream-sync-0.11.0)" = "$resolved" ]
    [ "$(cat "$T/live/VERSION")" = "0.11.0" ]
    [ -f "$T/live/FACTORY.md" ]
    [ "$(status_field outcome)" = "updated" ]
    grep -q '^Archon updated v0.10.1 → v0.11.0 |' "$NTFY_LOG"
}

@test "a fork branch that lacks the live HEAD or the tag is not adopted" {
    publish_release 0.11.0
    # a branch on the fork made from the tag alone: the factory commit is missing
    rm -rf "$T/bad" && git clone -q "$T/upstream.git" "$T/bad" 2>/dev/null
    (cd "$T/bad" && git checkout -q -b upstream-sync-0.11.0 v0.11.0 && git push -q "$T/origin.git" upstream-sync-0.11.0)
    before=$(live_sha)
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "adopt" ]
    grep -q '^Archon update FAILED: adopt | origin/upstream-sync-0.11.0 exists but does not contain both v0.11.0 and the live HEAD' "$NTFY_LOG"
    [ "$(live_sha)" = "$before" ]
    [ ! -f "$BUN_ARGV" ]
    [ ! -f "$SYSTEMCTL_ARGV" ]
}

@test "a cron-launched workflow the new engine stops listing fails validation" {
    publish_release 0.11.0
    export STUB_VALIDATE_NEW_DROP=archon-architect
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "validate" ]
    [[ "$output" == *"$T/projects/reli: !missing:archon-architect"* ]]
    [ "$(live_branch)" = "upstream-sync-0.10" ]

    # a required workflow missing under both engines is not a regression
    export STUB_VALIDATE_NEW_DROP="" ARCHON_UPDATE_REQUIRED_WORKFLOWS="archon-ship archon-not-installed"
    rm -f "$T/state/archon-update-issue-v0.11.0"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"errors before [!missing:archon-not-installed archon-smart-pr-review] after [!missing:archon-not-installed archon-smart-pr-review]"* ]]
}

@test "a retired workflow the new tree no longer ships is no regression, and the forge smoke becomes the command" {
    publish_release 0.11.0 retire-forge-check
    export ARCHON_UPDATE_RETIRED_WORKFLOWS=archon-architect
    export STUB_VALIDATE_NEW_DROP=archon-architect
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    # v0.15+ reads "remote" as a URL: "origin" names no forge host (#399)
    grep -qF 'forge check --json --data {"remote":"https://github.com/alexsiri7/reli.git","operations":["pr.view","pr.create","pr.merge"]}' "$ARCHON_ARGV"
    ! grep -q 'workflow run archon-forge-check' "$ARCHON_ARGV" || false
    [[ "$output" == *"and archon forge check in $T/projects/reli passed"* ]]
}

@test "a retired workflow the new tree still ships but the new CLI does not list still fails validation" {
    (
        cd "$T/live"
        mkdir -p .archon/workflows/factory
        echo "name: archon-architect" > .archon/workflows/factory/archon-architect.yaml
        git add -A && git commit -q -m "fork: ships archon-architect"
        git push -q origin upstream-sync-0.10 2>/dev/null
    )
    publish_release 0.11.0
    export ARCHON_UPDATE_RETIRED_WORKFLOWS=archon-architect
    export STUB_VALIDATE_NEW_DROP=archon-architect
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "validate" ]
    [[ "$output" == *"$T/projects/reli: !missing:archon-architect"* ]]
    [ "$(live_branch)" = "upstream-sync-0.10" ]
}

@test "validation runs with the factory's default provider" {
    load_fn validate_errors
    REQUIRED_WORKFLOWS="" VALIDATE_DEFAULT_ASSISTANT=claude
    fake_cli() {
        echo "Results: 1 workflow"
        if [ "${DEFAULT_AI_ASSISTANT:-}" = claude ]; then echo "  wf-a  ok"; else echo "  wf-a  ERRORS"; fi
    }
    run validate_errors fake_cli -- "$T"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    VALIDATE_DEFAULT_ASSISTANT=""
    run validate_errors fake_cli -- "$T"
    [ "$output" = "wf-a" ]
}

@test "an active archon run defers the update: nothing fetched, status deferred, last_ok untouched" {
    publish_release 0.11.0
    export STUB_ARCHON_RUNNING=archon-ship
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"archon run(s) active: archon-ship (/mnt/ext-fast/reli) — deferring the update"* ]]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field outcome)" = "deferred" ]
    [ "$(status_field last_ok)" = "0" ]
    [ "$(git -C "$T/live" tag | wc -l)" -eq 2 ]
    [ ! -f "$BUN_ARGV" ]
    [ ! -f "$NTFY_LOG" ]

    export STUB_ARCHON_RUNNING="" STUB_PGREP_HIT=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"'archon workflow run' process is alive — deferring"* ]]

    export STUB_PGREP_HIT=0 STUB_ARCHON_RUNS_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"cannot list archon runs this tick — deferring"* ]]
    [ "$(status_field outcome)" = "deferred" ]
}

@test "--retry-deferred does nothing unless the last run deferred" {
    publish_release 0.11.0
    run "$SCRIPT" --retry-deferred
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -f "$T/state/archon-update-status" ]
    [ ! -f "$BUN_ARGV" ]
    [ "$(git -C "$T/live" tag | wc -l)" -eq 2 ]

    local outcome
    for outcome in failed noop updated; do
        printf 'last_run=1\nlast_run_status=ok\nlast_ok=1\noutcome=%s\n' "$outcome" > "$T/state/archon-update-status"
        cp "$T/state/archon-update-status" "$T/status-before"
        run "$SCRIPT" --retry-deferred
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        cmp "$T/status-before" "$T/state/archon-update-status"
    done
    [ ! -f "$BUN_ARGV" ]
    [ ! -f "$NTFY_LOG" ]
}

@test "a deferred update is retried by --retry-deferred and goes through once runs clear" {
    publish_release 0.11.0
    export STUB_ARCHON_RUNNING=archon-ship
    run "$SCRIPT"
    [ "$(status_field outcome)" = "deferred" ]

    run "$SCRIPT" --retry-deferred
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== archon update start (retrying a deferred update) ==="* ]]
    [[ "$output" == *"— deferring the update"* ]]
    [ "$(status_field outcome)" = "deferred" ]
    [ ! -f "$BUN_ARGV" ]

    export STUB_ARCHON_RUNNING=""
    run "$SCRIPT" --retry-deferred
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(status_field outcome)" = "updated" ]
    [ "$(live_branch)" = "upstream-sync-0.11.0" ]
    [ "$(status_field last_ok)" = "$(status_field last_run)" ]

    run "$SCRIPT" --retry-deferred
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a second tick while one runs exits at the lock" {
    publish_release 0.11.0
    ( flock 9; touch "$T/locked"; sleep 3 ) 9>"$T/state/archon-update.lock" &
    until [ -e "$T/locked" ]; do sleep 0.05; done
    run "$SCRIPT"
    wait
    [ "$status" -eq 0 ]
    [[ "$output" == *"another archon-update run holds"* ]]
    [ ! -f "$BUN_ARGV" ]
}

@test "missing NTFY_TOPIC fails before doing anything" {
    : > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -f "$T/state/archon-update-status" ]
}

@test "a pristine log missing one ◀ line, whose every group still reported Ran, is no crash and no group-count difference (v0.14.0, 2026-11-22)" {
    load_fn crash_group_counts
    load_fn crash_group_regressions
    load_fn group_counts
    local merged="$BATS_TEST_TMPDIR/merged.log" pristine="$BATS_TEST_TMPDIR/pristine.log"
    cat > "$merged" <<'LOG'
@archon/core test: Ran 3 tests across 1 file. [0.10s]
@archon/core test: ◀ @archon/core ./src/a.test.ts 0.1s
@archon/core test: Ran 5 tests across 1 file. [0.20s]
@archon/core test: ◀ @archon/core ./src/b.test.ts 0.2s
LOG
    # Same two groups; interleaved output lost b's ◀ line, its Ran line survived.
    cat > "$pristine" <<'LOG'
@archon/core test: Ran 3 tests across 1 file. [0.10s]
@archon/core test: ◀ @archon/core ./src/a.test.ts 0.1s
@archon/core test: Ran 5 tests across 1 file. [0.20s]
LOG
    [ "$(crash_group_counts "$pristine")" = "0 @archon/core test" ]
    run crash_group_regressions "$merged" "$pristine"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(group_counts "$merged")" = "$(group_counts "$pristine")" ]
}

@test "a merged group that crashed (◀ with no Ran) is still a regression against a pristine log missing a ◀ line" {
    load_fn crash_group_counts
    load_fn crash_group_regressions
    local merged="$BATS_TEST_TMPDIR/merged.log" pristine="$BATS_TEST_TMPDIR/pristine.log"
    cat > "$merged" <<'LOG'
@archon/core test: Ran 3 tests across 1 file. [0.10s]
@archon/core test: ◀ @archon/core ./src/a.test.ts 0.1s
@archon/core test: ◀ @archon/core ./src/b.test.ts 0.2s
LOG
    cat > "$pristine" <<'LOG'
@archon/core test: Ran 3 tests across 1 file. [0.10s]
@archon/core test: ◀ @archon/core ./src/a.test.ts 0.1s
@archon/core test: Ran 5 tests across 1 file. [0.20s]
LOG
    run crash_group_regressions "$merged" "$pristine"
    [ "$output" = "@archon/core test" ]
}

# The real REQUIRED_WORKFLOWS default read straight out of the script text —
# every other test in this file overrides ARCHON_UPDATE_REQUIRED_WORKFLOWS
# (see setup()), so none of them would catch the production default itself
# drifting from what sweep-audits.sh actually launches.
required_workflows_default() {
    sed -n 's/^REQUIRED_WORKFLOWS="\${ARCHON_UPDATE_REQUIRED_WORKFLOWS-\(.*\)}"$/\1/p' "$SCRIPT"
}

sweep_audit_workflows() {
    awk '/^audit_spec\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$CRON_DIR/sweep-audits.sh" \
        | sed -n 's/^ *workflow=\([^ ]*\).*/\1/p'
}

@test "REQUIRED_WORKFLOWS' real default lists every workflow sweep-audits.sh's audit_spec can launch" {
    local required launched workflow missing=""
    required="$(required_workflows_default)"
    launched="$(sweep_audit_workflows)"
    [ -n "$required" ]
    [ -n "$launched" ]
    while read -r workflow; do
        [ -n "$workflow" ] || continue
        [[ " $required " == *" $workflow "* ]] || missing="$missing $workflow"
    done <<< "$launched"
    [ -z "$missing" ] || { echo "audit_spec workflows missing from REQUIRED_WORKFLOWS:$missing"; false; }
}
