#!/usr/bin/env bash
# sweep-audits.sh — nightly codebase audit, the one Lachesis plans.
#
# Asks Lachesis which audit is due (next_issue's `audit` offer: repo, kind,
# capability, model, already checked against its pace and budget), runs the
# archon workflow for that kind in the repo's clone, and reports the run with
# report_audit_run: outcome (clean, findings when it filed an issue or opened
# a PR, failed), the issues it filed, its tokens and the model that ran it. A
# failed run is reported too, with the issues it filed, so Lachesis keeps it due.
# Nothing offered: nothing runs.
#
# Up to SWEEP_MAX_AUDITS (default 3) audits run per night, one after another,
# while the quota gate allows and within SWEEP_DEADLINE_HOURS (default 5); the
# loop stops at the first failure, since a failed audit stays due.
#
# With --spare (every 30 minutes) it runs at most one audit, and only while
# the Claude account the audit would run on (Lachesis route_run's,
# lib/quota-pause.sh) has fuel to spare: read_fuel shows its use at least
# SWEEP_SPARE_PERCENT (default 15, about a day's share of the week) of the
# allowance below the pace for today. It starts nothing unless the factory runs
# as archon (lib/run-as.sh), where that account is the one used, nor within
# SWEEP_SPARE_RETRY_HOURS (default 12) of a sweep that failed or left its
# audit due, so one audit is not run all day. One sweep runs at a time: a
# spare one gives way at once, the nightly one waits up to an hour, then skips
# the night.
#
# Five kinds have a workflow (audit_spec). The requirements kind's is the
# override shipped in ops/host/archon-user/workflows/archon-requirements-audit.yaml,
# which picks its specification itself and ignores the prompt. The security kind's
# is the shipped override archon-security-audit.yaml, so a repo that is not private
# never gets an unfixed finding's location or exploit detail in a public issue (#487).
# The tests kind's is the shipped override archon-test-audit.yaml. Both file what they
# found even when a later step fails (#591).
# When the offer is another kind, the sweep runs the oldest due workflow-backed
# audit from read_audit_history instead, in a repo with no open audit issue, so an
# unrunnable kind never stalls it. An audit Lachesis names a non-Claude model
# for is not run: every audit workflow's nodes are pinned to Claude.
#
# An audit whose workflow fails at the same node in two consecutive runs is
# held in $STATE_DIR/held/<repo>-<kind>[-<capability>] (one ntfy says so). The
# sweep passes over it as it does over a kind no workflow runs, and runs it
# again once that file is removed (#352).
#
# Before the workflow runs, a Claude account (CLAUDE_ACCOUNTS, alternating by
# day) is probed with a real request; a failing account is reported through
# lib/claude-auth.sh and the next one is tried. Every sweep that gets as far as
# an audit to run records its outcome in $STATE_DIR/last-sweep for
# ops/bin/pipeline-status.
#
# Ported from archon/scripts/poll-sweep.sh. Matches the style of the other
# ops/cron scripts (log/notify helpers, lib/secrets.sh, SCRIPT_DIR, STATE_DIR).
#
# Crontab:
#   0 2 * * * <repo>/ops/cron/sweep-audits.sh >> ~/.local/state/archon-cron/logs/sweep-audits.log 2>&1
#   15,45 * * * * <repo>/ops/cron/sweep-audits.sh --spare >> ~/.local/state/archon-cron/logs/sweep-audits-spare.log 2>&1

set -uo pipefail

export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="$HOME/.archon/sweep-state"

SPARE=0 sweep_job=sweep-audits lock_wait=3600
case "${1:-}" in
  "") ;;
  --spare) SPARE=1 sweep_job=sweep-audits-spare lock_wait=0 ;;
  *) echo "usage: sweep-audits.sh [--spare]" >&2; exit 2 ;;
esac

# One sweep at a time, nightly or spare. Taken before anything is read, so the
# run-as mode and the quota gate below are current when the wait ends. The
# descriptor is closed for the archon runs (9>&-), so a process they leave behind
# cannot keep the lock.
mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/sweep.flock"
if ! flock -w "$lock_wait" 9; then
  echo "$(date -Is) [sweep-audits] another sweep is still running — nothing started"
  exit 0
fi

# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/lachesis.sh
source "$SCRIPT_DIR/lib/lachesis.sh"
# shellcheck source=lib/gh-factory.sh
source "$SCRIPT_DIR/lib/gh-factory.sh"
# shellcheck source=lib/throttle.sh
source "$SCRIPT_DIR/lib/throttle.sh"
should_tick "$sweep_job" || exit 0
runas_may_launch "sweep-audits" || exit 0
# Only the archon shim launches on the account Lachesis names; as asiri the audit
# would spend a login whose fuel nobody checked.
if [ "$SPARE" = 1 ] && ! runas_archon; then
  echo "$(date -Is) [sweep-audits] spare sweep: only while the factory runs as archon (ARCHON_RUN_AS=$ARCHON_RUN_AS) — nothing started"
  exit 0
fi
# shellcheck source=lib/ship-breaker.sh
source "$SCRIPT_DIR/lib/ship-breaker.sh"
# shellcheck source=lib/quota-pause.sh
source "$SCRIPT_DIR/lib/quota-pause.sh"
# Every sweep is an archon run: none while the Claude account is rate limited.
# A spare one asks as the audit it is, since spare_fuel judges the account named.
[ "$SPARE" = 0 ] || export QUOTA_RUN_KIND=audit
quota_may_launch "sweep-audits" || exit 0
# shellcheck source=lib/claude-auth.sh
source "$SCRIPT_DIR/lib/claude-auth.sh"
# shellcheck source=lib/human-labels.sh
source "$SCRIPT_DIR/lib/human-labels.sh"
# shellcheck source=lib/trust.sh
source "$SCRIPT_DIR/lib/trust.sh"
BASE_DIR="/mnt/ext-fast"
LOG_DIR="$HOME/.archon/logs/sweep"

# NTFY_TOPIC from Doppler (lib/secrets.sh). Fail loud if unset. CLAUDE_ACCOUNTS
# there overrides lib/claude-auth.sh's default.
# shellcheck source=lib/secrets.sh
source "$SCRIPT_DIR/lib/secrets.sh"
# shellcheck source=lib/ntfy.sh
source "$SCRIPT_DIR/lib/ntfy.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
secrets_load NTFY_TOPIC CLAUDE_ACCOUNTS
: "${NTFY_TOPIC:?NTFY_TOPIC not set — add it to Doppler factory/prd}"
LOG_PREFIX="[sweep-audits]"

export ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1

HOLD_DIR="$STATE_DIR/held" STREAK_DIR="$STATE_DIR/failures"
mkdir -p "$STATE_DIR" "$LOG_DIR" "$HOLD_DIR" "$STREAK_DIR"

log() { echo "$(date -Is) $LOG_PREFIX $*"; }

notify() { ntfy_alert "$@" || true; }

# Args: outcome (ok|failed), reason (empty when ok), account dir. A failure holds
# spare sweeps back ($STATE_DIR/spare-held), as report_audit does for an audit
# that ran but stays due.
record_sweep() {
  [ "$1" = ok ] || touch "$STATE_DIR/spare-held"
  printf 'last_run=%s\noutcome=%s\nreason=%s\nsweep=%s\nrepo=%s\naccount=%s\n' \
    "$(date +%s)" "$1" "$2" "$sweep_name" "$repo_name" "$3" > "$STATE_DIR/last-sweep"
  log "summary: outcome=$1${2:+ ($2)} sweep=$sweep_name repo=$repo_name account=${3:-none}"
}

# audit_spec <kind> — sets workflow, prompt, issue_label (the label the
# workflow files its disagreement issues under, empty when it files none) and
# group_title_prefix (the title prefix of the one grouped issue the workflow
# edits instead of labelling per-finding, empty when it has none) for a
# Lachesis audit kind. Fails for a kind no workflow here runs.
audit_spec() {
  group_title_prefix=""
  case "$1" in
    architecture)
      workflow=archon-architect-sweep issue_label=""
      prompt="Analyze the codebase architecture — identify complexity hotspots, unnecessary abstractions, and opportunities for simplification" ;;
    security)
      workflow=archon-security-audit issue_label=$SECURITY_FINDING_LABEL
      prompt="Perform a deep security and privacy audit of the entire codebase — check OWASP top 10, auth, data privacy, dependencies, and business logic" ;;
    tests)
      workflow=archon-test-audit issue_label=test-audit
      prompt="Audit test coverage and stability — fix flaky tests, add tests for critical uncovered code paths, improve test quality" ;;
    clean-code)
      workflow=archon-clean-code-audit issue_label=clean-code
      prompt="Audit the codebase against Robert C. Martin's Clean Code standards — above all, keep business rules apart from I/O, frameworks and delivery — and file one issue per coherent refactor" ;;
    requirements)
      workflow=archon-requirements-audit issue_label=$REQUIREMENTS_GAP_LABEL
      group_title_prefix="Write down the existing behaviour no requirement describes"
      prompt="Audit the requirements against the code — read the specification from openspec/specs/ where it exists, else requirements/requirements.yaml; first recheck the open requirements-gap issues, closing each one the current code or specification settles with its evidence and updating the ones that changed; file a requirements-gap issue for each disagreement between the app and the specification, saying what the app does, what the specification says and which side to change; and add behaviour no requirement describes to the project's one open 'Write down the existing behaviour no requirement describes' issue (enhancement, not requirements-gap)" ;;
    *) return 1 ;;
  esac
}

