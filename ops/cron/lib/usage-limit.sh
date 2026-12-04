#!/usr/bin/env bash
# The wording of a Claude account's usage limit, declared once for every
# reader: the run-DB queries in lib/ship-breaker.sh and lib/quota-pause.sh,
# claude-auth's probe and pipeline-health's token_limit_error.
#   You've hit your weekly limit · resets 2pm (Europe/London)
#   You've hit your 5-hour limit · resets 3pm (Europe/London)
#   You've hit your limit · resets 9am (Europe/London)
# Usage:
#   source "$SCRIPT_DIR/lib/usage-limit.sh"

# A SQL LIKE pattern (case-insensitive for ASCII, as SQLite's LIKE is).
# ${USAGE_LIMIT_LIKE//%/.*} is the same pattern as a regex.
USAGE_LIMIT_LIKE='%hit your%limit%'

# usage_limited <text> — whether <text> carries the usage-limit wording.
usage_limited() {
  local pattern="${USAGE_LIMIT_LIKE//%/*}"
  # shellcheck disable=SC2053  # a glob on purpose
  [[ "${1,,}" == ${pattern,,} ]]
}
