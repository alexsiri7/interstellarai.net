#!/usr/bin/env bats
# ops/host/archon-user: what can be checked without root. The sudoers step of
# install.sh runs through its sandbox hook (ARCHON_USER_INSTALL_SANDBOX) with a
# stubbed visudo; the rest is --dry-run, the real visudo parse of the drop-in,
# and the shape of the systemd unit.
#
# Run: bunx bats ops/cron/tests/archon-user-install.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    D="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/archon-user" && pwd)"
    mkdir -p "$T/bin" "$T/sudoers.d"
    cat > "$T/bin/visudo" <<'STUB'
#!/usr/bin/env bash
# -c -q -f <file>: parse check of one file; -c: the whole set (fails if STUB_VISUDO_FAIL=1)
if [ "$1" = -c ] && [ "$2" = -q ] && [ "$3" = -f ]; then [ -r "$4" ]; exit; fi
[ "${STUB_VISUDO_FAIL:-0}" = 1 ] && { echo "syntax error" >&2; exit 1; }
exit 0
STUB
    chmod +x "$T/bin/visudo"
}

# The drop-in with continuation lines joined and comments dropped.
sudoers_rules() { sed -e 's/#.*//' "$D/sudoers-archon-user" | sed -e ':a' -e '/\\$/N; s/[[:space:]]*\\\n[[:space:]]*/ /; ta' | grep -v '^[[:space:]]*$'; }

@test "the sudoers drop-in parses (real visudo)" {
    command -v visudo >/dev/null || skip "visudo not installed"
    run visudo -c -f "$D/sudoers-archon-user"
    [ "$status" -eq 0 ]
}

@test "sudoers: asiri -> archon anything (NOSETENV), the wrapper kept for cron; root only for root-owned entrypoints" {
    rules=$(sudoers_rules)
    grep -qx 'asiri ALL=(archon) NOPASSWD: ARCHON_AS' <<<"$rules"
    grep -qx 'asiri ALL=(archon) NOPASSWD:NOSETENV: ALL' <<<"$rules"
    grep -qx 'asiri ALL=(root)   NOPASSWD: ARCHON_SERVE, ARCHON_OPS' <<<"$rules"
    grep -qx 'Cmnd_Alias ARCHON_AS    = /usr/local/bin/archon-as-archon' <<<"$rules"
    grep -qx 'Cmnd_Alias ARCHON_SERVE = /usr/bin/systemctl restart archon-serve.service' <<<"$rules"
    grep -qx 'Cmnd_Alias ARCHON_OPS   = /usr/local/sbin/archon-user-install, /usr/local/sbin/archon-host-install, /usr/local/sbin/archon-ops-promote' <<<"$rules"
    grep -qx 'Defaults!ARCHON_AS !use_pty' <<<"$rules"
    # no ALL as root or any user, no SETENV, no runas list beyond archon/root
    ! grep -E '\((ALL|[^)]*,)' <<<"$rules" || false
    ! grep -E '\(root\).*:[[:space:]]*ALL' <<<"$rules" || false
    ! grep -E '(^|[^O])SETENV' <<<"$rules" || false
    ! grep -E 'env_keep|!env_reset|setenv' <<<"$rules" || false
    # nothing root may run lives where asiri or archon can write
    ! grep -E '/mnt/|/home/|/tmp/|~' <<<"$rules" || false
    [ "$(grep -c '^asiri ' <<<"$rules")" -eq 3 ]
}

@test "the entrypoints the sudoers names are the ones install.sh installs" {
    for e in archon-user-install archon-host-install archon-ops-promote; do
        grep -q "/usr/local/sbin/$e" "$D/sudoers-archon-user"
        grep -q "$e" <(sed -n 's/^OPS_ENTRYPOINTS=(\(.*\))$/\1/p' "$D/install.sh")
    done
}

@test "sandboxed sudoers step installs at 0440 and is idempotent" {
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$T/sudoers.d/archon-user")" = 440 ]
    cmp -s "$D/sudoers-archon-user" "$T/sudoers.d/archon-user"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already done"* ]]
}

@test "sandboxed sudoers step rolls back when the combined set fails" {
    PATH="$T/bin:$PATH" STUB_VISUDO_FAIL=1 ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh"
    [ "$status" -eq 1 ]
    [ ! -e "$T/sudoers.d/archon-user" ]
    [[ "$output" == *"removed"* ]]
}

@test "without root and without --dry-run it refuses" {
    [ "$(id -u)" -ne 0 ] || skip "running as root"
    run "$D/install.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"run as root"* ]]
    run "$D/install.sh" --cutover
    [ "$status" -eq 1 ]
    run "$D/install.sh" --bogus
    [ "$status" -eq 2 ]
}

