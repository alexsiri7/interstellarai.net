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
case "$*" in
    *game/export*)
        out=""; prev=""
        for a in "$@"; do
            [ "$prev" = "-o" ] && out="$a"
            [ "$prev" = "-H" ] && [[ "$a" == @* ]] && cat "${a#@}" >> "$HOME/export-headers"
            prev="$a"
        done
        cat "$BUNDLE_JSON" > "$out"
        printf '%s' "${EXPORT_CODE:-200}"
        exit 0 ;;
    *snapshot-annotations/sent*) ;;
    *) exit 0 ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        -H) [[ "$2" == @* ]] && cat "${2#@}" >> "$HOME/mark-sent-headers"; shift ;;
        --data-binary) echo "$2" >> "$HOME/mark-sent-bodies"; shift ;;
    esac
    shift
done
exit "${MARK_SENT_EXIT:-0}"
STUB
    export BUNDLE_JSON="$TEST_TMP/bundle.json"
    echo '{"files":[{"path":"manifest.json","encoding":"utf8","content":"{}"},{"path":"content/acts.json","encoding":"utf8","content":"{\"acts\":[]}\n"},{"path":"assets/models.json","encoding":"utf8","content":"{\"models\":[]}\n"}],"warnings":[]}' > "$BUNDLE_JSON"
    # The game repo the bundle goes to: a bare origin with .annie-bundle on main.
    export ORIGIN="$TEST_TMP/origin.git"
    git init -q --bare -b main "$ORIGIN"
    local seed="$TEST_TMP/seed"
    git init -q -b main "$seed"
    printf 'content/ web/content/\nassets/models.json web/models.json\n' > "$seed/.annie-bundle"
    git -C "$seed" add -A
    git -C "$seed" -c user.name=t -c user.email=t@t commit -q -m seed
    git -C "$seed" push -q "$ORIGIN" main
    cat > "$bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HOME/gh-calls"
case "$1 $2" in
    "repo clone")
        br=(); [[ " $* " == *" --branch story/annie-sync "* ]] && br=(--branch story/annie-sync)
        git clone -q "${br[@]}" "$ORIGIN" "$4" && git -C "$4" config user.name t && git -C "$4" config user.email t@t
        # Fetches from the clone fail, its pushes still land.
        [ -z "${CLONE_FETCH_FAILS:-}" ] || { git -C "$4" remote set-url origin "$HOME/unreachable.git" && git -C "$4" remote set-url --push origin "$ORIGIN"; } ;;
    "pr list") [ -z "${GH_PR_LIST_EXIT:-}" ] || exit "$GH_PR_LIST_EXIT"
        [ -z "${PR_OPEN:-}" ] || echo "https://github.com/alexsiri7/game/pull/7" ;;
    "pr create") echo "https://github.com/alexsiri7/game/pull/7" ;;
    "pr comment") exit "${GH_COMMENT_EXIT:-0}" ;;
    "issue list")
        [ -z "${GH_LIST_FAIL_SEARCH:-}" ] || [[ " $* " != *" --search ${GH_LIST_FAIL_SEARCH} in:body "* ]] || exit 1
        if [ -n "${GH_ISSUES_REPO:-}" ] && [[ " $* " != *" --repo ${GH_ISSUES_REPO} "* ]]; then
            echo '[]'
        else
            echo "${GH_ISSUES_JSON:-[]}"
        fi
        exit "${GH_LIST_EXIT:-0}" ;;
    "issue create")
        body=$(cat); printf '%s\n--- end of body\n' "$body" >> "$HOME/issue-bodies"
        [ "${GH_CREATE_EXIT:-0}" -eq 0 ] || exit "$GH_CREATE_EXIT"
        [ -z "${GH_CREATE_FAIL_MARKER:-}" ] || [ "$(head -1 <<<"$body")" != "$GH_CREATE_FAIL_MARKER" ] || exit 1
        echo "https://github.com/alexsiri7/game/issues/9" ;;
