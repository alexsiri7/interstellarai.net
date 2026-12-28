#!/usr/bin/env bash
# Google Antigravity (the agy CLI) as a second capacity source for the factory
# (#358). The engine side is the provider plugin alexsiri7/Archon
# plugins/provider-antigravity (alexsiri7/Archon#9), installed from its release
# like the forge plugin. This file holds the factory side:
#
#   antigravity_daily               once a day from pipeline-health: make sure the
#                                   plugin is installed for the factory's engine,
#                                   then probe the factory user's agy login with a
#                                   real request (`agy models`), alerting like
#                                   claude-auth.sh: one ntfy a day and one
#                                   human-needed issue, closed on recovery.
#   antigravity_quota_report        every ANTIGRAVITY_QUOTA_INTERVAL (4 h) from
#                                   pipeline-health: read the plan's quota with
#                                   `agy -p /usage --output-format json` (no
#                                   model call, 0 tokens) and report each model
#                                   group's weekly and five-hour limits to
#                                   Lachesis (report_antigravity_fuel), which
#                                   stops routing a group near its floor. The
#                                   owner chose this scripted read on 2026-12-06,
#                                   knowing Google's forum staff call headless
#                                   /usage unsupported on consumer plans; agy's
#                                   OAuth token is never read.
#   antigravity_model_args <json>   from a Lachesis route_run answer: the
#                                   `archon workflow run` flags that put the run's
#                                   small/medium/large tiers on Antigravity, when
#                                   route_run names an Antigravity model; nothing
#                                   otherwise. The archon shim adds them to the
#                                   launch.
#
# Off unless the owner turns it on, outside this repo so archon cannot (same
# shape as lib/lachesis.sh's switches):
#   $ANTIGRAVITY_FLAG (default ~/.config/archon-cron/antigravity), one line
#   ANTIGRAVITY=on
#
# Even on, it routes nothing until two owner steps are done: agy installed and
# logged in for the factory user (`antigravity_login_cmd` says how), and Lachesis
# able to name an Antigravity model (alexsiri7/lachesis#468). The owner accepted
# Google's stated risk of consumer-plan enforcement on 2026-11-28 (#358).
#
# Callers provide log() and notify().

[ -n "${_ARCHON_ANTIGRAVITY_SH:-}" ] && return 0
_ARCHON_ANTIGRAVITY_SH=1

# shellcheck source=lib/human-labels.sh
source "$(dirname "${BASH_SOURCE[0]}")/human-labels.sh"
# shellcheck source=lib/run-as.sh
source "$(dirname "${BASH_SOURCE[0]}")/run-as.sh"
# shellcheck source=lib/lachesis.sh
source "$(dirname "${BASH_SOURCE[0]}")/lachesis.sh"
# shellcheck source=lib/ship-breaker.sh
source "$(dirname "${BASH_SOURCE[0]}")/ship-breaker.sh"

ANTIGRAVITY_FLAG="${ANTIGRAVITY_FLAG:-$HOME/.config/archon-cron/antigravity}"
antigravity_enabled() { lachesis_flag_on "$ANTIGRAVITY_FLAG" ANTIGRAVITY; }

ANTIGRAVITY_PLUGIN="${ANTIGRAVITY_PLUGIN:-alexsiri7/Archon/plugins/provider-antigravity@provider-antigravity-v0.2.0}"
ANTIGRAVITY_PROVIDER_ID=antigravity
ANTIGRAVITY_STATE_DIR="${ANTIGRAVITY_STATE_DIR:-$HOME/.archon/pipeline-health-state/antigravity}"
ANTIGRAVITY_ISSUE_REPO="${ANTIGRAVITY_ISSUE_REPO:-alexsiri7/interstellarai.net}"
ANTIGRAVITY_PROBE_TIMEOUT="${ANTIGRAVITY_PROBE_TIMEOUT:-60}"
ANTIGRAVITY_AS_USER="${ARCHON_AS_USER:-archon}"
ANTIGRAVITY_AS_HOME="${ARCHON_HOME_DIR:-/mnt/ext-fast/archon-home}"
# The archon user's own PATH: agy installs into ~/.local/bin.
ANTIGRAVITY_AS_PATH="${ANTIGRAVITY_AS_PATH:-$ANTIGRAVITY_AS_HOME/.local/bin:$ANTIGRAVITY_AS_HOME/.bun/bin:/usr/local/bin:/usr/bin:/bin}"

