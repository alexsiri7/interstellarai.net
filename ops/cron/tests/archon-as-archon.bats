#!/usr/bin/env bats
# Tests for ops/host/archon-user/archon-as-archon — the only door from the
# owner's cron jobs into the factory user. Runs the wrapper as the current user
# through its test hook (ARCHON_AS_TEST=1, ARCHON_AS_DRY_EXEC=1 prints the
# directory, environment and argv it would exec).
#
# Run: bunx bats ops/cron/tests/archon-as-archon.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    W="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/archon-user" && pwd)/archon-as-archon"
    mkdir -p "$T/home/repos/reli/.git" "$T/home/repos/filmduel/.git" "$T/home/.local/bin" "$T/home/tmp" \
             "$T/owner/reli/ops/cron/lib" "$T/owner/filmduel" "$T/owner/notaproject" "$T/elsewhere"
    printf '# comment\nreli\nfilmduel   # trailing\n\n../evil\n' > "$T/projects"
    export ARCHON_AS_TEST=1 ARCHON_AS_DRY_EXEC=1
    export ARCHON_AS_HOME="$T/home" ARCHON_AS_PROJECTS_FILE="$T/projects" ARCHON_AS_OWNER_BASE="$T/owner"
    export ARCHON_AS_ARCHON_BIN=/usr/local/lib/archon-user/bin/archon
    export ARCHON_AS_APP_ENV_LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/factory-gh-app" && pwd)/app-env.sh"
    export ARCHON_AS_GITHUB_ORIGIN_LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/../lib" && pwd)/github-origin.sh"
    export ARCHON_AS_WORKFLOW_RUN_FLAGS_LIB="${W%/*}/workflow-run-flags.sh"
    unset SUDO_USER
    # A secret in the caller's environment must never reach the child.
    export RELI_DB_URL=postgres://secret NTFY_TOPIC=secret-topic GH_TOKEN=ghp_secret CLAUDE_CONFIG_DIR=/home/asiri/.claude
}

@test "GitHub App mode: off by default, on only with FACTORY_APP_ENABLED=1, values read as data" {
    d="$T/home/.config/factory-gh-app"; mkdir -p "$d"; : > "$d/key.pem"
    printf 'FACTORY_APP_ID=5968592\nFACTORY_APP_SLUG=alex-siri-ltd-factory\nFACTORY_APP_BOT_ID=362415236\n' > "$d/app.env"
    run "$W" claude-probe
    [[ "$output" != *GITHUB_APP_ID* && "$output" != *GIT_AUTHOR* ]]
    printf 'FACTORY_APP_ENABLED=1\n' >> "$d/app.env"
    run "$W" claude-probe
    [[ "$output" == *"ENV=GITHUB_APP_ID=5968592"* ]]
    [[ "$output" == *"ENV=GITHUB_APP_SLUG=alex-siri-ltd-factory"* ]]
    [[ "$output" == *"ENV=GITHUB_APP_PRIVATE_KEY_PATH=$d/key.pem"* ]]
    [[ "$output" == *"ENV=GIT_AUTHOR_NAME=alex-siri-ltd-factory[bot]"* ]]
    [[ "$output" == *"ENV=GIT_COMMITTER_EMAIL=362415236+alex-siri-ltd-factory[bot]@users.noreply.github.com"* ]]
    # no key: off
    rm "$d/key.pem"
    run "$W" claude-probe
    [[ "$output" != *GITHUB_APP_ID* ]]
    # malformed value: off, and nothing executed
    : > "$d/key.pem"
    printf 'FACTORY_APP_ENABLED=1\nFACTORY_APP_ID=$(touch %s/pwned)\nFACTORY_APP_SLUG=x\nFACTORY_APP_BOT_ID=1\n' "$T" > "$d/app.env"
    run "$W" claude-probe
    [[ "$output" != *GITHUB_APP_ID* ]]
    [ ! -e "$T/pwned" ]
}

@test "workflow run from the owner's clone runs in the factory clone, no --cwd passed on" {
    cd "$T/owner/reli"
    run "$W" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/reli"* ]]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon workflow run archon-ship fix #12"* ]]
}

@test "the child environment is built from scratch: no caller secrets, the factory's own settings" {
    cd "$T/owner/reli"
    run "$W" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    [[ "$output" != *secret* ]]
    [[ "$output" != *CLAUDE_CONFIG_DIR* ]]
    [[ "$output" == *"ENV=HOME=$T/home"* ]]
    [[ "$output" == *"ENV=CLAUDECODE=0"* ]]
    [[ "$output" == *"ENV=ENABLE_CLAUDEAI_MCP_SERVERS=false"* ]]
    [[ "$output" == *"ENV=TMPDIR=$T/home/tmp"* ]]
    [[ "$output" == *"ENV=PATH=/usr/local/lib/archon-user/gh-shim:$T/home/.bun/bin:"* ]]
}

@test "archon-serve.service's PATH is the one archon_env builds, gh-shim first" {
    mkdir -p "$T/home/.local/opt/flutter/bin" "$T/home/.local/opt/jdk/bin"
    cd "$T/owner/reli"
    run "$W" workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    env_path=$(grep '^ENV=PATH=' <<<"$output")
    env_path="${env_path#ENV=PATH=}"
    unit_path=$(grep '^Environment=PATH=' "$(dirname "$W")/archon-serve.service")
    unit_path="${unit_path#Environment=PATH=}"
    [ "${env_path//"$T/home"//mnt/ext-fast/archon-home}" = "$unit_path" ]
}

@test "--cwd pointing at the owner's clone is mapped and stripped" {
    run "$W" workflow run archon-pr-maintenance --cwd "$T/owner/filmduel" "PR #7"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/filmduel"* ]]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon workflow run archon-pr-maintenance PR #7"* ]]
}

@test "--cwd=<path> form is mapped too" {
    run "$W" workflow run archon-assist "--cwd=$T/owner/reli" "hi"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/reli"* ]]
}

@test "the factory clone path itself is accepted" {
    run "$W" workflow run archon-assist --dry-run --default-stubs --cwd "$T/home/repos/reli" "x"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon workflow run archon-assist --dry-run --default-stubs x"* ]]
}

@test "flags with values are validated and passed through" {
    cd "$T/owner/reli"
    run "$W" workflow run archon-review --input "scope=87" "review PR #87"
    [ "$status" -eq 0 ]
    [[ "$output" == *"workflow run archon-review --input scope=87 review PR #87"* ]]
    run "$W" workflow run archon-triage-issue "triage #5" --no-worktree
    [ "$status" -eq 0 ]
    [[ "$output" == *"workflow run archon-triage-issue triage #5 --no-worktree"* ]]
}

@test "workflow run without the installed flags file is refused and names install.sh" {
    cd "$T/owner/reli"
    export ARCHON_AS_WORKFLOW_RUN_FLAGS_LIB="$T/missing.sh"
    run "$W" workflow run archon-ship "fix #12"
    [ "$status" -eq 66 ]
    [[ "$output" == *archon-user/install.sh* ]]
}

@test "workflow run outside a project root is refused" {
    cd "$T/elsewhere"
    run "$W" workflow run archon-ship "fix #1"
    [ "$status" -eq 66 ]
    cd "$T/owner/notaproject"
    run "$W" workflow run archon-ship "fix #1"
    [ "$status" -eq 66 ]
    run "$W" workflow run archon-ship --cwd "$T/owner/reli/ops" "fix #1"
    [ "$status" -eq 64 ]
}

@test "dangerous or unknown flags are refused" {
    cd "$T/owner/reli"
    for f in --workflow-source --config --stubs --stubs-init --folder --exec-code --spawn --bogus; do
        run "$W" workflow run archon-assist "$f" /tmp/x "hi"
        [ "$status" -eq 64 ] || { echo "not refused: $f"; return 1; }
    done
}

@test "paths with .. are refused" {
    run "$W" workflow run archon-assist --cwd "$T/owner/reli/../filmduel" "hi"
    [ "$status" -eq 64 ]
    run "$W" workflow runs --all --cwd "$T/owner/reli/../../elsewhere"
    [ "$status" -eq 64 ]
}

@test "a project name from the list that is not a plain name is ignored" {
    mkdir -p "$T/owner/evil" "$T/home/repos/evil/.git"
    run "$W" workflow run archon-assist --cwd "$T/owner/evil" "hi"
    [ "$status" -eq 66 ]
}

@test "unknown verbs and subcommands are refused" {
    run "$W" bash -c id
    [ "$status" -eq 64 ]
    run "$W" workflow install evil
    [ "$status" -eq 64 ]
    run "$W" workflow approve abc
    [ "$status" -eq 64 ]
    run "$W"
    [ "$status" -eq 64 ]
    run "$W" isolation cleanup
    [ "$status" -eq 64 ]
}

@test "read-only verbs map any path inside a project (the ops lib dir) to its clone" {
    run "$W" workflow runs --all --status running --limit 100 --json --cwd "$T/owner/reli/ops/cron/lib"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/reli"* ]]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon workflow runs --all --status running --limit 100 --json"* ]]
}

@test "read-only verbs from an unrelated cwd use the first factory clone" {
    cd "$T/elsewhere"
    run "$W" workflow status
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/reli"* ]]
}

