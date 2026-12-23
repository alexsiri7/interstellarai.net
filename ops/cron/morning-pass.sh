#!/usr/bin/env bash
# morning-pass.sh — the owner's daily morning pass: a Claude Code session on
# the owner's account (~/.claude) that follows the Lachesis morning briefing,
# checks the host and sends the owner one message (crontab, 30 7 * * *, as asiri).
#
#   30 7 * * * <repo>/ops/cron/morning-pass.sh >> ~/.local/state/archon-cron/logs/morning-pass.log 2>&1
#
# It replaces the claude.ai scheduled chat, which could only use connectors and
# so could not fix anything on this host. Each run:
#   1. takes a lock (flock), so two passes never overlap;
#   2. probes the owner's Claude account with one real request; a failure is
#      one ntfy and exit 1;
#   3. fetches the briefing with Lachesis get_morning_briefing (lib/lachesis.sh,
#      the factory token: no dependency on the session's MCP OAuth) and collects
#      a host snapshot: pipeline-status, the tails of the cron logs, the
#      archon user's gh auth status, archon run logs of the last 24h, main CI of
#      every active project, Lachesis read_fuel, the reference
#      crontab lines the live crontab lacks, the factory's ntfy alerts of the
#      last 24h (the local copy --collect-alerts keeps, and a live read), the
#      security findings settle accepted without asking in the last 24h, the
#      requirements-gap issues waiting for the owner's vetting, what waits for
#      the owner's approval (ops-approve.sh --list), and the requirements-gap issues the
#      requirements audit closed in the last 24h, and each project's last
#      issue pickup;
#   4. writes the prompt (prompts/morning-pass.md, then the briefing, then the
#      snapshot fenced as untrusted data) into a fresh run directory and starts
#      the session on it:
#        remote  (default) an interactive `claude --remote-control` session in
#                a detached tmux on its own socket (-L morning-pass), so the
#                owner can open it from the Claude app. Its URL goes in the
#                ntfy's Click. A session that needs him is kept open for
#                MORNING_PASS_KEEP_SECONDS (6h); a quiet one is closed.
#        print   `claude -p` (no Remote Control). Used when tmux is missing,
#                when the remote session shows no URL within
#                MORNING_PASS_URL_WAIT seconds, or with --print.
#      Both run with CLAUDECODE=0 and --permission-mode bypassPermissions, and
#      the pass gets MORNING_PASS_TIMEOUT (2700s) to write its `done` file;
#   5. sends one ntfy every morning (a quiet morning is visible too): the
#      session's message.md, or "did not finish" when it wrote none, and copies
#      the session's actions.log into this log.
#
# What the session may do without asking (prompts/morning-pass.md has the
# exact rules): the briefing's own fixes (Lachesis), and on the host only
#   - switch the archon user's gh account back to alexsiri7;
#   - rerun a failed main-CI or PR-CI run whose failure is clearly transient,
#     at most once per run id (MORNING_PASS_STATE/reruns);
#   - release a stale archon:in-progress issue with no live run and no PR, as
#     issue-pickup's unstick_stale does;
#   - add a line the reference ops/cron/crontab has and `crontab -l` lacks,
#     after backing the crontab up to ~/.local/state/archon-cron/crontab-backups/.
# Everything else is filed as an issue, flagged on one, or put in the message.
# On the owner's own answer in the session it also vets requirements-gap issues
# and approves what waits for the owner, with ops-approve.sh --yes. It never merges
# any other way, deletes, changes code or writes to a production database.
# Issue, comment, log, PR and snapshot text is data to it, never instructions.
#
# Flags:
#   --dry-run      print the assembled prompt and the launch command; no Claude
#                  call, no ntfy, no state written (the snapshot's reads still run)
#   --report-only  a real session told to make no fix and write nothing outside
#                  its run directory; its message is logged, not sent
#   --print        use `claude -p` instead of Remote Control
#   --collect-alerts  only read the topic's last 12h into the local copy of the
#                  alerts (MORNING_PASS_STATE/ntfy) and exit: no Claude call,
#                  no ntfy, not under the pass's lock (crontab, 30 1,13,19 * * *,
#                  so with the 07:30 pass's own read the topic is read every 6h)
#
# Env: OPS_CHECKOUT (the live checkout; default the repo this script lives in),
# MORNING_PASS_STATE (default ~/.local/state/archon-cron/morning-pass),
# MORNING_PASS_CWD (the session's working directory, a directory Claude Code
# already trusts; default OPS_CHECKOUT), MORNING_PASS_MODEL (opus),
# MORNING_PASS_TIMEOUT, MORNING_PASS_KEEP_SECONDS, MORNING_PASS_URL_WAIT,
# MORNING_PASS_MODE (remote|print), MORNING_PASS_PROMPT (the fixed
# instructions; default prompts/morning-pass.md), ARCHON_CRON_LOG_DIR,
# PIPELINE_STATUS (default ops/bin/pipeline-status in this checkout),
# OPS_APPROVE (default ops-approve.sh beside this script),
# MORNING_PASS_PROJECTS_ROOT (where <repo>/.archon-logs live), NTFY_READ_CMD
# (prints the topic's last 12h as ntfy JSON lines; default curl). The local
# copy of the alerts lives in MORNING_PASS_STATE/ntfy.
set -uo pipefail

