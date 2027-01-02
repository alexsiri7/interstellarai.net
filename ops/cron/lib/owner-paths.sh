#!/usr/bin/env bash
# The paths where a change can give access or weaken a gate, for both reviewers
# that merge without the owner (#267): ops-pr-review.sh on the factory's own ops
# PRs, and held-pr-review.sh on held PRs in every repo. A PR that touches one
# takes the access review too (lib/access-review.sh), which leaves it to the
# owner when it loosens anything. One list, so a gate one of them protects is
# never open through the other.
#
#   source "$SCRIPT_DIR/lib/owner-paths.sh"
#   owner_only_path <path> [factory]
#
# Prints the category and returns 0 when <path> is one of them:
# secrets and credentials in any repo; with `factory`, on the factory's own
# repo, its host install, trust and screening, the archon-user sandbox, the
# project list, its merge and approval gates, and the job that holds the
# owner's Google login (#573). pr-maintenance-cron.sh is not listed: most of
# it is upkeep, and the reviewer escalates a change to the gates inside it.

[ -n "${_OWNER_PATHS_SH:-}" ] && return 0
_OWNER_PATHS_SH=1

owner_only_path() {
  local path="$1" lower base
  local re_trust='^ops/cron/lib/(trust|screen|claude-auth|usage-limit)\.sh$'
  local re_sandbox='^ops/cron/lib/run-as\.sh$|^ops/cron/lib/archon-shim/|^ops/cron/(archon-projects\.seed|onboard-projects\.sh)$|^ops/cron/lib/(archon-projects|project-repo|github-origin)\.sh$'
  local re_gates='^ops/cron/(ops-approve|ops-pr-review|held-pr-review|ops-self-update)\.sh$|^ops/cron/lib/(held-review|owner-digest|owner-paths|access-review|merge-precondition)\.sh$|^\.github/unsafe-change\.yml$'
  local re_google='^ops/cron/(google-setup\.sh|lib/google_setup\.py)$'
  lower="${path,,}"
  base="${lower##*/}"
  if [[ "$base" =~ ^\.env\.(example|sample|template)$ ]]; then :   # names, no values
  elif [[ "$base" == .env* || "$base" == *secret* || "$base" == *credential* || "$base" == *doppler* ]]; then
    echo "secrets or credentials"; return 0
  fi
  [ "${2:-}" = factory ] || return 1
  if [[ "$path" == ops/host/* ]]; then echo "host install and sandboxing"
  elif [[ "$lower" == *sudoers* ]]; then echo "sudoers"
  elif [[ "$path" =~ $re_trust ]]; then echo "trust, screening or Claude auth"
  elif [ "$path" = ops/cron/crontab ]; then echo "crontab install"
  elif [[ "$path" =~ $re_sandbox ]]; then echo "archon-user sandboxing"
  elif [[ "$path" =~ $re_gates ]]; then echo "the merge and approval gates"
  elif [[ "$path" =~ $re_google ]]; then echo "the owner's Google login"
  else return 1
  fi
}