# audit_key <repo> <kind> <capability> — the audit's file name in $HOLD_DIR and
# $STREAK_DIR.
audit_key() { echo "${1//\//_}-$2${3:+-$3}"; }

# audit_shaped <repo> <capability> — the repo is one owner/name and the
# capability empty or one specs/ directory name. Lachesis's repo and capability
# go into GitHub API paths, clone paths, file names and the audit's prompt, so
# an answer of any other shape is unreadable.
audit_shaped() {
  local segment='[A-Za-z0-9_-][A-Za-z0-9._-]*'
  [[ "$1" =~ ^$segment/$segment$ ]] && [[ -z "$2" || "$2" =~ ^$segment$ ]]
}
audit_held() { [ -f "$HOLD_DIR/$(audit_key "$@")" ]; }

# audit_listed <owner/repo> — the repo is one of the factory's projects
# (archon-projects.txt, or the owner's $ARCHON_PROJECTS_FILE override). An
# unlisted repo is paused or not the factory's, so its audits are passed over
# like held ones: issue pickup and PR maintenance already skip it, and an audit
# there would open PRs and issues nothing else picks up.
SWEEP_PROJECTS=()
load_archon_projects SWEEP_PROJECTS
audit_listed() {
  local p name="${1##*/}"
  for p in "${SWEEP_PROJECTS[@]}"; do [ "$p" = "$name" ] && return 0; done
  return 1
}

# record_failure — after a failed workflow run: the second consecutive failure
# of this audit at the same node holds it (and ends the streak, so a released
# audit gets two runs again); any other failure starts its streak. A failure
# that names no node (the CLI failed before any node ran) ends the streak: its
# cause cannot be compared.
record_failure() {
  local key sig
  key=$(audit_key "$repo" "$kind" "$capability")
  sig=$(grep -m1 -oE '\[[A-Za-z0-9_-]+\] Failed:' "$logfile" | sed -E 's/^\[(.*)\] Failed:$/\1/')
  if [ -z "$sig" ]; then
    rm -f "$STREAK_DIR/$key"
  elif [ "$(cat "$STREAK_DIR/$key" 2>/dev/null)" != "$sig" ]; then
    if ! echo "$sig" > "$STREAK_DIR/$key"; then
      log "ERROR: could not record $sweep_name's failure streak in $STREAK_DIR/$key — it cannot be held"
      notify "Sweep streak failed: $repo_name" "$sweep_name failed at $sig, but $STREAK_DIR/$key could not be written, so it will not be held however often it fails" high warning
    fi
  elif printf 'signature=%s\nheld_at=%s\nlog=%s\n' "$sig" "$(date -Is)" "$logfile" > "$HOLD_DIR/$key"; then
    rm -f "$STREAK_DIR/$key"
    log "$sweep_name on $repo_name failed at $sig twice running — held ($HOLD_DIR/$key)"
    notify "Sweep held: $repo_name" "$sweep_name failed at $sig twice running; it is not run again until the cause is fixed and $HOLD_DIR/$key is removed" high x
  else
    log "ERROR: $sweep_name on $repo_name failed at $sig twice running, but $HOLD_DIR/$key could not be written — not held"
    notify "Sweep hold failed: $repo_name" "$sweep_name failed at $sig twice running, but $HOLD_DIR/$key could not be written, so it will run again" high warning
  fi
}

