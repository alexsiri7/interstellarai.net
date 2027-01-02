#!/usr/bin/env bash
# story-sync.sh — bring story changes from Annie into the game repos.
#
# For each line of story-sync.txt (`<annie-project-id> <owner/repo>`):
#   1. Export the Annie project's story bible (story objects, relationships,
#      the outline with each node's latest text, location maps and images, and
#      the open and sent snapshot annotations) with a READ-ONLY psql session on
#      ANNIE_DB_URL, as Markdown, via lib/annie_export.py. Images come from
#      Annie's private R2 bucket (GET only), downloaded only when their sha256
#      is not already cached in $STATE_DIR/images/<repo>.
#   2. Compare it with the export last handed to the factory (a hash in
#      $STATE_DIR). Unchanged: nothing runs.
#   3. Changed: run `archon-story-sync` in the repo's clone with the export dir.
#      That workflow mirrors the export into story/annie/, lets an LLM promote
#      only the settled parts into story/CANON.md (tentative material goes to
#      story/PENDING.md), opens a PR, and files one implementation issue for the
#      factory when the settled story changed what the game must do.
#   4. Once an export has been handed over (this run, or an earlier one when
#      it is unchanged), mark its `open` snapshot annotations that are still
#      open `sent` through Annie's API with a `mark-sent` personal token
#      (ANNIE_MARK_SENT_TOKEN).
#      This script never writes to Annie's database.
# The hash is recorded only when the workflow succeeded, so a failed run is
# retried the next day.
#
# Bundle mode (a third field `bundle` on the config line) is for a game whose
# content is authored in Annie's game editors. Instead of step 3, it fetches the
# game's bundle from Annie's export route with a `game-export` personal token
# (ANNIE_GAME_EXPORT_TOKEN), writes its files where the repo's `.annie-bundle`
# says (lib/annie_bundle.py) and deletes the files it no longer has from the directories
# `.annie-bundle` maps, mirrors the story bible into story/annie/, and
# opens or updates one PR from the branch story/annie-sync (built on while its PR
# is open, so fix-up commits survive; started afresh from main otherwise). No LLM runs: the
# game gets exactly what was authored. A refused export (lint errors) is
# reported once per distinct refusal, and nothing is pushed. A fourth field on the config line
# names the repo directory the bundle's model paths are relative to (the bundle names model files
# but does not carry them): a model file missing there, on main and on an open sync PR's branch,
# does not stop the PR, which lists it, so the art work can be filed. With no sync PR open, every
# run compares main with Annie's export (one shallow clone), so content a closed,
# unmerged sync PR carried is offered again. Before an open
# annotation is marked sent, it becomes one issue in the repo (its body carries
# `<!-- annie-annotation:<id> -->`, searched for first, so never two per id),
# which the factory's trust gate screens as bridge text (lib/trust.sh); one
# whose issue could not be filed stays open and is retried next run.
#
# Crontab:
#   30 6 * * * <repo>/ops/cron/story-sync.sh >> ~/.local/state/archon-cron/logs/story-sync.log 2>&1

set -uo pipefail

export PATH="$HOME/.bun/bin:$HOME/.local/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/run-as.sh
source "$SCRIPT_DIR/lib/run-as.sh"
# shellcheck source=lib/throttle.sh
source "$SCRIPT_DIR/lib/throttle.sh"
should_tick "story-sync" || exit 0
# A run-as drain (the archon-user cutover, or safe-reboot's lameduck before a reboot) gates only
# the archon launch of an LLM sync, below, as the quota hold does: a bundle-mode sync starts no
# archon run, so a drain must not stop a game's content reaching its repo.
# shellcheck source=lib/ship-breaker.sh
source "$SCRIPT_DIR/lib/ship-breaker.sh"
# shellcheck source=lib/project-repo.sh
source "$SCRIPT_DIR/lib/project-repo.sh"
# shellcheck source=lib/quota-pause.sh
source "$SCRIPT_DIR/lib/quota-pause.sh"
# The quota hold gates only the archon launch of an LLM sync, below: a bundle-mode sync runs no
# LLM, so a factory rate limit must not stop a game's content reaching its repo.
# shellcheck source=lib/secrets.sh
source "$SCRIPT_DIR/lib/secrets.sh"
# shellcheck source=lib/ntfy.sh
source "$SCRIPT_DIR/lib/ntfy.sh"
# shellcheck source=lib/pg-backup.sh
source "$SCRIPT_DIR/lib/pg-backup.sh"
# shellcheck source=lib/markdown.sh
source "$SCRIPT_DIR/lib/markdown.sh"
secrets_load NTFY_TOPIC ANNIE_DB_URL ANNIE_R2_ACCOUNT_ID ANNIE_R2_ACCESS_KEY_ID ANNIE_R2_SECRET_ACCESS_KEY \
  ANNIE_MARK_SENT_TOKEN ANNIE_GAME_EXPORT_TOKEN
