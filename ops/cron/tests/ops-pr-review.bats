#!/usr/bin/env bats
# Tests for ops/cron/ops-pr-review.sh (#246): the scheduled reviewer that
# merges the ops PRs pr-maintenance holds for a human. The real script end to
# end, with gh, claude, curl, sudo and stat (and a test's systemctl) stubbed in $HOME/.local/bin (each records its
# argv), ops-self-update.sh replaced by OPS_SELF_UPDATE, Lachesis by
# LACHESIS_CALL_CMD, and the held PRs as ops-merge marks in a temp
# DEADLINE_STATE_DIR.
#
# Run: npx bats@1.13.0 ops/cron/tests/ops-pr-review.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    CRON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/gh"
    unset _ARCHON_TRUST_SH _ARCHON_DEADLINES_SH _OWNER_DIGEST_SH _OWNER_PATHS_SH _ACCESS_REVIEW_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS DEADLINE_FRESH_SECONDS DEADLINE_NOW
    export ARCHON_RUN_AS=archon
    export ARCHON_CRON_TRUST_FILE="$T/no-trust.env"
    export ACCESS_REVIEW_LOG="$T/access.log"
    export NTFY_TOPIC=test-topic
    export TRUST_STATE_DIR="$T/trust"
    export DEADLINE_STATE_DIR="$T/deadlines"
    export OPS_REVIEW_STATE="$T/state"
    export OPS_REVIEW_STATE_WAIT=0
    export OWNER_DIGEST_STATE="$T/digest"
    export OPS_REPO=alexsiri7/interstellarai.net
    export OPS_SELF_UPDATE="$T/self-update"
    export LACHESIS_CALL_CMD="$T/lachesis"
    export GH="$T/gh"

    # gh: answers from files under $GH, records argv (and a comment's body).
    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$T/argv"
case "$1 $2" in
  "pr view")
    case " $* " in
      *mergeCommit*) printf '%040d\n' "$3" ;;
      *) # UNKNOWN for the first $(cat unknown-<pr>) reads
        left=$(cat "$GH/unknown-$3" 2>/dev/null || echo 0)
        if [ "$left" -gt 0 ]; then
          echo $((left - 1)) > "$GH/unknown-$3"
          jq -c '.mergeStateStatus = "UNKNOWN"' "$GH/view-$3.json"
        else cat "$GH/view-$3.json"; fi ;;
    esac ;;
  "pr diff")
    case " $* " in
      *" --name-only "*) cat "$GH/files-$3" ;;
      *) cat "$GH/diff-$3" ;;
    esac ;;
  "issue view") cat "$GH/issue-$3.json" 2>/dev/null || echo '{"title":"Fix the thing","body":"Please fix it.","labels":[]}' ;;
  "api --paginate") [ ! -e "$GH/comments-fail" ] || exit 1; jq -r "$5" "$GH/comments.json" 2>/dev/null ;;
  "pr comment")
    [ ! -e "$GH/comment-post-fails" ] || exit 1
    while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s\n' "$2" >> "$T/comments"; shift; done ;;
esac
exit 0
STUB
    # claude: call n saves its prompt as prompt and prompt-<n>, and answers
    # claude-out-<n> when there is one, else $CLAUDE_OUT. The access review (its
    # schema has no findings) is not counted: it answers $ACCESS_OUT, by default
    # that the PR is the owner's, for the first review's reason.
    cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" != *'"findings"'* ]]; then
  echo access-review >> "$T/argv"; cat > "$T/access-prompt"
  printf '%s' "${ACCESS_OUT-$(jq -Rsc '{is_error: false, structured_output: {verdict: "owner", reason: rtrimstr("\n")}}' < <(sed -n 's/^The first review escalated it: //p' "$T/access-prompt"))}"
  exit
