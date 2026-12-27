#!/usr/bin/env bash
# The one way the shell crons send an ntfy (#599). ntfy.sh allows an anonymous
# sender 250 messages a day per IP address and refuses the rest with a 429, so
# every failed send is logged, and an urgent one is kept until it goes out.
#
#   source "$SCRIPT_DIR/lib/ntfy.sh"
#   ntfy_send  [-c <click-url>] <title> <message> [priority] [tags]
#   ntfy_alert [-u] [-c <click-url>] <title> <message> [priority] [tags]
#   ntfy_queue_flush                  # pipeline-health-cron.sh, every tick
#
# ntfy_send is for a caller that itself tries again until the send works (a
# marker written only once it returns 0). ntfy_alert is for one that does not:
# a failed alert of priority high or urgent, or any with -u, is queued. Using
# ntfy_alert in a caller that retries would deliver the alert twice.
#
# NTFY_TOPIC comes from the caller. It is the topic's only credential, so it
# never reaches curl's argv (#481) or a log line.
#
# Queue: NTFY_QUEUE_DIR (default ~/.local/state/archon-cron/ntfy-queue), one
# file per title and message, so an exact repeat is kept once and two events that
# share a title are both kept. Lines: epoch, priority, tags, click URL, title; the
# rest is the message.
# ops/host/safe-reboot and smartd-ntfy, which run as root and may not source
# this file, keep a queue of their own in the same format.

[ -n "${_ARCHON_NTFY_SH:-}" ] && return 0
_ARCHON_NTFY_SH=1

NTFY_QUEUE_MAX_AGE_SECONDS=259200

_ntfy_log() { echo "$(date -Is) [ntfy] $*" >&2; }

# The test suite once spent the host's whole daily allowance through tests that
# did not stub curl.
_ntfy_unstubbed_test() {
  [ -n "${BATS_TEST_FILENAME:-}" ] && ! declare -F curl >/dev/null || return 1
  case "$(type -P curl)" in /usr/bin/curl|/bin/curl) return 0 ;; *) return 1 ;; esac
}

# ntfy_send — 0 only when ntfy.sh took the message; otherwise 1, and one line
# on stderr (stdout may be a caller's command substitution).
ntfy_send() {
  local click_header=() code rc
  if [ "${1:-}" = -c ]; then
    [ -z "$2" ] || click_header=(-H "Click: $2")
    shift 2
  fi
  local title="$1" msg="$2" priority="${3:-default}" tags="${4:-robot}"
  if [ -z "${NTFY_TOPIC:-}" ]; then
    _ntfy_log "not delivered (NTFY_TOPIC not set): $title"
    return 1
  fi
  if _ntfy_unstubbed_test; then
    _ntfy_log "under bats with the real curl: not sent: $title"
    return 1
  fi
  # --data-raw: with -d, a message that starts with @ would send a file.
  code=$(curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s --fail --max-time 20 \
    -o /dev/null -w '%{http_code}' \
    -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" "${click_header[@]}" \
    --data-raw "$msg" 2>/dev/null) && return 0
  rc=$?
  if [[ "$code" =~ ^[1-9][0-9][0-9]$ ]]; then code="HTTP $code"; else code="curl exit $rc"; fi
  _ntfy_log "not delivered ($code): $title"
  return 1
}

# ntfy_alert — ntfy_send's status; a failed urgent alert is queued as well.
ntfy_alert() {
  local urgent=0 click=""
  while :; do
    case "${1:-}" in
      -u) urgent=1; shift ;;
      -c) click="$2"; shift 2 ;;
      *) break ;;
    esac
  done
  ntfy_send -c "$click" "$@" && return 0
  case "${3:-default}" in high|urgent) urgent=1 ;; esac
  [ "$urgent" -eq 0 ] || _ntfy_enqueue "$click" "$@"
  return 1
}

# No default under bats: a test must not write to the owner's real queue.
_ntfy_queue_dir() {
  if [ -n "${NTFY_QUEUE_DIR:-}" ]; then echo "$NTFY_QUEUE_DIR"
  elif [ -z "${BATS_TEST_FILENAME:-}" ]; then echo "$HOME/.local/state/archon-cron/ntfy-queue"
  else return 1; fi
}

# _ntfy_enqueue <click-url> <title> <message> [priority] [tags]
_ntfy_enqueue() {
  local dir tmp title="${2//$'\n'/ }"
  dir=$(_ntfy_queue_dir) || return 0
  if (umask 077 && mkdir -p "$dir") 2>/dev/null && tmp=$(mktemp "$dir/.new.XXXXXX" 2>/dev/null) \
    && printf '%s\n' "$(date +%s)" "${4:-default}" "${5:-robot}" "$1" "$title" "$3" 2>/dev/null > "$tmp" \
    && mv "$tmp" "$dir/$(printf '%s\n%s' "$title" "$3" | sha256sum | cut -d' ' -f1)" 2>/dev/null; then
    _ntfy_log "queued: $title"
  else
    _ntfy_log "could not queue in $dir: $title"
  fi
}

# ntfy_queue_flush — sends what ntfy_alert queued, oldest first, and stops at
# the first failure: a spent allowance refuses the rest too. Always returns 0.
ntfy_queue_flush() {
  local dir
  dir=$(_ntfy_queue_dir) && [ -d "$dir" ] || return 0
  ( flock -n 9 || exit 0; _ntfy_flush_locked "$dir" ) 9>"$dir/.lock"
  return 0
}

_ntfy_flush_locked() {
  local f epoch priority tags click title msg
  for f in "$1"/*; do
    [ -f "$f" ] && printf '%s\t%s\n' "$(head -n 1 "$f")" "$f"
  done | sort -n | while IFS=$'\t' read -r epoch f; do
    { read -r _; read -r priority; read -r tags; read -r click; read -r title; msg=$(cat); } < "$f"
    if [ $(( $(date +%s) - epoch )) -gt "$NTFY_QUEUE_MAX_AGE_SECONDS" ]; then
      _ntfy_log "dropped, undelivered since $(date -Is -d "@$epoch"): $title"
      rm -f "$f"
      continue
    fi
    ntfy_send -c "$click" "$title" "(delayed, first sent $(date -d "@$epoch" '+%F %H:%M')) $msg" \
      "$priority" "$tags" || break
    _ntfy_log "delivered late: $title"
    rm -f "$f"
  done
}