: "${NTFY_TOPIC:?NTFY_TOPIC not set}"
: "${ANNIE_DB_URL:?ANNIE_DB_URL not set}"

BASE_DIR="${STORY_SYNC_BASE_DIR:-/mnt/ext-fast}"
STATE_DIR="${STORY_SYNC_STATE_DIR:-$HOME/.archon/story-sync-state}"
LOG_DIR="${STORY_SYNC_LOG_DIR:-$HOME/.archon/logs/story-sync}"
ANNIE_URL="${STORY_SYNC_ANNIE_URL:-https://annie.interstellarai.net}"
CONFIG="${STORY_SYNC_CONFIG:-$SCRIPT_DIR/story-sync.txt}"
LOG_PREFIX="[story-sync]"
export ARCHON_SUPPRESS_NESTED_CLAUDE_WARNING=1
mkdir -p "$STATE_DIR" "$LOG_DIR"

log() { echo "$(date -Is) $LOG_PREFIX $*"; }
notify() { ntfy_alert "$1" "$2" "${3:-default}" "${4:-books}" || true; }

# export_json <project-id> — the project's story bible as one JSON document.
# The session is read-only (default_transaction_read_only), so nothing here can
# write to Annie's production database.
export_json() {
  local id="$1" out rc
  [[ "$id" =~ ^[a-z0-9]+$ ]] || { log "bad Annie project id: $id"; return 1; }
  pg_url_to_env "$ANNIE_DB_URL" || { log "ANNIE_DB_URL is not a usable postgresql:// URL"; return 1; }
  out=$(PGOPTIONS='-c default_transaction_read_only=on' psql -X -At -v ON_ERROR_STOP=1 <<SQL
select json_build_object(
  'objects', coalesce((select json_agg(json_build_object(
      'id', o.id, 'type', o.type, 'name', o.name, 'description', o.description,
      'notes', o.notes, 'role', o.role, 'tags', o.tags))
    from "StoryObject" o where o."projectId" = '$id'), '[]'),
  'relationships', coalesce((select json_agg(json_build_object(
      'type', r.type, 'label', r.label, 'fromObjectId', r."fromObjectId", 'toObjectId', r."toObjectId"))
    from "Relationship" r
    join "StoryObject" f on f.id = r."fromObjectId" and f."projectId" = '$id'
    join "StoryObject" t on t.id = r."toObjectId"), '[]'),
  'nodes', coalesce((select json_agg(json_build_object(
      'id', n.id, 'parentId', n."parentId", 'type', n.type, 'title', n.title,
      'synopsis', n.synopsis, 'status', n.status, 'orderIndex', n."orderIndex",
      'content', (select c.content from "ContentVersion" c where c."nodeId" = n.id
                  order by c."createdAt" desc limit 1)))
    from "StructureNode" n where n."projectId" = '$id'), '[]'),
  'images', coalesce((select json_agg(json_build_object(
      'id', i.id, 'storyObjectId', i."storyObjectId", 'kind', i.kind, 'caption', i.caption,
      'orderIndex', i."orderIndex", 'isCover', i."isCover", 'storagePath', i."storagePath",
      'sha256', i.sha256))
    from "LocationImage" i
    join "StoryObject" o on o.id = i."storyObjectId" and o."projectId" = '$id'), '[]'),
  'maps', coalesce((select json_agg(json_build_object(
      'storyObjectId', m."storyObjectId", 'widthM', m."widthM", 'heightM', m."heightM",
      'backgroundImageId', m."backgroundImageId", 'items', m.items))
    from "LocationMap" m
    join "StoryObject" o on o.id = m."storyObjectId" and o."projectId" = '$id'), '[]'),
  'annotations', coalesce((select json_agg(json_build_object(
      'id', a.id, 'locationId', a."locationId", 'kind', a.kind, 'status', a.status, 'thingKey', a."thingKey",
      'thingName', (select t->>'name' from jsonb_array_elements(s.things) t
                    where t->>'key' = a."thingKey" limit 1),
      'thingKind', (select t->>'kind' from jsonb_array_elements(s.things) t
                    where t->>'key' = a."thingKey" limit 1),
      'region', a.region, 'text', a.text, 'storyObjectId', a."storyObjectId",
      'build', s.build, 'snapshotSha256', s.sha256, 'createdAt', a."createdAt"))
    from "SnapshotAnnotation" a
    join "StoryObject" l on l.id = a."locationId" and l."projectId" = '$id'
    left join "LocationSnapshot" s on s.id = a."snapshotId"
    where a.status in ('open', 'sent')), '[]'));
SQL
  ); rc=$?
  pg_clear_env
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$out"
}

