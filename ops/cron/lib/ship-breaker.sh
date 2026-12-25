#!/usr/bin/env bash
# Circuit breaker for archon-ship relaunches, read from archon's run DB.
#
#   source "$SCRIPT_DIR/lib/ship-breaker.sh"   # after lib/run-as.sh
#   ship_breaker_check <project> <issue>       # 0 launch, 1 parked, 2 unknown
#
# 2026-10-02/03: one weekly Claude quota went in a day on the same seven issues
# relaunched every 15-30 minutes (lachesis #174: 52 runs, annie #1157: 23), each
# run failing the same way: the factory token could not push .github/workflows/**
# (it had no Workflows permission then), so the PR node returned no PR and the
# rest of the tail spent the tokens anyway. Nothing upstream of the launch
# remembered that the last runs had failed. Since 2026-10-04 the token has
# "Workflows: Read and write" (ops/host/archon-user/README.md "Decisions"), so
# the workflow-scope verdict below should stay dormant; it is kept because a
# token regenerated without that permission brings the loop straight back.
#
# Before every archon-ship launch on an issue this looks at that issue's runs:
#   - the newest counted run hit GitHub's workflow-permission push refusal:
#     trip at once — another run cannot push it either;
#   - the last SHIP_BREAKER_THRESHOLD (3) counted runs all failed: trip.
# A run the DB records as completed but whose no-PR verdict is a placeholder
# (lib/ship-verdict.sh, #209) counts as failed: its triage degenerated, and
# settle leaves the issue to be relaunched, so it must not reset the count.
# Runs that failed on a Claude rate limit are not counted (a quota wave must not
# park every issue it touched; lib/quota-pause.sh holds launches instead), nor
# runs GitHub refused the factory's credential (SHIP_BREAKER_GITHUB_AUTH), and
# only runs started after the breaker's last park comment on the issue count,
# so a human who re-queues a parked issue gets fresh attempts.
#
# Runs that failed the way ship runs in several repos failed at once are not
# counted either: a host outage is nothing the issue can fix (2026-11-22/24,
# #339/#342: the v0.14.0 engine had no forge plugin, every ship run failed at
# its forge node, and the breaker parked 11 issues across three repos). A failed
# run is host-wide when its newest node_failed error, with the run's own repo
# name replaced by <repo>, was the error of that same node in ship runs on at
# least SHIP_BREAKER_HOST_WIDE_REPOS (3) codebases within the
# SHIP_BREAKER_HOST_WIDE_HOURS (24) before it, and no ship run completed that
# node between the first of those failures and it. The last clause keeps
# stock-worded per-issue failures (a red project gate, a schema refusal)
# counted. It looks back only, so a run's verdict never changes once seen.
# pipeline-health escalates each such signature once (check_host_wide_failures),
# so the outage reaches a person once and not as one question per issue.
#
# A failed:<n> trip first allows one diagnose-and-retry run (#237): a comment
# carrying SHIP_BREAKER_RETRY_MARKER lists why the last runs failed, where the
# next run's triage reads it, and the launch goes ahead. Only a counted failure
# after that comment parks, and only when every counted run since the comment
# failed: a retry run that did not fail resets the count, so the next trip is a
# fresh streak and gets its own retry. A workflow-scope trip parks at once:
# another run cannot push it either. A human who re-queues a parked issue gets
# a retry again on its next trip.
#
# A park labels the issue manual-review + archon:skipped, posts one comment
# carrying SHIP_BREAKER_MARKER and logs it. A DB that cannot be read returns 2:
# the caller does not launch (fail closed — an unbounded relaunch is the
# expensive failure here) and logs it.

[ -n "${_SHIP_BREAKER_SH:-}" ] && return 0
_SHIP_BREAKER_SH=1

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

SHIP_BREAKER_THRESHOLD="${SHIP_BREAKER_THRESHOLD:-3}"
SHIP_BREAKER_MARKER="<!-- archon:ship-breaker -->"
SHIP_BREAKER_RETRY_MARKER="<!-- archon:ship-breaker-retry -->"

