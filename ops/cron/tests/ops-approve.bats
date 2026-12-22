#!/usr/bin/env bats
# Tests for ops/cron/ops-approve.sh, the owner's one approval step. The real
# script and lib/owner-digest.sh queue, with gh stubbed in $HOME/.local/bin
# (answers from files under $GH, records argv), ops-self-update.sh replaced by
# OPS_SELF_UPDATE, and the live checkout a temp clone.
#
# Run: npx bats@1.13.0 ops/cron/tests/ops-approve.bats

bats_require_minimum_version 1.5.0

SHA1=1111111111111111111111111111111111111111
SHA2=2222222222222222222222222222222222222222
NEW=3333333333333333333333333333333333333333
BASE=4444444444444444444444444444444444444444

setup() {
    export T="$BATS_TEST_TMPDIR"
    CRON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$T/home" GH="$T/gh"
    mkdir -p "$HOME/.local/bin" "$GH"
    unset _ARCHON_TRUST_SH _OWNER_DIGEST_SH _HELD_REVIEW_SH TRUSTED_AUTHORS
    export ARCHON_RUN_AS=archon ARCHON_CRON_TRUST_FILE="$T/no-trust.env" NTFY_TOPIC=test-topic
    export TRUST_STATE_DIR="$T/trust" HELD_REVIEW_STATE="$T/held" OWNER_DIGEST_STATE="$T/digest"
    export OPS_REVIEW_STATE="$T/state" OPS_REPO=alexsiri7/interstellarai.net
    export OPS_SELF_UPDATE="$T/self-update" OPS_APPROVE_POLL=0
    cat > "$HOME/.local/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$T/argv"
jqf=""; args=("$@")
for ((i = 0; i < $#; i++)); do [ "${args[i]}" != --jq ] || jqf="${args[i+1]}"; done
show() { if [ -n "$jqf" ]; then jq -r "$jqf" "$1"; else cat "$1"; fi; }
case "$1 $2" in
  "pr view") show "$GH/view-$3.json" ;;
  "pr diff") [ -e "$GH/diff-$3" ] && cat "$GH/diff-$3" ;;
  "pr merge") if [ -n "${MERGE_FAIL:-}" ]; then echo "head branch is not up to date"; exit 1; fi ;;
  "api -X") for f in "$GH"/after-*.json; do n=${f##*after-}; mv "$f" "$GH/view-$n"; done ;;
  "api --paginate") echo "modified big.bin +9 -9" ;;
  "api "*/pulls/*) echo main ;;
  "api "*/commits/main) echo "$BASE_SHA_NOW" ;;
  "api "*/commits/*) echo "$PARENTS_NOW" ;;
esac
STUB
    printf '#!/usr/bin/env bash\nprintf "self-update %%s\\n" "$*" >> "%s/argv"\nexit "${SELF_UPDATE_RC:-0}"\n' "$T" > "$OPS_SELF_UPDATE"
    printf '#!/usr/bin/env bash\nprintf "curl %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$HOME/.local/bin/curl"
    chmod +x "$HOME/.local/bin"/* "$OPS_SELF_UPDATE"
    export PATH="$HOME/.local/bin:$PATH"
    : > "$T/argv"
    git init -q -b main --bare "$T/origin.git"
    git clone -q "$T/origin.git" "$T/work" 2>/dev/null
    mkdir "$T/work/ops"; echo a > "$T/work/ops/a.sh"
    push init
    git clone -q "$T/origin.git" "$T/live"
    export OPS_CHECKOUT="$T/live"
}

push() {
    git -C "$T/work" add -A
    git -C "$T/work" -c user.email=t@t -c user.name=t commit -q -m "$1"
    git -C "$T/work" push -q origin main
}

waits() { # waits <project> <pr> <sha> <since> [mergeState] [conclusion]
    mkdir -p "$OWNER_DIGEST_STATE/pending"
    jq -nc --arg p "$1" --argjson n "$2" --arg s "$3" --argjson since "$4" \
      '{project: $p, pr: $n, sha: $s, title: "Change \($n)", verdict: "touches a gate", since: $since}' \
      > "$OWNER_DIGEST_STATE/pending/$1-$2"
    jq -nc --arg s "$3" --arg st "${5:-CLEAN}" --arg c "${6:-SUCCESS}" \
      '{state: "OPEN", isDraft: false, headRefOid: $s, mergeStateStatus: $st, body: "Fixes #1",
        mergeCommit: {oid: "5555555555555555555555555555555555555555"},
        statusCheckRollup: [{name: "bats", status: "COMPLETED", conclusion: $c}]}' > "$GH/view-$2.json"
    printf 'diff --git a/x b/x\n+new %s\n' "$2" > "$GH/diff-$2"
}

calls() { grep -c "^$1" "$T/argv" || true; }
approve() { run "$CRON/ops-approve.sh" "$@"; }

@test "nothing waits: says so, asks nothing" {
    approve </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == "Nothing waits for your approval." ]]
    approve --yes "$SHA1"
    [ "$status" -eq 1 ]
}

@test "bad arguments are refused" {
    for a in --nope "--yes" "--yes abc" "--list x"; do
        # shellcheck disable=SC2086
        approve $a
        [ "$status" -eq 2 ]
    done
}

@test "the longest waiting ready PR is shown alone; the list has them all, with why one is not ready" {
    waits catscape 7 "$SHA1" 100 DIRTY
    waits catscape 8 "$SHA2" 300
    waits interstellarai.net 9 "$NEW" 200
    approve --show
    [ "$status" -eq 0 ]
    [[ "$output" == *"Change 9"*"touches a gate"*"+new 9"*"--yes $NEW"* ]]
    [[ "$output" != *"Change 8"* && "$output" != *"Change 7"* ]]
    approve --list
    [[ "$output" == *"pull/7"*"it has merge conflicts"*"pull/9"*"pull/8"* ]]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(calls self-update)" -eq 0 ]
}

@test "a red PR cannot be approved" {
    waits catscape 7 "$SHA1" 100 UNSTABLE FAILURE
    approve --yes "$SHA1"
    [ "$status" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
}

@test "one yes merges the shown head of an ops PR and makes exactly that commit live" {
    waits interstellarai.net 9 "$SHA1" 100
    approve <<<y
    [ "$status" -eq 0 ]
    grep -q "^gh pr merge 9 .*--squash .*--match-head-commit $SHA1 --subject Change 9 (#9)" "$T/argv"
    [ "$(calls 'self-update --approve-reviewed 5555555555555555555555555555555555555555')" -eq 1 ]
    [[ "$output" == *"Approved, merged and live"* ]]
    [ ! -e "$OPS_REVIEW_STATE/pending-approve" ]
    [ ! -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-9" ]
}

@test "anything but y leaves it; no input leaves it; c closes it" {
    waits interstellarai.net 9 "$SHA1" 100
    approve <<<n;         [ "$status" -eq 1 ]
    approve </dev/null;   [ "$status" -eq 1 ]
    [ -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-9" ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    approve <<<c
    [ "$status" -eq 0 ]
    [ "$(calls 'gh pr close 9')" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ ! -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-9" ]
}

@test "--yes approves only the version that is next" {
    waits catscape 8 "$SHA1" 100
    waits catscape 9 "$SHA2" 200
    approve --yes "$SHA2"
    [ "$status" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    approve --yes "$SHA1"
    [ "$status" -eq 0 ]
    [ "$(calls 'gh pr merge 8')" -eq 1 ]
    [ "$(calls self-update)" -eq 0 ]
    [[ "$output" == *"1 more can be approved"* ]]
    # Its head moved since the review: it no longer counts.
    jq -c --arg s "$NEW" '.headRefOid = $s' "$GH/view-9.json" > "$T/v"; mv "$T/v" "$GH/view-9.json"
    approve --yes "$SHA2"
    [ "$status" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "a refused release says so and leaves the commit for the reviewer to retry" {
    waits interstellarai.net 9 "$SHA1" 100
    export SELF_UPDATE_RC=1
    approve --yes "$SHA1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"merged, but not live"* ]]
    [ "$(cat "$OPS_REVIEW_STATE/pending-approve")" = "5555555555555555555555555555555555555555 9" ]
}

@test "ops/ commits already on main come before any PR, as one pinned range" {
    waits interstellarai.net 9 "$SHA1" 100
    echo b > "$T/work/ops/a.sh"; push "Foreign change"
    target=$(git -C "$T/work" rev-parse HEAD)
    approve --show
    [[ "$output" == *"Foreign change"*"+b"*"--yes $target"* ]]
    [[ "$output" != *"Change 9"* ]]
    approve --yes "$SHA1"
    [ "$status" -eq 1 ]
    [ "$(calls self-update)" -eq 0 ]
    approve --yes "$target"
    [ "$status" -eq 0 ]
    [ "$(calls "self-update --approve $target")" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
}

@test "a branch GitHub wants up to date is updated and handed to pr-maintenance at the new head" {
    waits catscape 8 "$SHA1" 100 BEHIND
    jq -c --arg s "$NEW" '.headRefOid = $s' "$GH/view-8.json" > "$GH/after-8.json"
    export MERGE_FAIL=1 BASE_SHA_NOW="$BASE" PARENTS_NOW="$SHA1 $BASE"
    approve --yes "$SHA1"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q "^gh api -X PUT .*pulls/8/update-branch -f expected_head_sha=$SHA1" "$T/argv"
    grep -q "^gh pr edit 8 .*--add-label" "$T/argv"
    grep -rq "$NEW approve" "$HELD_REVIEW_STATE"
}

@test "an updated branch that holds anything else is not approved" {
    waits catscape 8 "$SHA1" 100 BEHIND
    jq -c --arg s "$NEW" '.headRefOid = $s' "$GH/view-8.json" > "$GH/after-8.json"
    export MERGE_FAIL=1 BASE_SHA_NOW="$BASE" PARENTS_NOW="$SHA2 $BASE"
    approve --yes "$SHA1"
    [ "$status" -eq 1 ]
    [ "$(calls 'gh pr edit')" -eq 0 ]
}

@test "control characters in a PR cannot hide text from the terminal" {
    waits catscape 8 "$SHA1" 100
    printf '+evil\033[2K\r+nice\n' > "$GH/diff-8"
    approve --show
    [[ "$output" == *"+evil[2K+nice"* ]]
}

@test "a diff GitHub will not show is named as not shown, with its files" {
    waits catscape 8 "$SHA1" 100
    rm "$GH/diff-8"
    approve --show
    [ "$status" -eq 0 ]
    [[ "$output" == *"NOT SHOWN"*"big.bin"* ]]
}
