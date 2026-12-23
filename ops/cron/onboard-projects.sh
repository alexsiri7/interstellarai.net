#!/usr/bin/env bash
# onboard-projects.sh — start a project in the factory once it is registered in
# Lachesis, and stop one that no longer is (#572). Crontab: every 15 minutes,
# five minutes before issue-pickup.
#
# Compares Lachesis list_repos with the host's project list
# (lib/project-repo.sh) and finishes whatever a registered project still lacks,
# in this order: owner, repository, write access, clone, wrapper list, factory
# clone, list. The list comes last, so no cron sees a project that is only
# partly set up. A step that fails is retried every tick and reported once, by
# name. A project the owner paused or cancelled is never touched; one that is
# no longer registered becomes `paused unregistered`, and starts again if it is
# registered again. A project is its owner and name: another owner's repository
# of the same name is a different one, unless GitHub says it was transferred.
# Nothing is ever deleted.
#
# A tick that cannot do its job (list_repos unreadable, the list unreadable or
# unwritable) is reported once after JOB_FAILURE_TICKS in a row. A list that
# existed and is gone is never rebuilt from the seed: that would drop the
# owner's pauses. It is reported at once, whatever failed before it.
#
# Only under ARCHON_RUN_AS=archon: in the other modes no wrapper list is in use.
#
# Usage: onboard-projects.sh [--dry-run]    # print what a tick would change
#
# State in $ONBOARD_STATE_DIR (default ~/.local/state/archon-cron/onboard):
#   setup-<name>   the steps are under way (project_setup_gap holds pickup)
#   list-seen      the list has existed; while it is there a missing list stops
#   job-<step>     how many ticks in a row could not do their job at <step>;
#                  a gone or misnamed list counts as list-gone, list-misnamed
#   failed-<key>   the failures already reported, one "<1|2> <step>" per line
#   outbox/        ntfys not delivered yet: title on line 1, then the message;
#                  a failure's is failed-<key>:<1|2>-<step>

set -uo pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/archon-projects.sh
source "$SCRIPT_DIR/lib/archon-projects.sh"
# shellcheck source=lib/lachesis.sh
source "$SCRIPT_DIR/lib/lachesis.sh"

DRY_RUN=0
case "${1:-}" in
  "") ;;
  --dry-run) DRY_RUN=1 ;;
  *) echo "usage: $(basename "$0") [--dry-run]" >&2; exit 2 ;;
esac

BASE_DIR="${BASE_DIR:-/mnt/ext-fast}"
PROJECT_ADD="${ARCHON_PROJECT_ADD:-/usr/local/sbin/archon-project-add}"
ONBOARD_STATE_DIR=$(onboard_state_dir)
LIST=$(host_projects_file)
OWNER_LIST="$LIST"   # what messages name
REPO_RE='^(alexsiri7|Alex-Siri-ltd)/([A-Za-z0-9][A-Za-z0-9._-]{0,99})$'

# A tick that hangs holds the lock, and with it every later tick.
gh_api() { timeout 60 gh api "$@" </dev/null; }

# plainly_named <owner/repo> — an allowed owner and a strict name. Anything else
# reaches no path and no command.
plainly_named() { [[ "${1,,}" =~ ${REPO_RE,,} && "$1" != *..* && "$1" != *.git ]]; }

log() { echo "$(date -Is) [onboard-projects]$([ "$DRY_RUN" = 0 ] || echo " DRY-RUN:") $*"; }

if ! runas_archon; then
  log "ARCHON_RUN_AS is $ARCHON_RUN_AS, not archon — nothing to do"
  exit 0
fi

if [ "$DRY_RUN" = 1 ]; then
  # The tick runs on copies of the list and the state, and prints what would
  # leave them.
  SANDBOX=$(mktemp -d) || exit 1
  trap 'rm -rf "$SANDBOX"' EXIT
  [ ! -f "$LIST" ] || cp "$LIST" "$SANDBOX/projects"
  [ ! -d "$ONBOARD_STATE_DIR" ] || cp -R "$ONBOARD_STATE_DIR" "$SANDBOX/state"
  LIST="$SANDBOX/projects" ONBOARD_STATE_DIR="$SANDBOX/state"