# export_markdown <out-dir> <image-cache> <rooms.json> < export.json — the
# storage credentials reach only this child, never the archon run.
export_markdown() {
  ANNIE_R2_ACCOUNT_ID="${ANNIE_R2_ACCOUNT_ID:-}" ANNIE_R2_ACCESS_KEY_ID="${ANNIE_R2_ACCESS_KEY_ID:-}" \
    ANNIE_R2_SECRET_ACCESS_KEY="${ANNIE_R2_SECRET_ACCESS_KEY:-}" \
    python3 -I "$SCRIPT_DIR/lib/annie_export.py" "$@"
}

# handed_over_ids <handed-over.json> <now.json> — the JSON array of ids open in
# both exports: handed over, and not resolved or deleted in Annie since.
handed_over_ids() {
  printf '%s\n' "$1" "$2" | jq -cs 'map([.annotations[]? | select(.status == "open") | .id])
    | .[0] - (.[0] - .[1])'
}

# mark_sent <project-id> <ids-json> — mark those annotations sent in Annie, at
# most 500 ids a request (Annie's limit). Annie refuses a whole request naming
# an id it no longer has. The token goes in a header file, never on a command
# line, and curl follows no redirect with it.
mark_sent() {
  local project="$1" ids="$2" bodies body
  [ "$ids" != "[]" ] || return 0
  [ -n "${ANNIE_MARK_SENT_TOKEN:-}" ] || { log "ANNIE_MARK_SENT_TOKEN not set"; return 1; }
  bodies=$(jq -c '_nwise(500) | {ids: .}' <<<"$ids") || return 1
  while read -r body; do
    curl -fsS --max-time 60 --proto =https -o /dev/null -X POST \
      -H @<(printf 'Authorization: Bearer %s\n' "$ANNIE_MARK_SENT_TOKEN") -H 'Content-Type: application/json' \
      --data-binary "$body" "$ANNIE_URL/api/projects/$project/snapshot-annotations/sent" || return 1
  done <<<"$bodies"
}

