#!/usr/bin/env bash
# issue-pickup-log.sh — the one place that knows the shape of a pickup run
# log's filename (.archon-logs/cron-issue-<issue>-<YYYYmmdd-HHMMSS>.log), so
# the writer (issue-pickup-cron.sh) and the readers that call into this lib
# (issue-pickup-cron.sh's own stale check, morning-pass.sh's snap_pickup_ages)
# stay in sync if it ever changes.

# issue_pickup_log_name <issue> — the writer's filename for a new run log,
# relative to the project's .archon-logs/.
issue_pickup_log_name() {
  printf 'cron-issue-%s-%s.log' "$1" "$(date +%Y%m%d-%H%M%S)"
}

# issue_pickup_log_glob <issue> — the glob a reader uses to find that
# issue's run logs under .archon-logs/.
issue_pickup_log_glob() {
  printf 'cron-issue-%s-*.log' "$1"
}

# issue_pickup_log_glob_all — the glob a reader uses to find every issue's
# run logs under .archon-logs/.
issue_pickup_log_glob_all() {
  printf 'cron-issue-*.log'
}

# issue_pickup_log_parse <filename> — "<YYYYmmddHHMMSS> <issue>" on stdout
# (sortable, oldest-first) when <filename> (basename only) matches
# issue_pickup_log_name's shape; nothing and exit 1 otherwise.
issue_pickup_log_parse() {
  local out
  out=$(sed -nE 's/^cron-issue-([0-9]+)-([0-9]{8})-([0-9]{6})\.log$/\2\3 \1/p' <<<"$1")
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}