@test "--dry-run as a normal user changes nothing and walks every prepare step" {
    [ "$(id -u)" -ne 0 ] || skip "running as root"
    [ -d /mnt/ext-fast ] && getent passwd asiri >/dev/null && command -v setfacl >/dev/null \
        || skip "not the factory host (needs /mnt/ext-fast, user asiri, setfacl)"
    run "$D/install.sh" --dry-run
    [ "$status" -eq 0 ]
    for s in "1. user archon" "2. owner secrets" "3. ACL" "4. NTFS" "5. archon's home" "6. toolchains" "7. wrapper"; do
        [[ "$output" == *"==> $s"* ]] || { echo "missing step: $s"; return 1; }
    done
    [[ "$output" == *"DRY-RUN: setfacl -d -m u:archon:--- /mnt/ext-fast"* ]]
    # BASE_ALLOW self-heal: a non-owned allowlisted entry (the archon engine
    # checkout, owned by asiri) gets the recursive strip; the owned one
    # (archon-home, owned by archon) is left alone (R3).
    [[ "$output" == *'DRY-RUN: setfacl -R -x u:archon\,d:u:archon /mnt/ext-fast/archon'* ]]
    [[ "$output" != *'setfacl -R -x u:archon\,d:u:archon /mnt/ext-fast/archon-home'* ]]
    # .tmp-root is excluded from the recursive strip: it has its own
    # non-recursive self-heal in ops/host/install.sh, and recursing into it
    # here would walk live, constantly-churning /tmp (R2).
    [[ "$output" != *'setfacl -R -x u:archon\,d:u:archon /mnt/ext-fast/.tmp-root'* ]]
    [[ "$output" == *"would write /etc/apt/apt.conf.d/80-archon-user-docker-acl"* ]]
    [[ "$output" == *"DPkg::Post-Invoke"* ]]
    [[ "$output" == *'then setfacl -m u:archon:--- /usr/bin/docker || true; fi'* ]]
    if [ -e /usr/bin/docker ]; then [[ "$output" == *"DRY-RUN: setfacl -m u:archon:--- /usr/bin/docker"* ]]; fi
    [[ "$output" == *"dry-run complete — nothing was changed."* ]]
    [[ "$output" != *"ERROR"* ]] || { echo "$output" | grep ERROR; return 1; }
}

@test "--help prints the header" {
    run "$D/install.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--cutover"* ]]
    [[ "$output" == *"--rollback"* ]]
}

@test "the system unit runs the server as archon, hardened, from archon's own bun" {
    u="$D/archon-serve.service"
    grep -qx 'User=archon' "$u"
    grep -qx 'NoNewPrivileges=yes' "$u"
    grep -qx 'ProtectHome=yes' "$u"
    grep -qx 'Environment=HOME=/mnt/ext-fast/archon-home' "$u"
    grep -qx 'Environment=CLAUDECODE=0' "$u"
    grep -qx 'Environment=HOST=127.0.0.1' "$u"
    grep -qx 'ExecStart=/mnt/ext-fast/archon-home/.bun/bin/bun /mnt/ext-fast/archon/packages/server/src/index.ts' "$u"
    grep -q '^Environment=PATH=/usr/local/lib/archon-user/gh-shim:' "$u"
    ! grep -q '/home/asiri' "$u"
}

@test "the wrapper and every script here pass shellcheck" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    run shellcheck -x -P SCRIPTDIR "$D/archon-as-archon" "$D/install.sh" "$D/verify.sh" "$D/gh-shim/gh" "$D/no-self-match"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "the no-self-match shim stops a pgrep -f/pidwait -f wait loop matching its own shell" {
    /usr/bin/pgrep --help 2>&1 | grep -q -- --ignore-ancestors || skip "procps without --ignore-ancestors"
    for n in pgrep pidwait ls; do cp "$D/no-self-match" "$T/bin/$n"; done

    run env PATH="$T/bin:$PATH" bash -c 'pgrep -f "zz-293-no-such-proc"'
    [ "$status" -eq 1 ]
    run env PATH="$T/bin:$PATH" timeout 5 bash -c 'pidwait -f "zz-293-no-such-proc"'
    [ "$status" -ne 124 ]
    run "$T/bin/ls"
    [ "$status" -eq 64 ]
}

@test "--allow-all-repos-token writes the opt-in (0644), idempotently; --no-allow-all-repos-token removes it" {
    ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --allow-all-repos-token
    [ "$status" -eq 0 ]
    grep -qx 'ALLOW_ALL_REPOS_TOKEN=1' "$T/etc-archon-user/config"
    [ "$(stat -c %a "$T/etc-archon-user/config")" = 644 ]
    ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --allow-all-repos-token
    [ "$status" -eq 0 ]
    [[ "$output" == *"already done"* ]]
    [ "$(grep -c ALLOW_ALL_REPOS_TOKEN "$T/etc-archon-user/config")" -eq 1 ]
    ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --no-allow-all-repos-token
    [ "$status" -eq 0 ]
    ! grep -q '^ALLOW_ALL_REPOS_TOKEN' "$T/etc-archon-user/config" || false
    [ ! -e "$T/sudoers.d/archon-user" ]    # the opt-in modes never touch sudoers
}

