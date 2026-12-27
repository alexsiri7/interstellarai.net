#!/usr/bin/env bash
# ops-self-update.sh — keep the live ops checkout on origin/main (crontab, */10).
#
#   ops/cron/ops-self-update.sh                 # the cron tick
#   ops/cron/ops-self-update.sh --approve       # owner, at the console: review and release a held update
#   ops/cron/ops-self-update.sh --approve <sha> # the same, unasked, only while origin/main is <sha> (ops-approve.sh)
#   ops/cron/ops-self-update.sh --dry-run       # say what a tick would do; changes nothing
#   ops/cron/ops-self-update.sh --approve-reviewed <sha>   # ops-pr-review.sh, ops-approve.sh: release exactly the commit it merged
#
# ARCHON_RUN_AS=asiri (default, lib/run-as.sh): exactly the old crontab line,
#   git -C <checkout> pull --ff-only -q origin main
#
# ARCHON_RUN_AS=archon: the factory user has push access to this repo, and the
#   crontab runs ops/** as asiri — with every secret — straight out of this
#   checkout. GitHub cannot tell the factory's token from the owner (both act as
#   alexsiri7), so the gate is local: an update whose range touches ops/** is
#   held until the owner approves that exact origin/main commit here, as asiri
#   (--approve shows the diff first). Anything else fast-forwards as before.
#   One ntfy per held commit. --approve records the sha in
#   ~/.config/archon-cron/ops-approved (0600, a dir archon cannot read).
#
#   PR authorship is not evidence of owner approval: archon holds a token for
#   the owner's account too (lib/gh-factory.sh, #272), so GitHub cannot tell a
#   pull request the factory opened as alexsiri7 from one the owner opened.
#   Every update whose range touches ops/** is held until the owner approves
#   that exact origin/main commit here, as asiri (--approve shows the diff
#   first), or ops-pr-review.sh passes it via --approve-reviewed.
#
#   --approve-reviewed <sha> is --approve without the console: it approves
#   origin/main only when <sha> is on it and is the one commit in HEAD..origin/main
#   that touches ops/** (ops-pr-review.sh passes the squash merge it just made,
#   so nothing it did not review rides along). Otherwise it changes nothing and
#   exits 1. A <sha> HEAD already contains is live: exit 0; with no ops/** change
#   pending it fast-forwards as a tick would.
#
#   After such a fast-forward (a tick, --approve or --approve-reviewed) whose range changes
#   ops/host/** (or ops/cron/archon-projects.txt), the script installs it itself, as the owner did by hand
#   (#182): `sudo -n archon-ops-promote`, then, only if that succeeded,
#   `sudo -n archon-user-install`, then, when it changed anything only
#   ops/host/install.sh installs (HOST_INSTALL_PATHS), `sudo -n archon-host-install`
#   (asiri's NOPASSWD rules allow exactly these).
#   Each command and its exit status go to the log; a failure sends one ntfy
#   and leaves the checkout where it is. This trusts nothing new: only commits
#   this script has already let in get installed. Asiri mode installs nothing
#   (it pulls ops/** unreviewed). Promote refuses anything but HEAD on origin/main.
#
# Env: OPS_CHECKOUT (default: the repo this script lives in), OPS_APPROVED_FILE,
# OPS_SELF_UPDATE_STATE (held-notice markers, the tick's last-tick heartbeat), NTFY_TOPIC via lib/secrets.sh,
# OPS_PROMOTE / OPS_USER_INSTALL / OPS_HOST_INSTALL (the sudo entrypoints; tests point them elsewhere).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/secrets.sh
source "$SCRIPT_DIR/lib/secrets.sh"
# shellcheck source=lib/ntfy.sh
source "$SCRIPT_DIR/lib/ntfy.sh"
REPO="${OPS_CHECKOUT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
APPROVED_FILE="${OPS_APPROVED_FILE:-$HOME/.config/archon-cron/ops-approved}"
STATE="${OPS_SELF_UPDATE_STATE:-$HOME/.local/state/archon-cron/ops-self-update}"
GUARDED_PATHS=(ops/)
# What the root installer reads from the promoted snapshot: ops/host, and the
# project list it writes to /etc/archon-user/projects.
HOST_PATHS=(ops/host/ ops/cron/archon-projects.txt)
OPS_PROMOTE="${OPS_PROMOTE:-/usr/local/sbin/archon-ops-promote}"
OPS_USER_INSTALL="${OPS_USER_INSTALL:-/usr/local/sbin/archon-user-install}"
# What only ops/host/install.sh installs (sudoers, systemd units, sshd, ...).
HOST_INSTALL_PATHS=(ops/host/ ':!ops/host/archon-user' ':!ops/host/archon-ops' ':!*.md')
OPS_HOST_INSTALL="${OPS_HOST_INSTALL:-/usr/local/sbin/archon-host-install}"
DRY_RUN=0
APPROVE_REVIEWED="" APPROVE_SHA=""
case "${1:-}" in
  --dry-run) DRY_RUN=1 ;;
  --approve)
    [ $# -eq 1 ] || [[ "$2" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 --approve [<40-hex commit sha>]" >&2; exit 2; }
    APPROVE_SHA="${2:-}" ;;
  --approve-reviewed)
    [[ "${2:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 --approve-reviewed <40-hex commit sha>" >&2; exit 2; }
    APPROVE_REVIEWED="$2" ;;
esac

log() { echo "$(date -Is) [ops-self-update] $*"; }

# notify <title> <tags> <message> — one high-priority ntfy, queued when it fails:
# a held commit is announced once.
notify() {
  # shellcheck disable=SC2034  # read by ntfy_alert
  local NTFY_TOPIC
  NTFY_TOPIC=$(secret_get NTFY_TOPIC)
  ntfy_alert "$1" "$3" high "$2" || true
}

# The cron tick's heartbeat (pipeline-health's check_cron_heartbeats): a
# tick with nothing to pull writes nothing to the log.
[ $# -eq 0 ] && mkdir -p "$STATE" && touch "$STATE/last-tick"

if ! runas_archon && [ "${1:-}" != --approve ]; then
  [ "$DRY_RUN" -eq 1 ] && { echo "DRY-RUN: would run: git -C $REPO pull --ff-only -q origin main"; exit 0; }
  exec git -C "$REPO" pull --ff-only -q origin main
fi

git -C "$REPO" fetch -q origin main || { log "git fetch failed"; exit 1; }
head=$(git -C "$REPO" rev-parse HEAD) || exit 1
target=$(git -C "$REPO" rev-parse FETCH_HEAD) || exit 1
if [ -n "$APPROVE_REVIEWED" ] && ! git -C "$REPO" merge-base --is-ancestor "$APPROVE_REVIEWED" "$target" 2>/dev/null; then
  log "not approving: $APPROVE_REVIEWED is not on origin/main ${target:0:10}"
  exit 1
fi
if [ "$head" = "$target" ]; then
  if [ "${1:-}" = --approve ] || [ -n "$APPROVE_REVIEWED" ]; then echo "already at origin/main ($target)"; fi
  exit 0
fi
if ! git -C "$REPO" merge-base --is-ancestor "$head" "$target"; then
  log "HEAD $head is not an ancestor of origin/main $target — not fast-forwarding (fix by hand)"
  exit 1
fi
guarded=$(git -C "$REPO" diff --name-only "$head" "$target" -- "${GUARDED_PATHS[@]}")

# install_host — after the fast-forward: when head..target changed ops/host/,
# (HOST_PATHS) promote the new checkout and re-run the user install, in that order, stopping
# at the first failure (one ntfy naming it). 0 when nothing failed.
install_host() {
  local cmd out rc
  local -a cmds=("$OPS_PROMOTE" "$OPS_USER_INSTALL")
  [ -n "$(git -C "$REPO" diff --name-only "$head" "$target" -- "${HOST_PATHS[@]}")" ] || return 0
  [ -z "$(git -C "$REPO" diff --name-only "$head" "$target" -- "${HOST_INSTALL_PATHS[@]}")" ] || cmds+=("$OPS_HOST_INSTALL")
  for cmd in "${cmds[@]}"; do
    if [ "$DRY_RUN" -eq 1 ]; then echo "DRY-RUN: would run: sudo -n $cmd"; continue; fi
    log "ops/host changed: + sudo -n $cmd"
    out=$(sudo -n "$cmd" 2>&1); rc=$?
    [ -n "$out" ] && printf '%s\n' "$out"
    if [ "$rc" -ne 0 ]; then
      log "sudo -n $cmd failed (exit $rc); checkout left at ${target:0:10}, run it by hand"
      notify "ops/host install failed" "warning" \
        "sudo -n $cmd exited $rc after fast-forwarding to ${target:0:10}: $(printf '%s\n' "$out" | tail -1). Run it by hand at the console."
      return 1
    fi
    log "sudo -n $cmd: ok"
  done
  return 0
}

# fast_forward — merge to $target (only say so under --dry-run), install
# ops/host if it changed, and exit.
fast_forward() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "DRY-RUN: would fast-forward to $target"
  else
    git -C "$REPO" merge --ff-only -q "$target" || exit $?
  fi
  install_host
  exit $?
}

if [ -n "$APPROVE_REVIEWED" ]; then
  if git -C "$REPO" merge-base --is-ancestor "$APPROVE_REVIEWED" "$head"; then
    echo "$APPROVE_REVIEWED is already live"
    exit 0
  fi
  [ -n "$guarded" ] || fast_forward
  pending=$(git -C "$REPO" rev-list "$head..$target" -- "${GUARDED_PATHS[@]}")
  if [ "$pending" != "$APPROVE_REVIEWED" ]; then
    log "not approving: ops/ changes in ${head:0:10}..${target:0:10} are $(printf '%s\n' "$pending" | cut -c1-10 | tr '\n' ' ')— not only ${APPROVE_REVIEWED:0:10}"
    exit 1
  fi
  mkdir -p "$(dirname "$APPROVED_FILE")"
  ( umask 077; echo "$target" >> "$APPROVED_FILE" )
  git -C "$REPO" merge --ff-only -q "$target" || exit $?
  log "approved reviewed commit ${APPROVE_REVIEWED:0:10}, fast-forwarded to $target"
  install_host
  exit $?
fi

if [ "${1:-}" = --approve ]; then
  if [ -z "$guarded" ]; then
    echo "nothing under ${GUARDED_PATHS[*]} changed; the next tick fast-forwards on its own"
    exit 0
  fi
  if [ -n "$APPROVE_SHA" ] && [ "$APPROVE_SHA" != "$target" ]; then
    log "not approving: origin/main is ${target:0:10}, not ${APPROVE_SHA:0:10}"
    exit 1
  fi
  if [ -z "$APPROVE_SHA" ]; then
    git -C "$REPO" --no-pager log --stat "$head..$target" -- "${GUARDED_PATHS[@]}"
    git -C "$REPO" --no-pager diff "$head" "$target" -- "${GUARDED_PATHS[@]}"
    printf '\nThis runs as %s from cron (and, if ops/host changed, promotes and installs it as root right after). Approve %s? [y/N] ' "$(id -un)" "$target"
    read -r answer
    [ "$answer" = y ] || [ "$answer" = Y ] || { echo "not approved"; exit 1; }
  fi
  mkdir -p "$(dirname "$APPROVED_FILE")"
  ( umask 077; echo "$target" >> "$APPROVED_FILE" )
  git -C "$REPO" merge --ff-only -q "$target" || exit $?
  echo "approved and fast-forwarded to $target"
  install_host
  exit $?
fi

if [ -z "$guarded" ] || grep -qxF "$target" "$APPROVED_FILE" 2>/dev/null; then
  fast_forward
fi

n=$(wc -l <<<"$guarded")
[ "$DRY_RUN" -eq 1 ] && { echo "DRY-RUN: would hold origin/main $target ($n file(s) under ${GUARDED_PATHS[*]}) for --approve"; exit 0; }
mkdir -p "$STATE"
if [ ! -e "$STATE/held-$target" ]; then
  : > "$STATE/held-$target"
  log "holding origin/main $target: $n file(s) under ${GUARDED_PATHS[*]} changed — approve with: $SCRIPT_DIR/ops-approve.sh"
  notify "ops update held for review" "lock" \
    "origin/main ${target:0:10} changes $n file(s) under ops/ — the cron runs these as asiri. Approve with ops/cron/ops-approve.sh"
fi
exit 0