# antigravity_as_factory <cmd...> — run a command as the user whose engine runs
# the factory: under ARCHON_RUN_AS=archon the archon user, with no_new_privs and
# a fresh environment (the same shape archon-update.sh uses for plugin installs,
# since the archon-as-archon wrapper has no verb for it); otherwise the caller.
antigravity_as_factory() {
  if runas_archon; then
    sudo -n -u "$ANTIGRAVITY_AS_USER" setpriv --no-new-privs -- env -i \
      HOME="$ANTIGRAVITY_AS_HOME" USER="$ANTIGRAVITY_AS_USER" LOGNAME="$ANTIGRAVITY_AS_USER" \
      LANG=C.UTF-8 PATH="$ANTIGRAVITY_AS_PATH" "$@"
  else
    "$@"
  fi
}

antigravity_account() { if runas_archon; then echo "$ANTIGRAVITY_AS_USER"; else id -un; fi; }

antigravity_login_cmd() {
  if runas_archon; then
    echo "sudo -u $ANTIGRAVITY_AS_USER env HOME=$ANTIGRAVITY_AS_HOME PATH=$ANTIGRAVITY_AS_PATH agy   # install agy for that user first if missing; sign in when it asks"
  else
    echo "agy   # sign in when it asks"
  fi
}

# antigravity_plugin_ready — whether antigravity_plugin_ensure has seen the
# pinned version installed. Coding work needs it: a plugin before 0.2.0 cannot
# run the implement step, which returns structured output.
antigravity_plugin_ready() {
  [ "$(cat "$ANTIGRAVITY_STATE_DIR/plugin-ready" 2>/dev/null)" = "$ANTIGRAVITY_PLUGIN" ]
}

# antigravity_plugin_ensure — install the pinned provider plugin for the
# factory's engine when it is missing, and update it when another version is
# there. 0 installed or already there, 1 not (logged).
# An engine older than the plugin's compatibility refuses the install until
# archon-update moves it on, so a first failure is only logged; one still
# failing on a later day sends an ntfy each day until the install succeeds.
antigravity_plugin_ensure() {
  local list line out since verb=add failing="$ANTIGRAVITY_STATE_DIR/plugin.failing"
  antigravity_plugin_ready && return 0
  # `plugin list` prints "<id>  <kind>  <tag>  <commit>  archon <range>"; `plugin
  # add` refuses an id that is installed, whatever its version.
  list=$(antigravity_as_factory timeout 60 archon plugin list 2>/dev/null) || list=""
  line=$(grep -F "${ANTIGRAVITY_PLUGIN%@*} " <<<"$list") || line=""
  [ -z "$line" ] || verb=update
  mkdir -p "$ANTIGRAVITY_STATE_DIR"
  if [[ " $line " == *" ${ANTIGRAVITY_PLUGIN##*@} "* ]]; then
    rm -f "$failing"
    echo "$ANTIGRAVITY_PLUGIN" > "$ANTIGRAVITY_STATE_DIR/plugin-ready"
    return 0
  fi
  if out=$(antigravity_as_factory timeout 300 archon plugin "$verb" "$ANTIGRAVITY_PLUGIN" 2>&1); then
    log "antigravity: installed $ANTIGRAVITY_PLUGIN for $(antigravity_account)"
    rm -f "$failing"
    echo "$ANTIGRAVITY_PLUGIN" > "$ANTIGRAVITY_STATE_DIR/plugin-ready"
    return 0
  fi
  out=$(printf '%s\n' "$out" | tail -1)
  log "antigravity: plugin install not done yet: $out"
  [ -s "$failing" ] || date +%F > "$failing"
  since=$(cat "$failing")
  [ "$since" = "$(date +%F)" ] && return 1
  notify "Antigravity plugin not installed" "$ANTIGRAVITY_PLUGIN has failed to install for $(antigravity_account) since $since: $out" default warning
  return 1
}

# Echoes the probe's last output line; non-zero when agy is missing or rejects
# the login. `agy models` fetches the model list with the stored login, so it
# fails the way a run would.
antigravity_probe() {
  local out rc
  out=$(antigravity_as_factory timeout "$ANTIGRAVITY_PROBE_TIMEOUT" agy models </dev/null 2>&1)
  rc=$?
  [ "$rc" -eq 124 ] && out="probe timed out after ${ANTIGRAVITY_PROBE_TIMEOUT}s"
  [ "$rc" -eq 127 ] && out="agy is not installed for $(antigravity_account)"
  printf '%s\n' "$out" | tail -1
  return "$rc"
}