@test "run ids are validated" {
    run "$W" workflow resume "abc-123_x" --detach --json --cwd "$T/owner/reli"
    [ "$status" -eq 0 ]
    [[ "$output" == *"workflow resume abc-123_x --detach --json"* ]]
    run "$W" workflow abandon '$(id)'
    [ "$status" -eq 64 ]
    run "$W" workflow get
    [ "$status" -eq 64 ]
    run "$W" workflow get a b
    [ "$status" -eq 64 ]
}

@test "--status and --limit values are validated" {
    run "$W" workflow runs --status 'running;id'
    [ "$status" -eq 64 ]
    run "$W" workflow runs --limit 1e9
    [ "$status" -eq 64 ]
}

@test "forge-check runs archon forge check with the fixed request in the factory clone" {
    rm -rf "$T/home/repos/filmduel" && git init -q "$T/home/repos/filmduel"
    git -C "$T/home/repos/filmduel" remote add origin https://github.com/Alex-Siri-ltd/filmduel.git
    run "$W" forge-check --cwd "$T/owner/filmduel"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/filmduel"* ]]
    # v0.15+ reads "remote" as a URL; "origin" names no forge host (#399)
    [[ "$output" == *'ARGV: /usr/local/lib/archon-user/bin/archon forge check --json --data {"remote":"https://github.com/Alex-Siri-ltd/filmduel.git","operations":["pr.view","pr.create","pr.merge"]}'* ]]
    # anything but a plain GitHub https URL is refused, and nothing runs
    git -C "$T/home/repos/filmduel" remote set-url origin 'https://github.com/a/b","x":"y'
    run "$W" forge-check --cwd "$T/owner/filmduel"
    [ "$status" -ne 0 ]
    [[ "$output" != *ARGV:* ]]
    run "$W" forge-check --data '{"remote":"evil"}'
    [ "$status" -eq 64 ]
    run "$W" forge-check extra
    [ "$status" -eq 64 ]
}

@test "--version and validate run in a factory clone" {
    run "$W" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon --version"* ]]
    run "$W" validate workflows --cwd "$T/owner/filmduel"
    [ "$status" -eq 0 ]
    [[ "$output" == *"DIR=$T/home/repos/filmduel"* ]]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon validate workflows"* ]]
    run "$W" --version extra
    [ "$status" -eq 64 ]
}

@test "claude-probe runs one haiku request with a bounded timeout" {
    run "$W" claude-probe 45
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARGV: timeout 45 claude -p --model haiku ok"* ]]
    run "$W" claude-probe '5; id'
    [ "$status" -eq 64 ]
}

@test "fuel-probe runs the root-owned probe with the account's token, no arguments" {
    ARCHON_AS_FUEL_PROBE=/x/fuel_probe.py run "$W" fuel-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARGV: timeout 60 python3 /x/fuel_probe.py"* ]]
    run "$W" fuel-probe 5
    [ "$status" -eq 64 ]
}

@test "the factory's Claude token is passed from its token file, read as data" {
    mkdir -p "$T/home/.config/archon-user"
    printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-abcDEF_123\n' > "$T/home/.config/archon-user/claude.env"
    run "$W" claude-probe
    [[ "$output" == *"ENV=CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-abcDEF_123"* ]]
    printf 'CLAUDE_CODE_OAUTH_TOKEN=$(touch %s/pwned)\n' "$T" > "$T/home/.config/archon-user/claude.env"
    run "$W" claude-probe
    [[ "$output" != *CLAUDE_CODE_OAUTH_TOKEN* ]]
    [ ! -e "$T/pwned" ]
}

@test "a missing factory clone is cloned from GitHub, as the factory user" {
    rm -rf "$T/home/repos/filmduel"
    cat > "$T/home/.local/bin/git" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/git-argv"
[ "\$1" = clone ] && mkdir -p "\$4/.git"
exit 0
STUB
    chmod +x "$T/home/.local/bin/git"
    cd "$T/owner/filmduel"
    run "$W" workflow run archon-ship "fix #3"
    [ "$status" -eq 0 ]
    grep -q "clone -q https://github.com/alexsiri7/filmduel.git $T/home/repos/filmduel" "$T/git-argv"
    [[ "$output" == *"DIR=$T/home/repos/filmduel"* ]]
}

@test "refuses to run as anyone but the factory user" {
    export ARCHON_AS_USER=someone-else
    run "$W" --version
    [ "$status" -eq 65 ]
}

@test "the test hook is ignored under sudo (SUDO_USER set)" {
    export SUDO_USER=asiri
    run "$W" --version
    # Real constants apply: not user archon -> 65 (or 66 if /etc/archon-user is absent first).
    [ "$status" -eq 65 ] || [ "$status" -eq 66 ]
}

# The cron scripts detect live runs with pgrep over command lines. After the
# cutover a run shows up as the owner's sudo process plus archon's bun child;
# every guard pattern must still match them the way it matched the old
# "bun ~/.bun/bin/archon workflow run ..." process.
@test "pgrep guard patterns still match the runs the wrapper starts" {
    cd "$T/owner/reli"
    run "$W" workflow run archon-ship "fix #1572"
    child="bun ${output##*ARGV: }"                     # env -> #!/usr/bin/env bun
    parent="sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-ship fix #1572"
    pm_parent="sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-pr-maintenance --cwd /mnt/ext-fast/reli PR #9"
    review_parent="sudo -n -u archon /usr/local/bin/archon-as-archon workflow run archon-review --input scope=87 review PR #87"
    num=1572 repo_dir=/mnt/ext-fast/reli
    for line in "$child" "$parent"; do
        grep -qE "archon workflow run" <<<"$line"                                          # tool-update, issue-pickup
        grep -qE "archon workflow run|cli\.ts workflow run" <<<"$line"                     # archon-update
        grep -qE "archon workflow run archon-(ship|fix-github-issue).*#$num\\b" <<<"$line" # issue-pickup settle guard
        grep -qE "archon workflow run archon-(ship|fix-github-issue)" <<<"$line"           # issue-pickup pick_and_fire
    done
    grep -qE "archon workflow run.*--cwd.*$repo_dir" <<<"$pm_parent"                        # issue-pickup triage guard
    grep -qE "archon workflow run archon-(review|smart-pr-review)" <<<"$review_parent"     # pr-review
}

# gh-probe judges the token by a write it can never complete (a ref at the
# all-zero sha): 422 = may write, 403/404 = may not.
stub_gh() {  # stub_gh <token> <archon-fork-status>
    cat > "$T/home/.local/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in
  "auth status") exit 0 ;;
  "api user --jq .login") echo alexsiri7 ;;
  "auth token") echo "$1" ;;
  *"repos/alexsiri7/Archon/git/refs"*) echo "HTTP/2.0 $2 X"; exit 1 ;;
  *"/git/refs"*) echo "HTTP/2.0 422 Unprocessable Entity"; exit 1 ;;
esac
STUB
    chmod +x "$T/home/.local/bin/gh"
}

@test "gh-probe: a fine-grained token that can write the factory repos and not the fork passes" {
    stub_gh github_pat_abc 404
    run "$W" gh-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS gh: token can write alexsiri7/reli"* ]]
    [[ "$output" == *"PASS gh: token can write alexsiri7/filmduel"* ]]
    [[ "$output" == *"PASS gh: token cannot write alexsiri7/Archon (404)"* ]]
}

@test "gh-probe: a classic token or one that reaches the fork fails" {
    export ARCHON_AS_CONFIG_FILE="$T/no-config"   # not the host's /etc/archon-user/config (it may hold the opt-in)
    stub_gh gho_classic 404
    run "$W" gh-probe
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL gh: not a fine-grained PAT"* ]]
    stub_gh github_pat_abc 422
    run "$W" gh-probe
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL gh: token can write alexsiri7/Archon"* ]]
}

@test "gh-probe: fork write access is a WARN only with the owner's ALLOW_ALL_REPOS_TOKEN=1 opt-in" {
    stub_gh github_pat_abc 422
    export ARCHON_AS_CONFIG_FILE="$T/config"
    printf '# opt-ins\nALLOW_ALL_REPOS_TOKEN=1\n' > "$T/config"
    run "$W" gh-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN gh: token can write alexsiri7/Archon — owner opted in to an all-repositories token"* ]]
    [[ "$output" != *"FAIL"* ]]
    for c in 'ALLOW_ALL_REPOS_TOKEN=0' 'ALLOW_ALL_REPOS_TOKEN=yes' '# ALLOW_ALL_REPOS_TOKEN=1' 'ALLOW_ALL_REPOS_TOKEN=1x'; do
        printf '%s\n' "$c" > "$T/config"
        run "$W" gh-probe
        [ "$status" -eq 1 ] || { echo "accepted: $c"; return 1; }
        [[ "$output" == *"FAIL gh: token can write alexsiri7/Archon"*"--allow-all-repos-token"* ]]
    done
    rm -f "$T/config"
    run "$W" gh-probe
    [ "$status" -eq 1 ]
}

