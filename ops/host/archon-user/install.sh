#!/usr/bin/env bash
# ops/host/archon-user/install.sh — run the Archon factory's agent sessions as
# the unprivileged user `archon` instead of the owner (asiri). See README.md.
#
# After `--install-sudo-ops` (once, with a password), the owner and the assistant
# run this through the root-owned snapshot instead, without a password:
#   sudo -n /usr/local/sbin/archon-user-install [args]     # = this script, from the snapshot
#   sudo -n /usr/local/sbin/archon-ops-promote [--status]  # refresh the snapshot (ops/host/archon-ops/README.md)
#
#   sudo ops/host/archon-user/install.sh                   # 1. prepare (idempotent; safe while the factory runs)
#   ops/host/archon-user/install.sh --dry-run              #    preview step 1 as any user
#   sudo ops/host/archon-user/install.sh --set-gh-token    # 2. fine-grained PAT for archon (stdin)
#   sudo ops/host/archon-user/install.sh --set-claude-token# 3. `claude setup-token` output for archon (stdin)
#   sudo ops/host/archon-user/install.sh --set-claude-token --account main
#                             # optional: a setup-token of the owner's MAIN account,
#                             # the fallback while the factory is rate limited
#                             # (ops/cron/lib/main-account.sh); also creates
#                             # ~/.claude-main with its paced budget guard
#   sudo ops/host/archon-user/install.sh --allow-all-repos-token     # owner opt-in: the PAT may reach
#   sudo ops/host/archon-user/install.sh --no-allow-all-repos-token  #   every repo (Archon fork: WARN, not FAIL)
#   sudo ops/host/archon-user/install.sh --drain           # 4. stop new launches, let runs finish
#   sudo ops/host/archon-user/install.sh --cutover [--force]  # 5. switch (refuses while runs are live)
#   sudo ops/host/archon-user/install.sh --rollback        #    one-step way back to running as asiri
#   ops/host/archon-user/install.sh --status               #    where things stand (any user)
#   sudo ops/host/archon-user/install.sh --install-sudo-ops   # only the passwordless-sudo part of step 7
#
# Prepare (no behaviour change for the running factory; nothing is started):
#   1. user + group `archon` (system, nologin, home /mnt/ext-fast/archon-home 0750);
#      asiri joins group archon (to read the factory's logs), never the reverse
#   2. owner secrets: home 0750, secret dirs 0700, secret files 0600
#   3. ACL deny for archon (u:archon:---) on every top-level entry of
#      /mnt/ext-fast except the engine and archon's home, on /mnt/nas and on
#      /home/*; /mnt/ext-fast itself becomes traverse-only for archon; the same
#      deny on /usr/bin/docker (archon has no Docker access, and with no docker
#      on PATH the engine skips verification-image cleanup, #367), kept across
#      docker.io upgrades by /etc/apt/apt.conf.d/80-archon-user-docker-acl
#   4. the NTFS mounts (/mnt/steam-*: DB backups) lose umask=000 in /etc/fstab
#      (-> umask=077) and are remounted when idle
#   5. archon's home: ~/.archon (config.yaml, .env, workflows), ~/.gitconfig,
#      ~/.claude/settings.json, ~/.cargo/config.toml (build-dir), the
#      pgrep/pidwait shims in ~/.local/bin (no-self-match), tmp, repos
#   6. toolchains copied into archon's home (bun, claude, gh, shellcheck, uv,
#      JDK, Android SDK, rustup/cargo, Flutter SDK), plus playwright-cli
#      installed and checked as archon (Playwright browsers are no longer copied
#      from the owner; archon-as-archon playwright-browsers matches repo pins)
#   7. /etc/archon-user/projects, /usr/local/lib/archon-user/bin/archon,
#      /usr/local/bin/archon-as-archon and its /usr/local/lib/archon-user/fuel_probe.py,
#      /usr/local/lib/archon-user/{github-origin,workflow-run-flags}.sh,
#      the comment-marking /usr/local/lib/archon-user/gh-shim/gh,
#      the root-owned ops snapshot
#      (/usr/local/lib/archon-ops, bootstrapped from the live checkout when absent)
#      and its entrypoints /usr/local/sbin/archon-{user-install,host-install,ops-promote},
#      /etc/sudoers.d/archon-user (visudo checked, rolled back on failure),
#      /etc/systemd/system/archon-serve.service (installed, not enabled)
#
# Everything this writes inside archon's home (steps 5 and 6) is written BY
# archon (runuser), so a symlink archon plants there can only lead where archon
# could write anyway. Likewise what steps 2, 5 and 6 read or chmod in asiri's
# home is done as asiri; the trees step 6 rsyncs must be asiri's.
#
# Owner opt-ins live in /etc/archon-user/config (root 0644, KEY=VALUE, read as
# data by the wrapper; archon can read it, not write it):
#   ALLOW_ALL_REPOS_TOKEN=1   archon's PAT has "All repositories" on purpose, so
#                             write access to the Archon fork is a WARN in
#                             gh-probe (verify.sh, --set-gh-token, --cutover)
#
# Test hook (ops/cron/tests/archon-user-install.bats): ARCHON_USER_INSTALL_SANDBOX=<dir>
# runs step 7's sudoers logic (with --install-sudo-ops also the entrypoints into
# <dir>/sbin and the snapshot bootstrap into <dir>/archon-ops; with
# --[no-]allow-all-repos-token the config write to <dir>/etc-archon-user/config)
# against <dir> with a stubbed visudo, as any user. It and ARCHON_USER_MIN_*_MB
# are ignored when running as root.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd)"   # the live checkout, or the root-owned snapshot
# The checkout cron runs (the shim link, the crontab line): always the live one,
# even when this runs from /usr/local/lib/archon-ops/releases/<sha>.
LIVE_CHECKOUT=/mnt/ext-fast/interstellarai.net
# Root never runs anything with a cwd someone else picked (python3 -c below
# would import from it).
cd / || exit 1

ARCHON_USER=archon
OWNER=asiri
BASE=/mnt/ext-fast
ENGINE=/mnt/ext-fast/archon
UNIT=archon-serve.service
UNIT_DST=/etc/systemd/system/$UNIT
LIBDIR=/usr/local/lib/archon-user
SANDBOX="${ARCHON_USER_INSTALL_SANDBOX:-}"
if [ "$(id -u)" -eq 0 ]; then
    [ -n "$SANDBOX" ] && echo "ignoring ARCHON_USER_INSTALL_SANDBOX (test hook) as root" >&2
    SANDBOX=""
    unset ARCHON_USER_MIN_ROOT_MB ARCHON_USER_MIN_BASE_MB
fi
AH="${SANDBOX:+$SANDBOX/archon-home}"; AH="${AH:-/mnt/ext-fast/archon-home}"
WRAPPER_DST="${SANDBOX:+$SANDBOX/bin/archon-as-archon}"; WRAPPER_DST="${WRAPPER_DST:-/usr/local/bin/archon-as-archon}"
ETC="${SANDBOX:+$SANDBOX/etc-archon-user}"; ETC="${ETC:-/etc/archon-user}"
CONFIG="$ETC/config"
SUDOERS_D="${SANDBOX:+$SANDBOX/sudoers.d}"; SUDOERS_D="${SUDOERS_D:-/etc/sudoers.d}"
SUDOERS_DST="$SUDOERS_D/archon-user"
HEALTH_URL=http://127.0.0.1:3090/
# The passwordless-root entrypoints and the snapshot they run (ops/host/archon-ops).
OPS_ROOT="${SANDBOX:+$SANDBOX/archon-ops}"; OPS_ROOT="${OPS_ROOT:-/usr/local/lib/archon-ops}"
SBIN="${SANDBOX:+$SANDBOX/sbin}"; SBIN="${SBIN:-/usr/local/sbin}"
OPS_ENTRY_SRC="$SCRIPT_DIR/../archon-ops/archon-ops"
OPS_ENTRYPOINTS=(archon-user-install archon-host-install archon-ops-promote)
# Top-level entries of $BASE archon may reach; everything else gets u:archon:---.
# .tmp-root: the NVMe dir /tmp is bound from (ops/host/install.sh step 11),
# root:root 1777 like /tmp itself. A deny ACL on it would lock archon out of /tmp.
BASE_ALLOW=(archon archon-home lost+found .tmp-root)
DOCKER_BIN=/usr/bin/docker
APT_DOCKER_ACL=/etc/apt/apt.conf.d/80-archon-user-docker-acl
PLAYWRIGHT_CLI_VERSION=0.1.27

OWNER_HOME=$(getent passwd "$OWNER" | cut -d: -f6); OWNER_HOME=${OWNER_HOME:-/home/$OWNER}
OWNER_UID=$(id -u "$OWNER" 2>/dev/null || echo 1000)
FLAG_FILE="$OWNER_HOME/.config/archon-cron/run-as"
LINK="$OWNER_HOME/.bun/bin/archon"
LINK_PREV="$OWNER_HOME/.config/archon-cron/archon-link.prev"
SHIM="$LIVE_CHECKOUT/ops/cron/lib/archon-shim/archon"
PROJECTS_SRC="$REPO_DIR/ops/cron/archon-projects.txt"

