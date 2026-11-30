#!/usr/bin/env bats
# Tests for lib/owner-conditions.sh (the owner-only steps a blocked verdict
# waits on, #356).
#
# Run: bunx bats ops/cron/tests/owner-conditions.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TMPDIR/owner-conditions-$$"
    mkdir -p "$T/bin" "$T/fixtures"
    # Stub gh: `api repos/o/r/<path>` answers from the fixture named <path>
    # with / as _ (absent = HTTP 404), run through the call's own --jq; a
    # fixture starting "gh:" is that error on stderr instead.
    cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_ARGV"
while [ $# -gt 0 ]; do
  case "$1" in --jq) q="$2"; shift ;; repos/*) path=${1#repos/*/*/} path=${path%%\?*} ;; esac
  shift
done
f="$GH_FIXTURES/${path//\//_}"
[ -e "$f" ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
grep -q '^gh:' "$f" && { cat "$f" >&2; exit 1; }
jq -r "$q" "$f"
STUB
    chmod +x "$T/bin/gh"
    export PATH="$T/bin:$PATH" GH_ARGV="$T/gh-argv" GH_FIXTURES="$T/fixtures"
    : > "$GH_ARGV"
    unset _OWNER_CONDITIONS_SH _SEVERITY_SH
    # shellcheck source=../lib/owner-conditions.sh
    source "$(dirname "$BATS_TEST_FILENAME")/../lib/owner-conditions.sh"
}

teardown() {
    rm -rf "$T"
}

fixture() { printf '%s\n' "$2" > "$T/fixtures/$1"; }

# envs <name>... — the repo's environments.
envs() {
    jq -nc '{environments: [$ARGS.positional[] | {name: .}]}' --args "$@" > "$T/fixtures/environments"
}