fi
export ARCHON_PROJECTS_FILE="$LIST"
(umask 077; mkdir -p "$ONBOARD_STATE_DIR/outbox") || exit 1
# A failure here shows when the list is written, where it is reported.
(umask 077; mkdir -p "$(dirname "$LIST")") || true

if [ "$DRY_RUN" = 0 ]; then
  exec 9>"$ONBOARD_STATE_DIR/lock"
  if ! flock -n 9; then log "the previous tick is still running"; exit 0; fi
  [ -n "${NTFY_TOPIC:-}" ] || NTFY_TOPIC=$(secret_get NTFY_TOPIC)
fi

# ------------------------------------------------------------------ messages
# queue_ntfy <key> <title> <message> — sent by flush_outbox, now or on a later
# tick, so a message is neither lost nor repeated.
queue_ntfy() { printf '%s\n%s\n' "$2" "$3" > "$ONBOARD_STATE_DIR/outbox/$1"; }

flush_outbox() {
  local f title message
  for f in "$ONBOARD_STATE_DIR"/outbox/*; do
    [ -f "$f" ] || continue
    title=$(head -n 1 "$f") message=$(tail -n +2 "$f")
    if [ "$DRY_RUN" = 1 ]; then log "would send: $title — $message"; continue; fi
    if [ -n "${NTFY_TOPIC:-}" ] \
        && curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s --fail -m 20 -o /dev/null \
             -H "Title: $title" -H "Priority: high" -H "Tags: factory" -d "$message"; then
      rm -f "$f"
    else
      log "ntfy not delivered, retrying next tick: $title"
    fi
  done
}

# ------------------------------------------------------------- the job itself
JOB_FAILURE_TICKS=3

# job_failed <step> <why> [ticks] [counter] — the tick could not do its job.
# Sent once, when it has failed this way <ticks> ticks in a row. Failures with
# different <ticks> need their own <counter> (default: the step), or one could
# start past its threshold and never be sent.
job_failed() {
  local key="${4:-${1// /-}}" n=0
  local count="$ONBOARD_STATE_DIR/job-$key"
  log "$2"
  [ ! -f "$count" ] || read -r n < "$count"
  n=$((n + 1))
  echo "$n" > "$count"
  [ "$n" -eq "${3:-$JOB_FAILURE_TICKS}" ] || return 0
  queue_ntfy "job-$key" "Project onboarding is failing" \
    "onboard-projects.sh failed at step '$1': $2. Until this is fixed no project is started or paused. It is retried every 15 minutes and not reported again."
}

job_recovered() { rm -f "$ONBOARD_STATE_DIR"/job-* "$ONBOARD_STATE_DIR"/outbox/job-*; }

# ---------------------------------------------------------------------- list
# replace_list <text> — becomes the list, in one move. Never an empty one: a
# list that lost its lines would make every paused project look new.
replace_list() {
  local tmp
  [ -n "$1" ] || return 1
  tmp=$(mktemp "$LIST.XXXXXX") || return 1
  if printf '%s\n' "$1" > "$tmp" && mv -T -- "$tmp" "$LIST"; then return 0; fi
  rm -f "$tmp"; return 1
}

# set_state <name> <state> [owner/repo] — the state of the project's line, and
# the repository when given; its comment is kept. A new line when it has none.
# The owner may have edited the list since the tick read it, so it is read
# again: 3, and nothing written, when the project is stopped by their word.
set_state() {
  local add="${3:-}" text now
  now=$(project_entries "$LIST" 2>/dev/null | awk -v n="${1,,}" 'tolower($1) == n { print $3 }')
  case "$now" in paused|cancelled|invalid) return 3 ;; esac
  text=$(awk -v key="${1,,}" -v state="$2" -v add="${add#alexsiri7/}" '
    {
      i = index($0, "#"); body = i ? substr($0, 1, i - 1) : $0; comment = i ? "  " substr($0, i) : ""
      n = split(body, f, " "); name = tolower(f[1]); sub(/^.*\//, "", name)
      if (n && name == key) { print (add == "" ? f[1] : add) " " state comment; found = 1 } else print
    }
    END { if (!found) print add " " state }' "$LIST") && replace_list "$text"
}

# seed_list — create the host's list from the seed, or add what it leaves out
# as stopped: a project missing from the owner's old list was left out on
# purpose and must not look new.
seed_list() {
  local missing
  if [ ! -f "$LIST" ]; then
    replace_list "$(
      echo "# The projects the factory runs: <repo> [active|paused|cancelled] [# comment]."
      echo "# Set paused or cancelled to stop one. onboard-projects.sh adds those registered"
      echo "# in Lachesis; the format is described in ops/cron/lib/project-repo.sh."
      grep -vE '^[[:space:]]*(#|$)' "$_PROJECTS_SEED"
    )" || return 1
    log "created $OWNER_LIST from $(basename "$_PROJECTS_SEED")"
    queue_ntfy list-created "Project list created" \
      "onboard-projects.sh found no $OWNER_LIST and created it from $(basename "$_PROJECTS_SEED"): the projects the seed has as active run. If you had a list elsewhere, or had stopped other projects, set them to paused in that file."
    return 0
  fi
  # An unreadable list would look empty, and be rewritten without its lines.
  [ -r "$LIST" ] || return 1
  missing=$({ project_entries "$LIST" 2>/dev/null | sed 's/^/list /'; project_entries "$_PROJECTS_SEED" | sed 's/^/seed /'; } \
    | awk '$1 == "list" { listed[tolower($2)] = 1; next }
           !(tolower($2) in listed) { sub(/^alexsiri7\//, "", $3); print $3, ($4 == "active" ? "paused" : $4) }')
  [ -n "$missing" ] || return 0
  replace_list "$(awk 1 "$LIST"; printf '%s' "$missing")" || return 1
  log "not in $OWNER_LIST, added as stopped: $(paste -sd';' <<<"$missing")"
}

# ------------------------------------------------------------------ one project
# The steps set STEP before they start and WHY when they fail. They return 1
# when they refuse or fail, 2 when GitHub did not answer, which is no verdict on
# the repository.
STEP="" WHY=""

last_line() { tail -n 1 <<<"$1" | cut -c1-200; }

# github_name <owner/repo> — the name GitHub has for it now: a transferred
# repository still answers to its old one. 1 when there is no such repository, 2
# (printing why) when GitHub did not say.
github_name() {
  local out
  if out=$(gh_api "repos/$1" --jq .full_name 2>&1); then printf '%s\n' "$out"; return 0; fi
  [[ "$out" == *"HTTP 404"* ]] && return 1
  github_error "$1" "$out"; return 2
}

github_error() { printf 'GitHub: %s\n' "$(last_line "${2:-no answer about $1}")"; }   # <owner/repo> <output>

# is_same_repo <owner/repo> <owner/repo> — 0 when GitHub knows both as one
# repository, 1 when not, 2 (with WHY) when it did not say.
is_same_repo() {
  [ "${1,,}" = "${2,,}" ] && return 0
  local a b rc
  a=$(github_name "$1"); rc=$?
  [ "$rc" != 2 ] || WHY="$a"
  [ "$rc" = 0 ] || return "$rc"
  b=$(github_name "$2"); rc=$?
  [ "$rc" != 2 ] || WHY="$b"
  [ "$rc" = 0 ] || return "$rc"
  [ "${a,,}" = "${b,,}" ]
}

# check_repository <owner/repo> <listed owner/repo or ""> — sets CANONICAL to
# the name GitHub has for it.
check_repository() {
  local out fork name other
  if ! out=$(gh_api "repos/$1" --jq '[.full_name, .fork] | @tsv' 2>&1); then
    if [[ "$out" == *"HTTP 404"* ]]; then WHY="GitHub has no such repository, or hides it from this account"; return 1; fi
    WHY=$(github_error "$1" "$out"); return 2
  fi
  IFS=$'\t' read -r CANONICAL fork <<<"$out"
  if ! [[ "$CANONICAL" =~ $REPO_RE ]]; then WHY="GitHub calls it $CANONICAL, not a repository of alexsiri7 or Alex-Siri-ltd"; return 1; fi
  if [ "$fork" != false ]; then WHY="it is a fork"; return 1; fi
  name="${CANONICAL##*/}" other="${1##*/}"
  if [ "${name,,}" != "${other,,}" ]; then WHY="it was renamed to $CANONICAL"; return 1; fi
  if [ -n "$2" ]; then
    WHY="$OWNER_LIST has $2 under that name"
    is_same_repo "$2" "$CANONICAL" || return
  fi
  # The wrapper's list holds bare names and it clones alexsiri7's first.
  [ "${CANONICAL%%/*}" = alexsiri7 ] && return 0
  other="alexsiri7/$name"
  out=$(github_name "$other")
  case $? in
    0) [ "${out,,}" = "${CANONICAL,,}" ] || { WHY="$other is a different repository with that name"; return 1; } ;;
    2) WHY="$out"; return 2 ;;
  esac
}

