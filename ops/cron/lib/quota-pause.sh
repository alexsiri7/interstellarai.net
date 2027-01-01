#!/usr/bin/env bash
# Hold every archon launch while the Claude account is rate limited.
#
#   source "$SCRIPT_DIR/lib/quota-pause.sh"    # after lib/ship-breaker.sh
#   quota_may_launch "<script>" || <skip the launch>
#
# A run that hits the limit fails with a node error like
#   Claude API error (rate_limit): You've hit your weekly limit · resets 3pm (Europe/London)
# and until 2026-10-03 nothing read it: every cron kept launching into the
# limit (62 node failures in 36h) and the issues it touched were re-queued
# as if they had crashed. This reads the newest such error from the run DB
# (lib/ship-breaker.sh picks the DB) and holds launches until the reset it
# names. The reset is resolved in the zone the message gives, as the first
# such moment after the error ("3pm" the same day or the next one, "Oct 5, 3pm"
# as written). A message whose reset cannot be read holds QUOTA_PAUSE_FALLBACK
# seconds from the error instead. No state file: the DB is the record, so a
# successful run is never needed to lift the hold and nothing is left to clear.
#
# A DB that cannot be read lifts nothing and holds nothing (returns 0): the
# per-issue breaker is the gate that fails closed.
#
# While held, a launch may still go to the owner's main account when the owner
# has turned that on and main is within its paced cap (lib/main-account.sh);
# the shim then runs it with --account main. Known gap: a main-account run that
# itself hits the limit (the owner's own use took main to 100%) is the newest
# such error and holds the factory until main's reset.

[ -n "${_QUOTA_PAUSE_SH:-}" ] && return 0
_QUOTA_PAUSE_SH=1

# shellcheck source=lib/usage-limit.sh
source "$(dirname "${BASH_SOURCE[0]}")/usage-limit.sh"
# shellcheck source=../../host/archon-user/workflow-run-flags.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../host/archon-user/workflow-run-flags.sh"

QUOTA_PAUSE_FALLBACK="${QUOTA_PAUSE_FALLBACK:-7200}"