# reli #1803's final verdict (2026-11-17T04:18), trimmed.
@test "the real reli #1803 verdict waits on both environments' RAILWAY_PROJECT_TOKEN, not on an environment called reli" {
    envs production staging 'reli / production'
    run oc_extract alexsiri7/reli 'Not done: blocked on Provisioning the two RAILWAY_PROJECT_TOKEN secrets (Railway dashboard tokens stored under the staging/production GitHub environments) is a Railway-console + GitHub-settings action with no git-tracked representation. BLOCKED: every staging-pipeline run since has failed at the "Validate Railway secrets" pre-flight step.'
    [ "$status" -eq 0 ]
    [ "$output" = "env-secret production RAILWAY_PROJECT_TOKEN present
env-secret staging RAILWAY_PROJECT_TOKEN present" ]
}

# reli #1803's verdict of 2026-11-17T03:49, trimmed: a secret being deleted
# is no secret to wait for.
@test "the real reli #1803 deletion verdict waits on the repository secret being gone" {
    envs production staging
    run oc_extract alexsiri7/reli 'Not done: blocked on What remains is purely human administration with no git-tracked representation: creating the two Railway project tokens (Railway dashboard) and storing them as the staging/production GitHub environment secrets (Doppler + gh secret set --env), then deleting the old repository-wide RAILWAY_TOKEN and revoking the old Railway account token.'
    [ "$status" -eq 0 ]
    [ "$output" = "repo-secret RAILWAY_TOKEN absent" ]
}

# cosmic-match #471's verdict of 2026-11-27, trimmed.
@test "the real cosmic-match #471 verdict waits on play-internal's deployment branch rule" {
    envs github-pages play-internal
    run oc_extract alexsiri7/cosmic-match "Not done: blocked on The remaining exposure — the play-internal environment's deployment-branch rule is unset (live-checked: deployment_branch_policy: null) — requires maintainer-only GitHub Settings."
    [ "$status" -eq 0 ]
    [ "$output" = "env-branch-policy play-internal" ]
}

# word-coach-annie #1588's verdict of 2026-11-22, trimmed: an owner decision,
# no setup step GitHub can show.
@test "a verdict waiting on an owner's decision records nothing" {
    run oc_extract alexsiri7/word-coach-annie 'Not done: blocked on Owner must decide the fix scope: redact the three raw Railway API response echoes in staging-smoke.yml only, or also split RAILWAY_TOKEN into role-scoped secrets, which first requires provisioning them in the Railway dashboard.'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "a job named deploy-production is not the production environment" {
    envs production
    run oc_extract alexsiri7/filmduel 'Not done: blocked on The job deploy-production in staging-pipeline.yml has an environment gate and is the only one reading RAILWAY_PRODUCTION_TOKEN.'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "environments GitHub does not list leave only the repository-secret conditions" {
    run oc_extract alexsiri7/reli 'Not done: blocked on storing RAILWAY_PROJECT_TOKEN in the staging environment, then deleting the repository secret RAILWAY_TOKEN.'
    [ "$status" -eq 0 ]
    [ "$output" = "repo-secret RAILWAY_TOKEN absent" ]
}

@test "an environment secret that exists holds, with when it was set; a missing one does not" {
    fixture environments_staging_secrets_RAILWAY_PROJECT_TOKEN '{"name":"RAILWAY_PROJECT_TOKEN","updated_at":"2026-11-19T10:00:00Z"}'
    run oc_check alexsiri7/reli 'env-secret staging RAILWAY_PROJECT_TOKEN present'
    [ "$status" -eq 0 ]
    [ "$output" = 'environment `staging` has secret `RAILWAY_PROJECT_TOKEN` (updated 2026-11-19T10:00:00Z)' ]
    grep -qx 'api repos/alexsiri7/reli/environments/staging/secrets/RAILWAY_PROJECT_TOKEN --jq .updated_at' "$GH_ARGV"

    run oc_check alexsiri7/reli 'env-secret production RAILWAY_PROJECT_TOKEN present'
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "a repository secret GitHub answers 404 for is gone; one it shows is not" {
    run oc_check alexsiri7/reli 'repo-secret RAILWAY_TOKEN absent'
    [ "$status" -eq 0 ]
    [ "$output" = 'repository secret `RAILWAY_TOKEN` is gone (GitHub answers 404)' ]

    fixture actions_secrets_RAILWAY_TOKEN '{"name":"RAILWAY_TOKEN","updated_at":"2026-01-01T00:00:00Z"}'
    run oc_check alexsiri7/reli 'repo-secret RAILWAY_TOKEN absent'
    [ "$status" -eq 1 ]
}

@test "an environment's deployment branch policy holds; none, or no environment, does not" {
    fixture environments_play-internal '{"name":"play-internal","deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    run oc_check alexsiri7/cosmic-match 'env-branch-policy play-internal'
    [ "$status" -eq 0 ]
    [ "$output" = 'environment `play-internal` deploys only from custom branch policies' ]

    fixture environments_play-internal '{"name":"play-internal","deployment_branch_policy":null}'
    run oc_check alexsiri7/cosmic-match 'env-branch-policy play-internal'
    [ "$status" -eq 1 ]

    run oc_check alexsiri7/cosmic-match 'env-branch-policy github-pages'
    [ "$status" -eq 1 ]
}

@test "a 403 is unreadable and any other failure unknown, for every kind" {
    local c
    for c in 'env-secret staging RAILWAY_PROJECT_TOKEN present' 'repo-secret RAILWAY_TOKEN absent' 'env-branch-policy staging'; do
        fixture environments_staging_secrets_RAILWAY_PROJECT_TOKEN 'gh: Resource not accessible by personal access token (HTTP 403)'
        fixture actions_secrets_RAILWAY_TOKEN 'gh: Resource not accessible by personal access token (HTTP 403)'
        fixture environments_staging 'gh: Resource not accessible by personal access token (HTTP 403)'
        run oc_check alexsiri7/reli "$c"
        [ "$status" -eq 2 ] || { echo "403: $c → $status"; return 1; }

        fixture environments_staging_secrets_RAILWAY_PROJECT_TOKEN 'gh: HTTP 502: Bad Gateway'
        fixture actions_secrets_RAILWAY_TOKEN 'gh: HTTP 502: Bad Gateway'
        fixture environments_staging 'gh: HTTP 502: Bad Gateway'
        run oc_check alexsiri7/reli "$c"
        [ "$status" -eq 3 ] || { echo "502: $c → $status"; return 1; }
    done
}

@test "a condition outside the three kinds is never looked up" {
    local c
    for c in 'env-secret staging/../x RAILWAY_TOKEN present' 'env-secret staging railway_token present' \
             'repo-secret RAILWAY_TOKEN present' 'env-branch-policy a b' 'env-branch-policy st?ging'; do
        ! oc_valid "$c" || { echo "valid: $c"; return 1; }
        run oc_check alexsiri7/reli "$c"
        [ "$status" -eq 3 ]
    done
    [ ! -s "$GH_ARGV" ]
    oc_valid 'env-secret reli.prod_1 RAILWAY_PROJECT_TOKEN present'
}

@test "oc_pending keeps what does not hold yet, unreadable included" {
    envs production staging
    fixture environments_production_secrets_RAILWAY_PROJECT_TOKEN '{"updated_at":"2026-11-19T10:00:00Z"}'
    fixture environments_staging_secrets_RAILWAY_PROJECT_TOKEN 'gh: Resource not accessible by personal access token (HTTP 403)'
    run oc_pending alexsiri7/reli 'Not done: blocked on RAILWAY_PROJECT_TOKEN missing from the staging and production environments.'
    [ "$status" -eq 0 ]
    [ "$output" = "env-secret staging RAILWAY_PROJECT_TOKEN present" ]
}

@test "the markers and the question's sentence name every condition" {
    local c=$'env-secret staging RAILWAY_PROJECT_TOKEN present\nrepo-secret RAILWAY_TOKEN absent'
    [ "$(oc_markers "$c")" = "<!-- archon-owner-condition: env-secret staging RAILWAY_PROJECT_TOKEN present -->
<!-- archon-owner-condition: repo-secret RAILWAY_TOKEN absent -->" ]
    [ "$(oc_question_note "$c")" = 'The factory re-checks on every pickup whether environment `staging` has secret `RAILWAY_PROJECT_TOKEN`; repository secret `RAILWAY_TOKEN` is deleted, and once all of them hold it answers this question itself with the evidence and runs the issue again (#356).' ]
}

@test "owner-conditions.sh passes shellcheck" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    cd "$(dirname "$BATS_TEST_FILENAME")/.."
    run shellcheck -x lib/owner-conditions.sh
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