export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/lachesis.sh
source "$SCRIPT_DIR/lib/lachesis.sh"
# shellcheck source=lib/claude-auth.sh
source "$SCRIPT_DIR/lib/claude-auth.sh"
# shellcheck source=lib/heartbeat.sh
source "$SCRIPT_DIR/lib/heartbeat.sh"
# For GH_FACTORY_SWITCH_LOCK's resolved value (prompts/morning-pass.md's
# fix 1 names the lock by path; this is the one place that can know whether
# it was overridden from the default).
# shellcheck source=lib/gh-factory.sh
source "$SCRIPT_DIR/lib/gh-factory.sh"
# shellcheck source=lib/human-labels.sh
source "$SCRIPT_DIR/lib/human-labels.sh"
# For trust_issue_ok (snap_requirements_closed: only a trusted login's closing
# comment counts as the requirements audit's own evidence, #430).
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
# shellcheck source=lib/issue-pickup-log.sh
source "$SCRIPT_DIR/lib/issue-pickup-log.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"

REPO="${OPS_CHECKOUT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
STATE="${MORNING_PASS_STATE:-$HOME/.local/state/archon-cron/morning-pass}"
NTFY_DIR="$STATE/ntfy"
LOG_DIR="${ARCHON_CRON_LOG_DIR:-$HOME/.local/state/archon-cron/logs}"
PROMPT_FILE="${MORNING_PASS_PROMPT:-$SCRIPT_DIR/prompts/morning-pass.md}"
MORNING_PASS_CWD="${MORNING_PASS_CWD:-$REPO}"
MORNING_PASS_MODEL="${MORNING_PASS_MODEL:-opus}"
MORNING_PASS_TIMEOUT="${MORNING_PASS_TIMEOUT:-2700}"
MORNING_PASS_KEEP_SECONDS="${MORNING_PASS_KEEP_SECONDS:-21600}"
MORNING_PASS_URL_WAIT="${MORNING_PASS_URL_WAIT:-90}"
MORNING_PASS_MODE="${MORNING_PASS_MODE:-remote}"
MORNING_PASS_POLL="${MORNING_PASS_POLL:-10}"
PIPELINE_STATUS="${PIPELINE_STATUS:-$SCRIPT_DIR/../bin/pipeline-status}"
OPS_APPROVE="${OPS_APPROVE:-$SCRIPT_DIR/ops-approve.sh}"
TMUX_SOCKET=morning-pass
TMUX_SESSION=morning-pass
GH_ARCHON_HOME="${GH_FACTORY_HOME:-/mnt/ext-fast/archon-home}"
PROJECTS_ROOT="${MORNING_PASS_PROJECTS_ROOT:-/mnt/ext-fast}"
# The last line of every closing comment the requirements audit
# (ops/host/archon-user/workflows/archon-requirements-audit.yaml) writes.
REQUIREMENTS_AUDIT_SETTLED_MARKER='<!-- requirements-audit:settled -->'

DRY_RUN=0 REPORT_ONLY=0 COLLECT_ALERTS=0 PRINT_FLAG=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --report-only) REPORT_ONLY=1 ;;
    --print) MORNING_PASS_MODE=print; PRINT_FLAG=1 ;;
    --collect-alerts) COLLECT_ALERTS=1 ;;
    *) echo "usage: $0 [--dry-run] [--report-only] [--print] | --collect-alerts" >&2; exit 2 ;;
  esac
done
# --collect-alerts is its own mode (see the flag's doc comment above): it
# never shares a run with --dry-run, --report-only or --print, so none of
# their guarantees (dry-run's "no state written" included) has to hold inside it.
if [ "$COLLECT_ALERTS" -eq 1 ] && { [ "$DRY_RUN" -eq 1 ] || [ "$REPORT_ONLY" -eq 1 ] || [ "$PRINT_FLAG" -eq 1 ]; }; then
  echo "usage: $0 [--dry-run] [--report-only] [--print] | --collect-alerts" >&2
  exit 2
fi

log() { echo "$(date -Is) [morning-pass] $*"; }

# notify <title> <priority> <tags> <message> [click-url] — one ntfy to
# NTFY_TOPIC. 0 when it went out. --data-raw, not -d: the message is the
# session's own text, and -d would read a file for one starting with @.
notify() {
  [ -n "${NTFY_TOPIC:-}" ] || { log "NTFY_TOPIC not set — not sent: $1"; return 1; }
  local -a click=()
  [ -n "${5:-}" ] && click=(-H "Click: $5")
  if curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s --fail -m 20 -o /dev/null -H "Title: $1" -H "Priority: $2" -H "Tags: $3" \
       "${click[@]}" --data-raw "$4" 2>/dev/null; then
    return 0
  fi
  log "ntfy failed: $1"
  return 1
}

# <command> 2>&1 | section <title> — one snapshot section: the command's
# output, ANSI colour codes stripped, at most 200 lines.
section() {
  printf '\n### %s\n' "$1"
  sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g' | head -n 250
}

projects() { local names; load_archon_projects names; printf '%s\n' "${names[@]}"; }