# A factory repo that moved off alexsiri7 (filmduel -> Alex-Siri-ltd): the
# fine-grained PAT gets 404 on the old path, the App's org installation 422.
stub_moved_repo() {  # PAT: filmduel 404; App: minter + curl stubs; App mode off
    stub_gh github_pat_abc 404
    sed -i 's#^  \*"/git/refs"\*)#  *"repos/alexsiri7/filmduel/git/refs"*) echo "HTTP/2.0 404 Not Found"; exit 1 ;;\n&#' "$T/home/.local/bin/gh"
    cat > "$T/minter" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  --installations) printf '1\talexsiri7\n2\tAlex-Siri-ltd\n' ;;
  "--owner Alex-Siri-ltd") echo ghs_apptoken ;;
  *) exit 1 ;;
esac
STUB
    cat > "$T/home/.local/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The App token must arrive on stdin, never on argv.
[[ "$*" == *ghs_apptoken* ]] && { echo "token on argv" >&2; exit 9; }
grep -q '^Authorization: Bearer ghs_apptoken$' || { printf 401; exit 0; }
if [[ "$*" == *"/repos/Alex-Siri-ltd/filmduel/git/refs"* ]]; then printf 422; else printf 404; fi
STUB
    chmod +x "$T/minter" "$T/home/.local/bin/curl"
    export ARCHON_AS_APP_MINTER="$T/minter" ARCHON_AS_GITHUB_API=https://api.invalid
    d="$T/home/.config/factory-gh-app"; mkdir -p "$d"; : > "$d/key.pem"
    printf 'FACTORY_APP_ID=1\nFACTORY_APP_SLUG=f\nFACTORY_APP_BOT_ID=2\n' > "$d/app.env"
}

@test "gh-probe: a repo that moved to another owner passes through the GitHub App when App mode is on" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    run "$W" gh-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS gh: token can write alexsiri7/reli"* ]]
    [[ "$output" == *"PASS gh: Alex-Siri-ltd/filmduel is writable through the factory GitHub App"* ]]
    [[ "$output" != *ghs_apptoken* ]]
}

@test "gh-probe: a moved repo still fails with App mode off, naming the App as the way in" {
    stub_moved_repo
    run "$W" gh-probe
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL gh: token cannot write alexsiri7/filmduel (write probe answered 404; want 422) — if it moved to another owner, only the factory GitHub App can reach it"* ]]
}

@test "gh-probe: App mode on but no installation can write the repo still fails" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    printf '#!/usr/bin/env bash\nprintf 403\n' > "$T/home/.local/bin/curl"
    run "$W" gh-probe
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL gh: token cannot write alexsiri7/filmduel (write probe answered 404; want 422)"* ]]
    [[ "$output" != *"factory-gh-app/setup --enable"* ]]
}

@test "selftest's PATH-check line passes when the gh-shim wrapper is first on PATH, fails otherwise" {
    mkdir -p "$T/ghshim"
    cat > "$T/ghshim/gh" <<'STUB'
#!/usr/bin/env bash
STUB
    chmod +x "$T/ghshim/gh"
    export ARCHON_AS_GH_SHIM_DIR="$T/ghshim"
    run "$W" selftest
    [[ "$output" == *"PASS gh: the comment-marking wrapper is first on PATH (#298)"* ]]

    rm "$T/ghshim/gh"
    mkdir -p "$T/home/.local/bin"
    stub_gh github_pat_abc 404
    run "$W" selftest
    [[ "$output" == *"FAIL gh resolves to $T/home/.local/bin/gh, not $T/ghshim/gh — factory comments would lack <!-- lachesis:automated --> (re-run install.sh)"* ]]
}

@test "selftest survives no gh resolving anywhere and still reaches the PATH-check line and the summary" {
    # archon_env's PATH is gh-shim, then the factory's own toolchains, then a
    # fixed system tail; emptying all three (ARCHON_AS_SYSTEM_PATH_TAIL is the
    # test-only override for the tail, which install.sh's real PATH cannot
    # otherwise avoid putting a real gh on) makes `command -v gh` itself find
    # nothing, the one shape that reaches the bare `out=$(...)` assignment's
    # failure under `set -e`.
    export ARCHON_AS_GH_SHIM_DIR="$T/no-such-shim"
    export ARCHON_AS_SYSTEM_PATH_TAIL="$T/no-such-system-bin"
    run "$W" selftest
    [[ "$output" == *"FAIL gh resolves to nothing, not $T/no-such-shim/gh — factory comments would lack <!-- lachesis:automated --> (re-run install.sh)"* ]]
    [[ "$output" == *"selftest: "*" failure(s)"* ]]
}

@test "selftest's docker line passes when docker on PATH is not executable, warns when it is (#367)" {
    mkdir -p "$T/sysbin"
    printf '#!/bin/sh\n' > "$T/sysbin/docker"
    chmod 0644 "$T/sysbin/docker"
    export ARCHON_AS_SYSTEM_PATH_TAIL="$T/sysbin"
    run "$W" selftest
    [[ "$output" == *"PASS docker: not executable by "*" (verification-image cleanup is skipped, #367)"* ]]

    chmod 0755 "$T/sysbin/docker"
    run "$W" selftest
    [[ "$output" == *"WARN docker executable by "*" at $T/sysbin/docker — every run's verification-image cleanup logs 'inventory failed' (#367); re-run install.sh"* ]]
}

@test "selftest survives a getent that fails for a missing asiri account and still reaches the PATH-check line" {
    mkdir -p "$T/bin"
    cat > "$T/bin/getent" <<'STUB'
#!/usr/bin/env bash
[ "$1" = passwd ] && [ "$2" = asiri ] && exit 2
exec /usr/bin/getent "$@"
STUB
    chmod +x "$T/bin/getent"
    export PATH="$T/bin:$PATH"
    mkdir -p "$T/ghshim"
    cat > "$T/ghshim/gh" <<'STUB'
#!/usr/bin/env bash
STUB
    chmod +x "$T/ghshim/gh"
    export ARCHON_AS_GH_SHIM_DIR="$T/ghshim"
    run "$W" selftest
    [[ "$output" == *"PASS gh: the comment-marking wrapper is first on PATH (#298)"* ]]
    [[ "$output" == *"selftest: "*" failure(s)"* ]]
}

@test "selftest sweep skips exactly Debian's dpkg/apt/alternatives backups in /var/backups" {
    eval "$(grep -E '^SYSTEM_BACKUPS_RE=' "$W")"
    for f in dpkg.status.0 dpkg.status.1.gz dpkg.arch.0 dpkg.arch.6.gz dpkg.diversions.0 dpkg.statoverride.3.gz \
             apt.extended_states.0 apt.extended_states.2.gz alternatives.tar.0 alternatives.tar.1.gz dpkg.status; do
        [[ "/var/backups/$f" =~ $SYSTEM_BACKUPS_RE ]] || { echo "not skipped: $f"; return 1; }
    done
    for f in passwd.bak shadow.bak group.bak gshadow.bak dpkg.status.0/x dpkg.statusx dpkg.status.0.gz.bak \
             sub/dpkg.status.0 secrets.tar.gz; do
        ! [[ "/var/backups/$f" =~ $SYSTEM_BACKUPS_RE ]] || { echo "wrongly skipped: $f"; return 1; }
    done
    ! [[ "/home/x/var/backups/dpkg.status.0" =~ $SYSTEM_BACKUPS_RE ]]
}

@test "worktree-trim drops cargo build dirs idle 6 hours, keeps fresh ones; --dry-run removes nothing" {
    echo notcloned > "$T/noprojects"   # no clone: the worktree half makes no gh calls
    export ARCHON_AS_PROJECTS_FILE="$T/noprojects"
    bd="$T/home/.cache/cargo-build"
    mkdir -p "$bd/ab/old1/debug/deps" "$bd/cd/new1/debug/deps" "$bd/ab/mixed/debug" "$bd/ef/recent/debug"
    touch -d '7 hours ago' "$bd/ab/old1/debug/deps/libx.rlib" "$bd/ab/old1/debug/deps" "$bd/ab/old1/debug" "$bd/ab/old1"
    touch -d '5 hours ago' "$bd/ef/recent/debug/x" "$bd/ef/recent/debug" "$bd/ef/recent"
    touch "$bd/cd/new1/debug/deps/liby.rlib"
    touch -d '3 days ago' "$bd/ab/mixed" "$bd/ab/mixed/debug"; touch "$bd/ab/mixed/debug/fresh"
    run "$W" worktree-trim --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would remove cargo build dir $bd/ab/old1 "* ]]
    [[ "$output" != *new1* && "$output" != *mixed* && "$output" != *recent* ]]
    [ -d "$bd/ab/old1" ]
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed 1 idle cargo build dirs"* ]]
    [ ! -e "$bd/ab/old1" ] && [ -d "$bd/ab/mixed" ] && [ -d "$bd/cd/new1" ] && [ -d "$bd/ef/recent" ]
}

# build_dir <dir> <source path...>: a Cargo build dir whose dep-info names the
# given sources, nothing written to it for an hour.
build_dir() {
    local d="$1"; shift
    mkdir -p "$d/debug/deps"
    echo "$d/debug/deps/x.d: $*" > "$d/debug/deps/x.d"
    touch -d '1 hour ago' "$d/debug/deps/x.d" "$d/debug/deps" "$d/debug" "$d"
}