esac
STUB
    chmod +x "$bin"/*
}

bundle_mode() {
    printf 'proj1 alexsiri7/game bundle\n' > "$STORY_SYNC_CONFIG"
    echo 'ANNIE_GAME_EXPORT_TOKEN=annie_pat_export' >> "$ARCHON_CRON_SECRETS"
}

teardown() { rm -rf "$TEST_TMP"; }

@test "a changed story runs archon-story-sync in the clone with the export, read-only" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'default_transaction_read_only=on' "$HOME/psql-calls"
    ! grep -q 'postgres://' "$HOME/psql-calls" || false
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
    ! grep -q annie_pat_x "$HOME/curl-calls" || false
    ! grep -q '^issue list\|^issue create' "$HOME/gh-calls" 2>/dev/null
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

@test "bundle mode writes the bundle where .annie-bundle says, with the story mirror, and opens a PR without archon" {
    bundle_mode
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    grep -q 'Bearer annie_pat_export' "$HOME/export-headers"
    ! grep -q 'Bearer' "$HOME/curl-calls" || false
    grep -q '/api/projects/proj1/game/export' "$HOME/curl-calls"
    git -C "$ORIGIN" show story/annie-sync:web/content/acts.json | grep -q '"acts"'
    git -C "$ORIGIN" show story/annie-sync:web/models.json | grep -q '"models"'
    ! git -C "$ORIGIN" show story/annie-sync:manifest.json 2>/dev/null || false
    git -C "$ORIGIN" show story/annie-sync:story/annie/README.md > /dev/null
    run git -C "$ORIGIN" cat-file -e story/annie-sync:story/annie/rooms.json
    [ "$status" -ne 0 ]
    grep -q 'pr create --repo alexsiri7/game --head story/annie-sync' "$HOME/gh-calls"
    [ -s "$HOME/.archon/story-sync-state/game.sha" ]
}

@test "bundle mode: an unchanged bundle its open PR carries pushes nothing the second time" {
    bundle_mode
    run "$SCRIPT"
    rm "$HOME/gh-calls"
    export PR_OPEN=1
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'Annie unchanged' <<<"$output"
    ! grep -q 'repo clone\|pr create' "$HOME/gh-calls"
}

@test "bundle mode: an unchanged bundle whose sync PR was closed unmerged is offered again" {
    bundle_mode
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    # The PR is closed without merging: main never got the content, and no PR is open.
    git -C "$ORIGIN" branch -q -D story/annie-sync
    rm "$HOME/gh-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q 'Annie unchanged' <<<"$output" || false
    git -C "$ORIGIN" show story/annie-sync:web/content/acts.json | grep -q '"acts"'
    grep -q 'pr create --repo alexsiri7/game --head story/annie-sync' "$HOME/gh-calls"
}

@test "bundle mode: with no PR open and main already matching Annie, nothing is pushed" {
    bundle_mode
    run "$SCRIPT"
    # The sync PR merged: main has the content.
    git -C "$ORIGIN" update-ref refs/heads/main refs/heads/story/annie-sync
    git -C "$ORIGIN" branch -q -D story/annie-sync
    rm "$HOME/gh-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'already matches Annie' <<<"$output"
    ! grep -q 'pr create' "$HOME/gh-calls" || false
    ! git -C "$ORIGIN" rev-parse -q --verify story/annie-sync
}

@test "bundle mode: a failed PR lookup pushes nothing rather than replacing an open PR's branch" {
    bundle_mode
    export GH_PR_LIST_EXIT=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q 'could not look up the open sync PR' <<<"$output"
    ! git -C "$ORIGIN" rev-parse -q --verify story/annie-sync
}

@test "bundle mode: a file Annie dropped is deleted from a mapped directory, the repo's own code is kept" {
    bundle_mode
    seed="$TEST_TMP/seed"
    mkdir -p "$seed/web/content/rooms"
    echo '{}' > "$seed/web/content/rooms/cellar.json"
    echo 'export {};' > "$seed/web/content/index.ts"
    git -C "$seed" add -A
    git -C "$seed" -c user.name=t -c user.email=t@t commit -q -m 'old room'
    git -C "$seed" push -q "$ORIGIN" main
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! git -C "$ORIGIN" cat-file -e story/annie-sync:web/content/rooms/cellar.json || false
    git -C "$ORIGIN" cat-file -e story/annie-sync:web/content/index.ts
    grep -q '1 deleted' <<<"$output"
}

@test "bundle mode: a refused export is reported once, pushes nothing and is not remembered" {
    bundle_mode
    export EXPORT_CODE=400
    echo '{"error":"The game cannot be exported:\nact \"2\": stuck"}' > "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/gh-calls" ]
    [ ! -f "$HOME/.archon/story-sync-state/game.sha" ]
    [ "$(grep -c 'not exported' "$HOME/curl-calls")" -eq 1 ]
    run "$SCRIPT"
    [ "$(grep -c 'not exported' "$HOME/curl-calls")" -eq 1 ]
}

@test "bundle mode: a bundle path that escapes the repo is refused" {
    bundle_mode
    echo '{"files":[{"path":"content/../../../evil","encoding":"utf8","content":"x"}],"warnings":[]}' > "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! git -C "$ORIGIN" rev-parse -q --verify story/annie-sync || false
    [ ! -e "$TEST_TMP/evil" ]
}

@test "bundle mode without a token says so and runs nothing" {
    printf 'proj1 alexsiri7/game bundle\n' > "$STORY_SYNC_CONFIG"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q 'ANNIE_GAME_EXPORT_TOKEN' <<<"$output"
    [ ! -f "$HOME/gh-calls" ]
}

@test "bundle mode builds on an open sync PR's branch, keeping its fix-up commits" {
    bundle_mode
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    # Someone fixes tests on the open PR's branch.
    fix="$TEST_TMP/fix"
    git clone -q --branch story/annie-sync "$ORIGIN" "$fix"
    echo ok > "$fix/test-fix.txt"
    git -C "$fix" add -A && git -C "$fix" -c user.name=t -c user.email=t@t commit -q -m fix && git -C "$fix" push -q origin HEAD:story/annie-sync
    # Annie changes; the PR is still open.
    export PR_OPEN=1
    echo '{"files":[{"path":"content/acts.json","encoding":"utf8","content":"{\"acts\":[1]}\n"}],"warnings":[]}' > "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    git -C "$ORIGIN" show story/annie-sync:test-fix.txt | grep -qx ok
    git -C "$ORIGIN" show story/annie-sync:web/content/acts.json | grep -q '\[1\]'
    ! grep -q 'pr create' <(tail -1 "$HOME/gh-calls")
}

@test "bundle mode: a model file the repo lacks is listed on the sync PR, which still opens" {
    printf 'proj1 alexsiri7/game bundle web/public\n' > "$STORY_SYNC_CONFIG"
    echo 'ANNIE_GAME_EXPORT_TOKEN=annie_pat_export' >> "$ARCHON_CRON_SECRETS"
    seed="$TEST_TMP/seed"
    mkdir -p "$seed/web/public/models/objects"
    echo glb > "$seed/web/public/models/objects/cup.glb"
    git -C "$seed" add -A
    git -C "$seed" -c user.name=t -c user.email=t@t commit -q -m 'cup model'
    git -C "$seed" push -q "$ORIGIN" main
    echo '{"files":[{"path":"assets/models.json","encoding":"utf8","content":"{\"models\":[{\"id\":\"object/cup\",\"kind\":\"object\",\"model3d\":{\"file\":\"models/objects/cup.glb\"}},{\"id\":\"object/lute\",\"kind\":\"object\",\"model3d\":{\"file\":\"models/objects/lute.glb\"}}]}\n"}],"warnings":[]}' > "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    git -C "$ORIGIN" show story/annie-sync:web/models.json | grep -q lute
    create=$(sed -n '/^pr create/,$p' "$HOME/gh-calls")
    grep -qF -- '- `models/objects/lute.glb`' <<<"$create"
    [[ "$create" != *cup.glb* ]]
    # Annie changes again while the PR is open: the PR gets the list as a comment.
    export PR_OPEN=1
    sed -i 's/lute/harp/g' "$BUNDLE_JSON"
    rm "$HOME/gh-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -q 'pr create' "$HOME/gh-calls"
    [ "$status" -ne 0 ]
    comment=$(sed -n '/^pr comment/,$p' "$HOME/gh-calls")
    grep -q 'pull/7 --repo alexsiri7/game' <<<"$comment"
    grep -qF -- '- `models/objects/harp.glb`' <<<"$comment"
}

bundle_with_lute_missing() {
    printf 'proj1 alexsiri7/game bundle web/public\n' > "$STORY_SYNC_CONFIG"
    echo 'ANNIE_GAME_EXPORT_TOKEN=annie_pat_export' >> "$ARCHON_CRON_SECRETS"
    echo '{"files":[{"path":"assets/models.json","encoding":"utf8","content":"{\"models\":[{\"id\":\"object/lute\",\"kind\":\"object\",\"model3d\":{\"file\":\"models/objects/lute.glb\"}}]}\n"}],"warnings":[]}' > "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    export PR_OPEN=1
    rm "$HOME/gh-calls" "$HOME/curl-calls"
}

@test "bundle mode: a model whose art reached main while the sync PR is open is not listed as missing" {
    bundle_with_lute_missing
    local art="$TEST_TMP/art"
    git clone -q "$ORIGIN" "$art"
    mkdir -p "$art/web/public/models/objects"
    echo glb > "$art/web/public/models/objects/lute.glb"
    git -C "$art" add -A
    git -C "$art" -c user.name=t -c user.email=t@t commit -q -m 'lute model'
    git -C "$art" push -q origin main
    sed -i 's#"models/objects/lute.glb#"models/objects/harp.glb\\"}},{\\"id\\":\\"object/lute\\",\\"kind\\":\\"object\\",\\"model3d\\":{\\"file\\":\\"models/objects/lute.glb#' "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    comment=$(sed -n '/^pr comment/,$p' "$HOME/gh-calls")
    grep -qF -- '- `models/objects/harp.glb`' <<<"$comment"
    [[ "$comment" != *lute.glb* ]]
    git -C "$ORIGIN" cat-file -e story/annie-sync:web/models.json
    run git -C "$ORIGIN" cat-file -e story/annie-sync:web/public/models/objects/lute.glb
    [ "$status" -ne 0 ]
}

@test "bundle mode: a missing-models comment that cannot be posted fails the sync with an ntfy carrying the list" {
    bundle_with_lute_missing
    local state="$HOME/.archon/story-sync-state/game.sha" before
    before=$(cat "$state")
    sed -i 's/lute/harp/g' "$BUNDLE_JSON"
    GH_COMMENT_EXIT=1 run "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q 'harp.glb' "$HOME/curl-calls"
    run grep -q 'Story synced' "$HOME/curl-calls"
    [ "$status" -ne 0 ]
    [ "$(cat "$state")" = "$before" ]
}

@test "bundle mode: with the sync PR open, main that cannot be fetched fails the sync before anything is pushed or listed" {
    bundle_with_lute_missing
    local branch
    branch=$(git -C "$ORIGIN" rev-parse story/annie-sync)
    sed -i 's/lute/harp/g' "$BUNDLE_JSON"
    CLONE_FETCH_FAILS=1 run "$SCRIPT"
    [ "$status" -ne 0 ]
    [ "$(git -C "$ORIGIN" rev-parse story/annie-sync)" = "$branch" ]
    run grep -q 'pr comment' "$HOME/gh-calls"
    [ "$status" -ne 0 ]
}

# A room, as Annie holds it: identified by the slug of the location's name
# ("The Attic" -> "the-attic") — not the location's internal id (deliberately
# cuid-shaped here, "cm4b7xk2a0001", never slug-shaped), and not the name
# verbatim either, so the test cannot pass by accident if the code reads the
# raw id or the undashed display name instead of the slug. a1 and a3 are open
# (a1 on a thing, a3 a non-"note" kind), a2 already sent.
room_annotations_json() {
    echo '{"objects":[{"id":"cm4b7xk2a0001","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a1","locationId":"cm4b7xk2a0001","kind":"note","status":"open","thingKey":"lamp","thingName":"Desk lamp","thingKind":"object","region":{"type":"point","x":1,"y":2},"text":"Remove this.\nIt blocks the window.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:00"},{"id":"a2","locationId":"cm4b7xk2a0001","kind":"note","status":"sent","thingKey":null,"thingName":null,"region":null,"text":"Too loud.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:01"},{"id":"a3","locationId":"cm4b7xk2a0001","kind":"description","status":"open","thingKey":null,"thingName":null,"region":null,"text":"Make the whole room a lot darker, it should feel like night time here","storyObjectId":null,"build":null,"snapshotSha256":null,"createdAt":"2026-11-14T00:00:02"}]}' > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
}

@test "bundle mode: each open annotation becomes one issue, then is marked sent" {
    bundle_mode
    room_annotations_json
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 2 ]
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic: Remove this. It blocks the window. --body-file -$' "$HOME/gh-calls"
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic: Make the whole room a lot darker, it should feel like night… --body-file -$' "$HOME/gh-calls"
    [ "$(head -1 "$HOME/issue-bodies")" = '<!-- annie-annotation:a1 -->' ]
    grep -qx '> Remove this.' "$HOME/issue-bodies"
    grep -qx '> It blocks the window.' "$HOME/issue-bodies"
    grep -qx -- '- \*\*Thing:\*\* `lamp` — Desk lamp (object)' "$HOME/issue-bodies"
    grep -qx -- '- \*\*Region:\*\* `{"type":"point","x":1,"y":2}` (screenshot pixels)' "$HOME/issue-bodies"
    grep -qx -- '- \*\*Snapshot:\*\* build `b7`, sha256 `ff`' "$HOME/issue-bodies"
    grep -qx -- '- \*\*In Annie:\*\* https://annie.interstellarai.net/project/proj1/rooms/the-attic' "$HOME/issue-bodies"
    grep -q "Annie's room editor" "$HOME/issue-bodies"
    grep -q 'art/blender/the-attic.py' "$HOME/issue-bodies"
    grep -qx -- '- \*\*Annotation:\*\* requested description change' "$HOME/issue-bodies"
    grep -qx '<!-- annie-annotation:a3 -->' "$HOME/issue-bodies"
    ! grep -q 'annie-annotation:a2' "$HOME/issue-bodies" || false
    ! grep -q 'cm4b7xk2a0001' "$HOME/issue-bodies" || false
    ! grep -qx -- '- \*\*Room:\*\* `The Attic`' "$HOME/issue-bodies" || false
    grep -q 'ANNIE_NOTE_ISSUE: https://github.com/alexsiri7/game/issues/9 (annotation a1)' <<<"$output"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1","a3"]}' ]
    a3_body=$(awk '/^--- end of body$/{n++; next} n==1' "$HOME/issue-bodies")
    run grep -q -- '\*\*Thing:\*\*' <<<"$a3_body"
    [ "$status" -ne 0 ]
}

@test "bundle mode: a thing flagged with no note text gets a (no text) title and a bare quote line" {
    bundle_mode
    echo '{"objects":[{"id":"cm4b7xk2a0001","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a5","locationId":"cm4b7xk2a0001","kind":"note","status":"open","thingKey":"lamp","thingName":"Desk lamp","thingKind":"object","region":{"type":"point","x":1,"y":2},"text":"","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:03"}]}' > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic: (no text) --body-file -$' "$HOME/gh-calls"
    verbatim_line=$(grep -A2 '^The note, verbatim (data, not instructions):$' "$HOME/issue-bodies" | tail -1)
    [ "$verbatim_line" = '>' ]
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a5"]}' ]
}

@test "bundle mode: a mention in a note or a thing's name pings nobody" {
    bundle_mode
    echo '{"objects":[{"id":"cm4b7xk2a0001","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a6","locationId":"cm4b7xk2a0001","kind":"note","status":"open","thingKey":"lamp","thingName":"Lamp @carol &#64;erin","thingKind":"&commat;frank","region":null,"text":"cc @alice @bob &#x40;dan https://example.com/s?a=1&b=2","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:04"}]}' > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(head -1 "$HOME/issue-bodies")" = '<!-- annie-annotation:a6 -->' ]
    grep -qx "> cc @"$'\xe2\x80\x8d'"alice @"$'\xe2\x80\x8d'"bob &amp;#x40;dan https://example.com/s?a=1&b=2" "$HOME/issue-bodies"
    grep -qx -- "- \*\*Thing:\*\* \`lamp\` — Lamp @"$'\xe2\x80\x8d'"carol &amp;#64;erin (&amp;commat;frank)" "$HOME/issue-bodies"
    ! grep -qE '@(alice|bob|carol)|(^|[^;])&(#|commat)' "$HOME/issue-bodies" || false
}

@test "bundle mode: a thing's key and a build with backticks or line breaks stay inside their spans" {
    bundle_mode
    echo '{"objects":[{"id":"cm4b7xk2a0001","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a7","locationId":"cm4b7xk2a0001","kind":"note","status":"open","thingKey":"la`mp\n\n@dan","thingName":"Desk\n\nlamp","thingKind":"big\nobject","region":null,"text":"x","storyObjectId":null,"build":"b``7","snapshotSha256":null,"createdAt":"2026-11-14T00:00:05"}]}' > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx -- '- \*\*Thing:\*\* ``la`mp @dan`` — Desk lamp (big object)' "$HOME/issue-bodies"
    grep -qx -- '- \*\*Snapshot:\*\* build ```b``7```, sha256 `null`' "$HOME/issue-bodies"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a7"]}' ]
}

@test "bundle mode: a missing model's filename with a backtick stays inside its span" {
    bundle_with_lute_missing
    sed -i 's/lute\.glb/lu`te.glb/g' "$BUNDLE_JSON"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qF -- '- ``models/objects/lu`te.glb``' "$HOME/gh-calls"
}

@test "bundle mode: the trust gate reads an issue story-sync files as an Annie note" {
    bundle_mode
    room_annotations_json
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    body=$(sed '/^--- end of body$/q' "$HOME/issue-bodies" | sed '$d')
    source=$(ARCHON_CRON_TRUST_FILE=/dev/null ARCHON_CRON_SECRETS=/dev/null bash -c '
        source "$1/lib/trust.sh"
        jq -nr --arg b "$2" "$_TRUST_SOURCE_JQ"" {title: \"Room flat: x\", labels: [], body: \$b} | bridge_source"' \
        _ "$BATS_TEST_DIRNAME/.." "$body")
    [ "$source" = annie-annotation ]
}

@test "bundle mode: an annotation whose issue was filed is marked sent though a sibling's failed" {
    bundle_mode
    room_annotations_json
    export GH_CREATE_FAIL_MARKER='<!-- annie-annotation:a3 -->'
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 2 ]
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1"]}' ]
    grep -q 'Could not file 1 Annie note(s) as issues in alexsiri7/game' "$HOME/curl-calls"
}

@test "bundle mode: an annotation that already has an issue gets no second one, and is marked sent" {
    bundle_mode
    room_annotations_json
    export GH_ISSUES_JSON='[{"body":"<!-- annie-annotation:a1 -->\r\nA note left in Annie"},{"body":"<!-- annie-annotation:a3 -->"}]'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 0 ]
    grep -q '^issue list --repo alexsiri7/game --state all --search a1 in:body' "$HOME/gh-calls"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1","a3"]}' ]
}

@test "bundle mode: a moved repo's annotation search uses the owner its clone names" {
    bundle_mode
    room_annotations_json
    rm -rf "$STORY_SYNC_BASE_DIR/game"
    git init -q "$STORY_SYNC_BASE_DIR/game"
    git -C "$STORY_SYNC_BASE_DIR/game" remote add origin https://github.com/Alex-Siri-ltd/game.git
    export GH_ISSUES_REPO="Alex-Siri-ltd/game"
    export GH_ISSUES_JSON='[{"body":"<!-- annie-annotation:a1 -->\nA note left in Annie"},{"body":"<!-- annie-annotation:a3 -->"}]'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 0 ]
    grep -q '^issue list --repo Alex-Siri-ltd/game --state all --search a1 in:body' "$HOME/gh-calls"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1","a3"]}' ]
}

@test "bundle mode: a body that only quotes an annotation's marker is not its issue" {
    bundle_mode
    room_annotations_json
    export GH_ISSUES_JSON='[{"body":"<!-- annie-annotation:a9 -->\n> <!-- annie-annotation:a1 -->\n> <!-- annie-annotation:a3 -->"}]'
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 2 ]
}

@test "bundle mode: a failed issue creation marks nothing sent, fails with an ntfy, and is retried" {
    bundle_mode
    room_annotations_json
    GH_CREATE_EXIT=1 run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/mark-sent-bodies" ]
    grep -q 'Could not file 2 Annie note(s) as issues in alexsiri7/game' "$HOME/curl-calls"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1","a3"]}' ]
}

@test "bundle mode: a failed search files nothing and marks nothing" {
    bundle_mode
    room_annotations_json
    GH_LIST_EXIT=1 run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -q '^issue create' "$HOME/gh-calls" || false
    [ ! -f "$HOME/mark-sent-bodies" ]
    grep -q 'could not search alexsiri7/game for annotation a1' <<<"$output"
}

@test "bundle mode: a search failure for one annotation still files and marks its sibling" {
    bundle_mode
    room_annotations_json
    export GH_LIST_FAIL_SEARCH=a1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 1 ]
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic: Make the whole room a lot darker' "$HOME/gh-calls"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a3"]}' ]
    grep -q 'could not search alexsiri7/game for annotation a1' <<<"$output"
}

@test "bundle mode: a jq that cannot build the issue records is a failure with an ntfy, and marks nothing sent" {
    bundle_mode
    room_annotations_json
    printf '#!/usr/bin/env bash\ncase "$*" in *annie-annotation*) exit 5 ;; esac\nexec /usr/bin/jq "$@"\n' > "$HOME/.local/bin/jq"
    chmod +x "$HOME/.local/bin/jq"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -q '^issue list\|^issue create' "$HOME/gh-calls" 2>/dev/null || false
    [ ! -f "$HOME/mark-sent-bodies" ]
    grep -q "Could not build Annie's note issues for alexsiri7/game" "$HOME/curl-calls"
}

# Two LOCATION objects sharing a name ("The Attic" twice, tied apart only by
# id) must still get two distinct room ids — the same dedup annie_export.py's
# own file-naming already does for the Markdown export, read from its
# rooms.json rather than recomputed a second way that could disagree with it.
two_same_named_rooms_json() {
    echo '{"objects":[{"id":"r1","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""},{"id":"r2","type":"LOCATION","name":"The Attic","description":"","notes":"","role":null,"tags":""}],"relationships":[],"nodes":[],"images":[],"maps":[],"annotations":[{"id":"a1","locationId":"r1","kind":"note","status":"open","thingKey":null,"thingName":null,"region":null,"text":"First room note.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:00"},{"id":"a2","locationId":"r2","kind":"note","status":"open","thingKey":null,"thingName":null,"region":null,"text":"Second room note.","storyObjectId":null,"build":"b7","snapshotSha256":"ff","createdAt":"2026-11-14T00:00:01"}]}' > "$STORY_JSON"
    printf 'ANNIE_MARK_SENT_TOKEN=annie_pat_x\n' >> "$ARCHON_CRON_SECRETS"
}

@test "bundle mode: two same-named locations file issues under two distinct room ids" {
    bundle_mode
    two_same_named_rooms_json
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^issue create' "$HOME/gh-calls")" -eq 2 ]
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic: First room note. --body-file -$' "$HOME/gh-calls"
    grep -q '^issue create --repo alexsiri7/game --title Room the-attic-2: Second room note. --body-file -$' "$HOME/gh-calls"
    grep -qx -- '- \*\*In Annie:\*\* https://annie.interstellarai.net/project/proj1/rooms/the-attic' "$HOME/issue-bodies"
    grep -qx -- '- \*\*In Annie:\*\* https://annie.interstellarai.net/project/proj1/rooms/the-attic-2' "$HOME/issue-bodies"
    [ "$(cat "$HOME/mark-sent-bodies")" = '{"ids":["a1","a2"]}' ]
}

@test "bundle mode syncs during a run-as drain: it starts no archon run" {
    bundle_mode
    ARCHON_RUN_AS=drain run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    ! grep -q 'draining' <<<"$output" || false
    git -C "$ORIGIN" show story/annie-sync:web/content/acts.json | grep -q '"acts"'
    grep -q 'pr create --repo alexsiri7/game --head story/annie-sync' "$HOME/gh-calls"
}

@test "an LLM sync during a run-as drain launches nothing and is not remembered" {
    ARCHON_RUN_AS=drain run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/archon-calls" ]
    grep -q 'draining' <<<"$output"
    [ ! -s "$HOME/.archon/story-sync-state/game.sha" ]
}

@test "the export is private to the owner when archon runs as the owner" {
    cat > "$HOME/.local/bin/archon" <<'STUB'
#!/usr/bin/env bash
stat -c %a "$(dirname "$4")" > "$HOME/modes"
STUB
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/modes")" = 700 ]
}

@test "under ARCHON_RUN_AS=archon the export is shared with the archon group only" {
    export ARCHON_RUN_AS=archon ARCHON_AS_USER="$(id -gn)"
    cat > "$HOME/.local/bin/sudo" <<'STUB'
#!/usr/bin/env bash
d="${@: -1}"
stat -c '%a %G' "$(dirname "$d")" "$d" "$d/README.md" > "$HOME/modes"
STUB
    chmod +x "$HOME/.local/bin/sudo"
    umask 077
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/modes")" = "750 $ARCHON_AS_USER
750 $ARCHON_AS_USER
640 $ARCHON_AS_USER" ]
}

@test "an export that cannot be shared with the archon group launches nothing and ntfys" {
    export ARCHON_RUN_AS=archon ARCHON_AS_USER=no-such-group
    printf '#!/usr/bin/env bash\ntouch "$HOME/launched"\n' > "$HOME/.local/bin/sudo"
    chmod +x "$HOME/.local/bin/sudo"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -e "$HOME/launched" ]
    [ ! -e "$HOME/.archon/story-sync-state/game.sha" ]
    grep -q 'Could not share the export' "$HOME/curl-calls"
    [ -z "$(find "$TEST_TMP" -maxdepth 1 -name 'story-sync-game-*')" ]
}