MODE=prepare DRY=0 FORCE=0 ACCOUNT=factory
want_account=0
for a in "$@"; do
    if [ "$want_account" -eq 1 ]; then
        case "$a" in factory|main) ACCOUNT="$a" ;; *) echo "--account: factory or main, not '$a'" >&2; exit 2 ;; esac
        want_account=0; continue
    fi
    case "$a" in
        --account) want_account=1 ;;
        --account=*) ACCOUNT="${a#--account=}"
                     case "$ACCOUNT" in factory|main) ;; *) echo "--account: factory or main, not '$ACCOUNT'" >&2; exit 2 ;; esac ;;
        --dry-run|-n) DRY=1 ;;
        --force) FORCE=1 ;;
        --set-gh-token) MODE=gh-token ;;
        --set-claude-token) MODE=claude-token ;;
        --allow-all-repos-token) MODE=allow-all-repos ;;
        --no-allow-all-repos-token) MODE=no-allow-all-repos ;;
        --drain) MODE=drain ;;
        --cutover) MODE=cutover ;;
        --rollback) MODE=rollback ;;
        --status) MODE=status ;;
        --install-sudo-ops) MODE=sudo-ops ;;
        -h|--help) sed -n '2,68p' "$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"; exit 0 ;;
        *) echo "unknown argument: $a (see --help)" >&2; exit 2 ;;
    esac
done
[ "$want_account" -eq 0 ] || { echo "--account needs a value: factory or main" >&2; exit 2; }
[ "$ACCOUNT" = factory ] || [ "$MODE" = claude-token ] || { echo "--account main goes with --set-claude-token only" >&2; exit 2; }

if [ "$DRY" -eq 0 ] && [ "$MODE" != status ] && [ -z "$SANDBOX" ] && [ "$(id -u)" -ne 0 ]; then
    echo "run as root: sudo $0 $*   (or $0 --dry-run to preview)" >&2
    exit 1
fi

# Disk: useradd, fstab, sudoers and the crontab spool all live on /, and a
# write that hits ENOSPC half-way leaves a broken system file behind. The
# toolchain copy needs ~12 GB on the factory disk. (/ had 121 MB free on
# 2026-09-26.)
MIN_ROOT_MB="${ARCHON_USER_MIN_ROOT_MB:-500}"
MIN_BASE_MB="${ARCHON_USER_MIN_BASE_MB:-20000}"
free_mb() { df -Pm "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
# (The opt-in modes write one small file with mktemp + mv: nothing to gate.)
if [ "$DRY" -eq 0 ] && [ "$MODE" != status ] && [ "$MODE" != allow-all-repos ] && [ "$MODE" != no-allow-all-repos ] \
        && [ -z "$SANDBOX" ]; then
    r=$(free_mb /); r=${r:-0}
    if [ "$r" -lt "$MIN_ROOT_MB" ]; then
        echo "refusing: only ${r} MB free on / (need ${MIN_ROOT_MB}) — this writes /etc/passwd, /etc/fstab, sudoers and the crontab there. Free space first (ops/cron/pipeline-health-cron.sh --trim, old dirs in /tmp)." >&2
        exit 1
    fi
    if [ "$MODE" = prepare ]; then
        b=$(free_mb "$BASE"); b=${b:-0}
        if [ "$b" -lt "$MIN_BASE_MB" ]; then
            echo "refusing: only ${b} MB free on $BASE (need ${MIN_BASE_MB} for archon's toolchains)" >&2
            exit 1
        fi
    fi
fi

# ---------------------------------------------------------------- helpers ---
say()   { printf '==> %s\n' "$*"; }
done_() { printf '    %s\n' "$*"; }
FAILED=()
fail()  { printf '    ERROR: %s\n' "$2" >&2; FAILED+=("$1"); }
run() {
    if [ "$DRY" -eq 1 ]; then printf '    DRY-RUN:'; printf ' %q' "$@"; printf '\n'; return 0; fi
    "$@"
}
as_archon() { run runuser -u "$ARCHON_USER" -- "$@"; }
# as_owner <cmd...> — run it as $OWNER, for anything root would otherwise read or
# chmod in $OWNER's home: a symlink there then only leads where $OWNER could go
# anyway, not wherever root can (#491). Not wrapped in run: callers that change
# something put run in front.
as_owner() { if [ "$(id -u)" = "$OWNER_UID" ]; then "$@"; else runuser -u "$OWNER" -- "$@"; fi; }
# write_file <path> <mode> <owner:group> <content> — atomic; no-op when identical.
write_file() {
    local path="$1" mode="$2" own="$3" content="$4"
    if [ -r "$path" ] && cmp -s "$path" <(printf '%s' "$content"); then
        run chmod "$mode" "$path"; run chown "$own" "$path"; done_ "$path already done"; return 0
    fi
    if [ "$DRY" -eq 1 ]; then
        printf '    DRY-RUN: would write %s (%s %s):\n' "$path" "$mode" "$own"
        printf '%s' "$content" | sed 's/^/        | /'; return 0
    fi
    local tmp; tmp=$(mktemp "${path}.XXXXXX") || return 1
    if ! { printf '%s' "$content" > "$tmp" && chmod "$mode" "$tmp" && chown "$own" "$tmp" && mv -f "$tmp" "$path"; }; then
        rm -f "$tmp"; return 1
    fi
    done_ "wrote $path"
}
# write_ah_file <path> <mode> <content> — like write_file, for a file inside
# archon's home: archon itself writes it (mktemp + mv in its own directory), so
# a symlink archon planted on the way can only lead where archon could write
# anyway. Root never opens, chmods or chowns a path there. Content goes over
# stdin, never argv.
write_ah_file() {
    local path="$1" mode="$2" content="$3" rc
    if [ "$DRY" -eq 1 ]; then
        printf '    DRY-RUN: would write %s (%s, as %s):\n' "$path" "$mode" "$ARCHON_USER"
        printf '%s' "$content" | sed 's/^/        | /'; return 0
    fi
    # shellcheck disable=SC2016  # expanded by the inner sh, as archon
    printf '%s' "$content" | runuser -u "$ARCHON_USER" -- sh -c '
        t=$(mktemp "$1.XXXXXX") || exit 1
        if ! { cat > "$t" && chmod "$2" "$t"; }; then rm -f "$t"; exit 1; fi
        if [ ! -L "$1" ] && cmp -s "$t" "$1"; then rm -f "$t"; chmod "$2" "$1"; exit 3; fi
        mv -f "$t" "$1"' sh "$path" "$mode"
    rc=$?
    case "$rc" in
        0) done_ "wrote $path" ;;
        3) done_ "$path already done" ;;
        *) return 1 ;;
    esac
}
finish() {
    echo
    if [ "${#FAILED[@]}" -gt 0 ]; then echo "FAILED steps: ${FAILED[*]} — fix and re-run (safe to repeat)." >&2; exit 1; fi
    [ "$DRY" -eq 1 ] && echo "dry-run complete — nothing was changed."
    exit 0
}
user_exists() { getent passwd "$ARCHON_USER" >/dev/null; }
flag_now() { sed -nE 's/^ARCHON_RUN_AS=([a-z]+).*/\1/p' "$FLAG_FILE" 2>/dev/null | tail -n 1; }
set_flag() {  # set_flag asiri|drain|archon
    run mkdir -p "$(dirname "$FLAG_FILE")"
    write_file "$FLAG_FILE" 0600 "$OWNER:$OWNER" "# Written by ops/host/archon-user/install.sh — read by ops/cron/lib/run-as.sh
ARCHON_RUN_AS=$1
" && done_ "flag: ARCHON_RUN_AS=$1 ($FLAG_FILE)"
}
serve_healthy() {  # serve_healthy <tries>
    local i
    for ((i = 1; i <= $1; i++)); do
        [ "$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$HEALTH_URL" 2>/dev/null)" = 200 ] && return 0
        sleep 2
    done
    return 1
}
owner_systemctl() { run systemctl --user -M "$OWNER@" "$@"; }
# restore_link: point $LINK back where cutover found it, as recorded in
# $LINK_PREV (the engine's cli.ts when nothing was). Both live in $OWNER's
# home: root opens $LINK_PREV with O_NOFOLLOW (an [ -L ] check before reading
# could be raced), and its content is a link target, never an option to ln.
restore_link() {
    local prev
    if ! prev=$(dd if="$LINK_PREV" iflag=nofollow status=none 2>/dev/null) && [ -L "$LINK_PREV" ]; then
        done_ "$LINK_PREV is a symlink — ignored"; prev=""
    fi
    prev=${prev:-$ENGINE/packages/cli/src/cli.ts}
    if [ "$(readlink "$LINK" 2>/dev/null)" = "$SHIM" ]; then
        run ln -sfn -- "$prev" "$LINK" && run chown -h "$OWNER:$OWNER" "$LINK" && done_ "$LINK -> $prev"
    else
        done_ "$LINK -> $(readlink "$LINK" 2>/dev/null || echo '?') (left alone)"
    fi
}
# read_secret <prompt> — one line from stdin, not echoed on a terminal.
read_secret() {
    local v
    if [ -t 0 ]; then read -r -s -p "$1: " v; echo >&2; else read -r v; fi
    printf '%s' "$v"
}