@test "worktree-trim --cargo-orphans drops build dirs whose workspace is gone, keeps live, unattributed and fresh ones; --dry-run removes nothing" {
    echo notcloned > "$T/noprojects"
    export ARCHON_AS_PROJECTS_FILE="$T/noprojects"
    ws="$T/home/.archon/workspaces/alexsiri7/p"
    wt="$ws/worktrees/archon"
    mkdir -p "$wt/task-archon-ship-live/src"; touch "$wt/task-archon-ship-live/src/lib.rs"
    bd="$T/home/.cache/cargo-build"
    build_dir "$bd/aa/gone" "$wt/task-archon-ship-gone/src/lib.rs"
    build_dir "$bd/aa/scratch" "$ws/artifacts/runs/r1/.archon/scratch/nodes/n/x/src/lib.rs"
    build_dir "$bd/bb/live" "$wt/task-archon-ship-live/src/lib.rs" "$wt/task-archon-ship-live/src/deleted.rs"
    build_dir "$bd/cc/registry" "$T/home/.cargo/registry/src/x/lib.rs"
    build_dir "$bd/dd/fresh" "$wt/task-archon-ship-gone/src/lib.rs"; touch "$bd/dd/fresh/debug/deps/x.d"
    mkdir -p "$bd/ee/empty/debug"; touch -d '1 hour ago' "$bd/ee/empty/debug" "$bd/ee/empty"
    # No gh may run: any call fails the trim's output check below.
    printf '#!/usr/bin/env bash\necho GH-CALLED\n' > "$T/home/.local/bin/gh"; chmod +x "$T/home/.local/bin/gh"
    run "$W" worktree-trim --cargo-orphans --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would remove cargo build dir $bd/aa/gone ("*"MB, workspace gone)"* ]]
    [[ "$output" == *"would remove cargo build dir $bd/aa/scratch ("*"MB, workspace gone)"* ]]
    [[ "$output" == *"dry run — 2 orphaned cargo build dirs"* ]]
    [ -d "$bd/aa/gone" ] && [ -d "$bd/aa/scratch" ]
    run "$W" worktree-trim --cargo-orphans
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed 2 cargo build dirs whose workspace is gone"* ]]
    [[ "$output" != *GH-CALLED* ]]
    [ ! -e "$bd/aa" ]
    [ -d "$bd/bb/live" ] && [ -d "$bd/cc/registry" ] && [ -d "$bd/dd/fresh" ] && [ -d "$bd/ee/empty" ]
}

@test "worktree-trim drops the build dir of a worktree whose pull request is closed, keeps one whose run has no PR or an open one" {
    echo testproj > "$T/projects"
    git init -q "$T/home/repos/testproj"
    git -C "$T/home/repos/testproj" remote add origin https://github.com/alexsiri7/testproj.git
    wt="$T/home/.archon/workspaces/alexsiri7/testproj/worktrees/archon"
    mkdir -p "$wt/task-archon-ship-merged/src" "$wt/task-archon-ship-running/src" "$wt/task-archon-ship-reopened/src"
    touch "$wt/task-archon-ship-merged/src/lib.rs" "$wt/task-archon-ship-running/src/lib.rs" "$wt/task-archon-ship-reopened/src/lib.rs"
    # The stub stands in for gh and its --jq filter: one merged PR, and a
    # branch with both a closed PR and an open one.
    cat > "$T/home/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *"--state open"*) echo archon/task-archon-ship-reopened ;;
    *"--state all"*) printf '%s\n' archon/task-archon-ship-merged archon/task-archon-ship-reopened ;;
esac
exit 0
STUB
    chmod +x "$T/home/.local/bin/gh"
    bd="$T/home/.cache/cargo-build"
    build_dir "$bd/aa/merged" "$wt/task-archon-ship-merged/src/lib.rs"
    build_dir "$bd/bb/running" "$wt/task-archon-ship-running/src/lib.rs"
    build_dir "$bd/cc/merged-fresh" "$wt/task-archon-ship-merged/src/lib.rs"; touch "$bd/cc/merged-fresh/debug/deps/x.d"
    build_dir "$bd/dd/reopened" "$wt/task-archon-ship-reopened/src/lib.rs"
    run "$W" worktree-trim --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would remove cargo build dir $bd/aa/merged ("*"MB, pull request closed)"* ]]
    [[ "$output" != *running* && "$output" != *merged-fresh* && "$output" != *reopened* ]]
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed 1 cargo build dirs whose pull request is closed"* ]]
    [ ! -e "$bd/aa/merged" ] && [ -d "$bd/bb/running" ] && [ -d "$bd/cc/merged-fresh" ] && [ -d "$bd/dd/reopened" ]
    [ -d "$wt/task-archon-ship-merged" ] && [ -d "$wt/task-archon-ship-running" ] && [ -d "$wt/task-archon-ship-reopened" ]
}

