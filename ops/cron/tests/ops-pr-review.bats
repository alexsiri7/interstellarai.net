#!/usr/bin/env bats
# Tests for ops/cron/ops-pr-review.sh (#246): the scheduled reviewer that
# merges the ops PRs pr-maintenance holds for a human. The real script end to
# end, with gh, claude, curl, sudo, stat and archon (and a test's systemctl) stubbed in $HOME/.local/bin (each records its
# argv), ops-self-update.sh replaced by OPS_SELF_UPDATE, Lachesis by
# LACHESIS_CALL_CMD, and the held PRs as ops-merge marks in a temp
# DEADLINE_STATE_DIR. The archon stub answers no running or paused runs
# unless a test sets ARCHON_RUNS_RUNNING/ARCHON_RUNS_PAUSED (lib/live-review.sh,
# #464).
#
# Run: npx bats@1.13.0 ops/cron/tests/ops-pr-review.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    CRON="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN" "$T/gh"
    unset _ARCHON_TRUST_SH _ARCHON_DEADLINES_SH _OWNER_DIGEST_SH _OWNER_PATHS_SH TRUSTED_AUTHORS TRUSTED_ISSUE_BOTS TRUSTED_MERGE_ONLY_AUTHORS TRUSTED_COMMENT_BOTS DEADLINE_FRESH_SECONDS DEADLINE_NOW
    export ARCHON_RUN_AS=archon
    export ARCHON_CRON_TRUST_FILE="$T/no-trust.env"
    export NTFY_TOPIC=test-topic
    export TRUST_STATE_DIR="$T/trust"
    export DEADLINE_STATE_DIR="$T/deadlines"
    export OPS_REVIEW_STATE="$T/state"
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
      *) cat "$GH/view-$3.json" ;;
    esac ;;
  "pr diff")
    case " $* " in
      *" --name-only "*) cat "$GH/files-$3" ;;
      *) cat "$GH/diff-$3" ;;
    esac ;;
  "issue view") cat "$GH/issue-$3.json" 2>/dev/null || echo '{"title":"Fix the thing","body":"Please fix it.","labels":[]}' ;;
  "pr comment")
    while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s\n' "$2" >> "$T/comments"; shift; done ;;
  "api --paginate")
    [ -z "${GH_COMMENTS_FAIL:-}" ] || exit 1
    pr_num=$(printf '%s' "$3" | sed -E 's#^.*/issues/([0-9]+)/comments$#\1#')
    reportjson=$(cat "$GH/report-comments-$pr_num.json" 2>/dev/null || echo '[]')
    if [ "$4" = --jq ]; then printf '%s' "$reportjson" | jq -r "$5"; else printf '%s' "$reportjson"; fi ;;
esac
exit 0
STUB
    # claude: call n saves its prompt as prompt and prompt-<n>, and answers
    # claude-out-<n> when there is one, else $CLAUDE_OUT.
    cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