@test "--allow-all-repos-token needs root unless --dry-run, which prints the config" {
    [ "$(id -u)" -ne 0 ] || skip "running as root"
    run "$D/install.sh" --allow-all-repos-token
    [ "$status" -eq 1 ]
    [[ "$output" == *"run as root"* ]]
    run "$D/install.sh" --allow-all-repos-token --dry-run
    [ "$status" -eq 0 ]
    # on a host where the owner already opted in, the file is already right
    if [[ "$output" != *"/etc/archon-user/config already done"* ]]; then
        [[ "$output" == *"would write /etc/archon-user/config"* ]]
        [[ "$output" == *"| ALLOW_ALL_REPOS_TOKEN=1"* ]]
    fi
}

@test "verify.sh probes sudoers with cached credentials ignored (sudo -k)" {
    grep -q 'sudo -k -n -u archon /bin/true' "$D/verify.sh"
    grep -q 'sudo -k -n -u archon "$WRAPPER" --version' "$D/verify.sh"
    grep -q 'sudo -k -n -E -u archon /bin/true' "$D/verify.sh"
    grep -q 'sudo -k -n /bin/true' "$D/verify.sh"
    ! grep -qE 'sudo -n (-E )?(-u archon )?/bin/true' "$D/verify.sh"
}

@test "the test hooks are ignored as root (sandbox, disk thresholds; host-install's sudoers dir)" {
    grep -q 'ignoring ARCHON_USER_INSTALL_SANDBOX (test hook) as root' "$D/install.sh"
    grep -q 'unset ARCHON_USER_MIN_ROOT_MB ARCHON_USER_MIN_BASE_MB' "$D/install.sh"
    grep -q 'unset HOST_INSTALL_SUDOERS_D' "$D/../install.sh"
}

@test "the installer never names the snapshot as the cron's checkout (shim, crontab, --cwd use the live one)" {
    grep -qx 'LIVE_CHECKOUT=/mnt/ext-fast/interstellarai.net' "$D/install.sh"
    grep -q '^SHIM="$LIVE_CHECKOUT/ops/cron/lib/archon-shim/archon"' "$D/install.sh"
    ! grep -nE 'REPO_DIR/ops/cron/ops-self-update|git -C \$REPO_DIR|--cwd "\$REPO_DIR"|SHIM="\$REPO_DIR' "$D/install.sh"
}

@test "no root write into archon's home goes through a path archon controls (steps 5, 6, claude token)" {
    # every install -d / ln / chmod there runs as archon; files go through write_ah_file
    ! grep -nE '^[[:space:]]*run (install -d|ln -sfn|chmod|chown)[^#]*"\$AH/' "$D/install.sh" || false
    ! grep -nE 'write_file "\$AH/|write_file "\$dir/claude.env' "$D/install.sh" || false
    ! grep -n 'rsync -a ' "$D/install.sh" || false
    grep -q 'runuser -u $ARCHON_USER --" "$src/" "env:$dst/"' "$D/install.sh"
}

# A tiny live checkout for the snapshot bootstrap: ops/ with both installers,
# HEAD on origin/main.
make_live() {
    local L="$T/live"
    git init -q -b main "$L"
    mkdir -p "$L/ops/host/archon-user"
    printf '#!/bin/bash\necho user-install "$@"\n' > "$L/ops/host/archon-user/install.sh"
    printf '#!/bin/bash\necho host-install "$@"\n' > "$L/ops/host/install.sh"
    chmod +x "$L/ops/host/archon-user/install.sh" "$L/ops/host/install.sh"
    git -C "$L" add -A && git -C "$L" -c user.name=t -c user.email=t@t commit -q -m init
    git -C "$L" update-ref refs/remotes/origin/main HEAD
}

@test "--install-sudo-ops (sandbox): entrypoints 0755, snapshot bootstrapped from the live checkout, sudoers 0440; idempotent" {
    make_live
    export ARCHON_OPS_LIVE="$T/live" ARCHON_OPS_FLAG_FILE="$T/flag"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --install-sudo-ops
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    for e in archon-user-install archon-host-install archon-ops-promote; do
        [ "$(stat -c %a "$T/sbin/$e")" = 755 ]
        cmp -s "$D/../archon-ops/archon-ops" "$T/sbin/$e"
    done
    sha=$(git -C "$T/live" rev-parse HEAD)
    [ "$(readlink "$T/archon-ops/current")" = "releases/$sha" ]
    [[ "$output" == *"promoted $sha"* ]]
    [ "$(stat -c %a "$T/sudoers.d/archon-user")" = 440 ]
    cmp -s "$D/sudoers-archon-user" "$T/sudoers.d/archon-user"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --install-sudo-ops
    [ "$status" -eq 0 ]
    [[ "$output" == *"archon-ops-promote already done"* ]]
    [[ "$output" == *"snapshot: $T/archon-ops/current -> releases/$sha"* ]]
    [[ "$output" == *"archon-user already done"* ]]
}