# 2026-10-02/03: pipeline-health ran worktree-trim from asiri's home, which
# archon cannot enter. The host's find (bfs) fails outright from there, every
# freshness test read "idle", and live run worktrees were deleted. The stub find
# fails the same way from $T/no-entry and is the real find anywhere else.
stub_find_failing_in() {
    mkdir -p "$T/fbin"
    cat > "$T/fbin/find" <<STUB
#!/usr/bin/env bash
case "\$(pwd -P)" in $1|$1/*) echo "find: cannot open working directory" >&2; exit 1 ;; esac
exec $(command -v find) "\$@"
STUB
    chmod +x "$T/fbin/find"
    export PATH="$T/fbin:$PATH"
}

@test "worktree-trim started from a directory find cannot work in removes nothing fresh" {
    echo testproj > "$T/projects"
    git init -q "$T/home/repos/testproj"
    git -C "$T/home/repos/testproj" remote add origin https://github.com/alexsiri7/testproj.git
    mkdir -p "$T/no-entry"
    wt="$T/home/.archon/workspaces/alexsiri7/testproj/worktrees/archon"
    mkdir -p "$wt/task-archon-ship-1" "$wt/task-archon-ship-2"
    touch -d '5 hours ago' "$wt/task-archon-ship-1"
    bd="$T/home/.cache/cargo-build"
    mkdir -p "$bd/cd/new1/debug"; touch "$bd/cd/new1/debug/x"
    stub_find_failing_in "$T/no-entry"
    # gh runs in the wrapper's own environment (archon's PATH): no open PRs.
    mkdir -p "$T/home/.local/bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$T/home/.local/bin/gh"; chmod +x "$T/home/.local/bin/gh"
    cd "$T/no-entry"
    run "$W" worktree-trim
    cd /
    [ "$status" -eq 0 ]
    [ ! -e "$wt/task-archon-ship-1" ]      # idle 5h: still trimmed
    [ -d "$wt/task-archon-ship-2" ]        # fresh: a live run's
    [ -d "$bd/cd/new1" ]
}

@test "worktree-trim asks gh about the repo the clone's origin names; no GitHub origin, nothing trimmed" {
    printf 'filmduel\nreli\n' > "$T/projects"
    rm -rf "$T/home/repos/filmduel" "$T/home/repos/reli"
    git init -q "$T/home/repos/filmduel"
    git -C "$T/home/repos/filmduel" remote add origin https://github.com/Alex-Siri-ltd/filmduel.git
    git init -q "$T/home/repos/reli"
    git -C "$T/home/repos/reli" remote add origin git@example.com:reli.git
    local p
    for p in filmduel reli; do
        mkdir -p "$T/home/.archon/workspaces/alexsiri7/$p/worktrees/archon/task-archon-ship-1"
        touch -d '5 hours ago' "$T/home/.archon/workspaces/alexsiri7/$p/worktrees/archon/task-archon-ship-1"
    done
    printf '#!/usr/bin/env bash\necho "$*" >> %q\n' "$T/gh-calls" > "$T/home/.local/bin/gh"; chmod +x "$T/home/.local/bin/gh"
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    grep -q '^pr list --repo Alex-Siri-ltd/filmduel --state open ' "$T/gh-calls"
    grep -q '^pr list --repo alexsiri7/filmduel --state all ' "$T/gh-calls"
    [ "$(wc -l < "$T/gh-calls")" -eq 2 ]
    [ ! -e "$T/home/.archon/workspaces/alexsiri7/filmduel/worktrees/archon/task-archon-ship-1" ]
    [ -d "$T/home/.archon/workspaces/alexsiri7/reli/worktrees/archon/task-archon-ship-1" ]
    [[ "$output" == *"no GitHub origin for reli — skipping its worktrees"* ]]
}

@test "repo-probe asks for an unlisted repo with the credential runs would use, and refuses other names" {
    stub_moved_repo
    run "$W" repo-probe alexsiri7/notlisted          # App mode off: archon's own token
    [ "$status" -eq 0 ]
    run "$W" repo-probe alexsiri7/filmduel
    [ "$status" -eq 1 ]
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    run "$W" repo-probe Alex-Siri-ltd/filmduel       # App mode on: the App's token
    [ "$status" -eq 0 ]
    [[ "$output" != *ghs_apptoken* ]]
    run "$W" repo-probe alexsiri7/notlisted          # no installation token for it
    [ "$status" -eq 1 ]
    [[ "$output" == *"gets no token for alexsiri7"* ]]
    for bad in evil/x alexsiri7/a/b alexsiri7/a..b alexsiri7/-x x; do
        run "$W" repo-probe "$bad"
        [ "$status" -eq 64 ]
    done
}

@test "ensure-clones <project> clones just that one, an organisation's repo through the App; an unlisted one is refused" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    rm -rf "$T/home/repos"
    cat > "$T/home/.local/bin/git" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *ghs_apptoken* ]] && { echo "token on argv" >&2; exit 9; }
[ "${GH_TOKEN:-}" = ghs_apptoken ] && [[ "$*" == *"clone -q https://github.com/Alex-Siri-ltd/filmduel.git "* ]] || exit 128
mkdir -p "${@: -1}/.git"
STUB
    chmod +x "$T/home/.local/bin/git"
    run "$W" ensure-clones filmduel
    [ "$status" -eq 0 ]
    [ -d "$T/home/repos/filmduel/.git" ] && [ ! -e "$T/home/repos/reli" ]
    [[ "$output" != *ghs_apptoken* ]]
    run "$W" ensure-clones notlisted
    [ "$status" -eq 66 ]
}

@test "a clone or a write probe that hangs is cut off, and the clone says so" {
    stub_moved_repo
    rm -rf "$T/home/repos"
    # any allowance is one second here
    printf '#!/usr/bin/env bash\nshift; exec %s 1 "$@"\n' "$(command -v timeout)" > "$T/home/.local/bin/timeout"
    printf '#!/usr/bin/env bash\nexec sleep 20\n' > "$T/home/.local/bin/git"
    cp "$T/home/.local/bin/git" "$T/home/.local/bin/gh"
    chmod +x "$T/home/.local/bin/timeout" "$T/home/.local/bin/git"
    run "$W" ensure-clones reli
    [ "$status" -eq 1 ]
    [[ "$output" == *"stopped after 10 minutes"* && "$output" != *"failed"* ]]
    SECONDS=0
    run "$W" repo-probe alexsiri7/notlisted
    [ "$status" -eq 75 ]
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    cp "$T/home/.local/bin/git" "$T/home/.local/bin/curl"
    run "$W" repo-probe Alex-Siri-ltd/filmduel
    [ "$status" -eq 75 ]
    cp "$T/home/.local/bin/git" "$T/minter"
    run "$W" repo-probe Alex-Siri-ltd/filmduel
    [ "$status" -eq 75 ]
    [ "$SECONDS" -lt 15 ]
}

@test "repo-probe tells an error on GitHub's side from a refusal" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    while read -r answer want; do
        printf '#!/usr/bin/env bash\nprintf %s\n' "$answer" > "$T/home/.local/bin/curl"
        run "$W" repo-probe Alex-Siri-ltd/filmduel
        [ "$status" -eq "$want" ] || { echo "$answer: $status"; return 1; }
    done <<<"403 1
404 1
429 75
502 75
000 75"
    printf '#!/usr/bin/env bash\nexit 22\n' > "$T/minter"      # its request to GitHub failed
    run "$W" repo-probe Alex-Siri-ltd/filmduel
    [ "$status" -eq 75 ]
}

@test "a clone through the App: git's own error, its limit and the token minter's limits" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    rm -rf "$T/home/repos"
    printf '#!/usr/bin/env bash\nshift; exec %s 1 "$@"\n' "$(command -v timeout)" > "$T/home/.local/bin/timeout"
    app_git() {   # what git does when it has the App's token
        printf '#!/usr/bin/env bash\n[ -n "${GH_TOKEN:-}" ] || { echo "fatal: repository not found" >&2; exit 128; }\n%s\n' "$1" > "$T/home/.local/bin/git"
        chmod +x "$T/home/.local/bin/git" "$T/home/.local/bin/timeout"
    }
    app_git 'echo "fatal: error: 502" >&2; exit 128'
    run "$W" ensure-clones filmduel
    [ "$status" -eq 1 ]
    [[ "$output" == *"git clone of filmduel failed: fatal: error: 502"* ]]
    app_git 'exec sleep 20'
    run "$W" ensure-clones filmduel
    [ "$status" -eq 1 ]
    [[ "$output" == *"stopped after 10 minutes"* && "$output" != *"failed"* ]]
    cp "$T/minter" "$T/minter.ok"
    SECONDS=0
    # the token for the clone itself: the second one asked for
    sed "2i [ \"\$1\" != --owner ] || mkdir $T/minted 2>/dev/null || exec sleep 20" "$T/minter.ok" > "$T/minter"
    run "$W" ensure-clones filmduel
    [ "$status" -eq 1 ] && [ -d "$T/minted" ]
    sed '2i [ "$1" != --installations ] || exec sleep 20' "$T/minter.ok" > "$T/minter"
    run "$W" ensure-clones filmduel
    [ "$status" -eq 1 ]
    [ "$SECONDS" -lt 15 ]
}

# #417: ensure_clone's origin still names alexsiri7/filmduel after the move, and
# archon's PAT cannot list the repo's PRs at either path; the App can.
@test "worktree-trim lists a moved repo's open PRs through the GitHub App; no listing, nothing trimmed" {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    printf 'filmduel\n' > "$T/projects"
    rm -rf "$T/home/repos/filmduel"
    git init -q "$T/home/repos/filmduel"
    git -C "$T/home/repos/filmduel" remote add origin https://github.com/alexsiri7/filmduel.git
    cat > "$T/home/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *ghs_apptoken* ]] && { echo "token on argv" >&2; exit 9; }
[ "${GH_TOKEN:-}" = ghs_apptoken ] || { echo "GraphQL: forbids access" >&2; exit 1; }
[ -e LISTING_FAILS ] && exit 1
[[ "$*" == "pr list --repo Alex-Siri-ltd/filmduel --state open "* ]] || exit 1
printf 'dependabot/1\narchon/task-archon-ship-2\narchon/task-archon-ship-3\n'
STUB
    sed -i "s#LISTING_FAILS#$T/listing-fails#" "$T/home/.local/bin/gh"   # gh runs with archon's env only
    wt="$T/home/.archon/workspaces/alexsiri7/filmduel/worktrees/archon"
    mkdir -p "$wt/task-archon-ship-1" "$wt/task-archon-ship-2" "$wt/task-archon-ship-3"
    touch -d '5 hours ago' "$wt"/task-archon-ship-*
    touch "$T/listing-fails"
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [[ "$output" == *"gh pr list failed for filmduel — skipping its worktrees"* ]]
    [ -d "$wt/task-archon-ship-1" ]
    rm "$T/listing-fails"
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    # The closed-PR listing (gh pr list --state all) goes through the plain
    # PAT path, not the App fallback app_open_pr_heads uses, so it still fails
    # for a moved repo; the build dirs it would have named just fall to the
    # idle-6h rule instead. Only the open listing, which the App does reach,
    # must not fail.
    [[ "$output" != *"gh pr list failed for filmduel"* && "$output" != *ghs_apptoken* ]]
    [ ! -e "$wt/task-archon-ship-1" ]
    [ -d "$wt/task-archon-ship-2" ] && [ -d "$wt/task-archon-ship-3" ]
}

@test "worktree-trim with App mode off skips a repo the PAT cannot list, trimming nothing" {
    stub_moved_repo
    printf 'filmduel\n' > "$T/projects"
    rm -rf "$T/home/repos/filmduel"
    git init -q "$T/home/repos/filmduel"
    git -C "$T/home/repos/filmduel" remote add origin https://github.com/alexsiri7/filmduel.git
    # App mode is off (FACTORY_APP_ENABLED unset), but stub_moved_repo's minter
    # and curl still work — only app_mode_on stands between app_write_owner and
    # a real token. So this gh must succeed on that token, not fail
    # unconditionally: a gate that is deleted or inverted would still reach
    # here with GH_TOKEN=ghs_apptoken, list a branch that doesn't cover
    # task-archon-ship-1, and trim it — catching the regression a stub that
    # always exits 1 cannot.
    cat > "$T/home/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *ghs_apptoken* ]] && { echo "token on argv" >&2; exit 9; }
[ "${GH_TOKEN:-}" = ghs_apptoken ] && { printf 'dependabot/unrelated\n'; exit 0; }
exit 1
STUB
    chmod +x "$T/home/.local/bin/gh"
    wt="$T/home/.archon/workspaces/alexsiri7/filmduel/worktrees/archon/task-archon-ship-1"
    mkdir -p "$wt"; touch -d '5 hours ago' "$wt"
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [[ "$output" == *"gh pr list failed for filmduel — skipping its worktrees"* ]]
    [[ "$output" != *ghs_apptoken* ]]
    [ -d "$wt" ]
}

@test "worktree-trim keeps whatever find cannot vouch for" {
    echo notcloned > "$T/noprojects"
    export ARCHON_AS_PROJECTS_FILE="$T/noprojects"
    bd="$T/home/.cache/cargo-build"
    mkdir -p "$bd/ab/old1/debug"
    touch -d '3 days ago' "$bd/ab/old1/debug" "$bd/ab/old1"
    stub_find_failing_in ""     # fails everywhere
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [ -d "$bd/ab/old1" ]
}

@test "branch-release detaches the finished run's own worktree and keeps the branch, its commits and edits" {
    echo testproj > "$T/projects"
    repo="$T/home/repos/testproj"; b=archon/task-archon-ship-1
    git init -q -b main "$repo"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
    wt="$T/home/.archon/workspaces/alexsiri7/testproj/worktrees/archon/task-archon-ship-1"
    git -C "$repo" worktree add -q -b "$b" "$wt"
    echo edit > "$wt/note"
    run "$W" branch-release testproj "$b"
    [ "$status" -eq 0 ]
    [ "$output" = "released $b from $wt" ]
    [ -e "$wt/note" ]
    # A later run can check it out now, and its checkout is never detached.
    git -C "$repo" worktree add -q "$T/later" "$b"
    run "$W" branch-release testproj "$b"
    [ "$status" -eq 0 ] && [ -z "$output" ]
    [ "$(git -C "$T/later" branch --show-current)" = "$b" ]
}

@test "branch-release and branch-restore refuse an unknown project and anything but an archon task branch" {
    for verb in branch-release branch-restore; do
        run "$W" "$verb" notaproject archon/task-archon-ship-1
        [ "$status" -eq 64 ]
        run "$W" "$verb" reli main
        [ "$status" -eq 64 ]
        run "$W" "$verb" reli
        [ "$status" -eq 64 ]
    done
}

restore_sandbox() {
    echo testproj > "$T/projects"
    local origin="$T/origin.git" repo="$T/home/repos/testproj" b=archon/task-archon-ship-1
    git init -q --bare "$origin"
    git init -q -b main "$repo"
    git -C "$repo" remote add origin "$origin"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
    git -C "$repo" push -q origin main
    wt="$T/home/.archon/workspaces/alexsiri7/testproj/worktrees/archon/task-archon-ship-1"
    git -C "$repo" worktree add -q -b "$b" "$wt"
    echo base > "$wt/note"
    git -C "$wt" add note
    git -C "$wt" -c user.name=t -c user.email=t@t commit -q -m work
    git -C "$wt" push -q origin "$b"
    git -C "$wt" switch -q --detach
}

@test "branch-restore puts a detached worktree back on its branch at origin's head, even after a rebase" {
    restore_sandbox
    local repo="$T/home/repos/testproj" b=archon/task-archon-ship-1
    git -C "$repo" worktree add -q "$T/maint" "$b"
    git -C "$T/maint" -c user.name=t -c user.email=t@t commit -q --amend -m rebased
    git -C "$T/maint" push -q -f origin "$b"
    git -C "$repo" worktree remove "$T/maint"

    run "$W" branch-restore testproj "$b"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(git -C "$wt" branch --show-current)" = "$b" ]
    [ "$(git -C "$wt" rev-parse HEAD)" = "$(git -C "$T/origin.git" rev-parse "$b")" ]
}

@test "branch-restore refuses a dirty worktree, stays detached and keeps the edit" {
    restore_sandbox
    local b=archon/task-archon-ship-1
    echo edit > "$wt/note"
    run "$W" branch-restore testproj "$b"
    [ "$status" -eq 1 ]
    [[ "$output" == *"has uncommitted changes"* ]]
    [ -z "$(git -C "$wt" branch --show-current)" ]
    [ "$(cat "$wt/note")" = edit ]
}

@test "branch-restore refuses a detached worktree with commits of its own" {
    restore_sandbox
    local b=archon/task-archon-ship-1
    git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m stray
    run "$W" branch-restore testproj "$b"
    [ "$status" -eq 1 ]
    [[ "$output" == *"has commits $b never had"* ]]
    [ -z "$(git -C "$wt" branch --show-current)" ]
}

@test "branch-restore fast-forwards a local branch behind origin to origin's head" {
    restore_sandbox
    local b=archon/task-archon-ship-1
    git clone -q "$T/origin.git" "$T/peer"
    git -C "$T/peer" switch -q "$b"
    echo upstream > "$T/peer/note"
    git -C "$T/peer" add note
    git -C "$T/peer" -c user.name=t -c user.email=t@t commit -q -m upstream
    git -C "$T/peer" push -q origin "$b"

    run "$W" branch-restore testproj "$b"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(git -C "$wt" branch --show-current)" = "$b" ]
    [ "$(git -C "$wt" rev-parse HEAD)" = "$(git -C "$T/origin.git" rev-parse "$b")" ]
}

@test "branch-restore refuses a local branch with commits its PR does not have" {
    restore_sandbox
    local repo="$T/home/repos/testproj" b=archon/task-archon-ship-1
    git -C "$repo" worktree add -q "$T/ahead" "$b"
    git -C "$T/ahead" -c user.name=t -c user.email=t@t commit -q --allow-empty -m unpushed
    git -C "$repo" worktree remove "$T/ahead"

    run "$W" branch-restore testproj "$b"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$b has commits its PR does not"* ]]
    [ -z "$(git -C "$wt" branch --show-current)" ]
}

# ── worktree-trim: /tmp and archon's own TMPDIR (#133) ──────────────────────
# make_tmp_sandbox: an idle dir, an idle file, a dir idle on the outside with a
# fresh file inside, a fresh dir and an idle session dir, in the /tmp stand-in
# and in $ARCHON_AS_HOME/tmp.
make_tmp_sandbox() {
    echo notcloned > "$T/noprojects"   # no clone: the worktree half makes no gh calls
    export ARCHON_AS_PROJECTS_FILE="$T/noprojects" ARCHON_AS_TMP_ROOT="$T/systmp"
    S="$T/systmp" H="$T/home/tmp"
    mkdir -p "$S/cargotest-builddir/ab/cdef/deps" "$S/review_5ea34/src" "$S/fresh" "$S/claude-1000/x" "$H/vam_check/target"
    touch "$S/cargotest-builddir/ab/cdef/deps/libx.rlib" "$S/review_5ea34/src/fresh.rs" "$S/fresh/a" "$S/old.log" "$H/vam_check/target/y"
    old='13 hours ago'
    touch -d "$old" "$S/cargotest-builddir/ab/cdef/deps/libx.rlib" "$S/cargotest-builddir/ab/cdef/deps" \
        "$S/cargotest-builddir/ab/cdef" "$S/cargotest-builddir/ab" "$S/cargotest-builddir" \
        "$S/review_5ea34/src" "$S/review_5ea34" "$S/old.log" "$S/claude-1000/x" "$S/claude-1000" \
        "$H/vam_check/target/y" "$H/vam_check/target" "$H/vam_check"
}

@test "deploy-evidence keeps stdin where only archon reads it and drops files older than 14 days" {
    dir="$T/home/.local/state/deploy-evidence"
    mkdir -p "$dir"; touch -d '15 days ago' "$dir/old.md"
    run "$W" deploy-evidence reli 0123456789abcdef <<<evidence
    [ "$status" -eq 0 ]
    [ "$output" = "$dir/reli-0123456789ab.md" ]
    [ "$(cat "$output")" = evidence ]
    [ "$(stat -c %a "$dir" "$output")" = $'700\n600' ]
    [ "$(ls -A "$dir")" = reli-0123456789ab.md ]
}

@test "deploy-evidence refuses an unknown project, a bad SHA, and empty or oversized input" {
    for args in "notaproject 0123456" "reli ../../x" "reli" "reli 0123456 x"; do
        # shellcheck disable=SC2086 # split into arguments
        run "$W" deploy-evidence $args <<<evidence
        [ "$status" -eq 64 ] || { echo "not refused: $args"; return 1; }
    done
    run "$W" deploy-evidence reli 0123456 </dev/null
    [ "$status" -eq 64 ]
    run "$W" deploy-evidence reli 0123456 < <(head -c 65537 /dev/zero)
    [ "$status" -eq 64 ]
    [ -z "$(ls -A "$T/home/.local/state/deploy-evidence")" ]
}

@test "worktree-trim --tmp-only: removes archon's entries idle 12h in /tmp and its TMPDIR, keeps active ones" {
    make_tmp_sandbox
    run "$W" worktree-trim --tmp-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed 3 idle tmp entries"* ]]
    [ ! -e "$S/cargotest-builddir" ] && [ ! -e "$S/old.log" ] && [ ! -e "$H/vam_check" ]
    [ -d "$S/review_5ea34" ]      # fresh file inside: a build still writing
    [ -d "$S/fresh" ]
    [ -d "$S/claude-1000" ]       # session dirs are never trimmed
}

@test "worktree-trim --tmp-only --dry-run lists candidates with sizes and removes nothing" {
    make_tmp_sandbox
    run "$W" worktree-trim --dry-run --tmp-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"would remove tmp entry $S/cargotest-builddir ("*"MB)"* ]]
    [[ "$output" == *"would remove tmp entry $H/vam_check ("* ]]
    [[ "$output" == *"dry run — 3 idle tmp entries"* ]]
    [[ "$output" != *review_5ea34* && "$output" != *fresh* && "$output" != *claude-1000* ]]
    [ -d "$S/cargotest-builddir" ] && [ -e "$S/old.log" ] && [ -d "$H/vam_check" ]
}

@test "worktree-trim keeps an idle tmp dir a live process has its cwd in, and sockets" {
    make_tmp_sandbox
    mkdir -p "$S/venv-server"; touch -d '13 hours ago' "$S/venv-server"
    (cd "$S/venv-server" && exec sleep 30) & pid=$!
    for _ in $(seq 50); do [ "$(readlink "/proc/$pid/cwd")" = "$S/venv-server" ] && break; sleep 0.1; done
    [ "$(readlink "/proc/$pid/cwd")" = "$S/venv-server" ]
    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$S/agent.sock"
    touch -h -d '13 hours ago' "$S/agent.sock"
    run "$W" worktree-trim --tmp-only
    kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    [ "$status" -eq 0 ]
    [ -d "$S/venv-server" ] && [ -S "$S/agent.sock" ]
    [ ! -e "$S/cargotest-builddir" ]
}

@test "worktree-trim without --tmp-only trims the tmp roots too; unknown flags are refused" {
    make_tmp_sandbox
    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [ ! -e "$S/cargotest-builddir" ] && [ -d "$S/review_5ea34" ]
    run "$W" worktree-trim --all
    [ "$status" -eq 64 ]
    run "$W" worktree-trim /tmp
    [ "$status" -eq 64 ]
    run "$W" worktree-trim --tmp-only --cargo-orphans
    [ "$status" -eq 64 ]
}

@test "worktree-trim never removes a symlink's target, only an idle link it owns" {
    make_tmp_sandbox
    mkdir -p "$T/precious"; touch "$T/precious/keep"
    ln -s "$T/precious" "$S/link"; touch -h -d '13 hours ago' "$S/link"
    run "$W" worktree-trim --tmp-only
    [ "$status" -eq 0 ]
    [ ! -L "$S/link" ] && [ -e "$T/precious/keep" ]
}

@test "worktree-trim drops /tmp Cargo build dirs idle 2 days and keeps fresh ones; --dry-run removes nothing" {
    printf '#!/bin/sh\nexit 1\n' > "$T/home/.local/bin/gh"; chmod +x "$T/home/.local/bin/gh"
    local tb="$T/home/.cargo/tmp-build"
    mkdir -p "$tb/ab/0123456789abcd" "$tb/cd/fedcba98765432"
    echo x > "$tb/ab/0123456789abcd/f"; touch -d "3 days ago" "$tb/ab/0123456789abcd/f"
    echo x > "$tb/cd/fedcba98765432/f"

    run "$W" worktree-trim --dry-run
    [ "$status" -eq 0 ]
    [ -f "$tb/ab/0123456789abcd/f" ]
    [ -f "$tb/cd/fedcba98765432/f" ]
    [[ "$output" == *"autoclean: would remove $tb/ab/0123456789abcd ("*"MB)"* ]]
    [[ "$output" != *"$tb/cd/"* ]]

    run "$W" worktree-trim
    [ "$status" -eq 0 ]
    [ ! -e "$tb/ab" ]
    [ -f "$tb/cd/fedcba98765432/f" ]
    [[ "$output" == *"autoclean: removed $tb/ab/0123456789abcd (idle >2d) — freed "*"MB"* ]]
}

@test "--account main: main's token file and config dir, never the factory's" {
    mkdir -p "$T/home/.config/archon-user" "$T/home/.claude-main"
    printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-factoryTOKEN_1\n' > "$T/home/.config/archon-user/claude.env"
    printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-mainTOKEN_22\n' > "$T/home/.config/archon-user/claude-main.env"
    cd "$T/owner/reli"
    run "$W" --account main workflow run archon-ship "fix #12"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ENV=CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-mainTOKEN_22"* ]]
    [[ "$output" != *factoryTOKEN* ]]
    [[ "$output" == *"ENV=CLAUDE_CONFIG_DIR=$T/home/.claude-main"* ]]
    [[ "$output" == *"ARGV: /usr/local/lib/archon-user/bin/archon workflow run archon-ship fix #12"* ]]
    run "$W" --account main fuel-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"ENV=CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-mainTOKEN_22"* ]]
    [[ "$output" != *factoryTOKEN* ]]
    [[ "$output" == *"ENV=CLAUDE_CONFIG_DIR=$T/home/.claude-main"* ]]
    run "$W" --account factory claude-probe
    [[ "$output" == *factoryTOKEN* ]]
    [[ "$output" != *CLAUDE_CONFIG_DIR* ]]
}

@test "--account main without its credential or config dir: refused, no fallback to the factory" {
    mkdir -p "$T/home/.config/archon-user"
    printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-factoryTOKEN_1\n' > "$T/home/.config/archon-user/claude.env"
    run "$W" --account main claude-probe
    [ "$status" -eq 69 ]
    [[ "$output" != *factoryTOKEN* ]]
    printf 'CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-mainTOKEN_22\n' > "$T/home/.config/archon-user/claude-main.env"
    run "$W" --account main claude-probe
    [ "$status" -eq 69 ]
}

@test "--account takes only factory or main" {
    run "$W" --account other claude-probe
    [ "$status" -eq 64 ]
    run "$W" --account
    [ "$status" -eq 64 ]
}

@test "workflow run passes --model tier=provider/model values, including Antigravity's, and refuses anything else" {
    run "$W" workflow run archon-assist --cwd "$T/owner/reli" \
        --model small=antigravity/gemini-4-neon-high --model large='claude-opus-5-5[1m]' "x"
    [ "$status" -eq 0 ]
    [[ "$output" == *"--model small=antigravity/gemini-4-neon-high --model large=claude-opus-5-5[1m]"* ]]
    for bad in 'small=a b' 'small=$(id)' 'small=x;y' '-x=y' 'small=a"b' 'nomodel' 'small='; do
        run "$W" workflow run archon-assist --cwd "$T/owner/reli" --model "$bad" "x"
        [ "$status" -eq 64 ] || { echo "accepted: $bad"; return 1; }
    done
}

# claude_versions <bad version...> — two fake versions, 1.0 live; `update` moves
# the link to 2.0; a version listed as bad fails its -p request.
claude_versions() {
    local v; V="$T/home/.local/share/claude/versions"; mkdir -p "$V"
    for v in 1.0 2.0; do
        printf '#!/bin/sh\n[ "$1" = update ] && exec ln -sfn "%s/2.0" "%s/home/.local/bin/claude"\ncase " %s " in *" %s "*) exit 1 ;; esac\n' \
            "$V" "$T" "$*" "$v" > "$V/$v"; chmod +x "$V/$v"
    done
    ln -sfn "$V/1.0" "$T/home/.local/bin/claude"
}

@test "claude-update: moves to the new version once it answers an opus request" {
    claude_versions
    ARCHON_AS_DRY_EXEC=0 run "$W" claude-update
    [ "$status" -eq 0 ]
    [ "$(readlink "$T/home/.local/bin/claude")" = "$V/2.0" ]
    ARCHON_AS_DRY_EXEC=0 run "$W" claude-update
    [[ "$output" == *"claude 2.0 is current"* ]]
    run "$W" claude-update 2.0
    [ "$status" -eq 64 ]
}

@test "claude-update: a new version that fails where the old one works is rolled back" {
    claude_versions 2.0
    ARCHON_AS_DRY_EXEC=0 run "$W" claude-update
    [ "$status" -eq 1 ]
    [[ "$output" == *"1.0 put back"* ]]
    [ "$(readlink "$T/home/.local/bin/claude")" = "$V/1.0" ]
}

@test "claude-update: both versions failing is the account's fault, the update stays" {
    claude_versions 1.0 2.0
    ARCHON_AS_DRY_EXEC=0 run "$W" claude-update
    [ "$status" -eq 0 ]
    [[ "$output" == *unproven* ]]
    [ "$(readlink "$T/home/.local/bin/claude")" = "$V/2.0" ]
}

# The App is installed on alexsiri7 and can write reli there; the stored token
# cannot read it (#572).
stub_app_only_repo() {
    stub_moved_repo
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    printf 'reli\n' > "$T/projects"
    rm -rf "$T/home/repos"
    cat > "$T/minter" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  --installations) printf '1\talexsiri7\n2\tAlex-Siri-ltd\n' ;;
  "--owner alexsiri7") echo ghs_apptoken ;;
  *) exit 1 ;;
esac
STUB
    printf '#!/usr/bin/env bash\ncat >/dev/null; [[ "$*" == */repos/alexsiri7/reli/git/refs* ]] && printf 422 || printf 404\n' > "$T/home/.local/bin/curl"
    cat > "$T/home/.local/bin/git" <<'STUB'
