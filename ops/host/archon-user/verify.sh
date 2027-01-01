#!/usr/bin/env bash
# ops/host/archon-user/verify.sh — prove the factory runs as `archon`, that
# `archon` cannot reach the owner's secrets, and that a factory run still works.
# Run as the owner (asiri), no sudo; `install.sh --cutover` runs it at the end.
#
#   ops/host/archon-user/verify.sh           # everything below; exit 1 on any FAIL
#   ops/host/archon-user/verify.sh --live    # also one real (tiny) Claude run through the factory path
#
# Before the cutover (flag not yet archon) the server/flag checks report WARN,
# so this doubles as a readiness check after `install.sh`, --set-gh-token and
# --set-claude-token.
#
#   1. host: flag, server unit + its user, owner unit stopped, health, links, crontab,
#      sudoers (asiri -> archon anything but no -E; asiri -> root only the
#      ops snapshot's entrypoints), the snapshot root-owned and current,
#      hardware watchdog armed by PID 1, no `splash` on the kernel cmdline
#   2. owner side: home and secret-file modes as asiri sees them
#   3. archon side (archon-as-archon selftest, as archon): identity, no sudo,
#      named secrets unreachable, sweep of /home /mnt /media /srv /var/backups
#      plus every top-level entry of the mounts (archon cannot list them itself),
#      /tmp leftovers (WARN), /tmp's NVMe source /mnt/ext-fast/.tmp-root is
#      1777 root:root (FAIL otherwise), write boundaries, process environments free of
#      secrets, toolchains, no claude.ai connectors
#   4. credentials: a real Claude request as archon; gh token fine-grained with
#      push to every factory repo and none to the Archon fork (WARN instead of
#      FAIL when the owner opted in: install.sh --allow-all-repos-token)
#   5. factory path: archon doctor; the cron's own `archon` (lib/run-as.sh +
#      shim) lists runs from archon's DB; a --dry-run of archon-assist through
#      the wrapper (no provider call); with --live a real one-line run
set -uo pipefail

REPO_DIR=/mnt/ext-fast/interstellarai.net   # the live checkout, also when run from the root-owned snapshot
WRAPPER=/usr/local/bin/archon-as-archon
UNIT=archon-serve.service
BASE=/mnt/ext-fast
LIVE=0
case "${1:-}" in --live) LIVE=1 ;; "") ;; -h|--help) sed -n '2,27p' "$0"; exit 0 ;; *) echo "usage: $0 [--live]" >&2; exit 2 ;; esac

FAILS=0 WARNS=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; FAILS=$((FAILS + 1)); }
warn() { echo "WARN $*"; WARNS=$((WARNS + 1)); }
wr()   { sudo -n -u archon "$WRAPPER" "$@"; }
# The sudoers probes pass -k: with a command, sudo then ignores the caller's
# cached credentials (a recent `sudo` in this terminal) for that one call,
# without clearing them, so only a NOPASSWD rule can make them succeed.

# shellcheck source=../../cron/lib/run-as.sh
source "$REPO_DIR/ops/cron/lib/run-as.sh"
MODE="$ARCHON_RUN_AS"
is_cut() { [ "$MODE" = archon ]; }
cutcheck() { if is_cut; then fail "$@"; else warn "$* (not cut over yet)"; fi; }

echo "== 1. host (ARCHON_RUN_AS=$MODE)"
if is_cut; then pass "flag: ARCHON_RUN_AS=archon"; else warn "flag: ARCHON_RUN_AS=$MODE (not cut over yet)"; fi
if systemctl is-active -q "$UNIT"; then
    pid=$(systemctl show -p MainPID --value "$UNIT"); u=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ')
    if [ "$u" = archon ]; then pass "system $UNIT active, main pid $pid runs as archon"; else fail "system $UNIT main pid $pid runs as '${u:-?}'"; fi
else
    cutcheck "system $UNIT not active"
