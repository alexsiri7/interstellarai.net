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
# registered again. Nothing is ever deleted.
#
# Only under ARCHON_RUN_AS=archon: in the other modes no wrapper list is in use.
#
# Usage: onboard-projects.sh [--dry-run]    # print what a tick would change
#
# State in $ONBOARD_STATE_DIR (default ~/.local/state/archon-cron/onboard):
#   setup-<name>   the steps are under way (project_setup_gap holds pickup)
#   failed-<key>   the failed steps already reported, one per line
#   outbox/        ntfys not delivered yet: title on line 1, then the message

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
ONBOARD_STATE_DIR="${ONBOARD_STATE_DIR:-$HOME/.local/state/archon-cron/onboard}"
LIST=$(host_projects_file)
OWNER_LIST="$LIST"   # what messages name
REPO_RE='^(alexsiri7|Alex-Siri-ltd)/([A-Za-z0-9][A-Za-z0-9._-]{0,99})$'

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
(umask 077; mkdir -p "$ONBOARD_STATE_DIR/outbox" "$(dirname "$LIST")") || exit 1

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

# set_state <name> <state> [owner/repo] — the state of the project's line, its
# comment kept; a new line for <owner/repo> when it has none.
set_state() {
  local add="${3:-}" text
  text=$(awk -v key="${1,,}" -v state="$2" -v add="${add#alexsiri7/}" '
    {
      i = index($0, "#"); body = i ? substr($0, 1, i - 1) : $0; comment = i ? "  " substr($0, i) : ""
      n = split(body, f, " "); name = tolower(f[1]); sub(/^.*\//, "", name)
      if (n && name == key) { print f[1] " " state comment; found = 1 } else print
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
    return 0
  fi
  missing=$({ project_entries "$LIST" 2>/dev/null | sed 's/^/list /'; project_entries "$_PROJECTS_SEED" | sed 's/^/seed /'; } \
    | awk '$1 == "list" { listed[tolower($2)] = 1; next }
           !(tolower($2) in listed) { sub(/^alexsiri7\//, "", $3); print $3, ($4 == "active" ? "paused" : $4) }')
  [ -n "$missing" ] || return 0
  replace_list "$(awk 1 "$LIST"; printf '%s' "$missing")" || return 1
  log "not in $OWNER_LIST, added as stopped: $(paste -sd';' <<<"$missing")"
}

# ------------------------------------------------------------------ one project
# The steps set STEP before they start and WHY when they fail.
STEP="" WHY=""

last_line() { tail -n 1 <<<"$1" | cut -c1-200; }

# is_same_repo <owner/repo> <canonical owner/repo> — whether GitHub knows both
# as one repository: a transferred one still answers to its old name.
is_same_repo() {
  [ "${1,,}" = "${2,,}" ] && return 0
  local now
  now=$(gh api "repos/$1" --jq .full_name 2>/dev/null) && [ "${now,,}" = "${2,,}" ]
}

# check_repository <owner/repo> <listed owner/repo or ""> — sets CANONICAL to
# the name GitHub has for it.
check_repository() {
  local out fork name other
  if ! out=$(gh api "repos/$1" --jq '[.full_name, .fork] | @tsv' 2>&1); then
    WHY="GitHub: $(last_line "$out")"; return 1
  fi
  IFS=$'\t' read -r CANONICAL fork <<<"$out"
  if ! [[ "$CANONICAL" =~ $REPO_RE ]]; then WHY="GitHub calls it $CANONICAL, not a repository of alexsiri7 or Alex-Siri-ltd"; return 1; fi
  if [ "$fork" != false ]; then WHY="it is a fork"; return 1; fi
  name="${CANONICAL##*/}" other="${1##*/}"
  if [ "${name,,}" != "${other,,}" ]; then WHY="it was renamed to $CANONICAL"; return 1; fi
  if [ -n "$2" ] && ! is_same_repo "$2" "$CANONICAL"; then
    WHY="$OWNER_LIST has $2 under that name"; return 1
  fi
  # The wrapper's list holds bare names and it clones alexsiri7's first.
  [ "${CANONICAL%%/*}" = alexsiri7 ] && return 0
  other="alexsiri7/$name"
  if out=$(gh api "repos/$other" --jq .full_name 2>&1); then
    [ "${out,,}" = "${CANONICAL,,}" ] || { WHY="$other is a different repository with that name"; return 1; }
  elif [[ "$out" != *"HTTP 404"* ]]; then
    WHY="GitHub: $(last_line "$out")"; return 1
  fi
}

# clone_project <canonical owner/repo> <name> — the owner's clone, which the
# crons work in. It appears whole or not at all.
clone_project() {
  local dir="$BASE_DIR/$2" tmp out origin
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    if has_checkout "$dir" && origin=$(github_repo_of "$dir") && is_same_repo "$origin" "$1"; then return 0; fi
    WHY="$dir exists and is not a clone of https://github.com/$1"; return 1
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
  local full="$1" name="$2" out CANONICAL=""
  STEP="owner"
  if ! [[ "${full,,}" =~ ${REPO_RE,,} ]] || [[ "$full" == *..* || "$full" == *.git ]]; then
    WHY="not a plainly named repository of alexsiri7 or Alex-Siri-ltd"; return 1
  fi
  STEP="repository"
  check_repository "$full" "$3" || return 1
  name="${name:-${CANONICAL##*/}}"
  full="${CANONICAL%%/*}/$name"
  STEP="write access"
  if ! out=$(runas_wrapper repo-probe "$full" 2>&1); then WHY=$(last_line "$out"); return 1; fi

  if [ "$DRY_RUN" = 1 ]; then
    log "would start $full: $(project_setup_gap "$name"); clone, wrapper list, factory clone, list"
    set_state "$name" active "$full"
    return 0
  fi
  STEP="clone"
  : > "$(project_setup_marker "$name")"
  clone_project "$CANONICAL" "$name" || return 1
  STEP="wrapper list"
  if ! out=$(sudo -n "$PROJECT_ADD" "$full" 2>&1); then WHY=$(last_line "$out"); return 1; fi
  log "$full: $(last_line "$out")"
  STEP="factory clone"
  if ! out=$(runas_wrapper ensure-clones "$name" 2>&1); then WHY=$(last_line "$out"); return 1; fi
  STEP="list"
  queue_ntfy "started-${name,,}" "Project started: $name" \
    "$full is registered in Lachesis and has started in the factory: issues, reviews, audits and daily releases. To stop it, set $name to paused or cancelled in $OWNER_LIST."
  if ! set_state "$name" active "$full"; then
    rm -f "$ONBOARD_STATE_DIR/outbox/started-${name,,}"
    WHY="cannot write $OWNER_LIST"; return 1
  fi
  rm -f "$(project_setup_marker "$name")"
  log "$full: started"
}

# report_failure <owner/repo> — the failed STEP, once until the project is up.
report_failure() {
  local shown key reported
  shown=$(tr -c '[:alnum:]._/\n-' '?' <<<"${1:0:120}")
  key="${shown//[^A-Za-z0-9._-]/_}"; key="${key,,}"
  reported="$ONBOARD_STATE_DIR/failed-$key"
  log "$shown: failed at step '$STEP': $WHY"
  grep -qxF -- "$STEP" "$reported" 2>/dev/null && return 0
  queue_ntfy "failed-$key-${STEP// /-}" "Project not started: ${shown##*/}" \
    "$shown is registered in Lachesis, but setting it up failed at step '$STEP': $WHY. It is retried every 15 minutes and this step is not reported again. To stop trying, add '${shown##*/} cancelled' to $OWNER_LIST." \
    && echo "$STEP" >> "$reported"
}

# ---------------------------------------------------------------------- tick
answer=$(lachesis_call list_repos '{}' 2>/dev/null) || answer=""
# FastMCP answers with one array or one object per row (lachesis_registered).
mapfile -t REGISTERED < <(jq -sr '
  .[] | (if type == "array" then .[] else . end) | .repo_name? // empty
  | select(type == "string") | gsub("[[:cntrl:]]"; "?")' <<<"$answer" 2>/dev/null)
if [ "${#REGISTERED[@]}" -eq 0 ]; then
  log "Lachesis list_repos could not be read or is empty — nothing changed"
  flush_outbox
  exit 0
fi
if ! seed_list; then log "cannot write $OWNER_LIST"; exit 1; fi

registered_name() {   # registered_name <name>, whoever owns it
  printf '%s\n' "${REGISTERED[@]##*/}" | grep -ixF -- "$1" >/dev/null
}
registered_repo() {   # registered_repo <owner/repo>
  printf '%s\n' "${REGISTERED[@]}" | grep -ixF -- "$1" >/dev/null
}

while read -r name _ state; do
  if [ "$state" != active ] || registered_name "$name"; then continue; fi
  if ! set_state "$name" "paused unregistered"; then log "$name: cannot write $OWNER_LIST"; continue; fi
  log "$name: no longer registered in Lachesis — paused"
  queue_ntfy "unregistered-${name,,}" "Project paused: $name" \
    "$name is not registered in Lachesis any more, so the factory stopped picking it up. Nothing was deleted; it starts again when it is registered again."
done < <(project_entries "$LIST")

[ "$DRY_RUN" = 1 ] || rm -rf "$BASE_DIR"/.onboard.??????   # left by a killed tick

for full in "${REGISTERED[@]}"; do
  entries=$(project_entries "$LIST" 2>/dev/null)
  # Without the list a paused project cannot be told from a new one.
  if [ -z "$entries" ]; then log "$OWNER_LIST cannot be read — stopping"; exit 1; fi
  entry="${full##*/}" name="" listed="" state=""
  read -r name listed state < <(awk -v n="${entry,,}" 'tolower($1) == n' <<<"$entries")
  case "$state" in
    paused|cancelled|invalid) continue ;;
    active)
      if [ "${listed,,}" != "${full,,}" ] && registered_repo "$listed"; then
        STEP="repository" WHY="$listed is registered under the same name and already runs"
        report_failure "$full"; continue
      fi
      [ -n "$(project_setup_gap "$name")" ] || continue ;;
  esac
  if set_up "$full" "$name" "$listed"; then
    key="failed-${full//\//_}"; key="${key,,}"
    rm -f "$ONBOARD_STATE_DIR/$key" "$ONBOARD_STATE_DIR/outbox/$key"-*
  else
    report_failure "$full"
  fi
done

flush_outbox
log "${#REGISTERED[@]} registered, $(project_entries "$LIST" 2>/dev/null | grep -c ' active$') active"