#!/usr/bin/env bash
[ "${GH_TOKEN:-}" = ghs_apptoken ] && [[ "$*" == *"clone -q https://github.com/alexsiri7/reli.git "* ]] || { echo "fatal: repository not found" >&2; exit 128; }
mkdir -p "${@: -1}/.git"
STUB
    chmod +x "$T/home/.local/bin/git"
}

@test "an alexsiri7 repo only the App can read: the probe passes and both forms of ensure-clones clone it" {
    stub_app_only_repo
    run "$W" repo-probe alexsiri7/reli
    [ "$status" -eq 0 ]
    for arg in alexsiri7/reli reli; do
        rm -rf "$T/home/repos"
        run "$W" ensure-clones "$arg"
        [ "$status" -eq 0 ] || { echo "$arg: $output"; return 1; }
        [ -d "$T/home/repos/reli/.git" ]
    done
}

@test "gh-probe: an alexsiri7 repo only the App can write passes, and is not called moved" {
    stub_app_only_repo
    sed -i 's#^  \*"/git/refs"\*)#  *"repos/alexsiri7/reli/git/refs"*) echo "HTTP/2.0 404 Not Found"; exit 1 ;;\n&#' "$T/home/.local/bin/gh"
    run "$W" gh-probe
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS gh: alexsiri7/reli is writable through the factory GitHub App (the stored token cannot write it"* ]]
}

@test "ensure-clones <owner/project> clones that owner's repo with the stored token, App mode off" {
    cat > "$T/home/.local/bin/git" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *"clone -q https://github.com/Alex-Siri-ltd/reli.git "* ]] || exit 128
