#!/usr/bin/env bats
# Tests for ops/cron/story-sync.sh: export Annie read-only, skip when it is
# unchanged, run archon-story-sync when it changed, and remember the export
# only after a successful run.
#
# Run: bunx bats ops/cron/tests/story-sync.bats

SCRIPT="$BATS_TEST_DIRNAME/../story-sync.sh"

setup() {
    TEST_TMP="$(mktemp -d)"
    export HOME="$TEST_TMP/home"
    export ARCHON_CRON_FORCE_TICK=1
    export ARCHON_CRON_SECRETS="$TEST_TMP/secrets.env"
    printf 'NTFY_TOPIC=test-topic\nANNIE_DB_URL=postgres://annie@db/annie\n' > "$ARCHON_CRON_SECRETS"
    export STORY_SYNC_CONFIG="$TEST_TMP/story-sync.txt"
    printf '# comment\nproj1 alexsiri7/game\n' > "$STORY_SYNC_CONFIG"
    export STORY_SYNC_BASE_DIR="$TEST_TMP/clones"
    export TMPDIR="$TEST_TMP"
    mkdir -p "$STORY_SYNC_BASE_DIR/game/.git" "$HOME/.local/bin"
    export STORY_JSON="$TEST_TMP/story.json"
    echo '{"objects":[{"id":"a","type":"CHARACTER","name":"The Cat","description":"A cat.","notes":"","role":"protagonist","tags":""}],"relationships":[],"nodes":[]}' > "$STORY_JSON"
    local bin="$HOME/.local/bin"
    cat > "$bin/psql" <<'STUB'
#!/usr/bin/env bash
echo "PGOPTIONS=$PGOPTIONS $*" >> "$HOME/psql-calls"
cat > /dev/null
cat "$STORY_JSON"
STUB
    cat > "$bin/archon" <<'STUB'
#!/usr/bin/env bash
echo "$PWD $*" >> "$HOME/archon-calls"
env | grep '^ANNIE_' >> "$HOME/archon-env"
cat "$4/README.md" > /dev/null || exit 9
cp -r "$4" "$HOME/last-export"
[ -z "${STORY_JSON_AFTER_RUN:-}" ] || cp "$STORY_JSON_AFTER_RUN" "$STORY_JSON"
echo "STORY_SYNC_PR: https://github.com/alexsiri7/game/pull/1"
exit "${ARCHON_EXIT:-0}"
STUB
    cat > "$bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HOME/curl-calls"
case "$*" in *snapshot-annotations/sent*) ;; *) exit 0 ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        -H) [[ "$2" == @* ]] && cat "${2#@}" >> "$HOME/mark-sent-headers"; shift ;;
        --data-binary) echo "$2" >> "$HOME/mark-sent-bodies"; shift ;;
    esac
    shift
done
exit "${MARK_SENT_EXIT:-0}"
STUB
    chmod +x "$bin"/*
}

teardown() { rm -rf "$TEST_TMP"; }

@test "a changed story runs archon-story-sync in the clone with the export, read-only" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'default_transaction_read_only=on' "$HOME/psql-calls"
    grep -q "^$STORY_SYNC_BASE_DIR/game workflow run archon-story-sync $TEST_TMP/story-sync-game-.*/annie$" "$HOME/archon-calls"
    [ -s "$HOME/.archon/story-sync-state/game.sha" ]
    ! ls -d "$TEST_TMP"/story-sync-game-* 2>/dev/null
}

@test "an unchanged story runs nothing" {
    run "$SCRIPT"
    rm "$HOME/archon-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    grep -q 'Annie unchanged' <<<"$output"
}

@test "a failed run is not remembered, so the next day retries it" {
    export ARCHON_EXIT=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/.archon/story-sync-state/game.sha" ]
    grep -q 'Story sync failed' "$HOME/curl-calls"
}

@test "an export Annie will not give is a failure with an ntfy, and nothing runs" {
    printf '#!/usr/bin/env bash\nexit 2\n' > "$HOME/.local/bin/psql"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/archon-calls" ]
    grep -q 'Could not read Annie project proj1' "$HOME/curl-calls"
}

@test "a project id that is not a plain id is refused before any query" {
    printf 'x%%27;drop alexsiri7/game\n' > "$STORY_SYNC_CONFIG"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/psql-calls" ]
}

@test "beats in a scene are exported as one line each, even when they contain >" {
    echo '{"objects":[],"relationships":[],"nodes":[{"id":"n1","parentId":null,"type":"SCENE","title":"The lesson","synopsis":"","status":"DRAFT","orderIndex":0,"content":"<!-- beat: CUTSCENE: The lesson --><!-- beat: > The cat sits. --><!-- beat: CAT: A song! -->"}]}' > "$STORY_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    f="$HOME/last-export/outline/001-the-lesson.md"
    grep -qx 'CUTSCENE: The lesson' "$f"
    grep -qx '> The cat sits.' "$f"
    grep -qx 'CAT: A song!' "$f"
    ! grep -q -- '-->' "$f"
}

