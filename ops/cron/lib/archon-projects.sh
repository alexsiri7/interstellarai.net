#!/usr/bin/env bash
# Shared loader for the archon-managed project list. Where the list is and what
# its lines mean: lib/project-repo.sh, sourced here.
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/archon-projects.sh"
#   load_archon_projects MY_ARRAY

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

# load_archon_projects <array> — fills the named array with the names of the
# active projects. With no list, or no active project in it, logs to stderr
# and exits 1.
load_archon_projects() {
    local _out_name="$1" _file
    local -a _tmp=()
    _file=$(projects_file)

    if [ ! -f "$_file" ]; then
        echo "archon-projects: file not found: $_file" >&2
        exit 1
    fi

    mapfile -t _tmp < <(project_entries "$_file" | awk '$3 == "active" { print $1 }')

    if [ "${#_tmp[@]}" -eq 0 ]; then
        echo "archon-projects: no active projects in $_file" >&2
        exit 1
    fi

    # Assign to caller's array by name. Using eval for broad bash-4 compatibility
    # (nameref requires bash 4.3+; most systems have it but eval is safer).
    eval "$_out_name=(\"\${_tmp[@]}\")"
}

# has_checkout <dir> — whether <dir> is a host clone the crons can work in.
# pipeline-health's check_checkout alerts and pipeline-status shows a project
# without one (#340).
has_checkout() {
    [ -d "$1/.git" ]
}

# onboard_state_dir — where onboard-projects.sh keeps its state.
onboard_state_dir() {
    printf '%s\n' "${ONBOARD_STATE_DIR:-$HOME/.local/state/archon-cron/onboard}"
}

# project_setup_marker <project> — present while onboard-projects.sh is setting
# the project up.
project_setup_marker() {
    printf '%s\n' "$(onboard_state_dir)/setup-${1,,}"
}

# project_gate_file — the list of projects the wrapper accepts.
project_gate_file() {
    printf '%s\n' "${ARCHON_GATE_FILE:-/etc/archon-user/projects}"
}

# project_in_gate <project> — whether the wrapper accepts the project.
project_in_gate() {
    awk '{ sub(/#.*/, ""); print $1 }' "$(project_gate_file)" 2>/dev/null | grep -xF -- "$1" >/dev/null
}

# project_setup_gap <project> — what a listed project still lacks before a run
# can be started on it, or nothing. Once runs go through the wrapper it must
# accept the project too, or a run started on it dies with the issue claimed.
project_setup_gap() {
    if ! has_checkout "$BASE_DIR/$1"; then
        echo "no repo at $BASE_DIR/$1"
    elif [ "${ARCHON_RUN_AS:-}" != archon ]; then
        :
    elif ! project_in_gate "$1"; then
        echo "$1 is not in $(project_gate_file)"
    elif [ -e "$(project_setup_marker "$1")" ]; then
        echo "onboard-projects has not finished setting it up"
    fi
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