mkdir -p "${@: -1}/.git"
STUB
    chmod +x "$T/home/.local/bin/git"
    rm -rf "$T/home/repos"
    run "$W" ensure-clones Alex-Siri-ltd/reli
    [ "$status" -eq 0 ]
    [ -d "$T/home/repos/reli/.git" ]
    run "$W" ensure-clones evil/reli
    [ "$status" -eq 66 ]
    run "$W" ensure-clones Alex-Siri-ltd/notlisted
    [ "$status" -eq 66 ]
}

@test "repo-probe: a 403 for a rate limit is no verdict, with the App's token or the stored one" {
    stub_moved_repo
    printf '#!/usr/bin/env bash\ncase "$*" in *"/git/refs"*) printf "HTTP/2.0 403 Forbidden\\r\\nX-Ratelimit-Remaining: 0\\r\\n"; exit 1 ;; esac\n' > "$T/home/.local/bin/gh"
    run "$W" repo-probe alexsiri7/reli
    [ "$status" -eq 75 ]
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    printf '#!/usr/bin/env bash\ncat >/dev/null; printf "HTTP/2 403\\r\\n\\r\\n{\\"message\\":\\"You have exceeded a secondary rate limit.\\"}\\n403"\n' > "$T/home/.local/bin/curl"
    run "$W" repo-probe Alex-Siri-ltd/filmduel
    [ "$status" -eq 75 ]
    printf '#!/usr/bin/env bash\ncat >/dev/null; printf "HTTP/2 403\\r\\nx-ratelimit-remaining: 4999\\r\\n\\r\\n{\\"message\\":\\"Resource not accessible by integration\\"}\\n403"\n' > "$T/home/.local/bin/curl"
    run "$W" repo-probe Alex-Siri-ltd/filmduel
    [ "$status" -eq 1 ]
}