@test "--install-sudo-ops (sandbox): a dirty live checkout is not snapshotted, the step fails, sudoers still checked" {
    make_live
    echo dirty >> "$T/live/ops/host/install.sh"
    export ARCHON_OPS_LIVE="$T/live" ARCHON_OPS_FLAG_FILE="$T/flag"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" run "$D/install.sh" --install-sudo-ops
    [ "$status" -eq 1 ]
    [ ! -e "$T/archon-ops/current" ]
    [[ "$output" == *"refusing to promote: ops/ has local changes"* ]]
    [[ "$output" == *"FAILED steps: ops-sudo"* ]]
}

@test "--install-sudo-ops needs root unless --dry-run, which writes nothing" {
    [ "$(id -u)" -ne 0 ] || skip "running as root"
    run "$D/install.sh" --install-sudo-ops
    [ "$status" -eq 1 ]
    [[ "$output" == *"run as root"* ]]
    run "$D/install.sh" --install-sudo-ops --dry-run
    [[ "$output" == *"DRY-RUN"*"/usr/local/sbin/archon-user-install"* ]]
    [[ "$output" == *"/etc/sudoers.d/archon-user"* ]]
}

# ── --set-gh-token (sandboxed): the gh-factory-switch.lock restore step ─────
#
# `gh auth login` makes the new PAT's account active; the restore step must
# put the prior active account back and, since R2, fail the whole command
# when it can't. Stubbed gh/runuser/archon-as-archon, like gh-factory.bats's
# sudo stub: `env -i` (install.sh's own as_archon_gh) wipes everything but
# HOME/PATH, so the gh stub tracks state under $HOME, not $ARGV/$T directly.

gh_token_stubs() {  # gh_token_stubs — writes the three stubs under $T
    mkdir -p "$T/archon-home/.local/bin"
    cat > "$T/archon-home/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
printf 'gh %s\n' "$args" >> "$HOME/.gh-argv"
case "$args" in
  "api user --jq .login")
    cat "$HOME/.gh-login" 2>/dev/null || true ;;
  "auth login --hostname github.com --git-protocol https --with-token")
    cat >/dev/null
    echo alexsiri7-factory > "$HOME/.gh-login" ;;
  "auth switch -u "*)
    [ -e "$HOME/.gh-fail-switch" ] && { echo "switch failed" >&2; exit 1; }
    printf '%s' "${args#auth switch -u }" > "$HOME/.gh-login" ;;
esac
STUB
    cat > "$T/bin/runuser" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/runuser-argv"
[ "$1" = -u ] || exit 1
shift 2
[ "$1" = -- ] && shift
exec "$@"
STUB
    cat > "$T/bin/archon-as-archon" <<'STUB'
#!/usr/bin/env bash
exit "${STUB_PROBE_RC:-0}"
STUB
    chmod +x "$T/archon-home/.local/bin/gh" "$T/bin/runuser" "$T/bin/archon-as-archon"
    printf 'ghp_%s\n' "$(printf 'x%.0s' $(seq 1 24))" > "$T/tok"
    export GH_FACTORY_SWITCH_LOCK="$T/state/gh-factory-switch.lock"
}

@test "--set-gh-token (sandboxed): gh auth login's active-account flip is restored; exit is the probe's" {
    gh_token_stubs
    printf alexsiri7 > "$T/archon-home/.gh-login"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" STUB_PROBE_RC=0 run "$D/install.sh" --set-gh-token < "$T/tok"
    [ "$status" -eq 0 ]
    [[ "$output" == *"restored the active account to alexsiri7 (gh auth login had switched it to alexsiri7-factory)"* ]]
    grep -qx 'gh auth switch -u alexsiri7' "$T/archon-home/.gh-argv"
    [ "$(cat "$T/archon-home/.gh-login")" = alexsiri7 ]
}

@test "--set-gh-token (sandboxed): a failed restore fails the command, even when the probe of the new account passes" {
    gh_token_stubs
    printf alexsiri7 > "$T/archon-home/.gh-login"
    touch "$T/archon-home/.gh-fail-switch"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" STUB_PROBE_RC=0 run "$D/install.sh" --set-gh-token < "$T/tok"
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not restore the active account to alexsiri7 after gh auth login switched it to alexsiri7-factory"* ]]
    [ "$(cat "$T/archon-home/.gh-login")" = alexsiri7-factory ]
}

@test "--set-gh-token (sandboxed): no restore needed when the active account did not change" {
    gh_token_stubs
    printf alexsiri7-factory > "$T/archon-home/.gh-login"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" STUB_PROBE_RC=0 run "$D/install.sh" --set-gh-token < "$T/tok"
    [ "$status" -eq 0 ]
    [[ "$output" != *"restore"* ]]
    ! grep -q 'auth switch' "$T/archon-home/.gh-argv"
}

@test "--set-gh-token (sandboxed): the switch lock is taken as the owner, and a symlink there is not truncated through (#490)" {
    gh_token_stubs
    printf alexsiri7-factory > "$T/archon-home/.gh-login"
    mkdir -p "$T/state"
    printf keep > "$T/elsewhere"
    ln -s "$T/elsewhere" "$GH_FACTORY_SWITCH_LOCK"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" STUB_PROBE_RC=0 run "$D/install.sh" --set-gh-token < "$T/tok"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/elsewhere")" = keep ]
    grep -q '^-u asiri -- sh -c ' "$T/runuser-argv"
}