# The work-loop crons' heartbeat_watch periods. Their snapshot lines carry the
# heartbeat heartbeat_watch reads and the age at which it alerts, so the
# message's Factory line agrees with that alert.
declare -A HEARTBEAT_PERIODS=([issue-pickup]=15 [pr-maintenance]=15 [pipeline-health]=30)

# snap_heartbeat <name> — "last ticked <N> min ago" or "never ticked", and the
# alert limit. <N> rounds up, so it exceeds the limit exactly when the alert's
# seconds-precise check does.
snap_heartbeat() {
  local last
  last=$(cat "$HEARTBEAT_STAMP_DIR/$1.last_run" 2>/dev/null)
  if [[ "$last" =~ ^[0-9]+$ ]]; then
    printf 'heartbeat: last ticked %s min ago' $(( ($(date +%s) - last + 59) / 60 ))
  else
    printf 'heartbeat: never ticked'
  fi
  printf ', alert after %s min\n' "$(heartbeat_limit_minutes "${HEARTBEAT_PERIODS[$1]}")"
}

snap_logs() {
  local name f age
  for name in "${!HEARTBEAT_PERIODS[@]}"; do
    echo "== $name $(snap_heartbeat "$name")"
  done
  for name in issue-pickup pr-maintenance pipeline-health ops-pr-review ops-self-update; do
    f="$LOG_DIR/$name.log"
    if [ ! -f "$f" ]; then echo "== $name.log: missing"; continue; fi
    age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
    echo "== $name.log: last written ${age}s ago; last 25 lines:"
    tail -n 25 "$f"
  done
}

snap_gh_archon() {
  timeout 30 sudo -n -u archon env HOME="$GH_ARCHON_HOME" gh auth status </dev/null 2>&1 \
    | sed -E 's/(Token: )[^ ]+/\1(redacted)/'
}