fi
printf 'claude %s\n' "$*" >> "$T/argv"
n=$(( $(cat "$T/claude-n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/claude-n"
cat > "$T/prompt"; cp "$T/prompt" "$T/prompt-$n"
if [ -e "$T/claude-out-$n" ]; then cat "$T/claude-out-$n"; else printf '%s' "$CLAUDE_OUT"; fi
STUB
    printf '#!/usr/bin/env bash\nprintf "sudo %%s\\n" "$*" >> "%s/argv"\n[[ "$*" != *"workflow runs"* ]] || { [[ "$*" == *"--status completed"* ]] && f=".status == \\"completed\\"" || f=true; jq -c ".runs |= map(select($f))" "$T/runs.json"; exit; }\nprintf "%%b\\n" "$SUDO_OUT"\nexit "${SUDO_RC:-0}"\n' "$T" > "$STUB_BIN/sudo"
    printf '#!/usr/bin/env bash\nprintf "stat %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$STUB_BIN/stat"
    printf '#!/usr/bin/env bash\nprintf "curl %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$STUB_BIN/curl"
    printf '#!/usr/bin/env bash\nprintf "self-update %%s\\n" "$*" >> "%s/argv"\nexit "${SELF_UPDATE_RC:-0}"\n' "$T" > "$OPS_SELF_UPDATE"
    printf '#!/usr/bin/env bash\nprintf "lachesis %%s\\n" "$*" >> "%s/argv"\necho "{}"\n' "$T" > "$LACHESIS_CALL_CMD"
    chmod +x "$STUB_BIN"/* "$OPS_SELF_UPDATE" "$LACHESIS_CALL_CMD"
    export PATH="$STUB_BIN:$PATH"
    : > "$T/argv"

    # The live checkout: main already names ntfy.sh.
    git init -q -b main --bare "$T/origin.git"
    git clone -q "$T/origin.git" "$T/work" 2>/dev/null
    echo 'curl "https://ntfy.sh/$topic"' > "$T/work/notify.sh"
    git -C "$T/work" add notify.sh
    git -C "$T/work" -c user.email=t@t -c user.name=t commit -q -m init
    git -C "$T/work" push -q origin main
    git clone -q "$T/origin.git" "$T/live"
    export OPS_CHECKOUT="$T/live"
}

SHA1=1111111111111111111111111111111111111111
SHA2=2222222222222222222222222222222222222222

mark() { # mark <pr> <sha> — pr-maintenance Phase 1 held it this tick
    bash -c 'source "$1/lib/deadlines.sh"; deadline_mark ops-merge interstellarai.net "$2" "$3" "archon/task-x" "touches ops/; needs a human merge"' _ "$CRON" "$1" "$2"
}

pr() { # pr <number> <head sha> [mergeState] [files...] — a green, owner's PR
    local n="$1" sha="$2" state="${3:-CLEAN}"
    shift 3 2>/dev/null || shift $#
    jq -nc --argjson n "$n" --arg sha "$sha" --arg st "$state" \
      '{number: $n, state: "OPEN", isDraft: false, headRefOid: $sha, mergeStateStatus: $st,
        title: "Fix the thing", body: "Fixes #30", author: {login: "alexsiri7"},
        isCrossRepository: false, labels: [], closingIssuesReferences: [{number: 30}],
        statusCheckRollup: [{name: "bats", conclusion: "SUCCESS"}]}' > "$GH/view-$n.json"
    [ $# -gt 0 ] || set -- ops/cron/pr-review-cron.sh
    printf '%s\n' "$@" > "$GH/files-$n"
    printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n-old\n+new\n' "$1" "$1" "$1" "$1" > "$GH/diff-$n"
}

verdict() { # verdict merge|block|escalate [blocking finding title]
    local findings='[]'
    [ -n "${2:-}" ] && findings=$(jq -nc --arg t "$2" '[{severity: "blocking", file: "ops/cron/x.sh", line: 3, title: $t, detail: "it breaks"}]')
    CLAUDE_OUT=$(jq -nc --arg v "$1" --argjson f "$findings" \
      '{type: "result", is_error: false, structured_output: {verdict: $v, matches_issue: true, summary: "looked at it", findings: $f}}')
    export CLAUDE_OUT
}

out_n() { # out_n <n> merge|block|escalate [host_checks json] — claude's answer to call n
    jq -nc --arg v "$2" --argjson h "${3:-[]}" \
      '{type: "result", is_error: false, structured_output: {verdict: $v, matches_issue: true, summary: "looked at it", findings: [], host_checks: $h}}' \
      > "$T/claude-out-$1"
}

access() { # access safe|owner [reason]
    ACCESS_OUT=$(jq -nc --arg v "$1" --arg r "${2:-reads only}" '{is_error: false, structured_output: {verdict: $v, reason: $r}}')
    export ACCESS_OUT
}

SUDOERS_CONCERN='[{"kind": "sudo", "arg": "", "claim": "asiri may not run sudo -n -u archon setpriv"}]'

review() { run "$CRON/ops-pr-review.sh"; [ "$status" -eq 0 ]; }
calls() { grep -c "^$1" "$T/argv" || true; }

launched() { # launched <sha> <seconds from now> — pr-maintenance launched #500's correction at that head then
    local dir="$HOME/.archon/state/pr-maintenance"
    mkdir -p "$dir"
    echo "$1" > "$dir/interstellarai.net-500.corrected"
    touch -d "@$(($(date +%s) + $2))" "$dir/interstellarai.net-500.corrected"
}

correction() { # correction <pr> <seconds from now> [status] — the archon run listing: that PR's correction, started then, completed
    jq -nc --arg at "$(date -u -d "@$(($(date +%s) + $2))" +%Y-%m-%dT%H:%M:%S.000Z)" \
      --arg st "${3:-completed}" --arg m "PR #$1 on alexsiri7/interstellarai.net is green, but its latest archon review report says ready: false" \
      '{runs: [{id: "run-ok", workflow_name: "archon-assist", status: $st, started_at: $at, user_message: $m}]}' > "$T/runs.json"
}

answer() { # the PR's comments: one before the block report, the report, a stranger's, the factory's answer
    jq -nc --rawfile report "$T/comments" '[
      {user: {login: "alexsiri7"}, body: "said before the review"},
      {user: {login: "alexsiri7"}, body: $report},
      {user: {login: "mallory"}, body: "said by a stranger"},
      {user: {login: "alex-siri-ltd-factory[bot]"}, body: "main already does this, see line 29"}]' > "$GH/comments.json"
}

# ---------------------------------------------------------------- deny list
@test "deny list: the sensitive set is a hit, ordinary ops code is not" {
    source "$CRON/lib/owner-paths.sh"
    source <(awk '/^ops_review_sensitive\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON/ops-pr-review.sh")
    for f in ops/host/archon-user/install.sh ops/host/sudoers-archon-cron \
             ops/cron/lib/trust.sh ops/cron/lib/screen.sh ops/cron/lib/claude-auth.sh ops/cron/lib/usage-limit.sh ops/cron/lib/secrets.sh \
             secrets.env ops/cron/doppler-push.sh .env config/credentials.json ops/cron/crontab ops/cron/lib/run-as.sh \
             ops/cron/lib/archon-shim/archon ops/cron/archon-projects.seed ops/cron/onboard-projects.sh ops/cron/lib/project-repo.sh ops/cron/lib/archon-projects.sh ops/cron/lib/github-origin.sh \
             ops/cron/ops-pr-review.sh ops/cron/ops-self-update.sh .github/unsafe-change.yml \
             ops/cron/held-pr-review.sh ops/cron/ops-approve.sh \
             ops/cron/lib/held-review.sh ops/cron/lib/owner-digest.sh ops/cron/lib/owner-paths.sh \
             ops/cron/google-setup.sh ops/cron/lib/google_setup.py; do
        run ops_review_sensitive <<<"$f"
        [ "$status" -eq 0 ] || { echo "not flagged: $f"; false; }
        [[ "$output" == "$f ("*")" ]]
    done
    for f in ops/cron/pr-maintenance-cron.sh .env.example ops/cron/pr-review-cron.sh ops/cron/README.md .github/workflows/deploy.yml \
             ops/cron/lib/archon-active-runs.sh ops/cron/tests/pr-hold-label.bats; do
        run ops_review_sensitive <<<"$f"
        [ "$status" -eq 1 ] || { echo "flagged: $f"; false; }
        [ -z "$output" ]
    done
}

@test "egress: a host main does not name is flagged, one it does is not" {
    source <(awk '/^ops_review_new_hosts\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON/ops-pr-review.sh")
    printf '+++ b/ops/cron/x.sh\n+curl https://evil.example.net/x\n+curl https://ntfy.sh/topic\n https://unchanged.example.org\n+  # see https://comment.example.org\n+++ b/README.md\n+see https://docs.example.org\n' > "$T/d"
    run ops_review_new_hosts "$T/d" "$T/live" "$(git -C "$T/live" rev-parse HEAD)"
    [ "$output" = "evil.example.net (new network egress host)" ]
}

# ---------------------------------------------------------------- no-op
@test "no marks, or only a stale one: nothing to do, no gh, no claude" {
    review
    [[ "$output" == *"no held ops PRs"* ]]
    mkdir -p "$DEADLINE_STATE_DIR"
    printf 'kind=ops-merge\nproject=interstellarai.net\nnumber=500\nfirst_seen=1000\nlast_seen=1000\nsha=%s\n' "$SHA1" \
        > "$DEADLINE_STATE_DIR/ops-merge--interstellarai.net--500"
    pr 500 "$SHA1"
    review
    [[ "$output" == *"no held ops PRs"* ]]
    [ "$(calls gh)" -eq 0 ]
    [ "$(calls claude)" -eq 0 ]
}

@test "outside archon mode it does nothing, even with a mark" {
    export ARCHON_RUN_AS=asiri
    mark 500 "$SHA1"; pr 500 "$SHA1"
    review
    [[ "$output" == *"pr-maintenance merges ops PRs itself"* ]]
    [ ! -s "$T/argv" ]
}

# ---------------------------------------------------------------- decisions
@test "a sensitive PR that loosens something is never merged: one comment, one entry in the owner's queue" {
    verdict merge; access owner "it trusts one more bot"
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    review
    review
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls access-review)" -eq 1 ]
    [ ! -e "$ACCESS_REVIEW_LOG" ]
    [ "$(calls 'gh pr comment')" -eq 1 ]
    [ "$(calls curl)" -eq 1 ]
    grep -q "^curl .*Needs your approval.*interstellarai.net#500" "$T/argv"
    grep -q "ops/cron/lib/trust.sh (trust, screening or Claude auth)" "$T/access-prompt"
    grep -q "it changes who can do what — it trusts one more bot" "$T/comments"
    jq -e --arg s "$SHA1" '.project == "interstellarai.net" and .pr == 500 and .sha == $s and (.verdict | startswith("it changes who can do what"))' \
      "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
}

@test "a sensitive PR that loosens nothing is merged and made live without the owner, and recorded" {
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/host/archon-user/install.sh
    verdict merge; access safe "it only narrows what root reads"
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
    [ "$(calls 'gh pr comment')" -eq 0 ]
    grep -q "^self-update --approve-reviewed" "$T/argv"
    [ ! -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-500" ]
    grep -q " https://github.com/alexsiri7/interstellarai.net/pull/500 it only narrows what root reads$" "$ACCESS_REVIEW_LOG"
}

@test "a sensitive PR with a problem the factory can fix is blocked, not left to the owner" {
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    verdict escalate "breaks the tick"
    review
    [ "$(calls access-review)" -eq 0 ]
    [ "$(cut -d' ' -f2 "$OPS_REVIEW_STATE/reviewed-500")" = block ]
}

@test "an access review that fails, answers nonsense or cannot be recorded merges nothing" {
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    verdict merge
    ACCESS_OUT='' review
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    ACCESS_OUT='{"structured_output":{"verdict":"merge","reason":"x"}}' review
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    rm "$OPS_REVIEW_STATE/attempts-500"
    access safe
    : > "$T/file"
    ACCESS_REVIEW_LOG="$T/file/log" review
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
}

@test "a sensitive PR that cannot go into the owner's queue gets no comment and is retried" {
    verdict merge; access owner
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    : > "$T/not-a-dir"
    OWNER_DIGEST_STATE="$T/not-a-dir" review
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    [[ "$output" == *"could not add it to the owner's queue"* ]]
    review
    [ "$(calls 'gh pr comment')" -eq 1 ]
    [ -e "$OPS_REVIEW_STATE/reviewed-500" ]
    [ -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-500" ]
}

@test "a PR closing an issue only screening vetted waits for the owner" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    echo '{"title":"Bug: x","body":"from a form","labels":[{"name":"archon:auto-approved"}]}' > "$GH/issue-30.json"
    review
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(calls claude)" -eq 0 ]
    grep -q "linked issue #30" "$T/comments"
}

@test "a green, non-sensitive PR the review passes is merged at its head and released" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    review
    grep -q "^gh pr merge 500 --repo alexsiri7/interstellarai.net --squash --delete-branch --match-head-commit $SHA1 --subject Fix the thing (#500)" "$T/argv"
    grep -qx "self-update --approve-reviewed $(printf '%040d' 500)" "$T/argv"
    [ ! -e "$OPS_REVIEW_STATE/pending-approve" ]
    grep -q "BEGIN UNTRUSTED [0-9a-f]* linked-issues" "$T/prompt"
    grep -q "^lachesis add_note .*merged" "$T/argv"
    [[ "$output" == *"1 held, 1 merged"* ]]
}

@test "a blocking review posts a review report pr-maintenance corrects, once per head" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge "breaks the tick"   # merge with a blocking finding is a block
    review
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(calls 'gh pr comment')" -eq 1 ]
    [ "$(head -n 1 "$T/comments")" = "# Ops review (ops-pr-review.sh, owner's account)" ]
    grep -qF '<!-- archon-review-report -->' "$T/comments"
    grep -qF "Reviewed commit: \`$SHA1\`" "$T/comments"
    grep -qx 'Verdict: not ready' "$T/comments"
    grep -qF 'action: **correct**' "$T/comments"
    grep -qF 'breaks the tick' "$T/comments"
}

@test "a blocked head whose correction completed without a commit is reviewed once more, with the answer, and merges" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict block "breaks the tick"
    out_n 2 merge
    review
    answer
    correction 500 5
    launched "$SHA2" 0; review      # at an earlier head
    launched "$SHA1" 0
    echo '{"runs":[]}' > "$T/runs.json"; review
    correction 500 -3600; review    # from before the launch
    correction 5000 5; review       # another PR's
    for st in running failed cancelled; do correction 500 5 "$st"; review; done
    echo 'not json' > "$T/runs.json"; review
    [[ "$output" == *"could not tell whether its correction finished"* ]]
    correction 500 5
    touch "$GH/comments-fail"; review; rm "$GH/comments-fail"
    [ "$(calls claude)" -eq 1 ]

    jq -c '.body = "Fixes #30, described anew"' "$GH/view-500.json" > "$T/view" && mv "$T/view" "$GH/view-500.json"
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr merge')" -eq 1 ]
    grep -q 'described anew' "$T/prompt-2"
    grep -q 'BEGIN UNTRUSTED [0-9a-f]* review-thread' "$T/prompt-2"
    grep -q 'breaks the tick' "$T/prompt-2"
    grep -q 'main already does this, see line 29' "$T/prompt-2"
    run ! grep -q 'said before the review\|said by a stranger' "$T/prompt-2"
}

@test "a head blocked again after its correction goes to the owner's queue, and is not reviewed a third time" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict block "breaks the tick"
    review
    answer; launched "$SHA1" 0; correction 500 5
    out_n 3 merge
    touch "$GH/comment-post-fails"; review; rm "$GH/comment-post-fails"
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(grep -cF '<!-- archon-review-report -->' "$T/comments")" -eq 1 ]
    jq -e --arg s "$SHA1" '.pr == 500 and .sha == $s and (.verdict | contains("breaks the tick (ops/cron/x.sh:3)"))' \
      "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
}

@test "a correction launched before the block, by another report at the same head, still gets the block its one more review" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    launched "$SHA1" -300; correction 500 -240
    verdict block "breaks the tick"
    review
    answer
    review
    review
    [ "$(calls claude)" -eq 2 ]
    [ -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-500" ]
}

@test "the one more review stops after OPS_REVIEW_ATTEMPTS failed calls, and the owner is told" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict block "breaks the tick"
    review
    answer; launched "$SHA1" 0; correction 500 5
    CLAUDE_OUT=""
    for _ in 1 2 3 4; do review; done
    [ "$(calls claude)" -eq 3 ]
    [ "$(calls 'curl .*Ops PR review failing')" -eq 1 ]
}

@test "an escalation on a sudoers concern is dropped once sudo -n -l shows the call is allowed" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 merge
    export SUDO_OUT='User asiri may run the following commands on interstellar:\n    (archon) NOSETENV: NOPASSWD: ALL'
    review
    grep -qx 'sudo -n -l' "$T/argv"
    [ "$(calls claude)" -eq 2 ]
    ! grep -q 'host-checks' "$T/prompt-1"
    grep -q 'BEGIN UNTRUSTED [0-9a-f]* host-checks' "$T/prompt-2"
    grep -qF 'Claim: asiri may not run sudo -n -u archon setpriv' "$T/prompt-2"
    grep -qF '(archon) NOSETENV: NOPASSWD: ALL' "$T/prompt-2"
    grep -q "^gh pr merge 500 .*--match-head-commit $SHA1" "$T/argv"
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [ ! -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-500" ]
}

@test "a host fact it could not check is named 'not verified on the host'" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 escalate
    export SUDO_RC=1 SUDO_OUT='sudo: a password is required'
    review
    [ "$(calls claude)" -eq 2 ]
    grep -qF 'not verified on the host: the check exited 1' "$T/prompt-2"
    [ "$(calls 'gh pr merge')" -eq 0 ]
    grep -qF 'looked at it (not verified on the host: sudo -n -l)' "$T/comments"
    jq -e '.verdict | endswith("(not verified on the host: sudo -n -l)")' "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
}

@test "a host fact only the second review names is 'not verified on the host'" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 escalate "$(jq -nc --argjson s "$SUDOERS_CONCERN" '$s + [{kind: "systemd_unit", arg: "archon-serve.service", claim: "c"}]')"
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls systemctl)" -eq 0 ]
    grep -qF 'looked at it (not verified on the host: systemd_unit archon-serve.service)' "$T/comments"
}

@test "an unverified host fact the second review merges past is in the decision note" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 merge
    export SUDO_RC=1 SUDO_OUT='sudo: a password is required'
    review
    grep -q "^gh pr merge 500 " "$T/argv"
    grep -q '^lachesis add_note .*passed — the second review passed it — looked at it (not verified on the host: sudo -n -l)' "$T/argv"
}

@test "a unit file's secret is redacted before the review sees it" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "%s/argv"\necho "Environment=GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123"\n' "$T" > "$STUB_BIN/systemctl"
    chmod +x "$STUB_BIN/systemctl"
    out_n 1 escalate '[{"kind": "systemd_unit", "arg": "archon-serve.service", "claim": "the unit sets GH_TOKEN"}]'
    out_n 2 escalate
    review
    grep -qx 'systemctl --user cat -- archon-serve.service' "$T/argv"
    grep -qF 'GH_TOKEN=[redacted]' "$T/prompt-2"
    ! grep -q 'ghp_abcdefghijklmnop' "$T/prompt-2"
}

@test "a unit fact whose values are redacted is 'not verified on the host'" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\nprintf "Environment=HOST=0.0.0.0\\nEnvironment=PORT=3090\\n"\n' > "$STUB_BIN/systemctl"
    chmod +x "$STUB_BIN/systemctl"
    out_n 1 escalate '[{"kind": "systemd_unit", "arg": "archon-serve.service", "claim": "the unit binds HOST=0.0.0.0"}]'
    out_n 2 escalate
    review
    grep -qF 'Environment=HOST=[redacted]' "$T/prompt-2"
    grep -qF 'not verified on the host: values in its output are redacted' "$T/prompt-2"
    grep -qF 'looked at it (not verified on the host: systemctl --user cat -- archon-serve.service)' "$T/comments"
}

@test "a unit fact with nothing to redact is settled" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\necho "ExecStart=/usr/bin/archon serve"\n' > "$STUB_BIN/systemctl"
    chmod +x "$STUB_BIN/systemctl"
    out_n 1 escalate '[{"kind": "systemd_unit", "arg": "archon-serve.service", "claim": "the unit runs archon serve"}]'
    out_n 2 escalate
    review
    grep -qF 'ExecStart=/usr/bin/archon serve' "$T/prompt-2"
    ! grep -q 'not verified on the host' "$T/prompt-2"
    ! grep -q 'not verified on the host' "$T/comments"
}

@test "a second review that quotes the sudo listing has it withheld from the comment and the weekly question" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    jq -nc '{type: "result", is_error: false, structured_output: {verdict: "escalate", matches_issue: true,
             summary: "sudo -n -l shows (archon) NOSETENV: NOPASSWD: ALL", findings: []}}' > "$T/claude-out-2"
    export SUDO_OUT='User asiri may run the following commands on interstellar:\n    (archon) NOSETENV: NOPASSWD: ALL'
    printf '#!/usr/bin/env bash\necho stub-hostname\n' > "$STUB_BIN/uname"
    printf '#!/usr/bin/env bash\necho stub-account\n' > "$STUB_BIN/id"
    chmod +x "$STUB_BIN/uname" "$STUB_BIN/id"
    review
    run ! grep -qF stub-hostname "$T/prompt-2"
    run ! grep -qF stub-account "$T/prompt-2"
    grep -qF '(host detail withheld)' "$T/comments"
    run ! grep -q NOPASSWD "$T/comments"
    jq -e '.verdict | contains("(host detail withheld)") and (contains("NOPASSWD") | not)' "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
}

@test "a blocking second review has quoted unit lines withheld from its review report" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\necho "ExecStart=/usr/bin/archon serve"\n' > "$STUB_BIN/systemctl"
    chmod +x "$STUB_BIN/systemctl"
    out_n 1 escalate '[{"kind": "systemd_unit", "arg": "archon-serve.service", "claim": "the unit runs archon serve"}]'
    jq -nc '{type: "result", is_error: false, structured_output: {verdict: "block", matches_issue: true, summary: "looked at it",
             findings: [{severity: "blocking", file: "ops/cron/x.sh", line: 3, title: "wrong binary",
                         detail: "the unit has ExecStart=/usr/bin/archon serve"}]}}' > "$T/claude-out-2"
    review
    grep -qF '<!-- archon-review-report -->' "$T/comments"
    grep -qF 'action: **correct**' "$T/comments"
    grep -qF 'wrong binary: the unit has (host detail withheld)' "$T/comments"
    ! grep -qF 'ExecStart=/usr/bin/archon' "$T/comments"
}

@test "a ~/ path fact is named unexpanded and the home path never reaches a comment" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\nprintf "stat %%s\\n" "$*" >> "%s/argv"\necho "stat: cannot statx: Permission denied"\nexit 1\n' "$T" > "$STUB_BIN/stat"
    out_n 1 escalate '[{"kind": "path", "arg": "~/.config/x", "claim": "the file is private"}]'
    jq -nc --arg h "$HOME" '{type: "result", is_error: false, structured_output: {verdict: "escalate", matches_issue: true,
             summary: "\($h)/.config/x could not be read", findings: []}}' > "$T/claude-out-2"
    review
    grep -qx "stat -- $HOME/.config/x" "$T/argv"
    grep -qF '(not verified on the host: stat -- ~/.config/x)' "$T/comments"
    ! grep -qF "$HOME" "$T/comments"
}

@test "a checked path fact under the home path stays settled, and a quoted line holding it goes whole" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\necho "  File: %s/.config/x"\n' "$HOME" > "$STUB_BIN/stat"
    out_n 1 escalate "$(jq -nc --arg h "$HOME" '[{kind: "path", arg: "\($h)/.config/x", claim: "the file exists"}]')"
    jq -nc --arg h "$HOME" '{type: "result", is_error: false, structured_output: {verdict: "escalate", matches_issue: true,
             summary: "stat shows File: \($h)/.config/x", findings: [],
             host_checks: [{kind: "path", arg: "\($h)/.config/x", claim: "the file exists"}]}}' > "$T/claude-out-2"
    review
    grep -qF 'stat shows (host detail withheld)' "$T/comments"
    run ! grep -qF 'not verified on the host' "$T/comments"
    run ! grep -qF '.config/x' "$T/comments"
}

@test "a second review the host detail cannot be withheld from posts nothing and is retried" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    jq -nc '{type: "result", is_error: false, structured_output: {verdict: "escalate", matches_issue: true, findings: []}}' > "$T/claude-out-2"
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ ! -e "$OWNER_DIGEST_STATE/pending/interstellarai.net-500" ]
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
}

@test "a fact only the second review names is unverified even when it withholds to the same text as a checked one" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    printf '#!/usr/bin/env bash\necho "$2"\n' > "$STUB_BIN/stat"
    out_n 1 escalate '[{"kind": "path", "arg": "/etc/archon/one.conf", "claim": "the file exists"}]'
    out_n 2 escalate "$(jq -nc --arg h "$HOME" '[{kind: "path", arg: "/etc/archon/one.conf", claim: "the file exists"},
                                                {kind: "path", arg: $h, claim: "the home is private"}]')"
    review
    grep -qF '(not verified on the host: path (host detail withheld))' "$T/comments"
    run ! grep -qF "$HOME" "$T/comments"
}

@test "a home path shorter than the withholding floor is still withheld" {
    source <(awk '/^ops_review_withhold\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON/ops-pr-review.sh")
    : > "$T/withheld"
    HOME=/h5 run ops_review_withhold "$T/withheld" <<<'{"summary": "/h5/x exists", "findings": []}'
    [ "$(jq -r .summary <<<"$output")" = "(host detail withheld)/x exists" ]
}

@test "host checks whose output could not be recorded for withholding get no second review" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 escalate
    printf '#!/usr/bin/env bash\nexit 1\n' > "$STUB_BIN/tee"
    chmod +x "$STUB_BIN/tee"
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
}

@test "an unverified host fact of one PR is not in another PR's hold reason" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    mark 501 "$SHA2"; pr 501 "$SHA2"
    out_n 1 escalate "$SUDOERS_CONCERN"
    out_n 2 escalate
    out_n 3 escalate
    export SUDO_RC=1 SUDO_OUT='sudo: a password is required'
    review
    [ "$(calls claude)" -eq 3 ]
    jq -e '.verdict | endswith("(not verified on the host: sudo -n -l)")' "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
    jq -e '.verdict | contains("not verified") | not' "$OWNER_DIGEST_STATE/pending/interstellarai.net-501"
}

@test "host checks are deduplicated and capped at 8" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$(jq -nc '[range(9) | {kind: "user", arg: "u\(.)", claim: "user u\(.) exists"}] + [{kind: "user", arg: "u0", claim: "again"}]')"
    out_n 2 escalate
    review
    [ "$(grep -c '^Claim: ' "$T/prompt-2")" -eq 9 ]
    ! grep -qF 'Claim: again' "$T/prompt-2"
    [ "$(grep -c 'over the 8-check cap' "$T/prompt-2")" -eq 1 ]
    grep -A2 -F 'Claim: user u8 exists' "$T/prompt-2" | grep -qF 'over the 8-check cap'
    grep -qF '(not verified on the host: id -- u8)' "$T/comments"
}

@test "host checks run nothing for an argument outside their kind's pattern" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    out_n 1 escalate "$(jq -nc --arg t "$T" '[{kind: "command", arg: "x; touch \($t)/pwned", claim: "a"},
                                              {kind: "path", arg: "/etc/../root", claim: "b"}]')"
    out_n 2 escalate
    review
    [ ! -e "$T/pwned" ]
    [ "$(calls stat)" -eq 0 ]
    [ "$(grep -c 'not verified on the host: not a checkable' "$T/prompt-2")" -eq 2 ]
    grep -qF "(not verified on the host: command x; touch $T/pwned; path /etc/../root)" "$T/comments"
}

@test "an escalation that names no host fact gets no second review" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict escalate
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls sudo)" -eq 0 ]
    grep -qF 'it changes who can do what — looked at it. It waits for the owner' "$T/comments"
}

@test "a merge state GitHub is still working out is waited for, up to the cap" {
    mark 500 "$SHA1"; pr 500 "$SHA1"; echo 3 > "$GH/unknown-500"
    verdict merge
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
    mark 501 "$SHA2"; pr 501 "$SHA2"; echo 99 > "$GH/unknown-501"
    review
    [ "$(calls 'gh pr merge 501')" -eq 0 ]
    [[ "$output" == *"PR #501: skipped: UNKNOWN"* ]]
    [ "$(cat "$GH/unknown-501")" -eq 93 ]
}

@test "a head that moved since the mark is not reviewed" {
    mark 500 "$SHA1"; pr 500 "$SHA2"
    verdict merge
    review
    [ "$(calls claude)" -eq 0 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"head moved since pr-maintenance last checked it"* ]]
}

@test "a merge whose commit cannot be read is announced through the queue when ntfy refuses it (#599)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    export NTFY_QUEUE_DIR="$T/queue"
    printf '#!/usr/bin/env bash\nexit 22\n' > "$STUB_BIN/curl"
    sed -i 's/^      \*mergeCommit\*) .*/      *mergeCommit*) exit 1 ;;/' "$STUB_BIN/gh"
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
    grep -qx "Ops merge not live" "$T/queue"/*
}

@test "a refused approval stops further merges until it passes" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    mark 501 "$SHA2"; pr 501 "$SHA2"
    verdict merge
    export SELF_UPDATE_RC=1
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
    grep -q "^gh pr merge 500 " "$T/argv"
    jq -c '.state = "MERGED"' "$GH/view-500.json" > "$T/v" && mv "$T/v" "$GH/view-500.json"
    [ "$(cat "$OPS_REVIEW_STATE/pending-approve")" = "$(printf '%040d' 500) 500" ]
    [ "$(calls curl)" -eq 1 ]
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
    [ "$(calls self-update)" -eq 2 ]
    [ "$(calls curl)" -eq 1 ]
    # released by hand: the next run clears it and merges the next PR
    export SELF_UPDATE_RC=0
    review
    [ ! -e "$OPS_REVIEW_STATE/pending-approve" ]
    grep -q "^gh pr merge 501 " "$T/argv"
}

@test "ops/ commits waiting on main stop merges, not reviews; what passed merges once they are live (#546)" {
    mkdir -p "$T/work/ops"; echo x > "$T/work/ops/y.sh"
    git -C "$T/work" add ops; git -C "$T/work" -c user.email=t@t -c user.name=t commit -q -m foreign
    git -C "$T/work" push -q origin main
    mark 500 "$SHA1"; pr 500 "$SHA1"
    mark 501 "$SHA2"; pr 501 "$SHA2"
    verdict merge
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"PR #501: skipped: review passed; not merged while ops/ commits on main wait for ops/cron/ops-approve.sh"* ]]
    git -C "$T/live" pull -q
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr merge')" -eq 2 ]
}

@test "a review that keeps failing is retried up to the cap, then one ntfy" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    export CLAUDE_OUT='{"type":"result","is_error":true,"result":"Not logged in"}'
    review
    review
    review
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls curl)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
}

@test "checks_green reads only the newest run of each check (#414)" {
    source "$CRON/lib/check-runs.sh"
    checks_green '{"statusCheckRollup":[
        {"workflowName":"Ops tests","name":"ops-tests","startedAt":"2026-12-10T11:55:21Z","conclusion":"CANCELLED"},
        {"workflowName":"Ops tests","name":"ops-tests","startedAt":"2026-12-10T12:09:27Z","conclusion":"SUCCESS"}]}'
    run checks_green '{"statusCheckRollup":[
        {"workflowName":"Ops tests","name":"ops-tests","startedAt":"2026-12-10T11:55:21Z","conclusion":"SUCCESS"},
        {"workflowName":"Ops tests","name":"ops-tests","startedAt":"2026-12-10T12:09:27Z","conclusion":"FAILURE"}]}'
    [ "$status" -ne 0 ]
    run checks_green '{"statusCheckRollup":[
        {"workflowName":"Ops tests","name":"ops-tests","startedAt":"2026-12-10T11:55:21Z","conclusion":"FAILURE"},
        {"workflowName":"Nightly","name":"ops-tests","startedAt":"2026-12-10T12:09:27Z","conclusion":"SUCCESS"}]}'
    [ "$status" -ne 0 ]
    ! checks_green '{"statusCheckRollup":[]}'
}