printf 'claude %s\n' "$*" >> "$T/argv"
n=$(( $(cat "$T/claude-n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/claude-n"
cat > "$T/prompt"; cp "$T/prompt" "$T/prompt-$n"
if [ -e "$T/claude-out-$n" ]; then cat "$T/claude-out-$n"; else printf '%s' "$CLAUDE_OUT"; fi
STUB
    # Under ARCHON_RUN_AS=archon the cron's `archon` is lib/archon-shim/archon
    # (first on PATH: lib/run-as.sh), which execs `sudo -n -u archon <wrapper>
    # <argv>`; hand that argv to the archon stub rather than counting it as
    # one of this script's own host-check sudo calls (lib/live-review.sh, #464).
    cat > "$STUB_BIN/sudo" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2 \$3" = "-n -u archon" ]; then
  shift 4
  exec "$STUB_BIN/archon" "\$@"
fi
printf 'sudo %s\n' "\$*" >> "$T/argv"
printf '%b\n' "\$SUDO_OUT"
exit "\${SUDO_RC:-0}"
STUB
    printf '#!/usr/bin/env bash\nprintf "stat %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$STUB_BIN/stat"
    printf '#!/usr/bin/env bash\nprintf "curl %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$STUB_BIN/curl"
    printf '#!/usr/bin/env bash\nprintf "self-update %%s\\n" "$*" >> "%s/argv"\nexit "${SELF_UPDATE_RC:-0}"\n' "$T" > "$OPS_SELF_UPDATE"
    printf '#!/usr/bin/env bash\nprintf "lachesis %%s\\n" "$*" >> "%s/argv"\necho "{}"\n' "$T" > "$LACHESIS_CALL_CMD"
    # archon: no runs by default (lib/archon-active-runs.sh's snapshot, read
    # by lib/live-review.sh to tell a live archon-review apart from a dead one).
    export ARCHON_RUNS_SNAPSHOT="$T/snapshot"
    export ARCHON_RUNS_RUNNING='{"runs": [], "total": 0}'
    export ARCHON_RUNS_PAUSED='{"runs": [], "total": 0}'
    cat > "$STUB_BIN/archon" <<'STUB'
#!/usr/bin/env bash
printf 'archon %s\n' "$*" >> "$T/argv"
if [ "$1 $2" = "workflow runs" ]; then
  case " $* " in
    *" --status running "*) printf '%s' "$ARCHON_RUNS_RUNNING" ;;
    *" --status paused "*) printf '%s' "$ARCHON_RUNS_PAUSED" ;;
    *) printf '{"runs": [], "total": 0}' ;;
  esac
fi
exit 0
STUB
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

report() { # report <pr> <sha> ready|not-ready — a trusted archon-review report comment at <sha>
    local line='Verdict: ready'
    [ "$3" = not-ready ] && line='Verdict: not ready'
    jq -nc --arg sha "$2" --arg v "$line" \
      '[{user: {login: "alex-siri-ltd-factory[bot]", type: "Bot"}, created_at: "2026-12-19T00:00:00Z", updated_at: "2026-12-19T00:00:00Z", html_url: "u",
        body: ("<!-- archon-review-report -->\nReviewed commit: `" + $sha + "`\n" + $v + "\n\n# Review report\n")}]' \
      > "$GH/report-comments-$1.json"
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

SUDOERS_CONCERN='[{"kind": "sudo", "arg": "", "claim": "asiri may not run sudo -n -u archon setpriv"}]'

review() { run "$CRON/ops-pr-review.sh"; [ "$status" -eq 0 ]; }
calls() { grep -c "^$1" "$T/argv" || true; }