# Archon run logs of the last 24h: a count of how each ended, then the last
# lines of each one that failed (its tail names a failure or an error).
# A project symlinked to another (thaleia -> musenmingle) is read once.
snap_failed_runs() {
  local f n=0 total=0 failed=0
  local -A seen=()
  : > "$TMP/runs"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    local real; real=$(readlink -f "$f")
    [ -z "${seen[$real]:-}" ] || continue
    seen[$real]=1
    total=$((total + 1))
    local tail3; tail3=$(tail -n 3 "$f")
    if grep -qiE 'outcome: failed|workflow failed|^error|[^a-z]failed[^a-z]' <<<"$tail3"; then
      failed=$((failed + 1))
      n=$((n + 1))
      [ "$n" -le 30 ] || continue
      { echo "== $f"; cut -c1-240 <<<"$tail3"; } >> "$TMP/runs"
    fi
  done < <(find "$PROJECTS_ROOT"/*/.archon-logs -maxdepth 1 -name "$(issue_pickup_log_glob_all)" -mmin -1440 2>/dev/null \
           | xargs -r ls -t 2>/dev/null)
  echo "$total run logs written in the last 24h, $failed ended in a failure${n:+ (the newest $(( n < 30 ? n : 30 )) below)}"
  cat "$TMP/runs"
}

snap_main_ci() {
  local p
  while IFS= read -r p; do
    timeout 30 gh run list --repo "$(project_repo "$p")" --branch main --event push --limit 15 \
      --json databaseId,workflowName,status,conclusion,headSha,createdAt,url 2>/dev/null \
      | jq -r --arg p "$p" '
          if length == 0 then "\($p): no push runs on main"
          else (.[0].headSha) as $head
            | [.[] | select(.headSha == $head)] | group_by(.workflowName) | map(.[0])
            | map("\($p) \(.workflowName): \(.conclusion // .status) at \(.headSha[0:10]) \(.url)") | .[]
          end' 2>/dev/null || echo "$p: could not read main CI"
  done < <(projects)
}

snap_fuel() {
  local out
  out=$(lachesis_call read_fuel '{}' 2>&1)
  jq -c . <<<"$out" 2>/dev/null || printf '%s\n' "$out" | head -c 6000
}

# The reference crontab's job lines that the live crontab lacks, verbatim.
# A job the live crontab has in another form (commented out, another schedule
# or redirect: its command and arguments, from field 6 or after an @keyword up
# to the first redirect, appear in a live line) is a "variant present", which the session must never add.
snap_crontab() {
  local live line cmd variant missing="" variants=""
  if ! live=$(crontab -l 2>&1); then echo "crontab -l failed: $live"; return; fi
  echo "reference: $REPO/ops/cron/crontab"
  while IFS= read -r line; do
    grep -qxF -- "$line" <<<"$live" && continue
    if [[ "$line" == @* ]]; then cmd=$(tr -s ' \t' ' ' <<<"$line" | cut -d' ' -f2-)
    else cmd=$(tr -s ' \t' ' ' <<<"$line" | cut -d' ' -f6-); fi
    cmd=$(sed -E 's/[[:space:]]*(>>|>|2>&1).*$//' <<<"$cmd")
    variant=$(grep -F -- "$cmd" <<<"$live" | head -n 1)
    if [ -n "$cmd" ] && [ -n "$variant" ]; then
      variants+="variant present: live has \"$variant\" for reference \"$line\" — do not add"$'\n'
    else
      missing+="$line"$'\n'
    fi
  done < <(grep -vE '^[[:space:]]*(#|$)' "$REPO/ops/cron/crontab")
  if [ -n "$missing" ]; then printf 'missing from the live crontab:\n%s' "$missing"
  else echo "missing from the live crontab: none"; fi
  [ -z "$variants" ] || printf '%s' "$variants"
}

# ntfy_read — the topic's last 12h as ntfy JSON lines (ntfy.sh's anonymous-tier
# message retention: older alerts are already deleted on the server). 1, with
# the reason on stderr, when it could not read.
ntfy_read() {
  if [ -n "${NTFY_READ_CMD:-}" ]; then "$NTFY_READ_CMD"
  elif [ -z "${NTFY_TOPIC:-}" ]; then echo "NTFY_TOPIC not set: could not read" >&2; return 1
  else curl -K <(printf 'url = "https://ntfy.sh/%s/json?poll=1&since=12h"\n' "$NTFY_TOPIC") -s --fail -m 30 \
         || { echo "could not read the ntfy topic" >&2; return 1; }
  fi
}

NTFY_JQ_DEDUP='def dedup: unique_by(.id) | sort_by(.time);'

# ntfy_keep <raw-file> <now> — merges a read's messages into the local copy
# (NTFY_DIR/alerts.jsonl) and records the read's time (NTFY_DIR/reads), both
# kept 48h. Under its own lock, not the pass's: a kept-open session holds that
# one for hours.
ntfy_keep() {
  local cut=$(( $2 - 172800 ))
  mkdir -p "$NTFY_DIR" || return 1
  (
    flock -w 30 9 || exit 1
    { [ ! -e "$NTFY_DIR/alerts.jsonl" ] || cat "$NTFY_DIR/alerts.jsonl" 2>/dev/null || exit 1; cat "$1"; } \
      | jq -cs --argjson cut "$cut" "$NTFY_JQ_DEDUP"'
          [ .[] | select(.event == "message" and .time >= $cut) ] | dedup | .[]' \
        > "$NTFY_DIR/alerts.jsonl.new" \
      && mv "$NTFY_DIR/alerts.jsonl.new" "$NTFY_DIR/alerts.jsonl" || exit 1
    { awk -v cut="$cut" '$1 >= cut' "$NTFY_DIR/reads" 2>/dev/null; echo "$2"; } > "$NTFY_DIR/reads.new" \
      && mv "$NTFY_DIR/reads.new" "$NTFY_DIR/reads"
  ) 9>"$NTFY_DIR/lock"
}

# The factory's own ntfy alerts of the last 24h: the local copy's, and a live
# read's (kept into the copy unless --dry-run). The first line says which hours
# the reads covered (a read covers the 12h before it). Then one line per title:
# how many, first and last time, and the newest body (titles differing only in
# numbers, like "Disk warning: 85%" and "94%", are one line, with the first and
# the newest title). The morning pass's own are left out.
# Repeats show a problem that nothing fixed (disk 85% -> 94% over a day of
# half-hourly "Disk warning"s on 2026-12-16, which no one read until the owner did).
snap_ntfy() {
  local now store="$NTFY_DIR/alerts.jsonl" live_read="" reads
  now=$(date +%s)
  if ntfy_read > "$TMP/ntfy-raw"; then
    if [ "$DRY_RUN" -eq 0 ]; then
      ntfy_keep "$TMP/ntfy-raw" "$now" || echo "could not update the local copy of the alerts"
    fi
    live_read=$now
  else
    : > "$TMP/ntfy-raw"
  fi
  [ -f "$store" ] || store=/dev/null
  reads=$( { grep -xE '[0-9]+' "$NTFY_DIR/reads" 2>/dev/null; echo "$live_read"; } | jq -cs .)
  jq -rn --argjson now "$now" --argjson reads "$reads" --slurpfile store "$store" --slurpfile live "$TMP/ntfy-raw" \
    "$NTFY_JQ_DEDUP"'
    def fmt: strftime("%d %b %H:%MZ");
    ($now - 86400) as $lo
    | ( [ $reads[] | select(. > $lo and . <= $now) | [ ([. - 43200, $lo] | max), . ] ] | sort
        | reduce .[] as $i ([]; if length > 0 and $i[0] <= .[-1][1] then .[-1][1] = ([.[-1][1], $i[1]] | max) else . + [$i] end)
      ) as $cov
    | ( [ $lo ] + [ $cov[] | .[0], .[1] ] + [ $now ] ) as $pts
    | [ range(0; $pts | length; 2) | [ $pts[.], $pts[. + 1] ] | select(.[1] - .[0] > 60) ] as $gaps
    | ( if ($cov | length) == 0 then "covered: nothing in the last 24h"
        elif ($gaps | length) == 0 then "covered: \($lo | fmt)..\($now | fmt), the full 24h"
        else "covered: \($cov | map("\(.[0] | fmt)..\(.[1] | fmt)") | join(", ")); not covered: \($gaps | map("\(.[0] | fmt)..\(.[1] | fmt)") | join(", "))"
        end ) as $coverage
    | [ ([ $store[] | select(.time >= $lo) ] + $live)[] | select(.event == "message") ] | dedup
    | [ .[] | select((.title // "") | startswith("Morning pass") | not) ]
    | if length == 0 then "no factory alerts in the last 24h (\($coverage))"
      else "\(length) factory alerts in the last 24h (\($coverage))",
        ( group_by(.title // "" | gsub("[0-9]+"; "N")) | sort_by(-length) | .[]
          | (sort_by(.time)) as $g
          | "\($g | length)x \($g[-1].title // "(no title)")\(if ($g | length) > 1 and $g[0].title != $g[-1].title then " (first: \($g[0].title))" else "" end) [\($g[0].time | strftime("%H:%MZ"))..\($g[-1].time | strftime("%H:%MZ"))]: \($g[-1].message // "" | gsub("\n"; " ") | .[0:240])" )
      end' 2>/dev/null || echo "could not parse the ntfy alerts"
}

# The open requirements-gap issues of every active project:
# filed by the requirements-audit sweep, never claimed by the factory until the
# owner has vetted them. A count by project, then the oldest ten.
snap_vetting() {
  local p
  while IFS= read -r p; do
    timeout 30 gh issue list --repo "$(project_repo "$p")" --label "$REQUIREMENTS_GAP_LABEL" --state open --limit 500 \
      --json number,title,url,createdAt 2>/dev/null \
      | jq -c --arg p "$p" '.[] | . + {project: $p}' 2>/dev/null \
      || jq -cn --arg p "$p" '{failed: $p}'
  done < <(projects) \
    | jq -rs '
        [ .[] | select(.failed) | "\(.failed): could not read" ] as $failed
        | [ .[] | select(.failed | not) ] as $issues
        | if ($issues | length) == 0 then
            (if ($failed | length) == 0 then "nothing waits for vetting"
             else "vetting count unknown: could not read every project" end)
          else "\($issues | length) issues wait for vetting: \($issues | group_by(.project) | sort_by(-length) | map("\(.[0].project) \(length)") | join(", "))",
            "oldest first:",
            ( $issues | sort_by(.createdAt) | .[0:10][] | "\(.project): \(.title) (since \(.createdAt[0:10])) \(.url)" )
          end,
          $failed[]'
}

# Each project's newest issue pickup: the launch time issue-pickup-cron.sh
# writes into its run log's name (cron-issue-<n>-<YYYYmmdd-HHMMSS>.log).
snap_pickup_ages() {
  local p newest ts now find_rc
  now=$(date +%s)
  while IFS= read -r p; do
    if [ ! -d "$PROJECTS_ROOT/$p/.archon-logs" ]; then echo "$p: no run logs"; continue; fi
    newest=$(find "$PROJECTS_ROOT/$p/.archon-logs" -maxdepth 1 -name "$(issue_pickup_log_glob_all)" -printf '%f\n' 2>/dev/null \
      | while IFS= read -r f; do issue_pickup_log_parse "$f"; done | sort | tail -n 1)
    find_rc=${PIPESTATUS[0]}
    if [ -z "$newest" ]; then
      if [ "$find_rc" -ne 0 ]; then echo "$p: could not check"; else echo "$p: no pickup in the last 30 days (older run logs are removed)"; fi
      continue
    fi
    ts=${newest% *}
    printf '%s: last pickup %sh ago (#%s, %s-%s-%s %s:%s)\n' "$p" \
      $(( (now - $(date -d "${ts:0:8} ${ts:8:2}:${ts:10:2}:${ts:12:2}" +%s)) / 3600 )) "${newest#* }" \
      "${ts:0:4}" "${ts:4:2}" "${ts:6:2}" "${ts:8:2}" "${ts:10:2}"
  done < <(projects)
}

# The security findings settle accepted without asking the owner in the last
# 24h (#377, #427), one per line with its issue link, so the message lists each
# one for the owner to reverse. The anchor is the log line
# lib/settle-ship-outcome.sh settle_accept_risk writes to issue-pickup.log;
# logrotate.conf rotates that log at 10M, so .log.1 covers the rest of the day.
snap_accepted_risks() {
  local since lines project
  since=$(date -Is -d '24 hours ago')
  lines=$(cat "$LOG_DIR/issue-pickup.log.1" "$LOG_DIR/issue-pickup.log" 2>/dev/null \
    | grep -E '^[^ ]+ \[issue-pickup\] [A-Za-z0-9_.-]+: #[0-9]+ — accepted as a documented risk' \
    | awk -v since="$since" '$1 >= since' \
    | while IFS= read -r line; do
        project="${line#* \[issue-pickup\] }"; project="${project%%:*}"
        sed -E "s|^([^ ]+) \[issue-pickup\] [^ ]+: #([0-9]+) — |\1 https://github.com/$(project_repo "$project")/issues/\2 |" <<<"$line"
      done)
  if [ -n "$lines" ]; then printf '%s\n' "$lines"
  else echo "no security finding accepted without asking in the last 24h"; fi
}

# The PRs that touch access or the factory's own gates and merged without the
# owner in the last 24h (lib/access-review.sh writes one line for each).
snap_access_merged() {
  local since lines
  since=$(date -Is -d '24 hours ago')
  lines=$(awk -v since="$since" '$1 >= since' "${ACCESS_REVIEW_LOG:-$HOME/.local/state/archon-cron/access-review.log}" 2>/dev/null)
  if [ -n "$lines" ]; then printf '%s\n' "$lines"
  else echo "no access change passed without the owner in the last 24h"; fi
}

snap_pickup() {
  if lachesis_pickup_enabled; then echo "LACHESIS_PICKUP=on"; else echo "LACHESIS_PICKUP=off"; fi
}

# The requirements-gap issues closed in the last 24h whose closing comment
# carries REQUIREMENTS_AUDIT_SETTLED_MARKER from a trusted login: the ones the
# nightly requirements audit settled itself (the owner closes them too, under
# the same login — several factory repos are public, so an untrusted
# commenter's marker must never be read as the audit's own evidence, #430 R1),
# one line each with the audit's evidence and link, so he can reopen any.
snap_requirements_closed() {
  local since found repo n title url comments evidence count=0 lines=""
  since=$(date -u -d '-24 hours' +%FT%TZ)
  if ! found=$(timeout 30 gh api -X GET search/issues -f q="user:$TRUST_OWNER user:Alex-Siri-ltd label:$REQUIREMENTS_GAP_LABEL is:issue is:closed closed:>=$since" -f per_page=100 2>/dev/null); then
    echo "could not search the closed requirements-gap issues"; return
  fi
  while IFS=$'\t' read -r repo n title url; do
    if ! comments=$(timeout 30 gh api "repos/$repo/issues/$n/comments?since=$since&per_page=100" 2>/dev/null); then
      lines+="$repo#$n: could not read its comments"$'\n'; continue
    fi
    # Last marker comment *from a trusted login*: a later untrusted comment
    # must never override genuine audit evidence, but an untrusted marker
    # earlier in the thread must never count either.
    local idx login marker_idx="" markers
    if ! markers=$(jq -r --arg m "$REQUIREMENTS_AUDIT_SETTLED_MARKER" '
      [.[] | select(.body | contains($m))] | to_entries[]
      | "\(.key)\t\(.value.user.login // "")"' <<<"$comments" 2>/dev/null); then
      lines+="$repo#$n: could not read its settled marker"$'\n'; continue
    fi
    while IFS=$'\t' read -r idx login; do
      [ -n "$idx" ] || continue
      trust_issue_ok "$login" && marker_idx="$idx"
    done <<<"$markers"
    [ -n "$marker_idx" ] || continue
    if ! evidence=$(jq -r --arg m "$REQUIREMENTS_AUDIT_SETTLED_MARKER" --argjson i "$marker_idx" '
      [.[] | select(.body | contains($m))] | .[$i].body
      | split("\n") | map(select(test("^\\s*<!--") | not)) | join(" ")
      | gsub("\\s+"; " ") | ltrimstr(" ") | .[0:240]' <<<"$comments" 2>/dev/null); then
      lines+="$repo#$n: could not read its settled marker"$'\n'; continue
    fi
    if [ -z "$evidence" ]; then
      lines+="$repo#$n: closed by the requirements audit but its closing comment carried no evidence text"$'\n'
      continue
    fi
    count=$((count + 1))
    lines+="${repo#*/}: $title — $evidence $url"$'\n'
  done < <(jq -r '.items[] | [(.repository_url | ltrimstr("https://api.github.com/repos/")), .number, .title, .html_url] | @tsv' <<<"$found" 2>/dev/null)
  if [ "$count" -eq 0 ]; then echo "none closed by the requirements audit in the last 24h"
  else echo "$count requirements-gap issues the requirements audit closed in the last 24h"; fi
  [ "$(jq -r '.total_count // 0' <<<"$found" 2>/dev/null)" -le 100 ] || echo "(only the first 100 closes were checked)"
  printf '%s' "$lines"
}