# ---------------------------------------------------------------- sudoers ---
install_sudoers() {
    local src="$SCRIPT_DIR/sudoers-archon-user"
    if ! visudo -c -q -f "$src"; then fail sudoers "$src does not parse (visudo -c) — not installed"; return; fi
    if [ -r "$SUDOERS_DST" ] && cmp -s "$src" "$SUDOERS_DST"; then done_ "$SUDOERS_DST already done"; return; fi
    if [ "$DRY" -eq 0 ] && [ -z "$SANDBOX" ] && ! out=$(visudo -c 2>&1); then
        printf '%s\n' "$out" | sed 's/^/        | /'
        fail sudoers "pre-existing sudoers problem (visudo -c fails before $SUDOERS_DST is installed) — not installed; see ops/host/README.md Troubleshooting"
        return
    fi
    local own=root grp=root
    [ -n "$SANDBOX" ] && { own=$(id -un); grp=$(id -gn); }
    run install -m 0440 -o "$own" -g "$grp" "$src" "$SUDOERS_DST" && done_ "installed $SUDOERS_DST (0440)"
    if [ "$DRY" -eq 0 ] && ! out=$(visudo -c 2>&1); then
        rm -f "$SUDOERS_DST"
        printf '%s\n' "$out" | sed 's/^/        | /'
        fail sudoers "combined sudoers failed visudo -c after install — $SUDOERS_DST removed"
    fi
}

# ---------------------------------------------------------------- ops sudo --
# The root-owned entrypoints the sudoers drop-in names (ops/host/archon-ops), and
# the snapshot they run. The snapshot is bootstrapped here only when there is
# none; afterwards it moves only by archon-ops-promote, which checks that the
# live checkout is clean under ops/ and on origin/main.
install_ops_entrypoints() {
    local own=root grp=root n out rc
    [ -n "$SANDBOX" ] && { own=$(id -un); grp=$(id -gn); }
    [ -r "$OPS_ENTRY_SRC" ] || { fail ops-sudo "$OPS_ENTRY_SRC missing"; return; }
    run install -d -m 0755 -o "$own" -g "$grp" "$SBIN" "$OPS_ROOT" "$OPS_ROOT/releases"
    for n in "${OPS_ENTRYPOINTS[@]}"; do
        if [ -r "$SBIN/$n" ] && cmp -s "$OPS_ENTRY_SRC" "$SBIN/$n"; then done_ "$SBIN/$n already done"
        else run install -m 0755 -o "$own" -g "$grp" "$OPS_ENTRY_SRC" "$SBIN/$n" && done_ "installed $SBIN/$n"; fi
    done
    if [ -L "$OPS_ROOT/current" ]; then
        done_ "snapshot: $OPS_ROOT/current -> $(readlink "$OPS_ROOT/current") (refresh after an approved ops/ update: sudo -n $SBIN/archon-ops-promote)"
    elif [ "$DRY" -eq 1 ]; then
        done_ "DRY-RUN: would bootstrap the snapshot from $LIVE_CHECKOUT: $SBIN/archon-ops-promote"
    else
        local envs=()
        [ -n "$SANDBOX" ] && envs=(ARCHON_OPS_TEST=1 "ARCHON_OPS_ROOT=$OPS_ROOT")
        out=$(env "${envs[@]}" "$SBIN/archon-ops-promote" 2>&1); rc=$?
        printf '%s\n' "$out" | sed 's/^/    /'
        [ "$rc" -eq 0 ] || fail ops-sudo "could not bootstrap the snapshot in $OPS_ROOT (above); the entrypoints refuse until: sudo $SBIN/archon-ops-promote"
    fi
}

# ---------------------------------------------------------------- config ----
# set_config <KEY> <VALUE|""> — set (or with "" remove) one KEY=VALUE line in
# $CONFIG, keeping every other line. root:root 0644: the wrapper reads it as archon.
set_config() {
    local key="$1" val="$2" cur="" new own=root:root
    [ -n "$SANDBOX" ] && own="$(id -un):$(id -gn)"
    [ -r "$CONFIG" ] && cur=$(grep -vE "^[[:space:]]*$key=" "$CONFIG")
    [ -n "$cur" ] || cur="# Owner opt-ins for the archon user — written by ops/host/archon-user/install.sh, read as data (never sourced).
# See ops/host/archon-user/README.md."
    new="$cur"$'\n'
    [ -n "$val" ] && new="$new$key=$val"$'\n'
    run install -d -m 0755 -o "${own%%:*}" -g "${own##*:}" "$ETC"
    write_file "$CONFIG" 0644 "$own" "$new"
}
config_get() { sed -nE "s/^[[:space:]]*$1=([^[:space:]#]*).*/\1/p" "$CONFIG" 2>/dev/null | tail -n 1; }

if [ "$MODE" = allow-all-repos ] || [ "$MODE" = no-allow-all-repos ]; then
    if [ "$MODE" = allow-all-repos ]; then
        say "owner opt-in: archon's GitHub token may have access to all repositories"
        set_config ALLOW_ALL_REPOS_TOKEN 1 || { fail config "could not write $CONFIG"; finish; }
        done_ "ALLOW_ALL_REPOS_TOKEN=1 in $CONFIG: write access to alexsiri7/Archon is now a WARN in verify.sh, --set-gh-token and --cutover"
        done_ "risk accepted: a hijacked agent could push to the Archon fork (archon-update builds from upstream release tags, not the fork's branches)"
    else
        say "owner opt-out: archon's GitHub token must not reach the Archon fork"
        set_config ALLOW_ALL_REPOS_TOKEN "" || { fail config "could not write $CONFIG"; finish; }
        done_ "ALLOW_ALL_REPOS_TOKEN removed from $CONFIG: write access to the Archon fork FAILs again"
    fi
    finish
fi

if [ -n "$SANDBOX" ] && [ "$MODE" != gh-token ]; then   # test hook: the sudoers step only (+ entrypoints with --install-sudo-ops); gh-token falls through to its own block below, stubbed
    [ "$MODE" = sudo-ops ] && install_ops_entrypoints
    install_sudoers; finish
fi

# ================================================================ sudo-ops ==
if [ "$MODE" = sudo-ops ]; then
    say "passwordless sudo: asiri -> archon (anything), asiri -> root (the snapshot's installers only)"
    install_ops_entrypoints
    install_sudoers
    finish
fi

# ================================================================ status ====
if [ "$MODE" = status ]; then
    echo "flag:          ARCHON_RUN_AS=$(flag_now 2>/dev/null || true) ($FLAG_FILE)"
    echo "user:          $(getent passwd "$ARCHON_USER" || echo 'not created')"
    echo "wrapper:       $(ls -l "$WRAPPER_DST" 2>/dev/null || echo missing)"
    echo "sudoers:       $(ls -l "$SUDOERS_DST" 2>/dev/null || echo 'missing (or unreadable without root)')"
    echo "system unit:   $(systemctl is-enabled "$UNIT" 2>/dev/null || true) / $(systemctl is-active "$UNIT" 2>/dev/null || true)"
    echo "owner unit:    $(systemctl --user -M "$OWNER@" is-enabled "$UNIT" 2>/dev/null || true) / $(systemctl --user -M "$OWNER@" is-active "$UNIT" 2>/dev/null || true)"
    echo "server:        $(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$HEALTH_URL" 2>/dev/null || echo down) on $HEALTH_URL"
    echo "archon link:   $LINK -> $(readlink "$LINK" 2>/dev/null || echo '?')"
    echo "ops snapshot:  $OPS_ROOT/current -> $(readlink "$OPS_ROOT/current" 2>/dev/null || echo 'none (sudo ops/host/archon-user/install.sh --install-sudo-ops)')"
    echo "opt-ins:       ALLOW_ALL_REPOS_TOKEN=$(config_get ALLOW_ALL_REPOS_TOKEN || true) ($CONFIG; empty = not opted in)"
    exit 0
fi