fi
if systemctl --user is-active -q "$UNIT" 2>/dev/null; then cutcheck "owner's user $UNIT still active"
else pass "owner's user $UNIT not active"; fi
code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' http://127.0.0.1:3090/ 2>/dev/null || echo 000)
if [ "$code" = 200 ]; then pass "server answers 200 on 127.0.0.1:3090"; else fail "server answers $code on 127.0.0.1:3090"; fi
link=$(readlink "$HOME/.bun/bin/archon" 2>/dev/null || true)
if [ "$link" = "$REPO_DIR/ops/cron/lib/archon-shim/archon" ]; then pass "$HOME/.bun/bin/archon -> shim (manual runs go to archon too)"
else cutcheck "$HOME/.bun/bin/archon -> ${link:-?} (manual 'archon' runs would start a stale factory as asiri)"; fi
if crontab -l 2>/dev/null | grep -q 'ops/cron/ops-self-update.sh'; then pass "crontab self-update goes through ops-self-update.sh"
else cutcheck "crontab self-update is still a bare git pull (ops/** changes would reach cron unreviewed)"; fi
if sudo -k -n -u archon "$WRAPPER" --version >/dev/null 2>&1; then pass "sudoers: asiri may run the wrapper as archon"
else fail "sudo -k -n -u archon $WRAPPER --version failed (sudoers/wrapper not installed?)"; fi
# asiri -> archon, anything: intended since --install-sudo-ops (interactive and
# assistant use; archon has less than asiri). The environment must not cross.
if sudo -k -n -u archon /bin/true >/dev/null 2>&1; then pass "sudoers: asiri may run anything as archon without a password (by design)"
else warn "sudoers: asiri cannot yet run arbitrary commands as archon without a password — sudo ops/host/archon-user/install.sh --install-sudo-ops"; fi
if out=$(sudo -k -n -E -u archon /bin/true 2>&1); then fail "sudoers lets asiri keep its environment (sudo -E) as archon — the rule must be NOSETENV"
else pass "sudoers: no sudo -E as archon (${out%%$'\n'*})"; fi
# asiri -> root: only the snapshot's entrypoints and one systemctl shape.
if out=$(sudo -k -n /bin/true 2>&1); then fail "sudoers lets asiri run arbitrary commands as root without a password"
elif grep -qi 'password is required' <<<"$out"; then pass "sudoers: no arbitrary root without a password"
else warn "sudo -k -n /bin/true: unexpected answer: ${out%%$'\n'*}"; fi
OPS_SNAP=/usr/local/lib/archon-ops
for e in archon-user-install archon-host-install archon-ops-promote archon-project-add; do
    if sudo -k -n -l "/usr/local/sbin/$e" >/dev/null 2>&1; then pass "sudoers: asiri may run /usr/local/sbin/$e as root without a password"
    else warn "sudoers: /usr/local/sbin/$e not allowed without a password — sudo ops/host/archon-user/install.sh --install-sudo-ops"; fi
    if [ -e "/usr/local/sbin/$e" ]; then
        st=$(stat -c '%U %a' "/usr/local/sbin/$e")
        if [ "$st" = "root 755" ]; then pass "/usr/local/sbin/$e root 755"; else fail "/usr/local/sbin/$e is '$st' (want root 755)"; fi
    fi
done
if [ -L "$OPS_SNAP/current" ]; then
    rel="$OPS_SNAP/$(readlink "$OPS_SNAP/current")"
    bad=$(find "$OPS_SNAP" "$rel" \( ! -user root -o \( ! -type l -perm /022 \) \) -print -quit 2>/dev/null)
    if [ -n "$bad" ]; then fail "ops snapshot not root-only: $bad"
    else pass "ops snapshot $(basename "$rel") is root-owned, nothing group/other-writable"; fi
    if [ "$(basename "$rel")" = "$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" ]; then pass "ops snapshot = the live checkout's HEAD"
    elif git -C "$REPO_DIR" diff --quiet "$(basename "$rel")" HEAD -- ops/ 2>/dev/null; then pass "ops snapshot: ops/ same as the live checkout's HEAD"
    else warn "ops snapshot $(basename "$rel") is behind the live checkout's ops/ — sudo -n /usr/local/sbin/archon-ops-promote"; fi
else
    warn "no ops snapshot at $OPS_SNAP/current — sudo ops/host/archon-user/install.sh --install-sudo-ops"
fi
# Hardware watchdog and kernel cmdline (ops/host/install.sh steps 14-15).
# shellcheck source=../watchdog/verify-host.sh
source "$(dirname "${BASH_SOURCE[0]}")/../watchdog/verify-host.sh"
verify_watchdog_and_cmdline