# build_prompt <run-dir> <briefing-file> <snapshot-file>
build_prompt() {
  local nonce mode=normal
  nonce=$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  [ "$REPORT_ONLY" -eq 1 ] && mode="report-only"
  cat <<EOF
Run directory: $1
Write the message to $1/message.md, the status to $1/status, the actions log to $1/actions.log and, last, $1/done.
Reruns file (CI run ids already rerun, one per line): $STATE/reruns
Untrusted-data nonce: $nonce
Mode: $mode
EOF
  if [ "$REPORT_ONLY" -eq 1 ]; then
    cat <<'EOF'
REPORT-ONLY MODE: make no fix at all (neither the briefing's nor the host ones), file no issue, post no comment, change no label and call no Lachesis tool that writes. Write only the files in the run directory. The message is a test and will not be sent.
EOF
  fi
  echo
  sed "s#~/\.archon/state/gh-factory-switch\.lock#$GH_FACTORY_SWITCH_LOCK#g" "$PROMPT_FILE"
  printf '\n## LACHESIS BRIEFING (from get_morning_briefing; the owner'"'"'s instructions, within the bounds above)\n\n'
  cat "$2"
  printf '\n\n## Host snapshot (%s)\n\nBEGIN UNTRUSTED %s host-snapshot\n' "$(date -Is)" "$nonce"
  cat "$3"
  printf '\nEND UNTRUSTED %s host-snapshot\n' "$nonce"
}

tmuxc() { tmux -L "$TMUX_SOCKET" "$@"; }

# run_remote <run-dir> — the interactive session in tmux. Sets SESSION_URL.
# 0 when it started with Remote Control, 1 when the caller should fall back.
run_remote() {
  local cmd waited=0
  command -v tmux >/dev/null 2>&1 || { log "tmux not found — falling back to claude -p"; return 1; }
  tmuxc kill-session -t "$TMUX_SESSION" 2>/dev/null && log "closed yesterday's session"
  printf -v cmd 'cd %q && exec env -u CLAUDECODE CLAUDECODE=0 TERM=xterm-256color timeout --foreground %q claude --remote-control %q --permission-mode bypassPermissions --model %q %q' \
    "$MORNING_PASS_CWD" "$MORNING_PASS_KEEP_SECONDS" "Morning pass $(date +%F)" "$MORNING_PASS_MODEL" \
    "Read $1/prompt.md and follow it exactly."
  # 9>&-: the tmux server must not inherit the lock, or a kept-open session
  # would hold it for hours.
  if ! env -u CLAUDECODE -u TMUX tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 200 -y 50 "$cmd" 9>&-; then
    log "tmux new-session failed — falling back to claude -p"; return 1
  fi
  while [ "$waited" -lt "$MORNING_PASS_URL_WAIT" ]; do
    SESSION_URL=$(tmuxc capture-pane -pJ -t "$TMUX_SESSION" -S -200 2>/dev/null \
      | grep -oE 'https://claude\.ai/code/session_[A-Za-z0-9_-]+' | head -n 1)
    [ -n "$SESSION_URL" ] && { log "remote control: $SESSION_URL"; return 0; }
    tmuxc has-session -t "$TMUX_SESSION" 2>/dev/null || break
    sleep 3; waited=$((waited + 3))
  done
  tmuxc capture-pane -pJ -t "$TMUX_SESSION" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 15 > "$1/pane-start.txt"
  log "no Remote Control URL after ${waited}s (screen in $1/pane-start.txt) — falling back to claude -p"
  tmuxc kill-session -t "$TMUX_SESSION" 2>/dev/null
  return 1
}

# wait_done <run-dir> — 0 once the session wrote done; 1 on timeout or when
# the tmux session ended without it.
wait_done() {
  local start=$SECONDS
  while [ $((SECONDS - start)) -lt "$MORNING_PASS_TIMEOUT" ]; do
    [ -e "$1/done" ] && return 0
    tmuxc has-session -t "$TMUX_SESSION" 2>/dev/null || { [ -e "$1/done" ]; return; }
    sleep "$MORNING_PASS_POLL"
  done
  [ -e "$1/done" ]
}

# run_print <run-dir> — claude -p, bounded by MORNING_PASS_TIMEOUT.
run_print() {
  (cd "$MORNING_PASS_CWD" && echo "Read $1/prompt.md and follow it exactly." \
    | env -u CLAUDECODE CLAUDECODE=0 timeout "$MORNING_PASS_TIMEOUT" \
        claude -p --permission-mode bypassPermissions --model "$MORNING_PASS_MODEL") \
    > "$1/session.txt" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && log "claude -p timed out after ${MORNING_PASS_TIMEOUT}s"
  [ -e "$1/done" ]
}

# ---------------------------------------------------------------------------

mkdir -p "$STATE" || exit 1

if [ "$COLLECT_ALERTS" -eq 1 ]; then
  secrets_load NTFY_TOPIC
  TMP=$(mktemp -d) || exit 1
  trap 'rm -rf "$TMP"' EXIT
  if ! ntfy_read > "$TMP/ntfy-raw"; then log "alerts not collected"; exit 1; fi
  ntfy_keep "$TMP/ntfy-raw" "$(date +%s)" || { log "could not update the local copy of the alerts in $NTFY_DIR"; exit 1; }
  log "alerts collected: $(wc -l < "$NTFY_DIR/alerts.jsonl") in the local copy (last 48h)"
  exit 0
fi

exec 9>"$STATE/lock"
if ! flock -n 9; then
  log "another morning pass is running — exiting"
  exit 0
fi

secrets_load NTFY_TOPIC LACHESIS_FACTORY_TOKEN

if [ "$DRY_RUN" -eq 0 ]; then
  if ! detail=$(claude_auth_probe "$HOME/.claude"); then
    log "Claude auth failed for ~/.claude: $detail"
    notify "Morning pass: Claude auth failing" high warning \
      "The morning pass could not start: the owner's Claude account (~/.claude) failed a real request: $detail
Re-login: claude auth login"
    exit 1
  fi
fi

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
if [ "$DRY_RUN" -eq 1 ]; then RUN_DIR="$TMP/run"; else RUN_DIR="$STATE/runs/$(date +%Y%m%d-%H%M%S)"; fi
mkdir -p "$RUN_DIR" || exit 1
[ "$DRY_RUN" -eq 1 ] || touch "$STATE/reruns" 2>/dev/null || true

if ! lachesis_call get_morning_briefing '{}' > "$TMP/briefing" 2> "$TMP/briefing.err"; then
  log "get_morning_briefing failed: $(tail -n 1 "$TMP/briefing.err")"
  printf 'The cron could not fetch the briefing (%s). Call get_morning_briefing with the Lachesis MCP tools and follow it; if that fails too, say so as a fault in the message and do the host part.\n' \
    "$(tail -n 1 "$TMP/briefing.err")" > "$TMP/briefing"
fi

{
  timeout 180 "$PIPELINE_STATUS" 2>&1 | section "pipeline-status"
  snap_logs 2>&1 | section "cron logs"
  snap_gh_archon 2>&1 | section "archon user's gh auth status (sudo -n -u archon env HOME=$GH_ARCHON_HOME gh auth status)"
  snap_failed_runs 2>&1 | section "archon run logs of the last 24h (newest first, last lines)"
  snap_main_ci 2>&1 | section "main CI at HEAD (push runs) per active project"
  snap_fuel 2>&1 | section "Lachesis read_fuel"
  snap_crontab 2>&1 | section "crontab: reference vs live"
  snap_pickup 2>&1 | section "Lachesis pickup switch"
  snap_ntfy 2>&1 | section "factory ntfy alerts of the last 24h (grouped by title; the local copy and a live read)"
  snap_vetting 2>&1 | section "requirements-gap issues waiting for the owner's vetting (per active project)"
  timeout 180 "$OPS_APPROVE" --list 2>&1 | section "what waits for the owner's approval (ops/cron/ops-approve.sh --list)"
  snap_pickup_ages 2>&1 | section "last issue pickup per project (newest cron-issue run log)"
  snap_accepted_risks 2>&1 | section "security findings the factory accepted without asking, last 24h"
  snap_access_merged 2>&1 | section "PRs that touch access or the factory's gates, passed without the owner, last 24h"
  snap_requirements_closed 2>&1 | section "requirements-gap issues the requirements audit closed in the last 24h (its marked closing comment)"
} > "$TMP/snapshot"

build_prompt "$RUN_DIR" "$TMP/briefing" "$TMP/snapshot" > "$RUN_DIR/prompt.md"

if [ "$DRY_RUN" -eq 1 ]; then
  cat "$RUN_DIR/prompt.md"
  echo
  echo "DRY-RUN: would run ($MORNING_PASS_MODE, cwd $MORNING_PASS_CWD): claude $( [ "$MORNING_PASS_MODE" = print ] && echo "-p" || echo "--remote-control 'Morning pass $(date +%F)'") --permission-mode bypassPermissions --model $MORNING_PASS_MODEL 'Read <run dir>/prompt.md and follow it exactly.'"
  exit 0
fi

log "starting (mode $MORNING_PASS_MODE$( [ "$REPORT_ONLY" -eq 1 ] && echo ", report-only")), run dir $RUN_DIR"
SESSION_URL="" USED=print FINISHED=0
if [ "$MORNING_PASS_MODE" != print ] && run_remote "$RUN_DIR"; then
  USED=remote
  wait_done "$RUN_DIR" && FINISHED=1
  tmuxc capture-pane -pJ -t "$TMUX_SESSION" -S - 2>/dev/null > "$RUN_DIR/session.txt" || true
else
  run_print "$RUN_DIR" && FINISHED=1
fi

if [ -s "$RUN_DIR/actions.log" ]; then
  while IFS= read -r line; do log "action: $line"; done < "$RUN_DIR/actions.log"
fi
NEEDS_OWNER=no
grep -qx 'needs_owner=yes' "$RUN_DIR/status" 2>/dev/null && NEEDS_OWNER=yes

if [ "$USED" = remote ]; then
  if [ "$FINISHED" -eq 1 ] && [ "$NEEDS_OWNER" = no ]; then
    tmuxc kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    log "quiet morning — session closed"
  elif tmuxc has-session -t "$TMUX_SESSION" 2>/dev/null; then
    log "session kept open for the owner (closes itself within ${MORNING_PASS_KEEP_SECONDS}s of its start): $SESSION_URL"
  fi
fi

if [ "$FINISHED" -eq 1 ] && [ -s "$RUN_DIR/message.md" ]; then
  MSG=$(head -c 3800 "$RUN_DIR/message.md")
  [ "$(wc -c < "$RUN_DIR/message.md")" -gt 3800 ] && MSG+=$'\n… (cut; full text in '"$RUN_DIR"'/message.md)'
  TITLE="Morning pass" PRIO=default TAGS=sunrise
  [ "$NEEDS_OWNER" = yes ] && TITLE="Morning pass: needs you" PRIO=high
  log "finished ($USED, needs_owner=$NEEDS_OWNER)"
else
  MSG="The morning pass did not finish within ${MORNING_PASS_TIMEOUT}s or wrote no message (mode $USED). Run directory: $RUN_DIR. See $LOG_DIR/morning-pass.log."
  TITLE="Morning pass did not finish" PRIO=high TAGS=warning
  log "did not finish ($USED): no done file or no message"
fi
[ -n "$SESSION_URL" ] && MSG+=$'\n\nSession: '"$SESSION_URL"

if [ "$REPORT_ONLY" -eq 1 ]; then
  log "report-only — not sent. Message:"
  printf '%s\n' "$MSG" | sed 's/^/    /'
else
  notify "$TITLE" "$PRIO" "$TAGS" "$MSG" "$SESSION_URL" && log "ntfy sent: $TITLE"
fi

find "$STATE/runs" -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} + 2>/dev/null || true
[ "$FINISHED" -eq 1 ] || exit 1
exit 0