# ---------------------------------------------------------------- deny list
@test "deny list: the sensitive set is a hit, ordinary ops code is not" {
    source "$CRON/lib/owner-paths.sh"
    source <(awk '/^ops_review_sensitive\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON/ops-pr-review.sh")
    for f in ops/host/archon-user/install.sh ops/host/sudoers-archon-cron \
             ops/cron/lib/trust.sh ops/cron/lib/screen.sh ops/cron/lib/claude-auth.sh ops/cron/lib/usage-limit.sh ops/cron/lib/secrets.sh \
             secrets.env ops/cron/doppler-push.sh .env config/credentials.json ops/cron/crontab ops/cron/lib/run-as.sh \
             ops/cron/lib/archon-shim/archon ops/cron/archon-projects.txt \
             ops/cron/ops-pr-review.sh ops/cron/ops-self-update.sh .github/unsafe-change.yml \
             ops/cron/held-pr-review.sh ops/cron/pr-maintenance-cron.sh \
             ops/cron/lib/held-review.sh ops/cron/lib/live-review.sh ops/cron/lib/owner-digest.sh ops/cron/lib/owner-paths.sh ops/cron/lib/review-report.sh; do
        run ops_review_sensitive <<<"$f"
        [ "$status" -eq 0 ] || { echo "not flagged: $f"; false; }
        [[ "$output" == "$f ("*")" ]]
    done
    for f in ops/cron/pr-review-cron.sh ops/cron/README.md .github/workflows/deploy.yml \
             ops/cron/lib/archon-active-runs.sh ops/cron/tests/pr-hold-label.bats; do
        run ops_review_sensitive <<<"$f"
        [ "$status" -eq 1 ] || { echo "flagged: $f"; false; }
        [ -z "$output" ]
    done
}

@test "egress: a host main does not name is flagged, one it does is not" {
    source <(awk '/^ops_review_new_hosts\(\)/{p=1} p{print} p && /^}$/{p=0}' "$CRON/ops-pr-review.sh")
    printf '+++ b/ops/cron/x.sh\n+curl https://evil.example.net/x\n+curl https://ntfy.sh/topic\n https://unchanged.example.org\n' > "$T/d"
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
@test "a sensitive PR is never merged: one comment, one entry in the owner's weekly question, no review" {
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    review
    review
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [ "$(calls claude)" -eq 0 ]
    [ "$(calls 'gh pr comment')" -eq 1 ]
    [ "$(calls curl)" -eq 0 ]
    grep -q "ops/cron/lib/trust.sh (trust, screening or Claude auth)" "$T/comments"
    jq -e --arg s "$SHA1" '.project == "interstellarai.net" and .pr == 500 and .sha == $s and (.verdict | startswith("it touches the sensitive set"))' \
      "$OWNER_DIGEST_STATE/pending/interstellarai.net-500"
}

@test "a sensitive PR that cannot go into the weekly question gets no comment and is retried" {
    mark 500 "$SHA1"; pr 500 "$SHA1" CLEAN ops/cron/lib/trust.sh
    : > "$T/not-a-dir"
    OWNER_DIGEST_STATE="$T/not-a-dir" review
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    [[ "$output" == *"could not comment or add it to the weekly question"* ]]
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
    grep -qF '<!-- archon-review-report -->' "$T/comments"
    grep -qF "Reviewed commit: \`$SHA1\`" "$T/comments"
    grep -qx 'Verdict: not ready' "$T/comments"
    grep -qF 'action: **correct**' "$T/comments"
    grep -qF 'breaks the tick' "$T/comments"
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
    grep -qF 'the review escalated it — looked at it. The owner' "$T/comments"
}

@test "a head that moved since the mark is not reviewed" {
    mark 500 "$SHA1"; pr 500 "$SHA2"
    verdict merge
    review
    [ "$(calls claude)" -eq 0 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"head moved since pr-maintenance last checked it"* ]]
}

@test "a PR under a live archon-review at its head is neither reviewed nor merged until the review exits (#464)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    mkdir -p "$HOME/.archon/state/pr-review"
    sleep 60 &
    local reviewer=$!
    echo "$reviewer:$SHA1" > "$HOME/.archon/state/pr-review/interstellarai.net-500.pid"
    review
    [ "$(calls claude)" -eq 0 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"archon-review is live at ${SHA1:0:10} — waiting for it to finish"* ]]
    kill "$reviewer"; wait "$reviewer" || true
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "a live archon-review of an older head does not hold the PR back" {
    mark 500 "$SHA2"; pr 500 "$SHA2"
    verdict merge
    mkdir -p "$HOME/.archon/state/pr-review"
    sleep 60 &
    local reviewer=$!
    echo "$reviewer:$SHA1" > "$HOME/.archon/state/pr-review/interstellarai.net-500.pid"
    review
    kill "$reviewer"; wait "$reviewer" || true
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "without a run snapshot a reaped review at the PR's head still holds it back (#464)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    mkdir -p "$HOME/.archon/state/pr-review"
    echo "$SHA1" > "$HOME/.archon/state/pr-review/interstellarai.net-500-reviewed.sha"
    ARCHON_RUNS_PAUSED='{"ok": false, "error": "db locked"}' review
    [ "$(calls claude)" -eq 0 ]
    [[ "$output" == *"archon-review is live at ${SHA1:0:10} — waiting for it to finish"* ]]
    review
    [ "$(calls claude)" -eq 1 ]
}