echo "== 2. owner side"
mode_ok() {  # mode_ok <path> <max-octal-mask-of-forbidden-bits> <label>
    [ -e "$1" ] || return 0
    local m; m=$(stat -c %a "$1")
    if [ $(( 8#$m & 8#$2 )) -eq 0 ]; then pass "$3 $1 ($m)"; else fail "$3 $1 is $m"; fi
}
mode_ok "$HOME" 007 "home not world-accessible:"
for d in .config/archon-cron .config/personal-ops .config/gh .config/opencode .config/rclone .railway .ssh .claude .archon backups; do
    mode_ok "$HOME/$d" 077 "private dir:"
done
for f in .config/archon-cron/secrets.env .config/archon-cron/consolidated-db.env .config/archon-cron/doppler.token .config/archon-cron/doppler-push.token .railway/config.json .claude/.credentials.json .archon/credential-key; do
    mode_ok "$HOME/$f" 077 "private file:"
done
if id -nG | tr ' ' '\n' | grep -qx archon; then pass "asiri is in group archon (reads factory logs)"; else warn "asiri not (yet) in group archon — log out and in again (or run: newgrp archon) after install.sh"; fi
if git config --global --get-all safe.directory 2>/dev/null | grep -qx '\*'; then
    warn "$HOME/.gitconfig has safe.directory = * — git as asiri would honour a repo config archon wrote; remove it (git config --global --unset-all safe.directory '\\*') and never run git as asiri in $BASE/archon-home"
else pass "no safe.directory = * for asiri"; fi

echo "== 3. archon side (selftest as archon)"
shopt -s dotglob nullglob
probe=("$BASE"/* /mnt/nas/* /mnt/steam-slow/* /mnt/steam-fast/* /home/* "$BASE"/nas/* "$BASE"/personal-ops/*)
shopt -u dotglob nullglob
if out=$(wr selftest "${probe[@]}" 2>&1); then pass "selftest (details below)"; else fail "selftest reported failures (below)"; fi
printf '%s\n' "$out" | sed 's/^/    /'
FAILS=$((FAILS + $(grep -c '^FAIL' <<<"$out")))

echo "== 4. credentials"
if out=$(wr claude-probe 90 2>&1); then pass "claude as archon: $(tail -n 1 <<<"$out" | cut -c1-80)"
else fail "claude as archon: $(tail -n 1 <<<"$out" | cut -c1-160) — install.sh --set-claude-token"; fi
out=$(wr gh-probe 2>&1); rc=$?
printf '%s\n' "$out" | sed 's/^/    /'
WARNS=$((WARNS + $(grep -c '^WARN' <<<"$out")))
if [ "$rc" -eq 0 ]; then pass "gh token for archon"; else fail "gh token for archon (see above) — README steps (a) and (c)"; fi

echo "== 5. factory path"
if out=$(wr doctor 2>&1); then pass "archon doctor"; else warn "archon doctor: $(tail -n 3 <<<"$out" | tr '\n' ' ' | cut -c1-200)"; fi
if runs=$(ARCHON_RUN_AS=archon PATH="$REPO_DIR/ops/cron/lib/archon-shim:$PATH" archon workflow runs --all --limit 1 --json 2>&1) \
        && python3 -c 'import json,sys; json.load(sys.stdin)["runs"]' <<<"$runs" 2>/dev/null; then
    pass "cron path: shim -> wrapper -> archon's DB lists runs"
else
    fail "cron path: 'archon workflow runs' via the shim failed: $(tail -n 1 <<<"$runs")"
fi
first=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' /etc/archon-user/projects 2>/dev/null | head -n 1)
if [ -n "$first" ]; then
    # Archon >= 0.11 prints "Simulation outcome: completed" (then "Authored
    # outcome: ..."); older engines printed "Outcome: completed". Accept both,
    # anchored at line start so "Authored outcome" never counts.
    if out=$(wr workflow run archon-assist --dry-run --default-stubs --cwd "$BASE/$first" "verify.sh dry run" 2>&1) \
            && grep -qE '^(Simulation outcome|Outcome): completed' <<<"$out"; then
        pass "dry run of archon-assist as archon in $first (no provider call)"
    else
        fail "dry run of archon-assist as archon in $first: $(tail -n 3 <<<"$out" | tr '\n' ' ' | cut -c1-200)"
    fi
    if [ "$LIVE" = 1 ]; then
        if out=$(wr workflow run archon-assist --no-worktree --cwd "$BASE/$first" \
                "verify.sh live check: reply with exactly the word FACTORY-OK and do nothing else. Do not use any tools." 2>&1) \
                && grep -q 'FACTORY-OK' <<<"$out"; then
            pass "live run of archon-assist as archon in $first"
        else
            fail "live run of archon-assist as archon in $first: $(tail -n 3 <<<"$out" | tr '\n' ' ' | cut -c1-200)"
        fi
    fi
else
    fail "/etc/archon-user/projects missing or empty"
fi

echo
echo "verify: $FAILS failure(s), $WARNS warning(s)"
[ "$FAILS" -eq 0 ]