# shellcheck source=lib/ship-verdict.sh
source "$(dirname "${BASH_SOURCE[0]}")/ship-verdict.sh"

# The run DB of whichever user runs the factory (ship_run_db,
# lib/ship-verdict.sh). Under bats only an explicit ARCHON_DB counts: tests
# must never read the host's live DB.
ship_breaker_db() { ship_run_db; }

# shellcheck source=lib/usage-limit.sh
source "$(dirname "${BASH_SOURCE[0]}")/usage-limit.sh"

# A run that failed on a Claude rate limit, as a condition on its events e.
SHIP_BREAKER_RATE_LIMITED="e.event_type IN ('node_failed', 'workflow_failed')
  AND (e.data LIKE '%rate_limit%' OR e.data LIKE '$USAGE_LIMIT_LIKE')"

# A run that failed because GitHub refused the factory's credential, as a
# condition on its events e: nothing the issue can fix. 2026-11-30..12-03: the
# App installation token a CLI run was dispatched with expired after an hour
# and was never refreshed (Archon refreshed it only through a server's
# ARCHON_PORT, which cron runs did not have), so every run that outlived it
# failed at publish with a forge 401, "Bad credentials" from gh, or a push
# refused with "Invalid username or token", and the breaker parked issues for
# it (word-coach-annie #1684, #1704). Matched on GitHub's own wording only, so
# an issue about an app's 401 handling is still counted. Not counted, like a
# rate limit: when the factory cannot mint a token at all, the gh-factory gate
# holds launches; pipeline-health still escalates a recurring signature.
SHIP_BREAKER_GITHUB_AUTH="e.event_type IN ('node_failed', 'workflow_failed')
  AND (e.data LIKE '%GitHub API request failed with HTTP 401%'
       OR e.data LIKE '%HTTP 401: Bad credentials%'
       OR e.data LIKE '%remote: Invalid username or token%')"

# ship_breaker_rate_limited — whether SHIP_BREAKER_RATE_LIMITED holds for a
# failed node whose event data is the error text on stdin.
ship_breaker_rate_limited() {
  local msg
  msg=$(cat)
  [ "$(sqlite3 :memory: "SELECT 1 FROM (SELECT 'node_failed' AS event_type,
    '${msg//\'/\'\'}' AS data) e WHERE $SHIP_BREAKER_RATE_LIMITED;")" = 1 ]
}

SHIP_BREAKER_HOST_WIDE_REPOS="${SHIP_BREAKER_HOST_WIDE_REPOS:-3}"
SHIP_BREAKER_HOST_WIDE_HOURS="${SHIP_BREAKER_HOST_WIDE_HOURS:-24}"