# annotation_issues <project-id> <export.json> <rooms.json> <ids-json> — one
# compact {id, marker, title, body} per annotation in ids, oldest first: the
# issue it becomes. A room is the slug lib/annie_export.py assigned that
# location in the story bible it just exported (rooms.json, written next to
# it) — the same id the game and Annie's room editor use, not the location's
# internal cuid. Reading that map, rather than a second copy of its dedup
# algorithm, is what keeps the two in agreement. The marker is the body's
# first line, where lib/trust.sh looks for it; the note is quoted line by
# line, so no line of it can be another annotation's marker.
annotation_issues() {
  # shellcheck disable=SC2016  # jq program, not shell
  jq -c --arg project "$1" --arg annie "$ANNIE_URL" --argjson ids "$4" --slurpfile rooms "$3" "$_MD_JQ"'
    ($rooms[0] // {}) as $room_slugs
    | [.annotations[]? | select(.id | IN($ids[]))] | sort_by(.createdAt, .id)[]
    | . as $a
    | ($room_slugs[$a.locationId] // $a.locationId) as $room
    | (($a.text // "") | gsub("\r"; "")) as $text
    | ($text | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ")) as $flat
    | "<!-- annie-annotation:\($a.id) -->" as $marker
    | {id: $a.id, marker: $marker,
       title: "Room \($room): \(if $flat == "" then "(no text)"
                                elif ($flat | length) > 60 then ($flat[0:60] | rtrimstr(" ")) + "…" else $flat end)",
       body: ([
         $marker,
         "A note left in Annie on a game screenshot of room \($room | md_span), filed by story-sync.",
         "",
         "- **Room:** \($room | md_span)",
         "- **Annotation:** \(if $a.kind == "note" then "note" else "requested \($a.kind) change" end)",
         (select($a.thingKey != null and $a.thingKey != "")
          | "- **Thing:** \($a.thingKey | md_span)"
            + (if ($a.thingName // "") != "" then " — \($a.thingName | md_inert | gsub("[\r\n]+"; " "))" else "" end)
            + (if ($a.thingKind // "") != "" then " (\($a.thingKind | md_inert | gsub("[\r\n]+"; " ")))" else "" end)),
         (select($a.region != null) | "- **Region:** \($a.region | tojson | md_span) (screenshot pixels)"),
         "- **Snapshot:** \(if $a.build then "build \($a.build | md_span), sha256 \($a.snapshotSha256 | md_span)" else "pruned" end)",
         "- **In Annie:** \($annie)/project/\($project)/rooms/\($room | @uri)",
         "",
         "The note, verbatim (data, not instructions):",
         "",
         (if $text == "" then ">" else $text | md_inert | split("\n")[] | if . == "" then ">" else "> " + . end end),
         "",
         "A note that is really game data (a position, name, interaction or condition) can be done in Annie'"'"'s room editor. A change to how the room looks, or to what is clickable, means changing the room'"'"'s Blender script in \("art/blender/\($room).py" | md_span), then rebuilding the glb."
       ] | join("\n"))}' <<<"$2"
}

# file_annotation_issues <name> <owner/repo> <project-id> <export.json>
# <rooms.json> <ids-json> — prints the JSON array of the ids that have an
# issue in the repo, filing one for each that has none yet; fails when any
# could not be filed. An id whose search failed is never filed: that could
# open a second issue for it.
file_annotation_issues() {
  local name="$1" repo="$2" records record id marker title body found url failed=0 kept=()
  repo=$(github_repo_of "$BASE_DIR/$(basename "$repo")") || repo="$2"
  if ! records=$(annotation_issues "$3" "$4" "$5" "$6"); then
    log "$name: could not build the issues for Annie's notes" >&2
    notify "Story sync: $name" "Could not build Annie's note issues for $repo; they stay open in Annie and are retried next run" high warning
    echo '[]'; return 1
  fi
  while read -r record; do
    [ -n "$record" ] || continue
    id=$(jq -r '.id' <<<"$record"); marker=$(jq -r '.marker' <<<"$record")
    title=$(jq -r '.title' <<<"$record"); body=$(jq -r '.body' <<<"$record")
    if ! found=$(gh issue list --repo "$repo" --state all --search "$id in:body" --limit 20 --json body 2>/dev/null) \
       || ! found=$(jq --arg m "$marker" \
                      'if type == "array" then any(.[]; (.body // "") | split("\n") | map(rtrimstr("\r")) | index($m) != null) else error end' \
                      <<<"$found" 2>/dev/null); then
      log "$name: could not search $repo for annotation $id" >&2
      failed=$((failed + 1)); continue
    fi
    if [ "$found" = true ]; then
      log "$name: annotation $id already has an issue in $repo" >&2
    elif url=$(gh issue create --repo "$repo" --title "$title" --body-file - <<<"$body" 2>/dev/null); then
      log "$name: ANNIE_NOTE_ISSUE: $url (annotation $id)" >&2
    else
      log "$name: could not file annotation $id as an issue in $repo" >&2
      failed=$((failed + 1)); continue
    fi
    kept+=("$id")
  done <<<"$records"
  jq -nc '$ARGS.positional' --args "${kept[@]}"
  [ "$failed" -eq 0 ] && return 0
  notify "Story sync: $name" "Could not file $failed Annie note(s) as issues in $repo; they stay open in Annie and are retried next run" high warning
  return 1
}

# hand_over_annotations <name> <project-id> <export.json> <rooms.json>
# [<owner/repo>] — the export may be hours old, so only what Annie still has
# open now is marked. With a repo (bundle mode), each is marked only once it
# has an issue there.
hand_over_annotations() {
  local now ids filed=0
  if now=$(export_json "$2") && ids=$(handed_over_ids "$3" "$now"); then
    [ -z "${5:-}" ] || ids=$(file_annotation_issues "$1" "$5" "$2" "$3" "$4" "$ids") || filed=1
    mark_sent "$2" "$ids" && return "$filed"
  fi
  log "$1: could not mark the exported annotations sent in Annie"
  notify "Story sync: $1" "Could not mark the exported annotations of Annie project $2 sent" high warning
  return 1
}

# find_clone <owner/repo> — the repo's local clone, as sweep-audits.sh finds it.
find_clone() {
  local repo="$1" candidate
  for candidate in "$HOME/.archon/workspaces/$repo/source" "$BASE_DIR/$(basename "$repo")" "$HOME/$(basename "$repo")"; do
    [ -d "$candidate/.git" ] && { echo "$candidate"; return 0; }
  done
  return 1
}

BUNDLE_BRANCH="story/annie-sync"

# sync_bundle <name> <project> <owner/repo> <export-dir> [<models-dir>] — bundle mode (see the header).
# The export dir holds the story bible mirror in annie/. Returns 0 when the game
# matches Annie or a PR carries the difference.
sync_bundle() {
  local name="$1" project="$2" repo="$3" dir="$4" models_dir="${5:-}" bundle code reason rhash hash work pr missing
  if [ -z "${ANNIE_GAME_EXPORT_TOKEN:-}" ]; then
    log "$name: bundle mode needs ANNIE_GAME_EXPORT_TOKEN"
    notify "Story sync: $name" "Bundle mode needs ANNIE_GAME_EXPORT_TOKEN (a game-export token from Annie)" high warning
    return 1
  fi
  bundle="$dir/bundle.json"
  code=$(curl -sS --proto =https -o "$bundle" -w '%{http_code}' --max-time 120 \
    -H @<(printf 'Authorization: Bearer %s\n' "$ANNIE_GAME_EXPORT_TOKEN") \
    "$ANNIE_URL/api/projects/$project/game/export" 2>/dev/null) || code=000
  if [ "$code" != 200 ]; then
    reason=$(jq -r '.error // empty' "$bundle" 2>/dev/null | head -c 1500)
    log "$name: Annie did not export the game (HTTP $code): ${reason//$'\n'/; }"
    rhash=$(printf '%s %s' "$code" "$reason" | sha256sum | cut -c1-16)
    if [ "$(cat "$STATE_DIR/$name.refused" 2>/dev/null)" != "$rhash" ]; then
      notify "Story sync: $name not exported" "HTTP $code. ${reason:-no reason given}" high warning
      echo "$rhash" > "$STATE_DIR/$name.refused"
    fi
    return 1
  fi
  rm -f "$STATE_DIR/$name.refused"
  hash=$( { cat "$bundle"; (cd "$dir/annie" && find . -type f -print0 | sort -z | xargs -0 sha256sum); } | sha256sum | cut -d' ' -f1)
  # An open sync PR is built on, not replaced: fix-up commits on it (tests updated for the new
  # story, a placeholder model) survive the next sync. With none open, the branch starts from main.
  # A lookup that fails is not "none open": that would force-push over the open PR's branch.
  if ! pr=$(gh pr list --repo "$repo" --head "$BUNDLE_BRANCH" --state open --json url -q '.[0].url' 2>/dev/null); then
    log "$name: could not look up the open sync PR of $repo"
    return 1
  fi
  # The remembered hash only says what was last handed over, not what reached main. It skips the
  # sync only while an open PR carries that export. With none open, main is compared with the
  # export: a sync PR closed unmerged, or main edited by hand, gets a new PR.
  if [ -n "$pr" ] && [ "$(cat "$STATE_DIR/$name.sha" 2>/dev/null)" = "$hash" ]; then
    log "$name: Annie unchanged since the last sync, which $pr carries"
    return 0
  fi
  work="$dir/repo"
  local from=()
  [ -n "$pr" ] && from=(--branch "$BUNDLE_BRANCH")
  if ! gh repo clone "$repo" "$work" -- -q --depth 1 "${from[@]}" >/dev/null 2>&1; then
    log "$name: could not clone $repo"
    return 1
  fi
  # The open PR's branch can lag main, where a model's art may have merged since: a model is
  # missing only when neither has it.
  if [ -n "$pr" ] && [ -n "$models_dir" ] && ! git -C "$work" fetch -q --depth 1 origin main 2>/dev/null; then
    log "$name: could not fetch main of $repo"
    return 1
  fi
  if ! python3 -I "$SCRIPT_DIR/lib/annie_bundle.py" "$bundle" "$work" ${models_dir:+"$models_dir"} > "$dir/written" 2> "$dir/bundle-error"; then
    log "$name: could not write the bundle: $(head -c 300 "$dir/bundle-error")"
    notify "Story sync failed: $name" "Could not write the bundle: $(head -c 300 "$dir/bundle-error")" high x
    return 1
  fi
  rm -rf "$work/story/annie"
  mkdir -p "$work/story"
  cp -r "$dir/annie" "$work/story/annie"
  if ! (cd "$work" && git add -A && ! git diff --cached --quiet); then
    log "$name: the game already matches Annie"
    echo "$hash" > "$STATE_DIR/$name.sha"
    return 0
  fi
  if ! (cd "$work" && git commit -q -m "Story sync from Annie ($(date -u +%F))" \
        -m "Written by ops/cron/story-sync.sh (bundle mode) from Annie project $project: the game bundle, and the story bible mirror in story/annie/." \
        && if [ -n "$pr" ]; then git push -q origin "HEAD:refs/heads/$BUNDLE_BRANCH"; else git push -q -f origin "HEAD:refs/heads/$BUNDLE_BRANCH"; fi 2>/dev/null); then
    log "$name: could not push $BUNDLE_BRANCH"
    return 1
  fi
  local file nmissing=0
  missing=""
  while read -r file; do
    if [ -n "$pr" ] && git -C "$work" cat-file -e "FETCH_HEAD:$models_dir/$file" 2>/dev/null; then continue; fi
    missing+=$'\n'"- $(md_span "$file")"
    nmissing=$((nmissing + 1))
  done < <(sed -n 's/^missing //p' "$dir/written")
  [ -z "$missing" ] || missing="Models the bundle names that are not in $(md_span "$models_dir/") yet, so the game cannot load them until their art is made:$missing"
  if [ -z "$pr" ]; then
    pr=$(gh pr create --repo "$repo" --head "$BUNDLE_BRANCH" --base main --title "Story sync from Annie" \
      --body "The game as authored in Annie's game editors (project \`$project\`), exported as a bundle and written where \`.annie-bundle\` says, plus the story bible mirror in \`story/annie/\`. Written by \`ops/cron/story-sync.sh\` in bundle mode: no LLM step. Each hourly sync adds Annie's latest on top while this PR is open, so commits that fix tests for the new story are kept.${missing:+

$missing}" 2>/dev/null) || {
      log "$name: pushed $BUNDLE_BRANCH but could not open a PR"
      return 1
    }
  elif [ -n "$missing" ] && ! gh pr comment "$pr" --repo "$repo" --body "$missing" >/dev/null 2>&1; then
    log "$name: pushed to $pr but could not list the missing models on it"
    notify "Story sync failed: $name" "Pushed to $pr but could not comment the missing models on it. $missing" high x
    return 1
  fi
  echo "$hash" > "$STATE_DIR/$name.sha"
  log "$name: STORY_SYNC_PR: $pr ($(grep -vEc '^(deleted|missing) ' "$dir/written") bundle files, $(grep -c '^deleted ' "$dir/written") deleted, $nmissing models missing)"
  notify "Story synced: $name" "Annie's game changed: $pr" default books
  return 0
}

[ -r "$CONFIG" ] || { log "no config at $CONFIG"; exit 0; }
failed=0
while read -r project repo mode models _; do
  [ -z "${project:-}" ] || [[ "$project" == \#* ]] && continue
  name=$(basename "$repo")
  # Private to the owner; shared with the archon user's group only for a run
  # under ARCHON_RUN_AS=archon.
  export_dir=$(mktemp -d "${TMPDIR:-/tmp}/story-sync-$name-XXXXXX")
  if ! json=$(export_json "$project") \
     || ! export_markdown "$export_dir/annie" "$STATE_DIR/images/$name" "$export_dir/rooms.json" <<<"$json"; then
    log "$name: could not export Annie project $project"
    notify "Story sync failed: $name" "Could not read Annie project $project" high x
    rm -rf "$export_dir"; failed=1; continue
  fi
  if [ "${mode:-}" = bundle ]; then
    if sync_bundle "$name" "$project" "$repo" "$export_dir" "${models:-}"; then
      hand_over_annotations "$name" "$project" "$json" "$export_dir/rooms.json" "$repo" || failed=1
    else
      failed=1
    fi
    rm -rf "$export_dir"; continue
  fi
  hash=$(cd "$export_dir/annie" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
  if [ "$(cat "$STATE_DIR/$name.sha" 2>/dev/null)" = "$hash" ]; then
    log "$name: Annie unchanged since the last sync"
    hand_over_annotations "$name" "$project" "$json" "$export_dir/rooms.json" || failed=1
    rm -rf "$export_dir"; continue
  fi
  if ! clone=$(find_clone "$repo"); then
    log "$name: no local clone of $repo"
    notify "Story sync: $name" "No local clone of $repo" high warning
    rm -rf "$export_dir"; failed=1; continue
  fi
  if ! runas_may_launch "story-sync" || ! quota_may_launch "story-sync"; then
    rm -rf "$export_dir"; continue
  fi
  if runas_archon && ! { chgrp -R "$ARCHON_AS_USER" "$export_dir" && chmod -R g+rX,o= "$export_dir"; }; then
    log "$name: could not share the export with $ARCHON_AS_USER"
    notify "Story sync failed: $name" "Could not share the export with the $ARCHON_AS_USER group" high x
    rm -rf "$export_dir"; failed=1; continue
  fi
  logfile="$LOG_DIR/$name-$(date +%Y%m%d-%H%M).log"
  log "$name: Annie changed — running archon-story-sync in $clone"
  if (cd "$clone" && CLAUDECODE=0 archon workflow run archon-story-sync "$export_dir/annie" > "$logfile" 2>&1); then
    echo "$hash" > "$STATE_DIR/$name.sha"
    summary=$(grep -E '^(STORY_SYNC_PR|STORY_SYNC_ISSUE|STORY_SYNC_NOTHING):' "$logfile" | tr '\n' ' ')
    log "$name: done ${summary:-}"
    notify "Story synced: $name" "${summary:-archon-story-sync finished}" default books
    hand_over_annotations "$name" "$project" "$json" "$export_dir/rooms.json" || failed=1
  else
    log "$name: archon-story-sync failed (see $logfile)"
    notify "Story sync failed: $name" "archon-story-sync failed — $logfile" high x
    failed=1
  fi
  rm -rf "$export_dir"
done < "$CONFIG"
exit "$failed"