# browser_fixture — stub npm, npx and uvx (npx and uvx log their argv to
# $T/installs and fail while $T/no-install exists; npm fails while $T/no-npm
# exists, else leaves a playwright-cli whose `open` fails while $T/no-browser
# exists), and
# give reli and filmduel clones of real remotes: npm and uv pins, and a pnpm one.
browser_fixture() {
    local b="$T/home/.local/bin" p
    printf '#!/bin/sh\necho "npx $*" >> "%s/installs"\n[ ! -e "%s/no-install" ]\n' "$T" "$T" > "$b/npx"
    printf '#!/bin/sh\necho "uvx $*" >> "%s/installs"\n[ ! -e "%s/no-install" ]\n' "$T" "$T" > "$b/uvx"
    cat > "$b/npm" <<EOF
#!/bin/sh
[ ! -e "$T/no-npm" ] || exit 1
mkdir -p node_modules/.bin
cat > node_modules/.bin/playwright-cli <<'CLI'
#!/bin/sh
case "\$*" in
    --version) echo 0.1.27 ;;
    *" open "*) [ ! -e "$T/no-browser" ] ;;
esac
CLI
chmod +x node_modules/.bin/playwright-cli
EOF
    chmod +x "$b/npm" "$b/npx" "$b/uvx"
    for p in reli filmduel; do
        rm -rf "$T/home/repos/$p"
        git init -q -b main "$T/remote/$p"
        lock_npm "$p" 1.60.0
    done
    printf 'packages:\n\n  playwright-core@1.65.1:\n    resolution: {}\n' > "$T/remote/filmduel/pnpm-lock.yaml"
    mkdir "$T/remote/filmduel/api"
    printf '[[package]]\nname = "playwright"\nversion = "1.66.1"\n' > "$T/remote/filmduel/api/uv.lock"
    push_lock filmduel
    for p in reli filmduel; do git clone -q "$T/remote/$p" "$T/home/repos/$p"; done
}
push_lock() { git -C "$T/remote/$1" add -A; git -C "$T/remote/$1" -c user.name=t -c user.email=t@t commit -qm lock; }
lock_npm() {
    printf '{"packages": {"node_modules/playwright-core": {"version": "%s"}}}' "$2" > "$T/remote/$1/package-lock.json"
    push_lock "$1"
}
browser_sync() { ARCHON_AS_DRY_EXEC=0 run --separate-stderr "$W" browser-sync; }

@test "browser-sync: installs each version the lockfiles pin upstream now, once" {
    browser_fixture
    lock_npm reli 1.64.1
    lock_npm filmduel 1.64.1
    browser_sync
    [ "$status" -eq 0 ]
    [ "$(sort "$T/installs")" = "npx -y playwright@1.64.1 install chromium
npx -y playwright@1.65.1 install chromium
uvx playwright@1.66.1 install chromium" ]
    run "$W" browser-sync now
    [ "$status" -eq 64 ]
}

@test "browser-sync: playwright-cli is linked once it opens a page, and the link is then left alone" {
    local link="$T/home/.local/bin/playwright-cli"
    browser_fixture
    touch "$T/no-browser"
    browser_sync
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAILED playwright-cli"* ]]
    [ ! -L "$link" ]
    grep -q 'playwright@1.66.1' "$T/installs"
    rm "$T/no-browser"
    browser_sync
    [ "$status" -eq 0 ]
    [ "$("$link" --version)" = 0.1.27 ]
    touch -h -d @1000 "$link"
    browser_sync
    [ "$(stat -c %Y "$link")" = 1000 ]
}

@test "browser-sync: a failed CLI upgrade leaves the linked one working; a good one moves the link" {
    local link="$T/home/.local/bin/playwright-cli" old
    browser_fixture
    # A copy, so that its pinned version can be changed.
    cp "$W" "$T/wrapper"
    W="$T/wrapper"
    browser_sync
    [ "$status" -eq 0 ]
    old=$(readlink "$link")
    sed -i 's/^PLAYWRIGHT_CLI_VERSION=.*/PLAYWRIGHT_CLI_VERSION=0.1.28/' "$W"
    sed -i 's/echo 0\.1\.27/echo 0.1.28/' "$T/home/.local/bin/npm"
    touch "$T/no-browser"
    browser_sync
    [[ "$output" == *"FAILED playwright-cli 0.1.28"* ]]
    [ "$(readlink "$link")" = "$old" ]
    [ "$("$link" --version)" = 0.1.27 ]
    rm "$T/no-browser"
    browser_sync
    [ "$status" -eq 0 ]
    [ "$("$link" --version)" = 0.1.28 ]
}

@test "browser-sync: a repo that cannot be fetched is reported and fails the sync, the others still install" {
    browser_fixture
    mv "$T/remote/reli" "$T/remote/gone"
    browser_sync
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAILED fetch reli"* ]]
    grep -q 'playwright@1.65.1' "$T/installs"
}

@test "browser-sync: a failed browser install is reported and fails the sync, the others are still tried" {
    browser_fixture
    touch "$T/no-install"
    browser_sync
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAILED npm 1.60.0"* ]]
    [[ "$output" == *"FAILED py 1.66.1"* ]]
}

@test "browser-sync: an unreadable lockfile fails the sync, the other repos still install" {
    browser_fixture
    echo 'not json' > "$T/remote/reli/package-lock.json"
    push_lock reli
    browser_sync
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAILED pins reli"* ]]
    grep -q 'playwright@1.65.1' "$T/installs"
}

@test "browser-sync: a pin that is not a version is never run, and fails the sync" {
    browser_fixture
    lock_npm reli https://example.com/x.tgz
    browser_sync
    [ "$status" -eq 1 ]
    grep -q 'playwright@1.65.1' "$T/installs"
    run ! grep -q 'example.com' "$T/installs"
}

@test "browser-sync: a later playwright-cli failure fails the sync and leaves the working link alone" {
    local link="$T/home/.local/bin/playwright-cli"
    browser_fixture
    browser_sync
    [ "$status" -eq 0 ]
    touch -h -d @1000 "$link"
    touch "$T/no-browser"
    browser_sync
    [ "$status" -eq 1 ]
    [ "$(stat -c %Y "$link")" = 1000 ]
    # An upgrade that cannot be installed: the old version still opens pages.
    rm "$T/no-browser"
    touch "$T/no-npm"
    sed -i 's/0\.1\.27/0.1.0/' "$T/home/.local/opt/playwright-cli/0.1.27/node_modules/.bin/playwright-cli"
    browser_sync
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAILED playwright-cli"* ]]
    [ "$(stat -c %Y "$link")" = 1000 ]
}