# ================================================================ tokens ====
if [ "$MODE" = gh-token ]; then
    [ -n "$SANDBOX" ] || user_exists || { echo "user $ARCHON_USER missing — run: sudo $0" >&2; exit 1; }
    say "GitHub PAT for $ARCHON_USER"
    [ -t 0 ] && echo "    Paste the token (github_pat_... or ghp_...), then Enter. It is not echoed." >&2
    tok=$(read_secret "token")
    # github_pat_: a fine-grained PAT. ghp_: a classic PAT of the factory's own
    # machine user (alexsiri7-factory), which fine-grained tokens cannot serve:
    # they reach only repos the token's own account owns.
    [[ "$tok" =~ ^(github_pat_|ghp_)[A-Za-z0-9_]{20,}$ ]] || { echo "    not a GitHub PAT (want github_pat_... or ghp_...); refusing — see README step (a)" >&2; exit 1; }
    ghbin="$AH/.local/bin/gh"
    [ -x "$ghbin" ] || { echo "    $ghbin missing — run: sudo $0" >&2; exit 1; }
    as_archon_gh() { runuser -u "$ARCHON_USER" -- env -i HOME="$AH" PATH="$AH/.local/bin:/usr/bin:/bin" "$ghbin" "$@"; }
    # gh auth login also makes the new account active, which would otherwise
    # silently undo whatever account the automated owner-account switch
    # (#272, ops/cron/lib/gh-factory.sh) last put in place. Take the same
    # lock that switch uses, restore the prior active account afterward.
    gh_token_lock="${GH_FACTORY_SWITCH_LOCK:-$OWNER_HOME/.archon/state/gh-factory-switch.lock}"
    # Root never opens this path: it is in $OWNER's home, where a symlink would
    # send root's open or chown anywhere (#490). $OWNER's own process takes the
    # lock instead, so the file is theirs, as gh_factory_try_switch (which opens
    # it unprivileged) needs, and holds it until this script exits and closes
    # its pipe.
    # shellcheck disable=SC2016  # expanded by the inner sh, as $OWNER
    coproc gh_token_holder { runuser -u "$OWNER" -- sh -c 'mkdir -p "$(dirname "$1")" && exec 9>>"$1" && flock -w 60 9 && echo locked && read -r _' sh "$gh_token_lock"; }
    read -r gh_token_locked <&"${gh_token_holder[0]}" || gh_token_locked=""
    if [ "$gh_token_locked" != locked ]; then
        echo "    could not take $gh_token_lock (another gh-factory account switch holds it, or $OWNER cannot open it) — try again shortly" >&2
        exit 1
    fi
    prev_login=$(as_archon_gh api user --jq .login 2>/dev/null) || prev_login=""
    [[ "$prev_login" =~ ^[A-Za-z0-9-]+$ ]] || prev_login=""
    if printf '%s\n' "$tok" | as_archon_gh auth login --hostname github.com --git-protocol https --with-token; then
        done_ "gh auth login done for $ARCHON_USER"
    else
        echo "    gh auth login failed" >&2; exit 1
    fi
    unset tok
    runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" gh-probe; probe_rc=$?
    new_login=$(as_archon_gh api user --jq .login 2>/dev/null) || new_login=""
    if [ -n "$prev_login" ] && [ "$prev_login" != "$new_login" ]; then
        if as_archon_gh auth switch -u "$prev_login" >/dev/null 2>&1; then
            done_ "restored the active account to $prev_login (gh auth login had switched it to ${new_login:-?})"
        else
            echo "    could not restore the active account to $prev_login after gh auth login switched it to ${new_login:-?} — run: runuser -u $ARCHON_USER -- env HOME=$AH PATH=$AH/.local/bin:/usr/bin:/bin $ghbin auth switch -u $prev_login" >&2
            exit 1
        fi
    fi
    exit "$probe_rc"
fi

if [ "$MODE" = claude-token ]; then
    user_exists || { echo "user $ARCHON_USER missing — run: sudo $0" >&2; exit 1; }
    if [ "$ACCOUNT" = main ]; then
        say "Claude credential of the owner's MAIN account for $ARCHON_USER (output of \`claude setup-token\`, signed in as main)"
        envfile=claude-main.env
    else
        say "Claude credential for $ARCHON_USER (output of \`claude setup-token\`)"
        envfile=claude.env
    fi
    [ -t 0 ] && echo "    Paste the token printed by 'claude setup-token' (sk-ant-oat...), then Enter. It is not echoed." >&2
    tok=$(read_secret "token")
    [[ "$tok" =~ ^sk-ant-[A-Za-z0-9._~+/=-]{20,}$ ]] || { echo "    does not look like a Claude OAuth token (sk-ant-...); refusing" >&2; exit 1; }
    dir="$AH/.config/archon-user"
    runuser -u "$ARCHON_USER" -- install -d -m 0700 "$AH/.config" "$dir"
    write_ah_file "$dir/$envfile" 0600 "CLAUDE_CODE_OAUTH_TOKEN=$tok
" || { echo "    could not write $dir/$envfile" >&2; exit 1; }
    unset tok
    if [ "$ACCOUNT" = main ]; then
        # Main's own config dir: no connectors, the plan-usage plugin, and its
        # paced budget guard (65% of the week, paced; 5-hour 60%), which both
        # the sessions and the cron's launch gate read. Kept when present, so
        # the owner's edits to the caps survive a token renewal.
        cm="$AH/.claude-main"
        runuser -u "$ARCHON_USER" -- install -d -m 0750 "$cm"
        if [ -f "$cm/settings.json" ]; then done_ "$cm/settings.json exists — kept"
        else write_ah_file "$cm/settings.json" 0640 '{
  "disableClaudeAiConnectors": true,
  "env": { "ENABLE_CLAUDEAI_MCP_SERVERS": "false" },
  "extraKnownMarketplaces": {
    "lachesis": { "source": { "source": "github", "repo": "alexsiri7/lachesis" }, "autoUpdate": true }
  },
  "enabledPlugins": { "plan-usage@lachesis": true }
}
'; fi
        if [ -f "$cm/budget-guard.json" ]; then done_ "$cm/budget-guard.json exists — kept"
        else write_ah_file "$cm/budget-guard.json" 0640 '{ "enabled": true, "weeklyCapPercent": 65, "fiveHourCapPercent": 60, "pace": true }
