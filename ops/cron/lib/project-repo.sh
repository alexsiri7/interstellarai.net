#!/usr/bin/env bash
# The project list and the GitHub repository each project is.
#
#   source "$SCRIPT_DIR/lib/project-repo.sh"
#   gh pr list --repo "$(project_repo "$project")"
#
# One list with a state per project, on the host and out of the factory's
# reach: ~/.config/archon-cron/projects ($ARCHON_PROJECTS_FILE moves it). A host
# that never had a list, and bats without the variable, use
# ops/cron/archon-projects.seed.
# One project per line:
#
#   <repo> [active|paused|cancelled] [unregistered] [# comment]
#
# <repo> is a bare name, for a repository of alexsiri7, or Alex-Siri-ltd/<name>:
# the name the repository is registered under in Lachesis, whose next_issue
# answers with it.
# No state means active. `paused` or `cancelled` is the owner's word and stays;
# `unregistered` is written by onboard-projects.sh, beside `paused`, for a
# project Lachesis no longer lists.

[ -n "${_PROJECT_REPO_SH:-}" ] && return 0
_PROJECT_REPO_SH=1

_PROJECTS_SEED="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/archon-projects.seed"

# host_projects_file — where the host's list is, whether or not it exists yet.
host_projects_file() {
  printf '%s\n' "${ARCHON_PROJECTS_FILE:-$HOME/.config/archon-cron/projects}"
}

# onboard_state_dir — where onboard-projects.sh keeps its state.
onboard_state_dir() {
  printf '%s\n' "${ONBOARD_STATE_DIR:-$HOME/.local/state/archon-cron/onboard}"
}

# projects_file — the list to read now. A host list onboard-projects.sh has
# seen and that is gone is still the answer, so the crons stop instead of
# running the seed without the owner's pauses.
projects_file() {
  if [ -n "${ARCHON_PROJECTS_FILE:-}" ] \
      || { [ -z "${BATS_TEST_FILENAME:-}" ] \
           && { [ -f "$(host_projects_file)" ] || [ -e "$(onboard_state_dir)/list-seen" ]; }; }; then
    host_projects_file
  else
    printf '%s\n' "$_PROJECTS_SEED"
  fi
}

# project_entries <file> — one row per project, "<name> <owner/repo> <state>",
# in list order. The state is active, paused, cancelled, unregistered (paused
# by onboard-projects.sh) or invalid. A line that cannot be read is invalid,
# with the reason on stderr, so a typo never starts a project; and of several
# lines for one project the first that is not active wins, so an appended
# `<repo> paused` stops it. The owner's word also wins over `unregistered`.
project_entries() {
  awk '
    { line = $0; sub(/#.*/, "") }
    !NF { next }
    {
      full = ($1 ~ /\//) ? $1 : "alexsiri7/" $1
      name = full; sub(/^.*\//, "", name)
      state = (NF > 1) ? $2 : "active"
      if (NF == 3 && $2 == "paused" && $3 == "unregistered") state = $3
      else if (NF > 2 || state !~ /^(active|paused|cancelled)$/ \
               || tolower(full) !~ /^(alexsiri7|alex-siri-ltd)\/[^\/]+$/) {
        print "archon-projects: not active, cannot read: " line > "/dev/stderr"
        state = "invalid"
      } else full = (tolower(full) ~ /^alexsiri7\// ? "alexsiri7/" : "Alex-Siri-ltd/") name
      key = tolower(name)
      if (!(key in states)) { order[++n] = key; names[key] = name; fulls[key] = full; states[key] = state }
      else if (states[key] == "active" || (states[key] == "unregistered" && state != "active")) states[key] = state
    }
    END { for (i = 1; i <= n; i++) print names[order[i]], fulls[order[i]], states[order[i]] }' "$1"
}

# project_repo <name> — <owner>/<repo>, as the list names the owner.
project_repo() {
  local full=""
  full=$(project_entries "$(projects_file)" 2>/dev/null \
    | awk -v n="${1,,}" 'tolower($1) == n { print $2 }')
  printf '%s\n' "${full:-alexsiri7/$1}"
}

# github_repo_of <dir> — <owner>/<repo> of <dir>'s origin, when it is a plain
# https://github.com/<owner>/<repo>[.git] URL. The origin, not a fixed owner:
# a repo can move (filmduel to Alex-Siri-ltd, #417).
github_repo_of() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  [[ "$url" =~ ^https://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]%.git}"
}

# project_github_repo <name> — the <owner>/<repo> GitHub has the project under
# now: the one its clone's origin names, else the one the list names. Use it
# for every lookup gh turns into a search (--label, --search, pr list
# --author): a search under a moved repository's old name lists nothing and
# exits 0 (#632). Lachesis calls keep project_repo, the registered name.
project_github_repo() {
  github_repo_of "${BASE_DIR:-/mnt/ext-fast}/$1" || project_repo "$1"
}

# project_repo_names <name> — every <owner>/<repo> the project can go by. The
# list names the owner Lachesis has it registered under; after a transfer GitHub
# answers with the new owner, and archon keeps the one it first recorded, in its
# database and workspace paths. This assumes the two owners never hold different
# repositories of one name: onboard-projects.sh looks for one only when it sets
# up an Alex-Siri-ltd repository, and nothing checks lines written by hand.
project_repo_names() {
  printf '%s\n' "alexsiri7/$1" "Alex-Siri-ltd/$1"
}

# is_project_repo <name> <owner/repo> — whether <owner/repo> is the project.
is_project_repo() {
  project_repo_names "$1" | grep -ixF -- "$2" >/dev/null
}