@test "the storage key reaches the export only, never the archon run" {
    printf 'ANNIE_R2_ACCOUNT_ID=0123456789abcdef0123456789abcdef\nANNIE_R2_ACCESS_KEY_ID=id\nANNIE_R2_SECRET_ACCESS_KEY=sekrit\nANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$HOME/archon-calls" ]
    [ ! -s "$HOME/archon-env" ]
}

@test "a location map and its review notes reach the export" {
    echo '{"objects":[{"id":"h","type":"LOCATION","name":"The Hall","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[{"storyObjectId":"h","widthM":10,"heightM":5,"backgroundImageId":null,"items":[]}],"annotations":[{"id":"a","locationId":"h","kind":"note","thingKey":null,"thingName":null,"region":{"type":"point","x":1,"y":2},"text":"Too dark.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:00"}]}' > "$STORY_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '"widthM": 10' "$HOME/last-export/location/the-hall.map.json"
    grep -qx 'Too dark.' "$HOME/last-export/location/the-hall.review.md"
    grep -q 'location/<slug>.map.json' "$HOME/last-export/README.md"
}

@test "images come from the persistent cache, so a cached image needs no storage key" {
    data='cached sketch'
    sum=$(printf '%s' "$data" | sha256sum | cut -d' ' -f1)
    mkdir -p "$HOME/.archon/story-sync-state/images/game"
    printf '%s' "$data" > "$HOME/.archon/story-sync-state/images/game/$sum.webp"
    echo '{"objects":[{"id":"h","type":"LOCATION","name":"The Hall","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[{"id":"i","storyObjectId":"h","kind":"sketch","caption":"","orderIndex":0,"isCover":true,"storagePath":"p/i/full.webp","sha256":"'"$sum"'"}],"maps":[],"annotations":[]}' > "$STORY_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/last-export/location/the-hall/01-sketch.webp")" = "$data" ]
    [ -f "$HOME/.archon/story-sync-state/images/game/$sum.webp" ]
}

annotations_json() {
    echo '{"objects":[{"id":"h","type":"LOCATION","name":"The Hall","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a1","locationId":"h","kind":"note","status":"open","thingKey":null,"thingName":null,"region":null,"text":"Too dark.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:00"},{"id":"a2","locationId":"h","kind":"note","status":"sent","thingKey":null,"thingName":null,"region":null,"text":"Too loud.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:01"}]}' > "$STORY_JSON"
}

@test "after a successful run the exported open annotations are marked sent through Annie's API" {
    annotations_json
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q -- '-X POST .*https://annie.interstellarai.net/api/projects/proj1/snapshot-annotations/sent$' "$HOME/curl-calls"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1"]}' ]
    grep -qx 'Authorization: Bearer annie_pat_x' "$HOME/mark-sent-headers"
    ! grep -q annie_pat_x "$HOME/curl-calls"
}

@test "a failed run marks nothing sent" {
    annotations_json
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    export ARCHON_EXIT=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/mark-sent-bodies" ]
}

@test "annotations Annie would not mark sent are a failure with an ntfy, and are retried on the unchanged export" {
    annotations_json
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    MARK_SENT_EXIT=22 run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ -s "$HOME/.archon/story-sync-state/game.sha" ]
    grep -q 'Could not mark the exported annotations of Annie project proj1 sent' "$HOME/curl-calls"
    rm "$HOME/archon-calls" "$HOME/mark-sent-bodies"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1"]}' ]
}

@test "annotations deleted or resolved in Annie during the run are not sent, the rest are" {
    annotations_json
    cp "$STORY_JSON" "$TEST_TMP/after.json"
    jq '.annotations += [.annotations[0] | .id = "a3"]' "$TEST_TMP/after.json" > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    STORY_JSON_AFTER_RUN="$TEST_TMP/after.json" run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1"]}' ]
}

@test "a hand-over jq cannot compute is a failure with an ntfy, not nothing to send" {
    annotations_json
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    printf '#!/usr/bin/env bash\ncase "$*" in *annotations*) exit 5 ;; esac\nexec /usr/bin/jq "$@"\n' > "$HOME/.local/bin/jq"
    chmod +x "$HOME/.local/bin/jq"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/mark-sent-bodies" ]
    grep -q 'Could not mark the exported annotations of Annie project proj1 sent' "$HOME/curl-calls"
}

@test "a jq that cannot batch ids for hand-over is a failure with an ntfy, not nothing to send" {
    annotations_json
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    printf '#!/usr/bin/env bash\ncase "$*" in *_nwise*) exit 5 ;; esac\nexec /usr/bin/jq "$@"\n' > "$HOME/.local/bin/jq"
    chmod +x "$HOME/.local/bin/jq"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/mark-sent-bodies" ]
    grep -q 'Could not mark the exported annotations of Annie project proj1 sent' "$HOME/curl-calls"
}

@test "open annotations without a mark-sent token are a failure with an ntfy" {
    annotations_json
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q 'ANNIE_MARK_SENT_TOKEN not set' <<<"$output"
    grep -q 'Could not mark the exported annotations' "$HOME/curl-calls"
}

@test "an export with no open annotations calls Annie for nothing" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q snapshot-annotations "$HOME/curl-calls" 2>/dev/null
}