'; fi
        cpath="$AH/.local/bin:/usr/local/bin:/usr/bin:/bin"
        # shellcheck disable=SC2016  # $HOME must expand in the inner sh (env -i HOME=...), not here
        if runuser -u "$ARCHON_USER" -- env -i HOME="$AH" PATH="$cpath" CLAUDE_CONFIG_DIR="$cm" \
                sh -c 'cd "$HOME" && { claude plugin marketplace add alexsiri7/lachesis || claude plugin marketplace update lachesis; } >/dev/null 2>&1 && claude plugin install plan-usage@lachesis >/dev/null 2>&1'; then
            done_ "plan-usage plugin installed in $cm"
        else
            echo "    could not install the plan-usage plugin in $cm: no plan-usage.json, so the launch gate holds every main launch" >&2
        fi
        if out=$(runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" --account main claude-probe 90 2>&1); then
            done_ "probe OK on main: $(tail -n 1 <<<"$out")"
        else
            echo "    probe FAILED on main: $(tail -n 1 <<<"$out")" >&2; exit 1
        fi
        done_ "main is still off: as $OWNER, put ARCHON_MAIN_ACCOUNT=on in $OWNER_HOME/.config/archon-cron/main-account to turn it on"
        exit 0
    fi
    if out=$(runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" claude-probe 90 2>&1); then
        done_ "probe OK: $(tail -n 1 <<<"$out")"
    else
        echo "    probe FAILED: $(tail -n 1 <<<"$out")" >&2; exit 1
    fi
    systemctl is-active -q "$UNIT" 2>/dev/null && run systemctl restart "$UNIT" && done_ "restarted $UNIT (new credential)"
    exit 0
fi

# ================================================================ drain =====
if [ "$MODE" = drain ]; then
    say "drain: no new archon launches; running and paused runs finish as $OWNER"
    set_flag drain
    done_ "watch: ARCHON_RUN_AS=asiri archon workflow runs --all --status running  (and --status paused)"
    done_ "then:  sudo $0 --cutover"
    finish
fi

# ================================================================ rollback ==
if [ "$MODE" = rollback ]; then
    say "rollback: agent sessions run as $OWNER again"
    set_flag asiri
    restore_link
    if systemctl is-active -q "$UNIT" 2>/dev/null || systemctl is-enabled -q "$UNIT" 2>/dev/null; then
        run systemctl disable --now "$UNIT" && done_ "stopped and disabled system $UNIT"
    fi
    owner_systemctl enable --now "$UNIT" && done_ "enabled and started $OWNER's user $UNIT"
    if [ "$DRY" -eq 0 ]; then
        if serve_healthy 30; then done_ "server healthy on $HEALTH_URL (as $OWNER)"
        else fail serve "$HEALTH_URL does not answer 200 — check: systemctl --user status $UNIT (as $OWNER)"; fi
        if user_exists && [ -x "$WRAPPER_DST" ]; then
            live=$(runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" workflow runs --all --status running --json 2>/dev/null \
                   | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("runs",[])))' 2>/dev/null || echo '?')
            done_ "runs still running as $ARCHON_USER: $live (they finish there; their records stay in $AH/.archon)"
        fi
    fi
    done_ "left in place (harmless for asiri mode): user $ARCHON_USER, its home, sudoers, ACLs, file modes, fstab"
    finish
fi

# ================================================================ cutover ===
if [ "$MODE" = cutover ]; then
    say "cutover preflight"
    ok=1
    user_exists || { fail preflight "user $ARCHON_USER missing — run: sudo $0"; ok=0; }
    [ -x "$WRAPPER_DST" ] || { fail preflight "$WRAPPER_DST missing — run: sudo $0"; ok=0; }
    [ -r "$SUDOERS_DST" ] || { fail preflight "$SUDOERS_DST missing — run: sudo $0"; ok=0; }
    [ -r "$UNIT_DST" ] || { fail preflight "$UNIT_DST missing — run: sudo $0"; ok=0; }
    if [ -s "$AH/.config/archon-user/claude.env" ] || [ -s "$AH/.claude/.credentials.json" ]; then done_ "Claude credential present"
    else fail preflight "no Claude credential for $ARCHON_USER — README step (c)"; ok=0; fi
    for m in /mnt/steam-slow /mnt/steam-fast; do
        mountpoint -q "$m" || continue
        if [ $(( 8#$(stat -c %a "$m") & 8#007 )) -ne 0 ]; then
            fail preflight "$m is still world-accessible (mode $(stat -c %a "$m")) — unmount/mount it (fstab now has umask=077) or reboot; it holds the DB backups"; ok=0
        fi
    done
    [ "$ok" -eq 1 ] || finish
    if [ "$DRY" -eq 0 ]; then
        if out=$(runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" gh-probe 2>&1); then
            done_ "gh: $(grep -c '^PASS' <<<"$out") checks pass"
            grep '^WARN' <<<"$out" | sed 's/^/    /' || true
        else printf '%s\n' "$out" | sed 's/^/        | /'; fail preflight "archon's GitHub token is not right — README steps (a) and (c)"; finish; fi
    fi

    say "drain check (runs as $OWNER must be finished: their records stay in $OWNER_HOME/.archon)"
    if [ "$(flag_now)" != drain ] && [ "$FORCE" -eq 0 ]; then
        fail drain "flag is '$(flag_now)', not drain — run: sudo $0 --drain, wait for the runs to finish, then --cutover"; finish
    fi
    busy=""
    if [ "$DRY" -eq 0 ]; then
        for st in running paused; do
            n=$(runuser -u "$OWNER" -- env -i HOME="$OWNER_HOME" PATH="$OWNER_HOME/.bun/bin:/usr/bin:/bin" CLAUDECODE=0 \
                ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1 "$OWNER_HOME/.bun/bin/bun" "$ENGINE/packages/cli/src/cli.ts" \
                workflow runs --all --status "$st" --limit 100 --json --cwd "$LIVE_CHECKOUT" 2>/dev/null \
                | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("runs",[])))' 2>/dev/null || echo unknown)
            done_ "$OWNER's DB: $st runs: $n"
            [ "$n" = 0 ] || busy="$busy $st=$n"
        done
        p=$(pgrep -u "$OWNER" -fc 'archon workflow run|cli\.ts workflow run' || true)
        done_ "'archon workflow run' processes as $OWNER: ${p:-0}"
        [ "${p:-0}" = 0 ] || busy="$busy processes=$p"
    fi
    if [ -n "$busy" ] && [ "$FORCE" -eq 0 ]; then
        fail drain "not drained:$busy — wait (paused runs are CI waits the server resumes), or --force to leave them behind"; finish
    fi
    [ -n "$busy" ] && done_ "--force: leaving$busy behind (paused runs will not resume; their issues are re-queued by issue-pickup's stuck check)"

    say "factory clones"
    as_archon "$WRAPPER_DST" ensure-clones || { fail clones "ensure-clones failed (see above)"; finish; }

    # The one check that exercises the real agent path (Agent SDK,
    # bypassPermissions, archon's first-run Claude state): a dry run and a bare
    # `claude -p` do not. Done before anything is switched.
    say "live factory smoke (one real run as $ARCHON_USER, before switching anything)"
    first=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$ETC/projects" 2>/dev/null | head -n 1)
    if [ "$DRY" -eq 1 ]; then
        done_ "DRY-RUN: would run archon-assist --no-worktree in $BASE/$first as $ARCHON_USER and expect FACTORY-OK"
    elif out=$(cd / && timeout 600 runuser -u "$ARCHON_USER" -- "$WRAPPER_DST" workflow run archon-assist --no-worktree \
            --cwd "$BASE/$first" "install.sh cutover smoke: reply with exactly the word FACTORY-OK and do nothing else. Do not use any tools." 2>&1) \
            && grep -q FACTORY-OK <<<"$out"; then
        done_ "archon-assist as $ARCHON_USER in $first: FACTORY-OK"
    else
        printf '%s\n' "$out" | tail -n 15 | sed 's/^/        | /'
        fail smoke "a real factory run as $ARCHON_USER did not complete — nothing was switched"
        finish
    fi

    say "switch the server to $ARCHON_USER"
    owner_systemctl disable --now "$UNIT" && done_ "stopped and disabled $OWNER's user $UNIT"
    run systemctl enable --now "$UNIT" && done_ "enabled and started system $UNIT (User=$ARCHON_USER)"
    if [ "$DRY" -eq 0 ] && ! serve_healthy 30; then
        fail serve "system $UNIT not healthy on $HEALTH_URL — rolling the server back (journalctl -u $UNIT)"
        systemctl disable --now "$UNIT"; owner_systemctl enable --now "$UNIT"
        finish
    fi

    say "switch the cron jobs"
    cur=$(readlink "$LINK" 2>/dev/null || true)
    if [ "$cur" != "$SHIM" ]; then
        [ -n "$cur" ] && write_file "$LINK_PREV" 0600 "$OWNER:$OWNER" "$cur"
        run ln -sfn "$SHIM" "$LINK" && run chown -h "$OWNER:$OWNER" "$LINK" && done_ "$LINK -> $SHIM (was ${cur:-none})"
    else
        done_ "$LINK already -> $SHIM"
    fi
    if crontab -u "$OWNER" -l 2>/dev/null | grep -q "git -C $LIVE_CHECKOUT pull --ff-only -q origin main"; then
        if [ "$DRY" -eq 1 ]; then done_ "DRY-RUN: would point the crontab's self-update line at ops/cron/ops-self-update.sh"
        else
            crontab -u "$OWNER" -l | sed "s#git -C $LIVE_CHECKOUT pull --ff-only -q origin main#$LIVE_CHECKOUT/ops/cron/ops-self-update.sh#" \
                | crontab -u "$OWNER" - && done_ "crontab: self-update now runs ops/cron/ops-self-update.sh (holds ops/** changes for --approve)"
        fi
    else
        done_ "crontab self-update line already switched (or absent)"
    fi
    set_flag archon

    say "verify"
    if [ "$DRY" -eq 0 ]; then
        runuser -u "$OWNER" -- "$SCRIPT_DIR/verify.sh" || fail verify "verify.sh reported failures (above) — fix, or roll back: sudo $0 --rollback"
    fi
    finish
fi

# ================================================================ prepare ===
[ "$DRY" -eq 1 ] && [ "$(id -u)" -ne 0 ] && echo "(dry-run as $(id -un): checks that need root are skipped)"

# ------------------------------------------------------------ 1. user -------
say "1. user $ARCHON_USER"
if user_exists; then
    done_ "user $ARCHON_USER already exists ($(getent passwd "$ARCHON_USER" | cut -d: -f6))"
else
    getent group "$ARCHON_USER" >/dev/null || run groupadd --system "$ARCHON_USER"
    run useradd --system --gid "$ARCHON_USER" --home-dir "$AH" --create-home --shell /usr/sbin/nologin \
        --comment "Archon factory agent sessions" "$ARCHON_USER" && done_ "created user $ARCHON_USER"
fi
run chown "$ARCHON_USER:$ARCHON_USER" "$AH"; run chmod 0750 "$AH"
if id -nG "$OWNER" 2>/dev/null | tr ' ' '\n' | grep -qx "$ARCHON_USER"; then done_ "$OWNER already in group $ARCHON_USER"
else run usermod -aG "$ARCHON_USER" "$OWNER" && done_ "$OWNER added to group $ARCHON_USER (read the factory's logs/artifacts)"; fi
if user_exists; then
    extra=$(id -nG "$ARCHON_USER" | tr ' ' '\n' | grep -vx "$ARCHON_USER" | tr '\n' ' ')
    [ -z "$extra" ] || fail user "$ARCHON_USER is in extra groups: $extra — remove them (gpasswd -d $ARCHON_USER <group>)"
fi

# ------------------------------------------------------------ 2. owner perms -
say "2. owner secrets: home 0750, secret dirs 0700, secret files 0600"
run as_owner chmod 0750 "$OWNER_HOME"
for d in .config .config/archon-cron .config/archon-cron/state .config/personal-ops .config/gh .config/opencode \
         .config/rclone .config/gcloud .config/.wrangler .wrangler .railway .ssh .gnupg .aws .docker .kube \
         .claude .claude-secondary .archon backups .local/share/keyrings .sdkman/tmp; do
    [ -d "$OWNER_HOME/$d" ] && [ ! -L "$OWNER_HOME/$d" ] && run as_owner chmod 0700 "$OWNER_HOME/$d"
done
for f in .railway/config.json .config/.wrangler/config/default.toml .claude.json .claude/settings.json \
         .archon/credential-key .archon/.env .bash_history .pgpass .netrc .git-credentials; do
    [ -f "$OWNER_HOME/$f" ] && [ ! -L "$OWNER_HOME/$f" ] && run as_owner chmod 0600 "$OWNER_HOME/$f"
done
for f in "$OWNER_HOME"/.claude.json.tmp.* "$OWNER_HOME"/.claude.json.backup*; do
    [ -f "$f" ] && [ ! -L "$f" ] && run as_owner chmod 0600 "$f"
done
done_ "done (the whole home is 0750 and group $OWNER has only $OWNER in it; these are belt and braces)"

# ------------------------------------------------------------ 3. ACLs -------
say "3. ACL: $ARCHON_USER denied everything on the mounts except the engine and its home"
if ! command -v setfacl >/dev/null; then
    fail acl "setfacl missing (apt-get install acl)"
elif ! user_exists && [ "$DRY" -eq 0 ]; then
    fail acl "user $ARCHON_USER missing"
else
    deny() { run setfacl -m "u:$ARCHON_USER:---" "$1"; }
    run setfacl -m "u:$ARCHON_USER:--x" "$BASE"      # traverse to its home and the engine, never list
    # Default ACL: a directory created under $BASE later (a new worktree, a
    # scratch clone) inherits the deny itself, so it is covered without a
    # re-run. Named-user ACL entries are not consulted for a file's owner, so
    # this never binds an allowlisted entry archon itself owns (archon-home).
    # An allowlisted entry archon does NOT own (the "archon" engine checkout;
    # lost+found) would inherit a real deny entry, on itself and everything
    # created inside it, if it were ever deleted and recreated — the loop
    # below strips any such stray entry recursively on every run, so a later
    # re-run is a genuine self-heal (.tmp-root is excluded from that loop; it
    # already has its own self-heal in ops/host/install.sh).
    run setfacl -d -m "u:$ARCHON_USER:---" "$BASE" \
        || fail acl "could not set the default ACL on $BASE — new directories will NOT inherit the deny"
    for a in "${BASE_ALLOW[@]}"; do
        # .tmp-root predates $BASE's default ACL and sits under a different
        # root-owned 1777 dir (ops/host/install.sh step 11); its contents never
        # inherit from $BASE, and it has its own non-recursive self-heal there
        # (setfacl -b "$TMP_SRC"). Recursing into it here would walk live,
        # constantly-churning /tmp and can fail spuriously mid-walk.
        [ "$a" = .tmp-root ] && continue
        e="$BASE/$a"
        [ -e "$e" ] || continue
        [ "$(stat -c '%U' "$e" 2>/dev/null)" = "$ARCHON_USER" ] && continue
        run setfacl -R -x "u:$ARCHON_USER,d:u:$ARCHON_USER" "$e" \
            || fail acl "could not strip the stray $ARCHON_USER ACL from $e"
    done
    n=0
    shopt -s dotglob nullglob
    for e in "$BASE"/*; do
        name=$(basename "$e")
        skip=0; for a in "${BASE_ALLOW[@]}"; do [ "$name" = "$a" ] && skip=1; done
        [ "$skip" -eq 1 ] && continue
        [ -L "$e" ] && continue               # a symlink's target is covered as its own entry
        deny "$e" && n=$((n + 1))
    done
    for e in /home/*; do [ "$e" = "$AH" ] || deny "$e"; done
    for e in /mnt/*; do
        [ "$e" = "$BASE" ] && continue
        [ -d "$e" ] || continue
        case "$(stat -f -c %T "$e" 2>/dev/null)" in fuseblk|fuse*) continue ;; esac   # NTFS: no ACLs, see step 4
        deny "$e"
    done
    shopt -u dotglob nullglob
    done_ "denied $n entries under $BASE, /home/*, /mnt/* (ext4); a directory created later directly under $BASE inherits the deny from its default ACL (one created elsewhere under /home or /mnt, or moved/renamed into $BASE from elsewhere on the same mount, is NOT covered — re-run this script; verify.sh flags it). If an allowlisted-but-unowned entry (archon, lost+found) is ever deleted and recreated, it inherits the same deny immediately — re-run this script right away, not just whenever it next happens to run, to strip the stray entry before anything tries to use it."
    if [ -e "$DOCKER_BIN" ]; then
        if deny "$DOCKER_BIN"; then
            done_ "$DOCKER_BIN: $ARCHON_USER may not execute it (no Docker access; the engine then skips verification-image cleanup, #367)"
        else
            fail acl "could not deny $ARCHON_USER execute on $DOCKER_BIN"
        fi
    else
        done_ "$DOCKER_BIN absent — nothing to deny"
    fi
    # dpkg replaces the binary on every docker.io upgrade, dropping the ACL.
    # The hook string may hold no '"' (apt.conf quoting) and must never fail apt.
    write_file "$APT_DOCKER_ACL" 0644 root:root "// Managed by interstellarai.net ops/host/archon-user/install.sh (step 3), issue #367.
// A docker.io upgrade replaces $DOCKER_BIN and drops its u:$ARCHON_USER:--- ACL;
// this re-applies it after every dpkg run. It never fails apt.
DPkg::Post-Invoke { \"if [ -e $DOCKER_BIN ] && getent passwd $ARCHON_USER >/dev/null && command -v setfacl >/dev/null; then setfacl -m u:$ARCHON_USER:--- $DOCKER_BIN || true; fi\"; };
" || fail acl "could not write $APT_DOCKER_ACL"
    if [ "$DRY" -eq 0 ] && ! apt-config dump DPkg::Post-Invoke | grep -q "u:$ARCHON_USER:---"; then
        fail acl "apt-config does not list the docker ACL hook after writing $APT_DOCKER_ACL"
    fi
fi

# ------------------------------------------------------------ 4. NTFS -------
say "4. NTFS mounts: umask=000 -> umask=077 (they hold the DB backups)"
if grep -qE '^[^#].*[[:space:]]ntfs(-3g)?[[:space:]].*umask=000' /etc/fstab; then
    run cp -a /etc/fstab "/etc/fstab.bak-archon-user-$(date +%Y%m%d%H%M%S)"
    run sed -i -E '/^[^#].*[[:space:]]ntfs(-3g)?[[:space:]]/ s/umask=000/umask=077/' /etc/fstab && done_ "fstab: umask=077 on the ntfs lines (backup alongside)"
else
    done_ "fstab has no ntfs line with umask=000 — already done"
fi
for m in /mnt/steam-slow /mnt/steam-fast; do
    mountpoint -q "$m" 2>/dev/null || continue
    mode=$(stat -c %a "$m")
    if [ $(( 8#$mode & 8#007 )) -eq 0 ]; then done_ "$m already private (mode $mode)"; continue; fi
    if [ "$DRY" -eq 1 ]; then done_ "DRY-RUN: would umount + mount $m (mode now $mode)"; continue; fi
    if umount "$m" 2>/dev/null && mount "$m"; then done_ "$m remounted (mode now $(stat -c %a "$m"))"
    else done_ "WARNING: $m busy — remount it when idle (sudo umount $m && sudo mount $m) or reboot; --cutover refuses until then"; fi
done

# ------------------------------------------------------------ 5. home -------
say "5. $ARCHON_USER's home: ~/.archon, ~/.gitconfig, ~/.claude, repos, tmp"
for d in .archon .config .config/archon-user .claude .local .local/bin .local/opt .local/share .bun .bun/bin .cache .cargo repos tmp; do
    as_archon install -d -m 0750 "$AH/$d"
done
as_archon chmod 0700 "$AH/.config/archon-user"
# archon_config — the owner's ~/.archon/config.yaml, read as $OWNER, with its
# paths moved to archon's home; a default when $OWNER has none or cannot read it.
archon_config() {
    local cfg=""
    [ -r "$OWNER_HOME/.archon/config.yaml" ] && cfg=$(as_owner sed -e "s#$OWNER_HOME/.local/bin/claude#$AH/.local/bin/claude#g" \
                                                        -e "s#/mnt/ext-fast/.archon/worktrees#$AH/.archon/worktrees#g" \
                                                        -e "s#$OWNER_HOME#$AH#g" "$OWNER_HOME/.archon/config.yaml")
    printf '%s' "${cfg:-"{assistants: {claude: {claudeBinaryPath: $AH/.local/bin/claude}}}"}"
}
write_ah_file "$AH/.archon/config.yaml" 0640 "$(archon_config)"$'\n'
write_ah_file "$AH/.archon/.env" 0600 "CLAUDE_USE_GLOBAL_AUTH=true
DEFAULT_AI_ASSISTANT=claude
CLAUDE_BIN_PATH=$AH/.local/bin/claude
"
# Cargo reads $CARGO_HOME/config.toml for every build, whatever the cwd, so this
# also covers `git worktree add /tmp/x && cargo test`, which the per-worktree
# config (pipeline-health-cron.sh, #131) never reaches: /tmp is on the slow
# root SSD (#133). A worktree's own .cargo/config.toml still wins. Final
# binaries stay in ./target; worktree-trim drops build dirs whose workspace is
# gone, or idle 6 hours.
write_ah_file "$AH/.cargo/config.toml" 0640 "# Managed by ops/host/archon-user/install.sh (step 5), issue #133.
[build]
build-dir = \"$AH/.cache/cargo-build/{workspace-path-hash}\"
"
# A `pgrep -f`/`pidwait -f` wait loop in an agent's Bash call matched its own
# shell and held its run for days (#243, #293). ~/.local/bin comes first on
# every archon PATH, so these shims add --ignore-ancestors to every such call.
for n in pgrep pidwait; do
    write_ah_file "$AH/.local/bin/$n" 0755 "$(cat "$SCRIPT_DIR/no-self-match")
" || fail no-self-match "could not write the $n shim in $AH/.local/bin"
done

# install_shipped_workflows <src dir> <workflows dir> — every <src>/*.yaml kept
# identical in <workflows dir>; a copy that fails is a failed home step.
install_shipped_workflows() {
    local w dst
    for w in "$1"/*.yaml; do
        [ -f "$w" ] || continue
        dst="$2/$(basename "$w")"
        if [ -L "$dst" ]; then fail home "$dst is a symlink — not writing through it as root"
        elif [ -f "$dst" ] && cmp -s "$w" "$dst"; then done_ "$dst already done"
        elif run install -m 0644 -o "$OWNER" -g "$ARCHON_USER" "$w" "$dst"; then done_ "installed workflow $(basename "$w")"
        else fail home "could not install workflow $(basename "$w") to $dst"; fi
    done
}

# copy_owner_workflows <owner's workflows dir> <workflows dir> — each of the
# owner's *.yaml that <workflows dir> does not have yet, read as $OWNER.
copy_owner_workflows() {
    local w dst body
    for w in "$1"/*.yaml; do
        [ -f "$w" ] || continue
        dst="$2/$(basename "$w")"
        if [ -e "$dst" ] || [ -L "$dst" ]; then done_ "$dst exists — kept (edit it there; the owner's copy is no longer read)"
        elif [ "$DRY" -eq 1 ]; then done_ "DRY-RUN: would copy $w (read as $OWNER) to $dst"
        elif ! body=$(as_owner cat "$w" && echo .); then fail home "could not read $w as $OWNER — not copied"
        elif write_file "$dst" 0644 "$OWNER:$ARCHON_USER" "${body%.}"; then done_ "copied workflow $(basename "$w")"
        else fail home "could not copy workflow $(basename "$w") to $dst"; fi
    done
}

# architect_drift_check <live file> <baseline file> <repo dir> — the sweep
# workflow (ops/host/archon-user/workflows/archon-architect-sweep.yaml)
# hand-copies its six non-validate nodes from the engine's live
# archon-architect.yaml override at $AH/.archon/workflows (not the owner's
# home copy, which is only consulted once, before this ever runs — see the
# "Global workflow overrides" block below). CI never has that live file, so
# this is the only place the real comparison against it can run; a mismatch
# is a failed home step, not a skip (#352/R1).
architect_drift_check() {
    local live="$1" baseline="$2" repo="$3" drift
    [ -f "$live" ] || return 0
    if [ ! -f "$baseline" ]; then
        fail home "missing $baseline — cannot check $live for drift from the shipped archon-architect-sweep workflow"
        return 0
    fi
    # shellcheck source=../../cron/lib/archon-architect-nodes.sh
    if ! source "$repo/ops/cron/lib/archon-architect-nodes.sh"; then
        fail home "could not load $repo/ops/cron/lib/archon-architect-nodes.sh — cannot check $live for drift"
        return 0
    fi
    if drift=$(diff <(nodes "$live") <(nodes "$baseline")); then
        done_ "$live's shared nodes match the checked-in $baseline"
    else
        fail home "$live's shared nodes differ from the checked-in $baseline — sync the fixture (and ops/host/archon-user/workflows/archon-architect-sweep.yaml) to the live override before this install can proceed:
$drift"
    fi
}

# Global workflow overrides: owned by the owner (who edits them without sudo),
# readable by archon, not writable by it. (Nominally: archon owns the parent
# ~/.archon, so it can rename the directory away and make its own.) The only
# step that writes into archon's home as root: it creates the directory, keeps
# the workflows this repository ships (ops/host/archon-user/workflows/) in step
# with the checkout on every install, and copies the owner's files only when
# they do not exist yet, never through a symlink it can see. A race with archon
# swapping a component between the check and the write remains; it only
# matters on a first install, a newly added override or a changed shipped one.
wf="$AH/.archon/workflows"
if [ -L "$AH/.archon" ] || [ -L "$wf" ] || { [ -e "$wf" ] && [ ! -d "$wf" ]; }; then
    fail home "$AH/.archon or $wf is a symlink or not a directory — not writing there as root; look at it (archon made it)"
else
    if [ -d "$wf" ]; then done_ "$wf already there"
    else run install -d -m 0755 -o "$OWNER" -g "$ARCHON_USER" "$wf"; fi
    install_shipped_workflows "$SCRIPT_DIR/workflows" "$wf"
    copy_owner_workflows "$OWNER_HOME/.archon/workflows" "$wf"
    architect_drift_check "$wf/archon-architect.yaml" \
        "$REPO_DIR/ops/cron/tests/fixtures/archon-architect.yaml" "$REPO_DIR"
fi
gname=$(as_owner git config --global user.name 2>/dev/null || echo "Archon factory")
gmail=$(as_owner git config --global user.email 2>/dev/null || echo "archon@localhost")
write_ah_file "$AH/.gitconfig" 0640 "[user]
	name = $gname
	email = $gmail
[init]
	defaultBranch = main
[credential \"https://github.com\"]
	helper =
	helper = !$AH/.local/bin/gh auth git-credential
[credential \"https://gist.github.com\"]
	helper =
	helper = !$AH/.local/bin/gh auth git-credential
[safe]
	# the engine checkout is the owner's; archon only reads it
	directory = $ENGINE
"
if [ -f "$AH/.claude/settings.json" ]; then done_ "$AH/.claude/settings.json exists — kept"
else write_ah_file "$AH/.claude/settings.json" 0640 '{
  "disableClaudeAiConnectors": true,
  "env": { "ENABLE_CLAUDEAI_MCP_SERVERS": "false" }
}
'; fi

# ------------------------------------------------------------ 6. toolchains -
say "6. toolchains for $ARCHON_USER (copied from $OWNER's installs; re-run to resync)"
# The owner's copies are read as the owner (copy_bin) or must be the owner's
# (sync_tree): a symlink in $OWNER's home must not make root copy what only root
# can read into archon's home (#491). Archon writes its own (see write_ah_file).
copy_bin() {  # copy_bin <src> <dst>
    local src="$1" dst="$2"
    [ -e "$src" ] || { done_ "skip $(basename "$dst"): $src missing"; return 0; }
    src=$(readlink -f "$src")
    [ -f "$src" ] || { fail toolchain "$1 resolves to $src, not a regular file — not copied"; return 0; }
    # Root compares with $OWNER's rights; a non-root dry run already has only
    # its own, and runuser would refuse it. A failed read is empty, so the sizes
    # must agree first.
    local read_src=(as_owner cat); [ "$(id -u)" -eq 0 ] || read_src=(cat)
    if [ -f "$dst" ] && [ ! -L "$dst" ] && [ "$(stat -c %s "$dst")" = "$(stat -c %s "$src")" ] \
        && cmp -s <("${read_src[@]}" "$src") "$dst"; then done_ "$(basename "$dst") already current"; return 0; fi
    if [ "$DRY" -eq 1 ]; then printf '    DRY-RUN: would copy %s to %s (0755, written as %s)\n' "$src" "$dst" "$ARCHON_USER"; return 0; fi
    # A read that fails as $OWNER still just ends archon's input: the size check
    # keeps a short copy from replacing $dst.
    # shellcheck disable=SC2016  # expanded by the inner sh, as archon
    if as_owner cat "$src" | runuser -u "$ARCHON_USER" -- sh -c 't=$(mktemp "$1.XXXXXX") || exit 1
            if cat > "$t" && [ "$(wc -c < "$t")" -eq "$2" ] && chmod 0755 "$t" && mv -f "$t" "$1"; then exit 0; fi
            rm -f "$t"; exit 1' sh "$dst" "$(stat -c %s "$src")"; then
        done_ "$(basename "$dst") <- $src"
    else
        fail toolchain "could not copy $src to $dst (as $ARCHON_USER)"
    fi
}
sync_tree() {  # sync_tree <src-dir> <dst-dir> [rsync excludes...]
    local src="$1" dst="$2"; shift 2
    [ -d "$src" ] || { done_ "skip $dst: $src missing"; return 0; }
    src=$(readlink -f "$src")
    # rsync's sending side is root: it cannot run as $OWNER while its
    # receiving side runs as archon. A swap after this check remains.
    [ "$(stat -c %U "$src")" = "$OWNER" ] || { fail toolchain "$1 resolves to $src, which $OWNER does not own — not copied"; return 0; }
    as_archon install -d -m 0750 "$(dirname "$dst")"
    # The receiving rsync runs as archon: -e makes it a "remote" one, started
    # by runuser, and the host part `env` is the command runuser execs.
    if run rsync -rlpt --delete "$@" -e "runuser -u $ARCHON_USER --" "$src/" "env:$dst/"; then done_ "$dst <- $src"
    else fail toolchain "rsync $src -> $dst failed"; fi
}
# link_claude <version> — point archon's claude at <version> unless it already
# runs a newer one (`archon-as-archon claude-update` moves it between installs).
link_claude() {
    local link="$AH/.local/bin/claude" want="$AH/.local/share/claude/versions/$1" cur
    cur=$(readlink "$link" 2>/dev/null || true)
    if [ -n "$cur" ] && [ "$cur" != "$want" ] \
        && [ "$(printf '%s\n%s\n' "$1" "$(basename "$cur")" | sort -V | tail -n 1)" != "$1" ]; then
        done_ "claude: keeping archon's newer $(basename "$cur")"
    elif as_archon ln -sfn "$want" "$link"; then done_ "claude: $1"
    else fail toolchain "could not point $link at $want"; fi
}
# install_playwright_cli <version> — install @playwright/cli as $ARCHON_USER
# into $AH/.local/opt/playwright-cli, check that it opens and closes a blank
# page, and expose $AH/.local/bin/playwright-cli only while that check passes.
# Keeps an existing link to the same target so its mtime tracks availability.
install_playwright_cli() {
    local ver="$1" dir="$AH/.local/opt/playwright-cli" link="$AH/.local/bin/playwright-cli"
    local cli_path=/usr/bin:/bin
    if [ "$DRY" -eq 1 ]; then
        printf '    DRY-RUN: would install @playwright/cli@%s into %s and link %s (as %s)\n' "$ver" "$dir" "$link" "$ARCHON_USER"
        return 0
    fi
    [ -n "${SANDBOX:-}" ] && [ "$(command id -u)" -ne 0 ] && cli_path="$PATH"
    # shellcheck disable=SC2016  # expanded by the inner sh, as archon
    if runuser -u "$ARCHON_USER" -- env -i HOME="$AH" TMPDIR="$AH/tmp" PATH="$cli_path" sh -c '
        set -e
        bin="$1/node_modules/.bin/playwright-cli"
        if [ "$("$bin" --version 2>/dev/null)" != "$3" ]; then
            mkdir -p "$1"
            timeout 600 npm install --prefix "$1" --save-exact --ignore-scripts --no-audit --no-fund "@playwright/cli@$3" >&2
        fi
        mkdir -p "$TMPDIR" "$(dirname "$2")"
        cd "$TMPDIR"
        timeout 60 "$bin" -s=install-check open about:blank >/dev/null
        timeout 30 "$bin" -s=install-check close >/dev/null
        [ "$(readlink "$2" 2>/dev/null)" = "$bin" ] || ln -sfn "$bin" "$2"
    ' sh "$dir" "$link" "$ver"; then
        done_ "playwright-cli: $ver"
    else
        as_archon rm -f "$link"
        fail toolchain "playwright-cli $ver install or browser check failed"
    fi
}
copy_bin "$OWNER_HOME/.bun/bin/bun" "$AH/.bun/bin/bun"
as_archon ln -sfn bun "$AH/.bun/bin/bunx"
# archon's own `archon` on its PATH (the one its agents may call) -> the engine checkout
as_archon ln -sfn "$ENGINE/packages/cli/src/cli.ts" "$AH/.bun/bin/archon"
cl=$(readlink -f "$OWNER_HOME/.local/bin/claude" 2>/dev/null || true)
if [ -n "$cl" ] && [ -f "$cl" ]; then
    v=$(basename "$cl")
    as_archon install -d -m 0750 "$AH/.local/share/claude" "$AH/.local/share/claude/versions"
    copy_bin "$cl" "$AH/.local/share/claude/versions/$v"
    link_claude "$v"
else
    fail toolchain "claude binary not found at $OWNER_HOME/.local/bin/claude"
fi
install_playwright_cli "$PLAYWRIGHT_CLI_VERSION"
copy_bin "$OWNER_HOME/.local/bin/gh" "$AH/.local/bin/gh"
copy_bin "$OWNER_HOME/.local/bin/shellcheck" "$AH/.local/bin/shellcheck"
copy_bin /snap/astral-uv/current/bin/uv "$AH/.local/bin/uv"
copy_bin /snap/astral-uv/current/bin/uvx "$AH/.local/bin/uvx"
sync_tree "$OWNER_HOME/.sdkman/candidates/java/current" "$AH/.local/opt/jdk"
sync_tree "$OWNER_HOME/.rustup" "$AH/.rustup" --exclude 'tmp/' --exclude 'downloads/'
sync_tree "$OWNER_HOME/.cargo/bin" "$AH/.cargo/bin"
sync_tree "$OWNER_HOME/snap/flutter/common/flutter" "$AH/.local/opt/flutter"
sync_tree "$OWNER_HOME/Android/Sdk" "$AH/Android/Sdk"
[ -d "$AH/.local/opt/flutter" ] && as_archon git config --global --add safe.directory "$AH/.local/opt/flutter" 2>/dev/null
true

# ------------------------------------------------------------ 7. system ----
say "7. wrapper, project list, ops snapshot + entrypoints, sudoers, systemd unit"
run install -d -m 0755 -o root -g root "$ETC" "$LIBDIR" "$LIBDIR/bin" "$LIBDIR/gh-shim" "$LIBDIR/factory-gh-app"
if [ -r "$PROJECTS_SRC" ]; then
    write_file "$ETC/projects" 0644 root:root "# Factory projects archon may work on (from ops/cron/archon-projects.txt at install time).
# Adding a project: edit archon-projects.txt, add the repo to archon's PAT, re-run install.sh.
$(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$PROJECTS_SRC")
" || fail projects "could not write $ETC/projects"
else
    fail projects "$PROJECTS_SRC missing"
fi
run ln -sfn "$ENGINE/packages/cli/src/cli.ts" "$LIBDIR/bin/archon"
# Before the wrapper, which refuses `workflow run` without it.
if [ -r "$LIBDIR/workflow-run-flags.sh" ] && cmp -s "$SCRIPT_DIR/workflow-run-flags.sh" "$LIBDIR/workflow-run-flags.sh"; then done_ "$LIBDIR/workflow-run-flags.sh already done"
else run install -m 0644 -o root -g root "$SCRIPT_DIR/workflow-run-flags.sh" "$LIBDIR/workflow-run-flags.sh" && done_ "installed $LIBDIR/workflow-run-flags.sh"; fi
if [ -r "$WRAPPER_DST" ] && cmp -s "$SCRIPT_DIR/archon-as-archon" "$WRAPPER_DST"; then done_ "$WRAPPER_DST already done"
else run install -m 0755 -o root -g root "$SCRIPT_DIR/archon-as-archon" "$WRAPPER_DST" && done_ "installed $WRAPPER_DST"; fi
if [ -r "$LIBDIR/fuel_probe.py" ] && cmp -s "$SCRIPT_DIR/fuel_probe.py" "$LIBDIR/fuel_probe.py"; then done_ "$LIBDIR/fuel_probe.py already done"
else run install -m 0644 -o root -g root "$SCRIPT_DIR/fuel_probe.py" "$LIBDIR/fuel_probe.py" && done_ "installed $LIBDIR/fuel_probe.py"; fi
if [ -r "$LIBDIR/gh-shim/gh" ] && cmp -s "$SCRIPT_DIR/gh-shim/gh" "$LIBDIR/gh-shim/gh"; then done_ "$LIBDIR/gh-shim/gh already done"
else run install -m 0755 -o root -g root "$SCRIPT_DIR/gh-shim/gh" "$LIBDIR/gh-shim/gh" && done_ "installed $LIBDIR/gh-shim/gh"; fi
# The GitHub App token minter (ops/host/factory-gh-app): pipeline-health's
# gh-factory probe runs it as archon when App mode is switched on.
APP_MINT_SRC="$SCRIPT_DIR/../factory-gh-app/factory-gh-token"
if [ -r "$LIBDIR/factory-gh-app/factory-gh-token" ] && cmp -s "$APP_MINT_SRC" "$LIBDIR/factory-gh-app/factory-gh-token"; then done_ "$LIBDIR/factory-gh-app/factory-gh-token already done"
else run install -m 0755 -o root -g root "$APP_MINT_SRC" "$LIBDIR/factory-gh-app/factory-gh-token" && done_ "installed $LIBDIR/factory-gh-app/factory-gh-token"; fi
# The one app.env parsing grammar archon-as-archon's factory_app_env sources
# (interstellarai.net#362 review R5); setup and gh-factory.sh use their own
# copy straight from the repo checkout.
APP_ENV_LIB_SRC="$SCRIPT_DIR/../factory-gh-app/app-env.sh"
if [ -r "$LIBDIR/factory-gh-app/app-env.sh" ] && cmp -s "$APP_ENV_LIB_SRC" "$LIBDIR/factory-gh-app/app-env.sh"; then done_ "$LIBDIR/factory-gh-app/app-env.sh already done"
else run install -m 0644 -o root -g root "$APP_ENV_LIB_SRC" "$LIBDIR/factory-gh-app/app-env.sh" && done_ "installed $LIBDIR/factory-gh-app/app-env.sh"; fi
# The "is this origin a plain github.com/<owner>/<repo> URL" predicate and
# its owner/repo extraction, that archon-as-archon's github_origin/
# github_repo source (interstellarai.net#440 review R1); pipeline-health-
# cron.sh uses the same file straight from the repo checkout.
GITHUB_ORIGIN_LIB_SRC="$SCRIPT_DIR/../../cron/lib/github-origin.sh"
if [ -r "$LIBDIR/github-origin.sh" ] && cmp -s "$GITHUB_ORIGIN_LIB_SRC" "$LIBDIR/github-origin.sh"; then done_ "$LIBDIR/github-origin.sh already done"
else run install -m 0644 -o root -g root "$GITHUB_ORIGIN_LIB_SRC" "$LIBDIR/github-origin.sh" && done_ "installed $LIBDIR/github-origin.sh"; fi
install_ops_entrypoints
install_sudoers
if [ -r "$UNIT_DST" ] && cmp -s "$SCRIPT_DIR/$UNIT" "$UNIT_DST"; then done_ "$UNIT_DST already done"
else
    run install -m 0644 -o root -g root "$SCRIPT_DIR/$UNIT" "$UNIT_DST" && run systemctl daemon-reload \
        && done_ "installed $UNIT_DST (not enabled: --cutover starts it)"
    systemctl is-active -q "$UNIT" 2>/dev/null && run systemctl restart "$UNIT" && done_ "restarted running $UNIT"
fi

# ------------------------------------------------------------ summary -------
say "next"
done_ "log out and in again (or: newgrp archon) so $OWNER's shell picks up group $ARCHON_USER"
done_ "(a)+(c) GitHub: create the fine-grained PAT (README step a), then: sudo $0 --set-gh-token"
done_ "        an all-repositories PAT on purpose? sudo $0 --allow-all-repos-token"
done_ "(c) Claude: claude setup-token (a normal terminal, not inside Claude Code)   then: sudo $0 --set-claude-token"
done_ "    ops/host/archon-user/verify.sh --live"
done_ "(d) sudo $0 --drain   … wait for runs to finish …   sudo $0 --cutover"
finish