# clone_project <canonical owner/repo> <name> — the owner's clone, which the
# crons work in. It appears whole or not at all.
clone_project() {
  local dir="$BASE_DIR/$2" tmp out origin
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    WHY="$dir exists and is not a clone of https://github.com/$1"
    has_checkout "$dir" && origin=$(github_repo_of "$dir") && is_same_repo "$origin" "$1"
    return
  fi
  tmp=$(mktemp -d "$BASE_DIR/.onboard.XXXXXX") || { WHY="cannot write in $BASE_DIR"; return 1; }
  if out=$(GIT_TERMINAL_PROMPT=0 timeout 600 git clone -q "https://github.com/$1.git" "$tmp/clone" 2>&1) \
      && out=$(mv -T -- "$tmp/clone" "$dir" 2>&1); then
    rmdir "$tmp"; return 0
  fi
  rm -rf "$tmp"
  WHY="$(last_line "${out:-git clone timed out}")"; return 1
}

# set_up <registered owner/repo> <listed name or ""> <listed owner/repo or "">
set_up() {
  local full="$1" name="$2" repo out rc new CANONICAL=""
  STEP="owner"
  if ! plainly_named "$full"; then
    WHY="not a plainly named repository of alexsiri7 or Alex-Siri-ltd"; return 1
  fi
  STEP="repository"
  check_repository "$full" "$3" || return
  name="${name:-${CANONICAL##*/}}"
  full="${full%%/*}/$name" repo="${CANONICAL%%/*}/$name"
  STEP="write access"
  out=$(runas_wrapper repo-probe "$repo" 2>&1); rc=$?
  if [ "$rc" != 0 ]; then WHY=$(last_line "$out"); [ "$rc" != 75 ] || return 2; return 1; fi

  if [ "$DRY_RUN" = 1 ]; then
    log "would start $full: $(project_setup_gap "$name"); clone, wrapper list, factory clone, list"
    set_state "$name" active "$full"; rc=$?
    [ "$rc" = 3 ] || return "$rc"
    return 0
  fi
  STEP="clone"
  : > "$(project_setup_marker "$name")"
  clone_project "$CANONICAL" "$name" || return
  STEP="wrapper list"
  new=1; ! project_in_gate "$name" || new=0
  if ! out=$(sudo -n "$PROJECT_ADD" "$repo" 2>&1); then WHY=$(last_line "$out"); return 1; fi
  log "$full: $(last_line "$out")"
  # Sent even when a later step fails; the started message replaces it.
  if [ "$new" = 1 ] && project_in_gate "$name"; then
    queue_ntfy "added-${name,,}" "Factory access added: $name" \
      "$repo was added to $(project_gate_file), so the factory's wrapper accepts it. It is not running yet: its setup has steps left. Stopping the project does not take it out of that file."
  fi
  STEP="factory clone"
  # Its stdout only says which clone failed; the reason is on stderr.
  # With the owner the probe measured: the wrapper's list holds only the name.
  if ! out=$(runas_wrapper ensure-clones "$repo" 2>&1 >/dev/null); then
    log "$full: ensure-clones: $out"
    WHY=$(last_line "$out"); return 1
  fi
  STEP="list"
  queue_ntfy "started-${name,,}" "Project started: $name" \
    "$full is registered in Lachesis, was let through the factory's wrapper and has started in the factory: issues, reviews, audits and daily releases. To stop it, set $name to paused or cancelled in $OWNER_LIST."
  set_state "$name" active "$full"; rc=$?
  if [ "$rc" != 0 ]; then
    rm -f "$ONBOARD_STATE_DIR/outbox/started-${name,,}"
    if [ "$rc" != 3 ]; then WHY="cannot write $OWNER_LIST"; return 1; fi
    # Stopped while it was being set up: not started, and nothing has failed.
    # A queued "access added" message still goes out.
    rm -f "$(project_setup_marker "$name")"
    log "$full: stopped in $OWNER_LIST while it was being set up — not started"
    return 0
  fi
  rm -f "$(project_setup_marker "$name")" "$ONBOARD_STATE_DIR/outbox/added-${name,,}"
  log "$full: started"
}