# archon_live_on_call <n> — a custom archon stub whose "workflow runs
# --status running" answers no running run on every call except the <n>th
# across the whole test (a persistent counter file), when it answers one
# matching archon-review for PR #500 on this script's own checkout. Lets a
# test put archon-review live for exactly one of ops-pr-review.sh's several
# archon_runs_snapshot calls in a run (the top-of-loop check, then each
# pre-action recheck) without any real timing (#464 R1).
archon_live_on_call() {
    cat > "$STUB_BIN/archon" <<STUB
#!/usr/bin/env bash
printf 'archon %s\n' "\$*" >> "$T/argv"
if [ "\$1 \$2" = "workflow runs" ]; then
  case " \$* " in
    *" --status running "*)
      c=\$(( \$(cat "$T/archon-running-calls" 2>/dev/null || echo 0) + 1 )); echo "\$c" > "$T/archon-running-calls"
      if [ "\$c" -eq $1 ]; then
        printf '{"runs": [{"id": "r1", "workflow_name": "archon-review", "status": "running", "user_message": "review PR #500", "metadata": {"workflow_source": {"origin": "$T/live"}}}], "total": 1}'
      else
        printf '{"runs": [], "total": 0}'
      fi ;;
    *" --status paused "*) printf '{"runs": [], "total": 0}' ;;
    *) printf '{"runs": [], "total": 0}' ;;
  esac
fi
exit 0
STUB
    chmod +x "$STUB_BIN/archon"
}

@test "a live archon-review that starts after the top-of-loop check still holds the block report (#464 R1)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge "breaks it"   # a blocking finding makes this a block verdict
    mkdir -p "$HOME/.archon/state/pr-review"
    echo "$SHA1" > "$HOME/.archon/state/pr-review/interstellarai.net-500-reviewed.sha"
    archon_live_on_call 2   # live only for the recheck right before the block report
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr comment')" -eq 0 ]
    [[ "$output" == *"archon-review is live at ${SHA1:0:10} — waiting for it to finish"* ]]
    [ ! -e "$OPS_REVIEW_STATE/reviewed-500" ]
    archon_live_on_call 1000   # not live again: the deferred block now posts
    review
    [ "$(calls claude)" -eq 2 ]
    [ "$(calls 'gh pr comment')" -eq 1 ]
}

@test "a live archon-review that starts after the top-of-loop check still holds the merge (#464 R1)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    mkdir -p "$HOME/.archon/state/pr-review"
    echo "$SHA1" > "$HOME/.archon/state/pr-review/interstellarai.net-500-reviewed.sha"
    archon_live_on_call 2   # live only for the recheck right before the merge
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"archon-review is live at ${SHA1:0:10} — waiting for it to finish"* ]]
    [ "$(cat "$OPS_REVIEW_STATE/reviewed-500")" = "$SHA1 merge" ]
    archon_live_on_call 1000   # not live again: the deferred merge now runs, no second review
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "a trusted not-ready report already on this exact head holds the merge even once archon-review has exited (#464 R1)" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    report 500 "$SHA1" not-ready
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"archon-review reported not ready at ${SHA1:0:10} — not merging over it"* ]]
    [ "$(cat "$OPS_REVIEW_STATE/reviewed-500")" = "$SHA1 merge" ]
}

@test "a not-ready report on an older head does not hold the merge at a new one" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    report 500 "$SHA2" not-ready
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "a ready report at this head does not hold the merge" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    report 500 "$SHA1" ready
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
}

@test "an unreadable set of PR comments holds the merge rather than risk one unread" {
    mark 500 "$SHA1"; pr 500 "$SHA1"
    verdict merge
    export GH_COMMENTS_FAIL=1
    review
    [ "$(calls claude)" -eq 1 ]
    [ "$(calls 'gh pr merge')" -eq 0 ]
    [[ "$output" == *"could not read this PR's review reports; not merging over one that might be unread"* ]]
    [ "$(cat "$OPS_REVIEW_STATE/reviewed-500")" = "$SHA1 merge" ]
    unset GH_COMMENTS_FAIL
    review
    [ "$(calls 'gh pr merge')" -eq 1 ]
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