# quota_reset_epoch <error-epoch> <message> — the reset the message names, as
# a unix epoch; the fallback hold when it names none.
quota_reset_epoch() {
  local at="$1" msg="$2" spec tz day year when
  local re='resets[[:space:]]+([^(]+)[(]([A-Za-z0-9_/+-]+)[)]'
  if [[ "$msg" =~ $re ]]; then
    spec="${BASH_REMATCH[1]}"; tz="${BASH_REMATCH[2]}"
    spec="${spec//,/}"; spec="${spec%"${spec##*[![:space:]]}"}"
    local dated='^[A-Za-z]{3}[a-z]*[[:space:]]+[0-9]'
    local with_year='[[:space:]][0-9]{4}([[:space:]]|$)'
    if [[ "$spec" =~ $dated ]]; then
      # A message with no year means the error's year, or the next when that has
      # passed ("Jan 2" read in late December); date would take today's year.
      if [[ ! "$spec" =~ $with_year ]]; then
        year=$(TZ="$tz" date -d "@$at" +%Y)
        when=$(TZ="$tz" date -d "$spec $year" +%s 2>/dev/null) || when=""
        [ -n "$when" ] && [ "$when" -lt "$at" ] && year=$((year + 1))
        spec="$spec $year"
      fi
      when=$(TZ="$tz" date -d "$spec" +%s 2>/dev/null) || when=""
    else
      day=$(TZ="$tz" date -d "@$at" +%F 2>/dev/null) \
        && when=$(TZ="$tz" date -d "$day $spec" +%s 2>/dev/null) || when=""
      [ -n "$when" ] && [ "$when" -le "$at" ] \
        && when=$(TZ="$tz" date -d "$day $spec tomorrow" +%s 2>/dev/null)
    fi
    [[ "$when" =~ ^[0-9]+$ ]] && [ "$when" -gt "$at" ] && { echo "$when"; return 0; }
  fi
  echo $((at + QUOTA_PAUSE_FALLBACK))
}

# quota_pause_until — epoch launches are held until (0 when not held).
quota_pause_until() {
  local db row at msg until
  db=$(ship_breaker_db)
  [ -r "$db" ] || { echo 0; return 0; }
  row=$(sqlite3 -readonly -separator $'\t' "file:$db?mode=ro" "
    SELECT strftime('%s', created_at), json_extract(data, '\$.error')
    FROM remote_agent_workflow_events
    WHERE created_at > datetime('now', '-8 days')
      AND event_type IN ('node_failed', 'workflow_failed')
      AND data LIKE '$USAGE_LIMIT_LIKE'
    ORDER BY created_at DESC LIMIT 1;" 2>/dev/null | head -n 1) || row=""
  at="${row%%$'\t'*}"; msg="${row#*$'\t'}"
  [[ "$at" =~ ^[0-9]+$ ]] || { echo 0; return 0; }
  until=$(quota_reset_epoch "$at" "$msg")
  if [ "$until" -gt "$(date +%s)" ]; then echo "$until"; else echo 0; fi
}

# ── Which account each run used ──────────────────────────────────────────────
# The archon shim records every launch it lets through, with the account it ran
# on, in QUOTA_LEDGER (one line: epoch<TAB>account<TAB>workflow<TAB>message).
# The run DB does not know the account, so a run is matched back to its launch:
# the newest launch of the same workflow and message from 15 minutes before
# the run started to 2 minutes after. A run with no such launch ran on factory
# (before the ledger, every run did). lachesis_report.py reads the same file
# for report_usage's account.
QUOTA_LEDGER="${QUOTA_LEDGER:-$HOME/.local/state/archon-cron/run-accounts.tsv}"
QUOTA_LEDGER_MAX="${QUOTA_LEDGER_MAX:-20000}"
# The same record of which Antigravity model a coding run was given, with the
# model where the account is: most of such a run's tokens are Claude's, so
# lachesis_report.py cannot tell from them whose code it was.
QUOTA_MODEL_LEDGER="${QUOTA_MODEL_LEDGER:-$HOME/.local/state/archon-cron/run-models.tsv}"

# quota_run_message <args after the workflow name...> — the message of an
# `archon workflow run`, as the CLI stores it: every argument that is neither a
# flag nor a flag's value, joined by spaces.
quota_run_message() {
  local -a words=()
  while [ "$#" -gt 0 ]; do
    if [[ " $WORKFLOW_RUN_VALUE_FLAGS " == *" $1 "* ]]; then
      shift
    elif [[ "$1" != -* ]]; then
      words+=("$1")
    fi
    [ "$#" -eq 0 ] || shift
  done
  printf '%s' "${words[*]}"
}

# quota_record_launch <account> <workflow> <message> — append to the ledger;
# never fails the launch.
quota_record_launch() {
  local msg="${3//[$'\t\n\r']/ }" lines
  {
    mkdir -p "$(dirname "$QUOTA_LEDGER")" \
      && printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$msg" >> "$QUOTA_LEDGER"
    lines=$(wc -l < "$QUOTA_LEDGER")
    if [ "${lines:-0}" -gt "$QUOTA_LEDGER_MAX" ]; then
      tail -n $((QUOTA_LEDGER_MAX / 2)) "$QUOTA_LEDGER" > "$QUOTA_LEDGER.tmp" \
        && mv "$QUOTA_LEDGER.tmp" "$QUOTA_LEDGER"
    fi
  } 2>/dev/null || true
}

# quota_account_of_run <started-epoch> <workflow> <message> — the account the
# ledger says that run used (factory when it says nothing).
quota_account_of_run() {
  [ -r "$QUOTA_LEDGER" ] || { echo factory; return 0; }
  Q_START="$1" Q_WF="$2" Q_MSG="${3//[$'\t\n\r']/ }" awk -F'\t' '
    $3 == ENVIRON["Q_WF"] && $4 == ENVIRON["Q_MSG"] \
      && $1 >= ENVIRON["Q_START"] - 900 && $1 <= ENVIRON["Q_START"] + 120 { a = $2 }
    END { print (a == "" ? "factory" : a) }' "$QUOTA_LEDGER"
}

# quota_pause_until_account <account> — epoch until which <account> is held by
# the newest rate-limit error of a run on it (0 when not held).
quota_pause_until_account() {
  local account="$1" db at msg start wf um until
  db=$(ship_breaker_db)
  [ -r "$db" ] || { echo 0; return 0; }
  while IFS=$'\x1f' read -r at msg start wf um; do
    [[ "$at" =~ ^[0-9]+$ ]] || continue
    [ "$(quota_account_of_run "${start:-0}" "$wf" "$um")" = "$account" ] || continue
    until=$(quota_reset_epoch "$at" "$msg")
    if [ "$until" -gt "$(date +%s)" ]; then echo "$until"; else echo 0; fi
    return 0
  done < <(sqlite3 -readonly -separator $'\x1f' "file:$db?mode=ro" "
    SELECT strftime('%s', e.created_at),
           replace(json_extract(e.data, '\$.error'), char(10), ' '),
           strftime('%s', r.started_at), r.workflow_name,
           replace(replace(r.user_message, char(10), ' '), char(9), ' ')
    FROM remote_agent_workflow_events e
    LEFT JOIN remote_agent_workflow_runs r ON r.id = e.workflow_run_id
    WHERE e.created_at > datetime('now', '-8 days')
      AND e.event_type IN ('node_failed', 'workflow_failed')
      AND e.data LIKE '$USAGE_LIMIT_LIKE'
    ORDER BY e.created_at DESC LIMIT 50;" 2>/dev/null)
  echo 0
}

# quota_route_account <script-name> — with LACHESIS_ROUTE on: the account
# Lachesis route_run names for a run of QUOTA_RUN_KIND (default
# implementation), in QUOTA_ACCOUNT. route_run already weighs every account's
# fuel, pause and pace (and main's share and five-hour pause); the local hold
# for that account is the safety net when fuel is stale. QUOTA_RUN_SIZE, when
# set, goes along as the run's size: route_run offers a model on trial only for
# a sized run. QUOTA_RUN_REPO and QUOTA_RUN_ISSUE, set together, name the
# issue, so a trial that failed on it is redone by a trusted model, and stand
# in for the size: Lachesis then uses the one it has for the issue. An ask with
# either that is refused, or that names an Antigravity model which cannot launch
# here, is asked again without them. Returns 0
# launch, 1 hold (one log line why), 2 route_run could not be read.
quota_route_account() {
  local kind="${QUOTA_RUN_KIND:-implementation}" json via account reason until on
  local -a model_args=()
  local args
  args=$(jq -nc --arg k "$kind" --arg s "${QUOTA_RUN_SIZE:-}" \
    --arg r "${QUOTA_RUN_REPO:-}" --arg i "${QUOTA_RUN_ISSUE:-}" \
    '{kind: $k}
     + (if $s != "" then {size: ($s | tonumber)} else {} end)
     + (if $r != "" and $i != "" then {repo: $r, issue: ($i | tonumber)} else {} end)')
  if ! json=$(lachesis_call route_run "$args" 2>/dev/null) \
      || ! jq -e 'has("via")' <<<"$json" >/dev/null 2>&1; then
    if [ -n "${QUOTA_RUN_SIZE:-}${QUOTA_RUN_ISSUE:-}" ]; then
      echo "$(date -Is) [lachesis-route] $1: route_run gave no answer for a sized $kind — asking without the size"
      QUOTA_RUN_SIZE="" QUOTA_RUN_REPO="" QUOTA_RUN_ISSUE="" quota_route_account "$1"
      return
    fi
    echo "$(date -Is) [lachesis-route] $1: route_run could not be read — using the local rate-limit hold"
    return 2
  fi
  via=$(jq -r '.via // ""' <<<"$json")
  account=$(jq -r '.account // ""' <<<"$json")
  reason=$(jq -r '.reason // ""' <<<"$json")
  # shellcheck source=lib/antigravity.sh
  source "$(dirname "${BASH_SOURCE[0]}")/antigravity.sh"
  # A sized ask may draw a Requesty trial, which nothing here can launch.
  if [ -n "${QUOTA_RUN_SIZE:-}${QUOTA_RUN_ISSUE:-}" ] && [ "$via" != allowance ] \
      && [ "$via" != "$ANTIGRAVITY_PROVIDER_ID" ]; then
    QUOTA_RUN_SIZE="" QUOTA_RUN_REPO="" QUOTA_RUN_ISSUE="" quota_route_account "$1"
    return
  fi
  if [ "$via" = "$ANTIGRAVITY_PROVIDER_ID" ]; then
    # An Antigravity model (lib/antigravity.sh, #358): its tiers go to agy, and
    # any node that pins Claude runs on the factory account, so the factory's
    # hold applies. Coding work is planned and reviewed by Claude, on the
    # account route_run names for it.
    account="${account:-factory}"
    mapfile -t model_args < <(antigravity_model_args "$json" "$kind")
    # The size is what drew a trial. Where agy cannot take it (switch off, the
    # factory account held), the run still goes to a Claude account.
    if [ -n "${QUOTA_RUN_SIZE:-}${QUOTA_RUN_ISSUE:-}" ] && { [ "${#model_args[@]}" -eq 0 ] \
        || [ "$(quota_pause_until_account "$account")" -gt 0 ]; }; then
      echo "$(date -Is) [lachesis-route] $1: Antigravity cannot take this $kind here — asking without the size"
      QUOTA_RUN_SIZE="" QUOTA_RUN_REPO="" QUOTA_RUN_ISSUE="" quota_route_account "$1"
      return
    fi
    if [ "${#model_args[@]}" -eq 0 ]; then
      echo "$(date -Is) [lachesis-route] $1: Lachesis names Antigravity for $kind, but it is off here, the factory does not run as archon, or the model is not usable — no launch"
      return 1
    fi
    on="antigravity/$(jq -r '.model' <<<"$json") on $account"
  elif [ "$via" != allowance ] || [ -z "$account" ]; then
    echo "$(date -Is) [lachesis-route] $1: no Claude account for $kind — ${reason:-route_run named none}"
    return 1
  fi
  case "$account" in
    factory) ;;
    main)
      # shellcheck source=lib/main-account.sh
      source "$(dirname "${BASH_SOURCE[0]}")/main-account.sh"
      if ! main_account_enabled; then
        echo "$(date -Is) [lachesis-route] $1: Lachesis names main for $kind, but the owner's ARCHON_MAIN_ACCOUNT is off — no launch"
        return 1
      fi ;;
    *)
      echo "$(date -Is) [lachesis-route] $1: Lachesis names account '$account', which has no credential here — no launch"
      return 1 ;;
  esac
  until=$(quota_pause_until_account "$account")
  if [ "${until:-0}" -gt 0 ]; then
    echo "$(date -Is) [lachesis-route] $1: Lachesis names ${on:-$account}, but its last run hit the rate limit until $(date -d "@$until" -Is) — no launch"
    return 1
  fi
  QUOTA_ACCOUNT="$account"
  QUOTA_MODEL_ARGS=("${model_args[@]}")
  echo "$(date -Is) [lachesis-route] $1: $kind on ${on:-$account} (${reason})"
  return 0
}

# quota_launch_account <script-name> — the account a launch may use now, in
# QUOTA_ACCOUNT. With the owner's LACHESIS_ROUTE switch on, the one Lachesis
# route_run names (quota_route_account), falling back to the rules below only
# when route_run cannot be read. Otherwise: factory when it is not held; main
# while it is held and the owner's main account is on and within its paced cap
# (lib/main-account.sh). False, with one log line, when nothing may launch.
QUOTA_ACCOUNT=factory
# Extra `archon workflow run` flags for the routed model (lib/antigravity.sh),
# which the archon shim adds to the launch; empty for a Claude route.
QUOTA_MODEL_ARGS=()
quota_launch_account() {
  local until rc
  QUOTA_ACCOUNT=factory
  QUOTA_MODEL_ARGS=()
  # shellcheck source=lib/lachesis.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
  if lachesis_route_enabled; then
    rc=0; quota_route_account "$1" || rc=$?
    [ "$rc" = 2 ] || return "$rc"
    QUOTA_ACCOUNT=factory
  fi
  until=$(quota_pause_until)
  [ "${until:-0}" -gt 0 ] || return 0
  # shellcheck source=lib/main-account.sh
  source "$(dirname "${BASH_SOURCE[0]}")/main-account.sh"
  if main_account_may_launch "$1"; then
    QUOTA_ACCOUNT=main
    return 0
  fi
  echo "$(date -Is) [quota-pause] $1: Claude rate limit in effect until $(date -d "@$until" -Is) — no archon launches"
  return 1
}

# quota_may_launch <script-name> — false (and one log line) while held and
# main may not take the launch either.
quota_may_launch() {
  quota_launch_account "$1"
}