# failure_key <owner/repo> — names its failure state. Never holds a ":".
failure_key() {
  local key="${1:0:120}"
  key="${key//[^A-Za-z0-9._-]/_}"; printf '%s\n' "failed-${key,,}"
}

# clear_failures <owner/repo> — it is up: a later failure is reported anew.
clear_failures() {
  local key; key=$(failure_key "$1")
  rm -f "$ONBOARD_STATE_DIR/$key" "$ONBOARD_STATE_DIR/outbox/$key":*
}

# report_failure <owner/repo> <1|2> — the failed STEP, with the status it
# returned. Each status is sent once until the project is up: a 2 must not hide a
# later 1, and after a 1 a 2 has nothing to add.
report_failure() {
  local shown key reported again="this step is not reported again" advice
  shown=$(tr -c '[:alnum:]._/\n-' '?' <<<"${1:0:120}")
  key=$(failure_key "$1")
  reported="$ONBOARD_STATE_DIR/$key"
  log "$shown: failed at step '$STEP': $WHY"
  grep -qxF -e "1 $STEP" -e "$2 $STEP" "$reported" 2>/dev/null && return 0
  case "$2:$STEP" in
    2:*) again="reported again only if it fails for another reason than GitHub not answering"
         advice="Nothing is known to be wrong with the repository." ;;
    # The list knows projects by bare name, which may be another project's here.
    1:owner|1:repository) advice="To stop trying, unregister or rename that repository." ;;
    *) advice="To stop trying, set '${shown##*/} cancelled' in $OWNER_LIST." ;;
  esac
  queue_ntfy "$key:$2-${STEP// /-}" "Project not started: ${shown##*/}" \
    "$shown is registered in Lachesis, but setting it up failed at step '$STEP': $WHY. It is retried every 15 minutes and $again. $advice" \
    && echo "$2 $STEP" >> "$reported"
}