# choose_audit — the audit to run as one JSON object {repo, kind, capability,
# model, source: offered|fallback}. Returns 0 with one chosen, 3 when there is
# nothing to run, 2 when Lachesis could not be read or answered something
# unreadable (the reason logged).
choose_audit() {
  local offer offered history candidates candidate
  if ! offer=$(lachesis_call next_issue '{}'); then
    log "Lachesis next_issue could not be read" >&2
    return 2
  fi
  if ! offered=$(jq -r '.audit | if . == null then "none" elif type == "object" then "offer"
      else error("audit is not an object") end' <<<"$offer" 2>&1); then
    log "Lachesis next_issue answered something unreadable: $offered" >&2
    return 2
  fi
  if [ "$offered" = none ]; then
    log "nothing offered ($(jq -r '.reason // "no audit in the offer"' <<<"$offer"))" >&2
    return 3
  fi
  local repo kind capability
  repo=$(jq -r '.audit.repo' <<<"$offer")
  kind=$(jq -r '.audit.kind // ""' <<<"$offer")
  capability=$(jq -r '.audit.capability // ""' <<<"$offer")
  if ! audit_shaped "$repo" "$capability"; then
    log "Lachesis next_issue offers an audit of repo '$repo', capability '$capability' — not an owner/name and a specs/ directory name" >&2
    return 2
  fi
  if ! audit_spec "$kind"; then
    log "Lachesis offers a $kind audit, which no workflow here runs — falling back to the oldest due one that does" >&2
  elif ! audit_listed "$repo"; then
    log "Lachesis offers the $kind audit of $repo, which is not in the factory's project list (paused or not the factory's) — falling back to the oldest due one in a listed repo" >&2
  elif audit_held "$repo" "$kind" "$capability"; then
    log "Lachesis offers the $kind audit of $repo, held after failing the same way twice ($HOLD_DIR/$(audit_key "$repo" "$kind" "$capability"); remove it once the cause is fixed) — falling back to the oldest due one that is not held" >&2
  else
    jq -c '.audit | {repo, kind, capability, model, source: "offered"}' <<<"$offer"
    return 0
  fi
  if ! history=$(lachesis_call read_audit_history '{}'); then
    log "Lachesis read_audit_history could not be read" >&2
    return 2
  fi
  # Every due audit in a repo with no open audit issue, never-run first, then
  # oldest run first.
  if ! candidates=$(jq -c '
      [ .model as $m | .repos[] | select(.open_audit == null) | .repo as $repo
        | .audits[] | select(.due)
        | {repo: $repo, kind, capability, model: $m, source: "fallback",
           last: (.last_run.finished_at // "")} ]
      | sort_by(.last) | .[] | del(.last)' <<<"$history" 2>&1); then
    log "Lachesis read_audit_history answered something unreadable: $candidates" >&2
    return 2
  fi
  while IFS= read -r candidate; do
    if [ -n "$candidate" ] && ! audit_shaped "$(jq -r .repo <<<"$candidate")" \
        "$(jq -r '.capability // ""' <<<"$candidate")"; then
      log "Lachesis read_audit_history names a due audit not of an owner/name repo and a specs/ directory capability: $candidate" >&2
      return 2
    fi
    if [ -n "$candidate" ] && audit_spec "$(jq -r .kind <<<"$candidate")" \
        && audit_listed "$(jq -r .repo <<<"$candidate")" \
        && ! audit_held "$(jq -r .repo <<<"$candidate")" "$(jq -r .kind <<<"$candidate")" \
          "$(jq -r '.capability // ""' <<<"$candidate")"; then
      echo "$candidate"
      return 0
    fi
  done <<<"$candidates"
  log "no due audit has a workflow here and is not held — nothing to run" >&2
  return 3
}

# sweep_once — choose one audit, run it and report it. Returns 0 when an audit ran
# and was reported clean or findings, 3 when there is nothing (more) to run, 4
# when the audit ran but was reported failed (it stays due, so the night ends
# rather than retrying it), and 1 when the sweep itself failed (exit 1).
sweep_once() {
  rc=0; audit=$(choose_audit) || rc=$?
  case "$rc" in
    0) ;;
    3) return 3 ;;
    *)
      sweep_name=- repo_name=-
      notify "Sweep failed" "Lachesis could not be read — no audit run" high x
      record_sweep failed lachesis ""
      return 1 ;;
  esac
  repo=$(jq -r .repo <<<"$audit")
  kind=$(jq -r .kind <<<"$audit")
  capability=$(jq -r '.capability // ""' <<<"$audit")
  model=$(jq -r '.model // ""' <<<"$audit")
  repo_name=$(basename "$repo")
  audit_spec "$kind"
  sweep_name="${workflow#archon-}"
  [ -n "$capability" ] && prompt+=" Focus this audit on the $capability capability (specs/$capability/)."

  log "=== sweep: $sweep_name on $repo_name (Lachesis: $kind${capability:+/$capability}, model $model, $(jq -r .source <<<"$audit")) ==="

  if [[ "${model,,}" != *claude* ]]; then
    log "Lachesis names ${model:-no model} for audits; no workflow here runs it — not run"
    return 3
  fi

  # read_findings <since-iso> — sets issues (a JSON array of numbers) and prs
  # (a count) to what the run launched at since_epoch filed. Its PR is the one
  # on its own branch, archon/task-<workflow>-<launch ms>; its issues are the
  # ones the factory login opened since then under its workflow's issue_label,
  # plus — for a kind with a group_title_prefix — the one grouped issue the
  # run created or added items to (it carries no distinct label, so it is
  # matched by title prefix and counted when either it was created since
  # since_iso, or the run's own login left its "Added <k> items..." comment on
  # it since then — not merely touched, e.g. by the factory picking it up).
  # Queries the repository named by $local_path's origin (falling back to $repo
  # when origin is not a plain https://github.com URL) so a moved repository
  # reads from its real owner while Lachesis keeps the registered name. Fails
  # when GitHub could not be read.
  read_findings() {
    local since_iso="$1" gh_repo pulls login listing group_issues="[]"
    gh_repo=$(github_repo_of "$local_path") || gh_repo="$repo"
    pulls=$(gh_factory_gh_for "$gh_repo" api "repos/$gh_repo/pulls?state=all&sort=created&direction=desc&per_page=100") || return 1
    prs=$(jq --arg p "archon/task-$workflow-" --argjson ms "$(( since_epoch * 1000 ))" \
      '[.[].head.ref | select(startswith($p)) | ltrimstr($p) | select((tonumber? // 0) >= $ms)] | length' \
      <<<"$pulls") || return 1
    issues="[]"
    [ -n "$issue_label" ] || [ -n "$group_title_prefix" ] || return 0
    login=$(gh_factory_creator_login) && [ -n "$login" ] || return 1
    if [ -n "$issue_label" ]; then
      listing=$(gh_factory_gh_for "$gh_repo" api "repos/$gh_repo/issues?creator=$login&labels=$issue_label&state=all&since=$since_iso&per_page=100") || return 1
      issues=$(jq -c --arg s "$since_iso" \
        '[.[] | select((has("pull_request") | not) and .created_at >= $s) | .number]' <<<"$listing") || return 1
    fi
    if [ -n "$group_title_prefix" ]; then
      listing=$(gh_factory_gh_for "$gh_repo" api "repos/$gh_repo/issues?creator=$login&state=all&since=$since_iso&per_page=100") || return 1
      local candidates n comments
      candidates=$(jq -c --arg prefix "$group_title_prefix" \
        '[.[] | select((has("pull_request") | not) and ((.title // "") | startswith($prefix)))]' <<<"$listing") || return 1
      group_issues=$(jq -c --arg s "$since_iso" \
        '[.[] | select(.created_at >= $s) | .number]' <<<"$candidates") || return 1
      local login_canon
      login_canon=$(trust_canon_login "$login")
      for n in $(jq -r --arg s "$since_iso" '.[] | select(.created_at < $s) | .number' <<<"$candidates"); do
        comments=$(gh_factory_gh_for "$gh_repo" api "repos/$gh_repo/issues/$n/comments?since=$since_iso&per_page=100") || return 1
        jq -e --arg login "$login_canon" \
          "$_TRUST_CANON_LOGIN_JQ"'
          any(.[]; ((.user.login // "") | trust_canon_login) == $login
            and (.body // "" | test("^Added [0-9]+ items from the requirements audit")))' \
          <<<"$comments" >/dev/null \
          && group_issues=$(jq -cn --argjson a "$group_issues" --argjson b "$n" '$a + [$b]')
      done
      issues=$(jq -cn --argjson a "$issues" --argjson b "$group_issues" '($a + $b) | unique') || return 1
    fi
  }

  # report_audit ok|failed — report the run that just finished with
  # report_audit_run. Sets outcome and issue_list ("#12 #13") for the ntfy. A
  # failed run may have filed issues too. A run whose findings GitHub would not
  # show is reported failed, so Lachesis keeps it due instead of recording it
  # clean.
  report_audit() {
    local issues="[]" prs=0 usage args
    outcome=failed issue_list=""
    if read_findings "$(date -u -d "@$since_epoch" +%FT%TZ)"; then
      issue_list=$(jq -r 'map("#\(.)") | join(" ")' <<<"$issues")
      if [ "$1" = ok ]; then
        outcome=clean
        [ "$issues" != "[]" ] || [ "$prs" -gt 0 ] && outcome=findings
      fi
    else
      issues="[]"
      log "could not read the issues and PRs $sweep_name filed in $repo — reporting it failed"
      [ "$1" != ok ] || notify "Sweep unread: $repo_name" "$sweep_name ran, but GitHub would not show what it filed; reported failed so Lachesis keeps it due" default warning
    fi
    [ "$outcome" != failed ] || touch "$STATE_DIR/spare-held"
    usage=$(python3 -B "$SCRIPT_DIR/lib/archon_run_tokens.py" "$workflow" "$repo" \
      "$(date -u -d "@$since_epoch" '+%F %T')") || log "the run's tokens could not be read — reporting 0 and the offered model"
    jq -e 'has("tokens_in")' <<<"$usage" >/dev/null 2>&1 || usage='{"tokens_in":0,"tokens_out":0}'
    args=$(jq -nc --arg repo "$repo" --arg kind "$kind" --arg outcome "$outcome" \
      --arg at "$(date -u -Iseconds)" --arg offered "$model" --arg cap "$capability" \
      --argjson issues "$issues" --argjson u "$usage" \
      '{repo: $repo, kind: $kind, outcome: $outcome, finished_at: $at, model: ($u.model // $offered),
        issues: $issues, tokens_in: $u.tokens_in, tokens_out: $u.tokens_out}
       + (if $cap == "" then {} else {capability: $cap} end)')
    if lachesis_call report_audit_run "$args" >/dev/null; then
      log "reported: outcome=$outcome issues=${issue_list:-none} $(jq -r '"model=\(.model) tokens=\(.tokens_in) in / \(.tokens_out) out"' <<<"$args")"
    else
      touch "$STATE_DIR/spare-held"
      log "report_audit_run failed for $sweep_name on $repo_name"
      notify "Sweep not reported: $repo_name" "$sweep_name ($outcome) could not be reported to Lachesis; Lachesis keeps it due and will offer it again" default warning
    fi
  }

  # Skip if a sweep is already running for this repo (lock TTL: 2h)
  lock_file="$STATE_DIR/${repo_name}.lock"
  if [ -f "$lock_file" ]; then
    lock_age=$(( $(date +%s) - $(stat -c %Y "$lock_file") ))
    if [ "$lock_age" -lt 7200 ]; then
      log "$repo_name: sweep still running (${lock_age}s), skipping"
      return 3
    else
      log "$repo_name: stale lock (${lock_age}s), removing"
      rm -f "$lock_file"
    fi
  fi

  # Find local clone
  local_path=""
  for candidate in \
    "$HOME/.archon/workspaces/${repo}/source" \
    "$BASE_DIR/$repo_name" \
    "$HOME/$repo_name"; do
    if [ -d "$candidate/.git" ]; then
      local_path="$candidate"
      break
    fi
  done

  if [ -z "$local_path" ]; then
    log "ERROR: no local clone found for $repo"
    notify "Sweep: $repo_name" "No local clone found" high warning
    record_sweep failed no-clone ""
    return 1
  fi

  # Alternate Claude accounts by day, falling back through the rest in order.
  IFS=':' read -ra accounts <<< "$(runas_claude_accounts)"
  account_dir=""
  start=$(( 10#$(date +%j) % ${#accounts[@]} ))
  for (( i = 0; i < ${#accounts[@]}; i++ )); do
    candidate="${accounts[$(( (start + i) % ${#accounts[@]} ))]}"
    if claude_auth_check "$candidate"; then
      account_dir="$candidate"
      break
    fi
  done
  if [ -z "$account_dir" ]; then
    log "$repo_name: $sweep_name sweep not run — no Claude account in CLAUDE_ACCOUNTS passes the probe"
    notify "Sweep failed: $repo_name" "$sweep_name not run — every Claude account failed auth" high x
    record_sweep failed auth ""
    return 1
  fi
  export CLAUDE_CONFIG_DIR="$account_dir"

  log "repo: $local_path"
  log "workflow: $workflow"
  log "account: $(basename "$account_dir")"
  if ! cd "$local_path"; then
    log "ERROR: the clone $local_path is gone"
    notify "Sweep: $repo_name" "The clone went away before the audit ran" high warning
    record_sweep failed no-clone "$account_dir"
    return 1
  fi
  touch "$lock_file"

  logfile="$LOG_DIR/${repo_name}-${sweep_name}-$(date +%Y%m%d).log"

  since_epoch=$(date +%s)
  if CLAUDECODE=0 archon workflow run "$workflow" "$prompt" > "$logfile" 2>&1 9>&-; then
    report_audit ok
    # A run whose findings GitHub would not show neither breaks nor extends a streak.
    [ "$outcome" = failed ] || rm -f "$STREAK_DIR/$(audit_key "$repo" "$kind" "$capability")"
    log "$repo_name: $sweep_name sweep complete"
    notify "Sweep done: $repo_name" "$sweep_name complete — $outcome${issue_list:+, issues $issue_list}" default mag
    record_sweep ok "" "$account_dir"
  else
    report_audit failed
    record_failure
    log "$repo_name: $sweep_name sweep failed (see $logfile)"
    notify "Sweep failed: $repo_name" "$sweep_name failed — check $logfile${issue_list:+, issues $issue_list}" high x
    record_sweep failed workflow "$account_dir"
  fi

  rm -f "$lock_file"
  log "=== sweep complete ==="
  # A failed run stays due: stop for the night rather than retry it now.
  [ "${outcome:-failed}" != failed ] || return 4
  return 0
}

# spare_fuel — 0 when the account the quota gate chose (QUOTA_ACCOUNT, which the
# archon shim asks for again at launch) may take work (lib/lachesis.sh) and is at
# least SWEEP_SPARE_PERCENT of the allowance below its pace for today, 1 when it is
# not, 2 when that could not be read or judged. Spare fuel on another account does
# not count: the audit would spend this one's.
spare_fuel() {
  local fuel rc=0
  fuel=$(lachesis_call read_fuel '{}') || return 2
  jq -e --argjson spare "${SWEEP_SPARE_PERCENT:-15}" --arg account "$QUOTA_ACCOUNT" "$LACHESIS_ACCOUNT_USABLE_JQ"'
    any(.accounts[]?; .name == $account and account_usable and (.pace.limit_percent - .used_percent) >= $spare)' \
    <<<"$fuel" >/dev/null || rc=$?
  [ "$rc" -le 1 ] || rc=2
  return "$rc"
}

if [ "$SPARE" = 1 ]; then
  SWEEP_MAX_AUDITS=1
  held_at=$(stat -c %Y "$STATE_DIR/spare-held" 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - held_at )) -lt $(( ${SWEEP_SPARE_RETRY_HOURS:-12} * 3600 )) ]; then
    log "spare sweep: a recent sweep failed or left its audit due — left to the nightly one"
    exit 0
  fi
  rc=0; spare_fuel || rc=$?
  case "$rc" in
    0) ;;
    1) log "spare sweep: the $QUOTA_ACCOUNT account has no fuel to spare — nothing started"; exit 0 ;;
    *) log "spare sweep: the fuel left could not be read — nothing started"; exit 0 ;;
  esac
fi

# Up to SWEEP_MAX_AUDITS audits per night (default 3), one after another, while the
# quota gate allows and before SWEEP_DEADLINE_HOURS (default 5) have passed since the
# sweep began. Lachesis still decides what is due and whether it fits the budget.
max_audits=${SWEEP_MAX_AUDITS:-3}
deadline=$(( $(date +%s) + ${SWEEP_DEADLINE_HOURS:-5} * 3600 ))
ran=0
while [ "$ran" -lt "$max_audits" ]; do
  if [ "$ran" -gt 0 ]; then
    [ "$(date +%s)" -lt "$deadline" ] || { log "deadline reached after $ran audit(s)"; break; }
    quota_may_launch "sweep-audits" || break
    cd "$SCRIPT_DIR" || break
  fi
  outcome="" rc=0
  sweep_once || rc=$?
  case "$rc" in
    0) ran=$((ran + 1)) ;;
    3|4) break ;;
    *) exit 1 ;;
  esac
done
log "sweep finished: $ran audit(s) run"