@test "--set-gh-token (sandboxed): when the owner cannot take the switch lock, the step refuses before gh auth login" {
    gh_token_stubs
    printf alexsiri7 > "$T/archon-home/.gh-login"
    : > "$T/state"
    PATH="$T/bin:$PATH" ARCHON_USER_INSTALL_SANDBOX="$T" STUB_PROBE_RC=0 run "$D/install.sh" --set-gh-token < "$T/tok"
    [ "$status" -eq 1 ]
    ! grep -q 'auth login' "$T/archon-home/.gh-argv" 2>/dev/null
}

@test "GH_FACTORY_SWITCH_LOCK's hand-duplicated default agrees between gh-factory.sh and install.sh (R4)" {
    owner_home=$(getent passwd asiri | cut -d: -f6)
    [ -n "$owner_home" ] || skip "asiri user not present in this environment"
    # install.sh's gh_token_lock default is $OWNER_HOME/.archon/state/gh-factory-switch.lock
    # (install.sh:374); gh-factory.sh's GH_FACTORY_SWITCH_LOCK default is
    # $HOME/.archon/state/gh-factory-switch.lock (gh-factory.sh:54). The owner's
    # own cron scripts run with HOME=$OWNER_HOME, so the two must agree there.
    gh_factory_default=$(env -i HOME="$owner_home" PATH="$PATH" bash -c '
        unset GH_FACTORY_SWITCH_LOCK
        source "$1/../../cron/lib/gh-factory.sh"
        echo "$GH_FACTORY_SWITCH_LOCK"
    ' _ "$D")
    install_default="$owner_home/.archon/state/gh-factory-switch.lock"
    [ "$gh_factory_default" = "$install_default" ]
}

# install.sh's step-5 install_shipped_workflows with its helpers: the step only
# runs as root, so the function is loaded on its own with `install` stubbed.
shipped_workflows() {
    mkdir -p "$T/src" "$T/wf"
    [ -f "$T/src/x.yaml" ] || echo 'name: x' > "$T/src/x.yaml"
    bash -c '
        DRY=0 OWNER=$(id -un) ARCHON_USER=$(id -gn) FAILED=()
        eval "$(sed -n "/^done_()/p; /^fail()/p; /^run() {/,/^}/p; /^install_shipped_workflows() {/,/^}/p" "$1")"
        install_shipped_workflows "$2/src" "$2/wf"
        echo "FAILED=${FAILED[*]}"' sh "$D/install.sh" "$T"
}

@test "step 5: a shipped workflow that cannot be installed is a failed home step" {
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/install"; chmod +x "$T/bin/install"
    PATH="$T/bin:$PATH" run shipped_workflows
    [[ "$output" == *"ERROR: could not install workflow x.yaml"* ]]
    [[ "$output" == *"FAILED=home"* ]]
}

@test "step 5: a shipped workflow is installed, then already done" {
    run shipped_workflows
    [[ "$output" == *"installed workflow x.yaml"* ]]
    [[ "$output" == *"FAILED=" ]]
    cmp -s "$T/src/x.yaml" "$T/wf/x.yaml"
    run shipped_workflows
    [[ "$output" == *"$T/wf/x.yaml already done"* ]]
}

@test "step 5: a shipped workflow whose source changed is reinstalled, not skipped" {
    run shipped_workflows
    [[ "$output" == *"installed workflow x.yaml"* ]]
    echo 'name: x changed' > "$T/src/x.yaml"
    run shipped_workflows
    [[ "$output" == *"installed workflow x.yaml"* ]]
    [[ "$output" != *"already done"* ]]
    cmp -s "$T/src/x.yaml" "$T/wf/x.yaml"
}

@test "step 5: a shipped workflow is never written through a symlink" {
    mkdir -p "$T/wf"
    echo 'name: outside' > "$T/outside"
    ln -s "$T/outside" "$T/wf/x.yaml"
    run shipped_workflows
    [[ "$output" == *"$T/wf/x.yaml is a symlink — not writing through it as root"* ]]
    [[ "$output" == *"FAILED=home"* ]]
    [ "$(cat "$T/outside")" = 'name: outside' ]
}

# architect_drift_check (#352/R1): the only place the real comparison between
# the owner's live archon-architect.yaml override and the checked-in baseline
# can run, since CI never has the live file. Load it on its own, same as
# shipped_workflows above, against a real ops/cron/lib/archon-architect-nodes.sh.
architect_drift() {
    bash -c '
        DRY=0 OWNER=$(id -un) ARCHON_USER=$(id -gn) FAILED=()
        eval "$(sed -n "/^done_()/p; /^fail()/p; /^architect_drift_check() {/,/^}/p" "$1")"
        architect_drift_check "$2" "$3" "$4"
        echo "FAILED=${FAILED[*]}"' sh "$D/install.sh" "$1" "$2" "$D/../../.."
}

@test "architect drift check: no live override installed is a no-op" {
    run architect_drift "$T/missing.yaml" "$T/baseline.yaml"
    [ "$status" -eq 0 ]
    [ "$output" = "FAILED=" ]
}

@test "architect drift check: missing baseline fixture is a failed home step" {
    echo 'name: x' > "$T/live.yaml"
    run architect_drift "$T/live.yaml" "$T/no-baseline.yaml"
    [[ "$output" == *"ERROR: missing $T/no-baseline.yaml"* ]]
    [[ "$output" == *"FAILED=home"* ]]
}

@test "architect drift check: live override matching the baseline passes" {
    cat > "$T/live.yaml" <<'EOF'
nodes:
  - id: alpha
    bash: |
      echo hi
  - id: validate
    bash: |
      echo validate
EOF
    cp "$T/live.yaml" "$T/baseline.yaml"
    run architect_drift "$T/live.yaml" "$T/baseline.yaml"
    [[ "$output" == *"$T/live.yaml's shared nodes match the checked-in $T/baseline.yaml"* ]]
    [[ "$output" != *"FAILED=home"* ]]
}

@test "architect drift check: a drifted live override is a failed home step with the diff" {
    cat > "$T/live.yaml" <<'EOF'
nodes:
  - id: alpha
    bash: |
      echo hi
  - id: validate
    bash: |
      echo validate
EOF
    cat > "$T/baseline.yaml" <<'EOF'
nodes:
  - id: alpha
    bash: |
      echo bye
  - id: validate
    bash: |
      echo validate
EOF
    run architect_drift "$T/live.yaml" "$T/baseline.yaml"
    [[ "$output" == *"ERROR: $T/live.yaml's shared nodes differ from the checked-in $T/baseline.yaml"* ]]
    [[ "$output" == *"echo hi"* ]]
    [[ "$output" == *"echo bye"* ]]
    [[ "$output" == *"FAILED=home"* ]]
}

# link_claude on its own (step 6 only runs as root), as_archon run directly.
link_claude_to() {
    mkdir -p "$T/ah/.local/bin"
    bash -c '
        AH=$2/ah FAILED=()
        as_archon() { "$@"; }
        eval "$(sed -n "/^done_()/p; /^fail()/p; /^link_claude() {/,/^}/p" "$1")"
        link_claude "$3"' sh "$D/install.sh" "$T" "$1"
}

@test "step 6: archon's claude moves to a newer owner version, never back to an older one" {
    link_claude_to 2.1.283
    link_claude_to 2.1.354
    [ "$(basename "$(readlink "$T/ah/.local/bin/claude")")" = 2.1.354 ]
    run link_claude_to 2.1.99
    [[ "$output" == *"keeping archon's newer 2.1.354"* ]]
    [ "$(basename "$(readlink "$T/ah/.local/bin/claude")")" = 2.1.354 ]
}

# --rollback's restore_link, loaded on its own: the mode only runs as root.
restore_link() {
    mkdir -p "$T/home"
    ln -sfn "$T/shim" "$T/home/archon"
    bash -c '
        DRY=0 OWNER=$(id -un) ENGINE="$2/engine" LINK="$2/home/archon" LINK_PREV="$2/home/archon-link.prev" SHIM="$2/shim"
        eval "$(sed -n "/^done_()/p; /^run() {/,/^}/p; /^restore_link() {/,/^}/p" "$1")"
        restore_link' sh "$D/install.sh" "$T"
}

@test "--rollback: the link goes back to the recorded target" {
    mkdir -p "$T/home"
    printf '%s' "$T/prev-cli.ts" > "$T/home/archon-link.prev"
    run restore_link
    [ "$status" -eq 0 ]
    [ "$(readlink "$T/home/archon")" = "$T/prev-cli.ts" ]
}

@test "--rollback: a recorded target that looks like an ln option is a target, not an option" {
    mkdir -p "$T/home"
    printf '%s' '--help' > "$T/home/archon-link.prev"
    run restore_link
    [ "$status" -eq 0 ]
    [ "$(readlink "$T/home/archon")" = '--help' ]
}

@test "--rollback: a symlinked record is not read through; the link falls back to the engine's cli.ts" {
    mkdir -p "$T/home"
    printf 'secret' > "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/home/archon-link.prev"
    run restore_link
    [ "$status" -eq 0 ]
    [ "$(readlink "$T/home/archon")" = "$T/engine/packages/cli/src/cli.ts" ]
    [[ "$output" != *secret* ]]
}

# install.sh's step-5 archon_config/copy_owner_workflows and step-6 copy_bin/sync_tree with
# their helpers, loaded on their own (they only run as root). The stubbed
# runuser refuses owner-stub any path that resolves outside $T/owner, as the
# kernel refuses the owner a root-only file; $T/secret stands for one (#491).
owner_home_stubs() {
    mkdir -p "$T/owner" "$T/ah"
    printf 'root only\n' > "$T/secret"
    cat > "$T/bin/runuser" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -u ] || exit 1
user=$2; shift 2
[ "$1" = -- ] && shift
[ "${STUB_UID:-0}" -eq 0 ] || { echo "runuser: may not be used by non-root users" >&2; exit 1; }
if [ "$user" = owner-stub ]; then
    own=$(realpath -m "$T/owner")
    for a in "$@"; do
        case "$a" in /*) ;; *) continue ;; esac
        case "$(realpath -m "$a")" in "$own"/*) ;; *) echo "$a: Permission denied" >&2; exit 1 ;; esac
    done
fi
exec "$@"
STUB
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/chown"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$T/rsync-argv"\n' > "$T/bin/rsync"
    chmod +x "$T/bin/runuser" "$T/bin/chown" "$T/bin/rsync"
}
owner_home_fns() {
    PATH="$T/bin:$PATH" bash -c '
        DRY=${STUB_DRY:-0} OWNER=${STUB_OWNER:-owner-stub} OWNER_UID=999999 ARCHON_USER=archon-stub FAILED=()
        OWNER_HOME=$T/owner AH=$T/ah SANDBOX=$T
        id() { if [ "$*" = -u ]; then echo "${STUB_UID:-0}"; else command id "$@"; fi; }
        eval "$(sed -n "/^done_()/p; /^fail()/p; /^run() {/,/^}/p; /^as_archon()/p; /^as_owner()/p; /^write_file() {/,/^}/p; /^archon_config() {/,/^}/p; /^copy_owner_workflows() {/,/^}/p; /^copy_bin() {/,/^}/p; /^sync_tree() {/,/^}/p; /^install_playwright_cli() {/,/^}/p" "$1")"
        shift; "$@"
        echo "FAILED=${FAILED[*]}"' sh "$D/install.sh" "$@"
}

@test "step 6: copy_bin copies the owner's binary, also through the owner's own symlink" {
    owner_home_stubs
    mkdir -p "$T/owner/versions"
    printf 'claude 1.0\n' > "$T/owner/versions/1.0"
    ln -s "$T/owner/versions/1.0" "$T/owner/claude"
    run owner_home_fns copy_bin "$T/owner/claude" "$T/ah/claude"
    [[ "$output" == *"FAILED=" ]]
    [ "$(cat "$T/ah/claude")" = 'claude 1.0' ]
    [ -x "$T/ah/claude" ]
}

@test "step 6: copy_bin does not copy a root-only file the owner's symlink points at, nor clobber the old copy (#491)" {
    owner_home_stubs
    printf 'old gh\n' > "$T/ah/gh"
    ln -s "$T/secret" "$T/owner/gh"
    run owner_home_fns copy_bin "$T/owner/gh" "$T/ah/gh"
    [[ "$output" == *"FAILED=toolchain"* ]]
    [ "$(cat "$T/ah/gh")" = 'old gh' ]
    [ -z "$(find "$T/ah" -name 'gh.*')" ]
}

@test "step 6: copy_bin does not compare a root-only file the owner's symlink points at as root (#491)" {
    owner_home_stubs
    cp "$T/secret" "$T/ah/gh"
    ln -s "$T/secret" "$T/owner/gh"
    run owner_home_fns copy_bin "$T/owner/gh" "$T/ah/gh"
    [[ "$output" == *"FAILED=toolchain"* ]]
}

@test "step 6: copy_bin does not take a failed read of a root-only file for an empty copy that is already current (#491)" {
    owner_home_stubs
    : > "$T/ah/gh"
    ln -s "$T/secret" "$T/owner/gh"
    run owner_home_fns copy_bin "$T/owner/gh" "$T/ah/gh"
    [[ "$output" == *"FAILED=toolchain"* ]]
    [[ "$output" != *"already current"* ]]
}

@test "step 6: a dry run as a normal user still sees an already-current copy" {
    owner_home_stubs
    printf 'uv 1.0\n' > "$T/owner/uv"
    cp "$T/owner/uv" "$T/ah/uv"
    STUB_DRY=1 STUB_UID=1234 run owner_home_fns copy_bin "$T/owner/uv" "$T/ah/uv"
    [[ "$output" == *"uv already current"* ]]
    [[ "$output" != *"would copy"* ]]
}

@test "step 6: copy_bin refuses a source that is not a regular file (#491)" {
    owner_home_stubs
    ln -s /dev/zero "$T/owner/bun"
    run owner_home_fns copy_bin "$T/owner/bun" "$T/ah/bun"
    [[ "$output" == *"FAILED=toolchain"* ]]
    [ ! -e "$T/ah/bun" ]
}

@test "step 6: sync_tree syncs a tree the owner owns, also through the owner's own symlink" {
    owner_home_stubs
    mkdir -p "$T/owner/java/21"
    ln -s "$T/owner/java/21" "$T/owner/java/current"
    STUB_OWNER=$(id -un) run owner_home_fns sync_tree "$T/owner/java/current" "$T/ah/jdk"
    [[ "$output" == *"FAILED=" ]]
    grep -qF "$T/owner/java/21/ env:$T/ah/jdk/" "$T/rsync-argv"
}

@test "step 6: sync_tree refuses a symlink to a tree the owner does not own (#491)" {
    owner_home_stubs
    [ "$(stat -c %U /etc)" != "$(id -un)" ] || skip "running as the owner of /etc"
    ln -s /etc "$T/owner/rustup"
    STUB_OWNER=$(id -un) run owner_home_fns sync_tree "$T/owner/rustup" "$T/ah/rustup"
    [[ "$output" == *"FAILED=toolchain"* ]]
    [ ! -e "$T/rsync-argv" ]
}

@test "step 5: the owner's workflows are copied, but not a root-only file one of them links to (#491)" {
    owner_home_stubs
    mkdir -p "$T/owner/wf" "$T/wf"
    printf 'name: mine\n\n' > "$T/owner/wf/mine.yaml"
    ln -s "$T/secret" "$T/owner/wf/leak.yaml"
    run owner_home_fns copy_owner_workflows "$T/owner/wf" "$T/wf"
    [[ "$output" == *"FAILED=home"* ]]
    cmp -s "$T/owner/wf/mine.yaml" "$T/wf/mine.yaml"
    [ ! -e "$T/wf/leak.yaml" ]
}

@test "step 5: archon's config is the owner's config.yaml with its paths moved to archon's home" {
    owner_home_stubs
    mkdir -p "$T/owner/.archon"
    printf 'claudeBinaryPath: %s\n' "$T/owner/.local/bin/claude" > "$T/owner/.archon/config.yaml"
    run owner_home_fns archon_config
    [[ "$output" == *"claudeBinaryPath: $T/ah/.local/bin/claude"* ]]
}

@test "step 5: archon's config is the default, not a root-only file the owner's config.yaml links to (#491)" {
    owner_home_stubs
    mkdir -p "$T/owner/.archon"
    ln -s "$T/secret" "$T/owner/.archon/config.yaml"
    run owner_home_fns archon_config
    [[ "$output" != *"root only"* ]]
    [[ "$output" == *"claudeBinaryPath: $T/ah/.local/bin/claude"* ]]
}

stub_npm_playwright() {
    cat > "$T/bin/npm" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/npm-calls"
[ -e "$T/npm-fail" ] && exit 1
prefix=""
for ((i = 1; i <= \$#; i++)); do
    if [ "\${!i}" = --prefix ]; then j=\$((i + 1)); prefix="\${!j}"; break; fi
done
mkdir -p "\$prefix/node_modules/.bin"
cat > "\$prefix/node_modules/.bin/playwright-cli" <<'PW'
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then echo "0.1.27"; exit 0; fi
printf '%s\n' "\$*" >> "$T/pw-calls"
if [[ " \$* " == *" open "* ]] && [ -e "$T/pw-open-fail" ]; then exit 1; fi
exit 0
PW
chmod +x "\$prefix/node_modules/.bin/playwright-cli"
STUB
    chmod +x "$T/bin/npm"
}

@test "step 6: install_playwright_cli links only after a successful open, preserves mtime on repeat, and removes link on failure" {
    owner_home_stubs
    stub_npm_playwright
    mkdir -p "$T/ah/.local/bin" "$T/ah/tmp"

    STUB_DRY=1 run owner_home_fns install_playwright_cli 0.1.27
    [[ "$output" == *"DRY-RUN: would install @playwright/cli@0.1.27"* ]]
    [ ! -e "$T/ah/.local/bin/playwright-cli" ]

    run owner_home_fns install_playwright_cli 0.1.27
    [[ "$output" == *"FAILED=" ]]
    [ "$(readlink "$T/ah/.local/bin/playwright-cli")" = "$T/ah/.local/opt/playwright-cli/node_modules/.bin/playwright-cli" ]
    grep -q -- '-s=install-check open about:blank' "$T/pw-calls"
    grep -q -- '-s=install-check close' "$T/pw-calls"
    [ "$(wc -l < "$T/npm-calls")" -eq 1 ]

    touch -h -d '2026-01-01 00:00:00 UTC' "$T/ah/.local/bin/playwright-cli"
    mtime=$(stat -c %Y "$T/ah/.local/bin/playwright-cli")
    run owner_home_fns install_playwright_cli 0.1.27
    [[ "$output" == *"FAILED=" ]]
    [ "$(stat -c %Y "$T/ah/.local/bin/playwright-cli")" = "$mtime" ]
    [ "$(wc -l < "$T/npm-calls")" -eq 1 ]

    touch "$T/pw-open-fail"
    run owner_home_fns install_playwright_cli 0.1.27
    [[ "$output" == *"FAILED=toolchain"* ]]
    [ ! -e "$T/ah/.local/bin/playwright-cli" ]
    [ ! -L "$T/ah/.local/bin/playwright-cli" ]

    ! grep -q 'ms-playwright' "$D/install.sh"
}