# ---------------------------------------------------------------------- tick
# give_up <status> <step> <why> [ticks] [counter]
give_up() { job_failed "$2" "$3" "${4:-}" "${5:-}"; flush_outbox; exit "$1"; }

SEEN="$ONBOARD_STATE_DIR/list-seen"
if [ -e "$LIST" ]; then
  : > "$SEEN"
  rm -f "$ONBOARD_STATE_DIR/job-list-gone" "$ONBOARD_STATE_DIR/job-list-misnamed"
elif [ -e "$SEEN" ]; then
  give_up 1 "list" "$OWNER_LIST is gone — nothing changed. Restore it, or remove $(onboard_state_dir)/list-seen to have it created from the seed again" 1 list-gone
elif [ "$(host_projects_file)" != "$HOME/.config/archon-cron/projects" ] && [ -e "$HOME/.config/archon-cron/projects" ]; then
  give_up 1 "list" "ARCHON_PROJECTS_FILE names $OWNER_LIST, which does not exist, but $HOME/.config/archon-cron/projects does — nothing changed. Remove the assignment if the list was moved there" 1 list-misnamed
fi

mapfile -t REGISTERED < <(lachesis_repos)
if [ "${#REGISTERED[@]}" -eq 0 ]; then
  give_up 0 "list_repos" "Lachesis list_repos could not be read or is empty — nothing changed"
