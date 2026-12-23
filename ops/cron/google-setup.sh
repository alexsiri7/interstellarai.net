#!/usr/bin/env bash
# google-setup.sh — set up Google Cloud for the projects that declare what they
# need in .archon/google.json (crontab, hourly; #573). It runs with the owner's
# gcloud login. lib/google_setup.py does the work and lists what it never does;
# see README.md, "Google Cloud setup".
#
# Usage: google-setup.sh [--dry-run]
#          --dry-run reads everything, prints what would change, changes nothing
#        google-setup.sh --connect-doppler <repo>
#          run once per project by the owner, from a session where the Doppler
#          CLI is logged in: stores a service token that can write to that
#          project's prd config, and creates the Doppler project if there is none
#
# Secrets (Doppler factory/prd, lib/secrets.sh): NTFY_TOPIC. The per-project
# write tokens are in ~/.config/archon-cron/google-setup/<repo>.token (0600).

set -uo pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

CRON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="${BASE_DIR:-/mnt/ext-fast}"
TOKEN_DIR="$HOME/.config/archon-cron/google-setup"
STATE_DIR="$HOME/.local/state/archon-cron/google-setup"
# shellcheck source=lib/archon-projects.sh
. "$CRON_DIR/lib/archon-projects.sh"
load_archon_projects PROJECTS

usage() { echo "usage: $0 [--dry-run | --connect-doppler <repo>]" >&2; exit 2; }

# token_works <file> — Doppler accepts the token. The empty configuration keeps
# the CLI off the owner's own login.
token_works() {
  local cfg rc=0
  cfg=$(mktemp -d) || return 1
  DOPPLER_TOKEN=$(tr -d '[:space:]' < "$1") doppler --configuration "$cfg/doppler.yaml" \
    secrets --only-names --json >/dev/null 2>&1 || rc=$?
  rm -rf "$cfg"
  return "$rc"
}

connect_doppler() {
  local repo="$1" project known=0 listing
  for project in "${PROJECTS[@]}"; do [ "$project" = "$repo" ] && known=1; done
  [ "$known" -eq 1 ] || { echo "Not a project in archon-projects.txt." >&2; return 1; }

  umask 077
  mkdir -p "$TOKEN_DIR" && chmod 700 "$TOKEN_DIR" || return 1
  local file="$TOKEN_DIR/$repo.token"
  if [ -s "$file" ] && token_works "$file"; then
    echo "$repo is already connected; its token works and was kept."
    return 0
  fi

  listing=$(doppler projects --json) || { echo "Could not list the Doppler projects." >&2; return 1; }
  if ! jq -e --arg p "$repo" 'any(.[]; .name == $p)' >/dev/null <<<"$listing"; then
    doppler projects create "$repo" >/dev/null || { echo "Could not create the Doppler project." >&2; return 1; }
    echo "Created the Doppler project $repo."
  fi
  if ! doppler configs tokens create google-setup --project "$repo" --config prd \
      --access read/write --plain > "$file.new" || [ ! -s "$file.new" ]; then
    rm -f "$file.new"
    echo "Could not create the service token." >&2
    return 1
  fi
  mv "$file.new" "$file" || return 1
  echo "Connected: the setup job can now write to Doppler $repo, config prd."
}

ARGS=()
case "${1:-}" in
  "") ;;
  --dry-run) [ "$#" -eq 1 ] || usage; ARGS=(--dry-run) ;;
  --connect-doppler) [ "$#" -eq 2 ] || usage; connect_doppler "$2"; exit ;;
  *) usage ;;
esac

mkdir -p "$STATE_DIR" || exit 1
exec 9>"$STATE_DIR/lock"
if ! flock -n 9; then
  echo "[google-setup] another run holds the lock; nothing done"
  exit 0
fi

for p in "${PROJECTS[@]}"; do
  gh_repo=$(github_repo_of "$BASE_DIR/$p") || gh_repo="alexsiri7/$p"
  ARGS+=("$p=$gh_repo")
done

# shellcheck source=lib/secrets.sh
. "$CRON_DIR/lib/secrets.sh"
secrets_load NTFY_TOPIC
NTFY_TOPIC="${NTFY_TOPIC:-}" python3 "$CRON_DIR/lib/google_setup.py" "${ARGS[@]}"