antigravity_issue_title() { echo "Antigravity login failing: $(antigravity_account)"; }

antigravity_find_issue() {
  local title list
  title=$(antigravity_issue_title)
  list=$(gh issue list --repo "$ANTIGRAVITY_ISSUE_REPO" --state open --label "$HUMAN_NEEDED_LABEL" \
    --limit 100 --json number,title 2>/dev/null) || return 1
  jq -r --arg t "$title" 'map(select(.title == $t)) | .[0].number // empty' <<<"$list"
}

antigravity_failed() {
  local detail="$1" public today issue first_today=1
  local failing="$ANTIGRAVITY_STATE_DIR/login.failing" alerted="$ANTIGRAVITY_STATE_DIR/login.alerted"
  today=$(date +%F)
  mkdir -p "$ANTIGRAVITY_STATE_DIR"
  touch "$failing"
  log "antigravity: $(antigravity_account) failed the login probe: $detail"
  public=$(ship_breaker_redact_public <<<"$detail")
  [ "$(cat "$alerted" 2>/dev/null)" = "$today" ] && first_today=0

  if issue=$(antigravity_find_issue); then
    if [ -z "$issue" ]; then
      gh label create --repo "$ANTIGRAVITY_ISSUE_REPO" "$HUMAN_NEEDED_LABEL" \
        --color D93F0B --description "Needs a human — not picked up by archon" >/dev/null 2>&1 || true
      if gh issue create --repo "$ANTIGRAVITY_ISSUE_REPO" --label "$HUMAN_NEEDED_LABEL" \
          --title "$(antigravity_issue_title)" --body "$(cat <<EOF
The factory user's Google Antigravity login (\`agy\`, for $(antigravity_account)) fails a real request, so no run can go to Antigravity:

\`\`\`
$public
\`\`\`

Sign in again (only the owner can):

\`\`\`
$(antigravity_login_cmd)
\`\`\`

If the error says the service was disabled for a Terms of Service violation, Google has suspended Antigravity on this account (the risk accepted in #358): say so here rather than signing in again.

Auto-filed by \`ops/cron/lib/antigravity.sh\`. Claude keeps doing the work meanwhile. This issue is closed automatically once the probe passes again.

<!-- lachesis:automated -->
EOF
)" >/dev/null 2>&1; then
        log "antigravity: opened tracking issue"
      else
        log "antigravity: WARNING: could not open tracking issue"
      fi
    elif [ "$first_today" -eq 1 ]; then
      gh issue comment "$issue" --repo "$ANTIGRAVITY_ISSUE_REPO" \
        --body "Still failing on $today: \`$public\`

<!-- lachesis:automated -->" >/dev/null 2>&1 || true
    fi
  else
    log "antigravity: WARNING: could not list issues on $ANTIGRAVITY_ISSUE_REPO"
  fi

  [ "$first_today" -eq 1 ] || return 0
  notify "Antigravity login failing" "$(antigravity_account): $detail
Sign in: $(antigravity_login_cmd)" default key
  echo "$today" > "$alerted"
}

antigravity_recovered() {
  local failing="$ANTIGRAVITY_STATE_DIR/login.failing" issue
  [ -f "$failing" ] || return 0
  if ! issue=$(antigravity_find_issue); then
    log "antigravity: WARNING: could not list issues on $ANTIGRAVITY_ISSUE_REPO (recovery check)"
    return 0
  fi
  if [ -n "$issue" ] && ! gh issue close "$issue" --repo "$ANTIGRAVITY_ISSUE_REPO" \
      --comment "The login probe passes again on $(date +%F); closing.

<!-- lachesis:automated -->" >/dev/null 2>&1; then
    log "antigravity: WARNING: could not close tracking issue #$issue"
    return 0
  fi
  rm -f "$failing" "$ANTIGRAVITY_STATE_DIR/login.alerted"
  log "antigravity: login recovered"
}

# antigravity_daily — once per day (stamp file); never fails the caller.
antigravity_daily() {
  local stamp="$ANTIGRAVITY_STATE_DIR/last-check" today detail
  antigravity_enabled || return 0
  today=$(date +%F)
  # Outside the daily stamp: a newly pinned version goes in at the next tick.
  antigravity_plugin_ensure || true
  [ "$(cat "$stamp" 2>/dev/null)" = "$today" ] && return 0
  mkdir -p "$ANTIGRAVITY_STATE_DIR"
  if detail=$(antigravity_probe); then
    log "antigravity: $(antigravity_account) login ok"
    antigravity_recovered
  else
    antigravity_failed "${detail:-probe failed}"
  fi
  echo "$today" > "$stamp"
  return 0
}

ANTIGRAVITY_QUOTA_INTERVAL="${ANTIGRAVITY_QUOTA_INTERVAL:-14400}"

# antigravity_quota_buckets — read /usage as the factory user and print the
# report_antigravity_fuel arguments ({"buckets": [...]}); non-zero with the
# reason on stdout when agy fails or its answer has no buckets.
antigravity_quota_buckets() {
  local out rc args
  out=$(antigravity_as_factory timeout "$ANTIGRAVITY_PROBE_TIMEOUT" \
    agy -p /usage --output-format json </dev/null 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && out="timed out after ${ANTIGRAVITY_PROBE_TIMEOUT}s"
    printf '%s\n' "$out" | tail -1
    return 1
  fi
  args=$(jq -c '{buckets: [.command.data.groups[]? as $g | $g.buckets[]?
      | select(.window == "weekly" or .window == "5h")
      | select((.remaining_fraction | type) == "number" and (.reset_time | type) == "string")
      | {group: $g.name, window, resets_at: .reset_time,
         remaining_percent: ((.remaining_fraction * 1000 | round) / 10)}]}' \
    <<<"$out" 2>/dev/null)
  if [ -z "$args" ] || [ "$(jq '.buckets | length' <<<"$args")" -eq 0 ]; then
    echo "agy /usage gave no quota buckets"
    return 1
  fi
  printf '%s\n' "$args"
}

# antigravity_quota_report — at most every ANTIGRAVITY_QUOTA_INTERVAL seconds
# (stamp file), only with the switch on; never fails the caller. A failure is
# logged and retried next interval: the daily login probe owns alerting.
antigravity_quota_report() {
  local stamp="$ANTIGRAVITY_STATE_DIR/quota-reported" now last args out
  antigravity_enabled || return 0
  now=$(date +%s)
  last=$(cat "$stamp" 2>/dev/null || true)
  if [[ "$last" =~ ^[0-9]+$ ]] && [ $((now - last)) -lt "$ANTIGRAVITY_QUOTA_INTERVAL" ]; then
    return 0
  fi
  mkdir -p "$ANTIGRAVITY_STATE_DIR"
  echo "$now" > "$stamp"
  if ! args=$(antigravity_quota_buckets); then
    log "antigravity: quota read failed: ${args:-unknown}"
    return 0
  fi
  if out=$(lachesis_call report_antigravity_fuel "$args" 2>&1); then
    log "antigravity: quota reported: $(jq -r '[.buckets[] | "\(.group) \(.window) \(.remaining_percent)%"] | join(", ")' <<<"$args")"
  else
    log "antigravity: report_antigravity_fuel failed: $(printf '%s' "$out" | tail -1)"
  fi
  return 0
}

# antigravity_model_args <route_run json> [kind] — print one flag per line for
# `archon workflow run` when route_run names an Antigravity model
# (via "antigravity"); print nothing for any other route. Coding work (kind
# implementation) binds only the implement step's @implementer alias: the plan,
# the review and every other step stay on Claude, so no model reviews code
# written by itself (the owner's rule, 2026-12-28). It also needs the pinned
# plugin (antigravity_plugin_ready). Any other kind binds every tier. The model must look
# like an agy model id, so an unexpected value never reaches the command line.
# Only under ARCHON_RUN_AS=archon: the archon shim is what puts these flags on
# every launch, and agy is logged in for the archon user only.
antigravity_model_args() {
  local via model tier
  antigravity_enabled && runas_archon || return 0
  via=$(jq -r '.via // empty' <<<"$1" 2>/dev/null) || return 0
  [ "$via" = "$ANTIGRAVITY_PROVIDER_ID" ] || return 0
  model=$(jq -r '.model // empty' <<<"$1" 2>/dev/null)
  [[ "$model" =~ ^[a-z0-9][a-z0-9.-]{0,63}$ ]] || return 0
  if [ "${2:-}" = implementation ]; then
    antigravity_plugin_ready || return 0
    printf '%s\n' --model "@implementer=$ANTIGRAVITY_PROVIDER_ID/$model"
    return 0
  fi
  for tier in small medium large; do
    printf '%s\n' --model "$tier=$ANTIGRAVITY_PROVIDER_ID/$model"
  done
}