# ship_breaker_host_wide_sql [select] — whether run r (codebase c) failed
# host-wide (see the header), as a boolean SQL expression. With `select`, a
# SELECT printing "<node><TAB><error>" for such a run instead, its error
# repo-normalized, flattened to one line and cut to 500 characters. A knob
# that is not a number is logged and no run is host-wide: it must not take the
# per-issue breaker down with it. The unary + on event_type/step_name keeps
# SQLite off the event_type index for the created_at one: 6-14 s per issue
# without it, 0.1 s with it, on the live DB.
ship_breaker_host_wide_sql() {
  if ! [[ "$SHIP_BREAKER_HOST_WIDE_REPOS" =~ ^[0-9]+$ && "$SHIP_BREAKER_HOST_WIDE_HOURS" =~ ^[0-9]+$ ]]; then
    echo "$(date -Is) [ship-breaker] SHIP_BREAKER_HOST_WIDE_REPOS='$SHIP_BREAKER_HOST_WIDE_REPOS' / SHIP_BREAKER_HOST_WIDE_HOURS='$SHIP_BREAKER_HOST_WIDE_HOURS' is not a whole number: counting host-wide failures too" >&2
    if [ "${1:-}" = select ]; then printf 'SELECT NULL'; else printf '0'; fi
    return 0
  fi
  local sig_e="replace(replace(json_extract(e.data, '\$.error'), c.name, '<repo>'), substr(c.name, instr(c.name, '/') + 1), '<repo>')"
  local sig_p="replace(replace(json_extract(pe.data, '\$.error'), pc.name, '<repo>'), substr(pc.name, instr(pc.name, '/') + 1), '<repo>')"
  local peers="FROM remote_agent_workflow_events pe
        JOIN remote_agent_workflow_runs pr ON pr.id = pe.workflow_run_id
        JOIN remote_agent_codebases pc ON pc.id = pr.codebase_id
        WHERE +pe.event_type = 'node_failed' AND +pe.step_name = k.node
          AND pe.created_at BETWEEN datetime(k.at, '-$SHIP_BREAKER_HOST_WIDE_HOURS hours') AND k.at
          AND pr.workflow_name IN ('archon-ship', 'archon-ship-block')
          AND json_valid(pe.data) AND $sig_p = k.err"
  local from="FROM (
      SELECT k.node, k.at, k.err,
        (SELECT count(DISTINCT pr.codebase_id) $peers) AS repos,
        (SELECT min(pe.created_at) $peers) AS first_at
      FROM (SELECT e.step_name AS node, e.created_at AS at, $sig_e AS err
            FROM remote_agent_workflow_events e
            WHERE e.workflow_run_id = r.id AND e.event_type = 'node_failed'
              AND e.step_name IS NOT NULL AND json_valid(e.data)
            ORDER BY e.rowid DESC LIMIT 1) k
      WHERE k.err IS NOT NULL) h
    WHERE h.repos >= $SHIP_BREAKER_HOST_WIDE_REPOS
      AND NOT EXISTS (SELECT 1 FROM remote_agent_workflow_events de
                      JOIN remote_agent_workflow_runs dr ON dr.id = de.workflow_run_id
                      WHERE +de.event_type = 'node_completed' AND +de.step_name = h.node
                        AND de.created_at BETWEEN h.first_at AND h.at
                        AND dr.workflow_name IN ('archon-ship', 'archon-ship-block'))"
  if [ "${1:-}" = select ]; then
    printf '%s' "SELECT h.node || char(9) || substr(replace(replace(h.err, char(10), ' '), char(9), ' '), 1, 500) $from"
  else
    printf '%s' "EXISTS (SELECT 1 $from)"
  fi
}

# ship_breaker_runs_sql <project> <issue> <since> — the FROM and WHERE that
# select the issue's archon-ship runs (r) started after <since>, the runs the
# breaker counts. 2 when an argument would not be safe to interpolate.
ship_breaker_runs_sql() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$2" =~ ^[0-9]+$ \
     && "$3" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] || return 2
  local names
  names=$(project_repo_names "$1" | sed "s/.*/'&'/" | paste -sd,)
  printf '%s' "FROM remote_agent_workflow_runs r
    JOIN remote_agent_codebases c ON c.id = r.codebase_id
    WHERE r.workflow_name IN ('archon-ship', 'archon-ship-block')
      AND r.user_message = 'fix #$2'
      AND c.name IN ($names)
      AND r.started_at > '$3'"
}