fi
if ! seed_list; then give_up 1 "list" "cannot read or write $OWNER_LIST"; fi
: > "$SEEN"
UNWRITTEN=""

registered_repo() {   # registered_repo <owner/repo>
  printf '%s\n' "${REGISTERED[@]}" | grep -ixF -- "$1" >/dev/null
}

# registered_as <name> <listed owner/repo> — what a project that is not
# registered under its listed owner is registered as after a transfer. 1 when it
# is not registered, 2 (with WHY) when GitHub did not say.
registered_as() {
  local full rc=1
  for full in "${REGISTERED[@]}"; do
    if [[ "${full,,}" != */"${1,,}" ]] || ! plainly_named "$full"; then continue; fi
    is_same_repo "$2" "$full"
    case $? in 0) NOW="$full"; return 0 ;; 2) rc=2 ;; esac
  done
  return "$rc"
}

while read -r name listed state; do
  if [ "$state" != active ] || registered_repo "$listed"; then continue; fi
  registered_as "$name" "$listed"
  case $? in
    0) set_state "$name" active "${NOW%%/*}/$name"
       case $? in
         0) log "$name: $listed is registered as $NOW now — list updated" ;;
         3) log "$name: stopped in $OWNER_LIST meanwhile — left as it is" ;;
         *) UNWRITTEN="$name" ;;
       esac
       continue ;;
    2) log "$name: cannot tell whether $listed is still registered, left as it is: $WHY"; continue ;;
  esac
  set_state "$name" "paused unregistered"
  case $? in
    0) ;;
    3) log "$name: stopped in $OWNER_LIST meanwhile — left as it is"; continue ;;
    *) UNWRITTEN="$name"; continue ;;
  esac
  log "$name: no longer registered in Lachesis — paused"
  queue_ntfy "unregistered-${name,,}" "Project paused: $name" \
    "$listed is not registered in Lachesis any more, so the factory stopped picking it up. Nothing was deleted; it starts again when it is registered again."
done < <(project_entries "$LIST")

[ "$DRY_RUN" = 1 ] || rm -rf "$BASE_DIR"/.onboard.??????   # left by a killed tick

for full in "${REGISTERED[@]}"; do
  entries=$(project_entries "$LIST" 2>/dev/null)
  # Without the list a paused project cannot be told from a new one.
  if [ -z "$entries" ]; then give_up 1 "list" "$OWNER_LIST cannot be read — stopping"; fi
  entry="${full##*/}" name="" listed="" state=""
  read -r name listed state < <(awk -v n="${entry,,}" 'tolower($1) == n' <<<"$entries")
  case "$state" in
    paused|cancelled|invalid) continue ;;
    active)
      if [ "${listed,,}" != "${full,,}" ]; then
        # Not registered itself: the pass above could not tell what it is.
        registered_repo "$listed" || continue
        rc=1
        if plainly_named "$full"; then is_same_repo "$listed" "$full"; rc=$?; fi
        case $rc in
          0) ;;   # both names of a repository being moved
          2) log "$full: cannot tell whether it is $listed: $WHY" ;;
          *) STEP="repository" WHY="$listed is registered under the same name and already runs"
             report_failure "$full" 1 ;;
        esac
        continue
      fi
      if [ -z "$(project_setup_gap "$name")" ]; then clear_failures "$full"; continue; fi ;;
  esac
  if set_up "$full" "$name" "$listed"; then
    clear_failures "$full"
  else
    report_failure "$full" $?
  fi
done

if [ -n "$UNWRITTEN" ]; then job_failed "list" "cannot write $OWNER_LIST (project $UNWRITTEN)"
else job_recovered; fi

flush_outbox
log "${#REGISTERED[@]} registered, $(project_entries "$LIST" 2>/dev/null | grep -c ' active$') active"