# ship_breaker_rows <project> <issue> [since 'YYYY-MM-DD HH:MM:SS' UTC]
# Newest first, at most 10:
# status<TAB>uncounted(0|1)<TAB>workflow_scope(0|1)<TAB>host_wide(0|1), where
# uncounted is a Claude rate limit or a refused GitHub credential.
# A completed run whose outcome node printed a placeholder verdict reads failed.
# The outcome node is `outcome` (v0.14 archon-ship-block) or `build__outcome`
# (v0.18 archon-ship, the archon-build include); its result goes through
# ship_verdict_line (lib/ship-verdict.sh) with the run's triage decision, so a
# v0.18 result, whose summary carries no verdict prefix, is judged on the same
# line a v0.14 one printed (#410). Both come back as compact JSON (json() and
# json_extract of an object), so neither carries a tab or a newline, and
# each is 'null' when absent: an empty field would let read's tab splitting
# shift the next one into its place.
# The workflow-scope match reads only node and workflow results, where a
# refused push lands. The agent's own stream (provider_event, tool_called,
# tool_completed) is skipped: a run that reads or edits this file sees these
# very LIKE patterns, and on 2026-10-22 that parked interstellarai.net#209 as
# workflow-scope although nothing was pushed (its real failure was review__route).
# Both json_valid guards matter: one malformed node_output would otherwise fail
# the whole query, and the breaker would refuse every launch.
ship_breaker_rows() {
  local project="$1" issue="$2" since="${3:-1970-01-01 00:00:00}" db runs host out
  local status rate scope host_wide result decision verdict
  runs=$(ship_breaker_runs_sql "$project" "$issue" "$since") || return 2
  host=$(ship_breaker_host_wide_sql)
  db=$(ship_breaker_db)
  [ -r "$db" ] || return 2
  out=$(sqlite3 -readonly -separator $'\t' "file:$db?mode=ro" "
    SELECT r.status,
      EXISTS (SELECT 1 FROM remote_agent_workflow_events e
              WHERE e.workflow_run_id = r.id
                AND (($SHIP_BREAKER_RATE_LIMITED) OR ($SHIP_BREAKER_GITHUB_AUTH))),
      EXISTS (SELECT 1 FROM remote_agent_workflow_events e
              WHERE e.workflow_run_id = r.id
                AND e.event_type IN ('node_failed', 'node_completed', 'workflow_failed')
                AND (e.data LIKE '%create or update workflow%'
                     OR e.data LIKE '%without \`workflow\` scope%'
                     OR e.data LIKE '%lacks \`workflow\` scope%')),
      $host,
      coalesce((SELECT CASE WHEN json_valid(o) THEN json(o) END
       FROM (SELECT json_extract(e.data, '\$.node_output') AS o
             FROM remote_agent_workflow_events e
             WHERE e.workflow_run_id = r.id AND e.event_type = 'node_completed'
               AND e.step_name IN ('outcome', 'build__outcome') AND json_valid(e.data)
             ORDER BY e.rowid DESC LIMIT 1)), 'null'),
      coalesce((SELECT CASE WHEN json_valid(o) THEN json_extract(o, '\$.decision') END
       FROM (SELECT json_extract(e.data, '\$.node_output') AS o
             FROM remote_agent_workflow_events e
             WHERE e.workflow_run_id = r.id AND e.event_type = 'node_completed'
               AND e.step_name = 'triage__triage' AND json_valid(e.data)
             ORDER BY e.rowid DESC LIMIT 1)), 'null')
    $runs
    ORDER BY r.started_at DESC
    LIMIT 10;" 2>/dev/null) || return 2
  while IFS=$'\t' read -r status rate scope host_wide result decision; do
    [ -n "$status" ] || continue
    verdict=""
    [ "$result" != null ] && verdict=$(ship_verdict_line "$result" "$decision" | head -n 1)
    [ "$status" = completed ] && verdict_is_placeholder "$verdict" && status=failed
    printf '%s\t%s\t%s\t%s\n' "$status" "$rate" "$scope" "$host_wide"
  done <<<"$out"
}

# ship_breaker_diagnosis <project> <issue> [since] — why the newest counted
# runs failed, one "- <started_at>: <error>" line each for at most three. The
# newest runs that are neither rate-limited nor host-wide are the ones a trip
# counted: anything else would have reset the count. The lines go into a public issue comment, so
# they pass through ship_breaker_redact_public first.
ship_breaker_diagnosis() {
  local project="$1" issue="$2" since="${3:-1970-01-01 00:00:00}" db runs host out started error
  db=$(ship_breaker_db)
  host=$(ship_breaker_host_wide_sql)
  if runs=$(ship_breaker_runs_sql "$project" "$issue" "$since") && [ -r "$db" ] \
     && out=$(sqlite3 -readonly -separator $'\t' "file:$db?mode=ro" "
    SELECT r.started_at,
      (SELECT substr(replace(replace(json_extract(e.data, '\$.error'), char(10), ' '), char(9), ' '), 1, 300)
       FROM remote_agent_workflow_events e
       WHERE e.workflow_run_id = r.id AND e.event_type IN ('node_failed', 'workflow_failed')
         AND json_valid(e.data) AND json_extract(e.data, '\$.error') IS NOT NULL
       ORDER BY e.rowid DESC LIMIT 1)
    $runs
      AND NOT EXISTS (SELECT 1 FROM remote_agent_workflow_events e
                      WHERE e.workflow_run_id = r.id
                        AND (($SHIP_BREAKER_RATE_LIMITED) OR ($SHIP_BREAKER_GITHUB_AUTH)))
      AND NOT $host
    ORDER BY r.started_at DESC
    LIMIT 3;" 2>/dev/null); then
    while IFS=$'\t' read -r started error; do
      [ -n "$started" ] || continue
      printf -- '- %s: %s\n' "$started" "${error:-no error recorded (a placeholder verdict, or a crash before any node reported)}"
    done <<<"$out" | ship_breaker_redact_public
  else
    echo "- the run history could not be read"
  fi
}

# ship_breaker_host_wide_runs — every host-wide failed ship run on an issue
# started in the last SHIP_BREAKER_HOST_WIDE_HOURS, rate-limited ones aside
# (they are not counted anyway), oldest first, one
# "<node><TAB><error><TAB><project><TAB><issue><TAB><started_at>" line each, the
# error as ship_breaker_host_wide_sql select prints it. pipeline-health
# escalates these (check_host_wide_failures). 2 when the DB cannot be read.
ship_breaker_host_wide_runs() {
  local db sig
  sig=$(ship_breaker_host_wide_sql select)
  db=$(ship_breaker_db)
  [ -r "$db" ] || return 2
  sqlite3 -readonly -separator $'\t' "file:$db?mode=ro" "
    SELECT sig, substr(name, instr(name, '/') + 1), substr(user_message, 6), started_at
    FROM (SELECT ($sig) AS sig, c.name, r.user_message, r.started_at
          FROM remote_agent_workflow_runs r
          JOIN remote_agent_codebases c ON c.id = r.codebase_id
          WHERE r.workflow_name IN ('archon-ship', 'archon-ship-block') AND r.status = 'failed'
            AND r.user_message LIKE 'fix #%'
            AND r.started_at > datetime('now', '-$SHIP_BREAKER_HOST_WIDE_HOURS hours')
            AND NOT EXISTS (SELECT 1 FROM remote_agent_workflow_events e
                            WHERE e.workflow_run_id = r.id AND $SHIP_BREAKER_RATE_LIMITED))
    WHERE sig IS NOT NULL
    ORDER BY started_at;" 2>/dev/null || return 2
}

# ship_breaker_redact — stdin to stdout with secret-shaped text replaced by
# [redacted] (ops/cron/README.md: no secret value in an issue). A node error
# can quote a token, an authenticated URL or an environment dump.
ship_breaker_redact() {
  sed -E \
    -e 's/\b(gh[opsur]_|github_pat_)[A-Za-z0-9_]{16,}/[redacted]/g' \
    -e 's/\b(sk-|xox[abeprs]-|dp\.(st|ct|pt|sa|scrt)\.)[A-Za-z0-9_.-]{16,}/[redacted]/g' \
    -e 's/\bAKIA[0-9A-Z]{16}/[redacted]/g' \
    -e 's/\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_.-]+/[redacted]/g' \
    -e 's#://[^/@[:space:]]+@#://[redacted]@#g' \
    -e 's/\b(bearer|basic|token) +[A-Za-z0-9._~+/=-]{16,}/\1 [redacted]/Ig' \
    -e "s/([A-Za-z0-9_]*(token|secret|passw(or)?d|api[_-]?key|private[_-]?key)[A-Za-z0-9_]*[\"']?[:=] *[\"']?)[^[:space:]\"',]+/\1[redacted]/Ig" \
    -e 's/\b([A-Z][A-Z0-9_]{2,})=[^[:space:]]+/\1=[redacted]/g'
}

# ship_breaker_redact_public — ship_breaker_redact, plus Google credentials and
# email addresses, for tool output quoted in an issue on a public repo. Separate
# because ops-pr-review.sh reads any redaction as "not verified", and a systemd
# unit such as user@1000.service looks like an email address.
ship_breaker_redact_public() {
  ship_breaker_redact | sed -E \
    -e 's/\bya29\.[A-Za-z0-9_.-]+/[redacted]/g' \
    -e 's/\bAIza[A-Za-z0-9_-]{20,}/[redacted]/g' \
    -e 's#\b1//[A-Za-z0-9_-]{20,}#[redacted]#g' \
    -e 's/[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,}/[redacted]/g'
}

# ship_breaker_verdict — reads ship_breaker_rows on stdin; prints
# "ok", "workflow-scope" or "failed:<n>".
ship_breaker_verdict() {
  awk -F'\t' -v max="$SHIP_BREAKER_THRESHOLD" '
    # rate limit or GitHub credential, or host-wide (never a refused push): not counted
    $1 == "failed" && ($2 == 1 || ($4 == 1 && $3 != 1)) { next }
    $1 != "failed" { exit }                     # a success/live run resets
    n == 0 && $3 == 1 { scope = 1; exit }       # newest counted run: no push
    { n++ }
    END {
      if (scope) print "workflow-scope"
      else if (n >= max) print "failed:" n
      else print "ok"
    }'
}

# ship_breaker_since_retry — reads the ship_breaker_rows since a retry comment
# on stdin; prints "pending" (no counted run yet), "reset" (a counted run did
# not fail, so the streak now tripping is a fresh one) or "failed" (every
# counted run since, the retry run among them, failed).
ship_breaker_since_retry() {
  awk -F'\t' '
    NF == 0 { next }                            # no rows: a here-string of ""
    $1 == "failed" && ($2 == 1 || ($4 == 1 && $3 != 1)) { next }
    $1 != "failed" { r = "reset"; exit }
    { r = "failed" }
    END { print (r ? r : "pending") }'
}

# ship_breaker_retry <project> <issue> <verdict> [since] — the
# diagnose-and-retry comment. 0 when posted (launch), 1 when not.
ship_breaker_retry() {
  local project="$1" issue="$2" verdict="$3" since="${4:-}"
  echo "$(date -Is) [ship-breaker] $project: #$issue — circuit would open ($verdict); one diagnose-and-retry run first"
  gh issue comment "$issue" --repo "$(project_repo "$project")" --body "The archon-ship circuit breaker would park #$issue: its last ${verdict#failed:} runs all failed (rate-limit, GitHub-credential and host-wide failures not counted). Before parking, one more run. The next run should read why they failed and not repeat it:
$(ship_breaker_diagnosis "$project" "$issue" "$since")

If this run fails too, the breaker parks the issue.

${SHIP_BREAKER_RETRY_MARKER}
<!-- lachesis:automated -->" >/dev/null 2>&1 && return 0
  echo "$(date -Is) [ship-breaker] $project: #$issue — could not post the retry comment; not launching, will retry next tick"
  return 1
}

# ship_breaker_check <project> <issue> — see the header.
ship_breaker_check() {
  local project="$1" issue="$2" rows verdict marks since retry_at retried=""
  rows=$(ship_breaker_rows "$project" "$issue") || return 2
  verdict=$(ship_breaker_verdict <<<"$rows")
  [ "$verdict" = ok ] && return 0

  # The breaker's own comments, oldest first: "park|retry<TAB>created_at".
  marks=$(gh api --paginate "repos/$(project_repo "$project")/issues/$issue/comments" \
    --jq ".[] | if (.body | contains(\"$SHIP_BREAKER_RETRY_MARKER\")) then \"retry\t\(.created_at)\"
                elif (.body | contains(\"$SHIP_BREAKER_MARKER\")) then \"park\t\(.created_at)\"
                else empty end" 2>/dev/null) || return 2
  since=$(awk -F'\t' '$1 == "park" { t = $2 } END { print t }' <<<"$marks")
  retry_at=$(awk -F'\t' '$1 == "retry" { t = $2 } END { print t }' <<<"$marks")
  # ISO-8601 Z timestamps order as strings; a retry before the last park is spent.
  [[ -n "$since" && ! "$retry_at" > "$since" ]] && retry_at=""

  # Re-queued by a human after an earlier park: count only the runs since.
  if [ -n "$since" ]; then
    since=$(date -u -d "$since" '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || return 2
    rows=$(ship_breaker_rows "$project" "$issue" "$since") || return 2
    verdict=$(ship_breaker_verdict <<<"$rows")
    [ "$verdict" = ok ] && return 0
  fi

  if [[ "$verdict" == failed:* ]]; then
    [ -n "$retry_at" ] || { ship_breaker_retry "$project" "$issue" "$verdict" "$since"; return; }
    retry_at=$(date -u -d "$retry_at" '+%Y-%m-%d %H:%M:%S' 2>/dev/null) || return 2
    rows=$(ship_breaker_rows "$project" "$issue" "$retry_at") || return 2
    case "$(ship_breaker_since_retry <<<"$rows")" in
      pending) return 0 ;;
      reset) ship_breaker_retry "$project" "$issue" "$verdict" "$since"; return ;;
    esac
    retried="One diagnose-and-retry run after the breaker's comment failed too. "
  fi

  local why
  case "$verdict" in
    workflow-scope)
      why="its last archon-ship run could not push: the branch changes .github/workflows/**, and GitHub refused the factory token for lack of the Workflows permission. The token should have \"Workflows: Read and write\" (ops/host/archon-user/README.md, step (a)); check it was not regenerated without it. Until then another run cannot push it either: push the change by hand." ;;
    *)
      why="its last ${verdict#failed:} archon-ship runs all failed (rate-limit, GitHub-credential and host-wide failures not counted). ${retried}Read the run logs under .archon-logs/cron-issue-$issue-* before re-queuing." ;;
  esac
  # With Lachesis pickup on (lib/lachesis.sh) labels gate nothing: the park is
  # a question for the author, which labels the issue needs-author so
  # next_issue passes over it until it is answered. The marker travels in the
  # question's comment, so the answered issue gets fresh attempts. A question
  # that could not be recorded is not a park: no launch, retried next tick.
  if [ -n "${SHIP_BREAKER_ASK:-}" ]; then
    if "$SHIP_BREAKER_ASK" "$project" "$issue" \
        "archon-ship keeps failing on #$issue. Look at why, then answer this question to let the factory try it again." \
        "Parked by the archon-ship circuit breaker: ${why}

Only runs after this comment will count.

${SHIP_BREAKER_MARKER}"; then
      echo "$(date -Is) [ship-breaker] $project: #$issue — circuit open ($verdict), asked the author in Lachesis"
    else
      echo "$(date -Is) [ship-breaker] $project: #$issue — circuit open ($verdict), could not record the question in Lachesis; not launching, will retry next tick"
    fi
    return 1
  fi
  echo "$(date -Is) [ship-breaker] $project: #$issue — circuit open ($verdict), parking as manual-review + archon:skipped"
  # The marker comment resets the count, so it is only posted once the park
  # holds: posted after a failed relabel, the next tick would count no runs
  # and launch again. Not launching either way.
  if ! gh issue edit "$issue" --repo "$(project_repo "$project")" \
      --remove-label "archon:queued" --remove-label "archon:in-progress" \
      --add-label "manual-review" --add-label "archon:skipped" >/dev/null 2>&1; then
    echo "$(date -Is) [ship-breaker] $project: #$issue — could not relabel; not launching, will retry next tick"
    return 1
  fi
  gh issue comment "$issue" --repo "$(project_repo "$project")" --body "Parked by the archon-ship circuit breaker: ${why}

Remove \`manual-review\` and \`archon:skipped\` and add \`archon:queued\` to run it again; only runs after this comment will count.

${SHIP_BREAKER_MARKER}
<!-- lachesis:automated -->" >/dev/null 2>&1 || true
  return 1
}
