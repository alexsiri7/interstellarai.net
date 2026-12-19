#!/usr/bin/env bats
# Tests for lib/severity.sh (the severity tier of a no-PR ship outcome, #237).
#
# Run: bunx bats ops/cron/tests/severity.bats

bats_require_minimum_version 1.5.0

setup() {
    unset _SEVERITY_SH
    # shellcheck source=../lib/severity.sh
    source "$(dirname "$BATS_TEST_FILENAME")/../lib/severity.sh"
}

@test "an outcome with no tier, or one that is not 1-3, is tier 2" {
    [ "$(severity_tier '' 'No delivery needed: a false positive.')" = 2 ]
    [ "$(severity_tier 4 'No delivery needed: a false positive.')" = 2 ]
    [ "$(severity_tier act 'No delivery needed: a false positive.')" = 2 ]
}

@test "a declared tier stands for ordinary text" {
    [ "$(severity_tier 1 'No delivery needed: a false positive.')" = 1 ]
    [ "$(severity_tier 3 'No delivery needed: a false positive.')" = 3 ]
}

@test "each tier-3 category raises tier 1 and tier 2 to 3" {
    local text
    for text in \
        'the fix deletes production data' \
        'rewrite the git history to drop the file' \
        'make the repo public' \
        'needs a GDPR answer' \
        'Stripe billing is involved' \
        'rotate the API keys first' \
        'publish to the Play Store'; do
        [ "$(severity_tier 1 "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
        [ "$(severity_tier '' "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
    done
}

# un-reminder #491 (2026-11-12): "rotating/repairing" kept the rotate clause
# from matching, and the run's owner-only secret closed as a precedent.
@test "an owner-held secret or third-party credential is tier 3 (#305)" {
    local text
    for text in \
        'Not done: blocked on Fixing this requires rotating/repairing the Cloudflare Worker secret UR_REQUESTY_KEY (and/or the underlying Requesty.ai API key), which only the owner can do via their Requesty.ai account and wrangler secret access; no code change in this repository can repair an upstream credential that Requesty'"'"'s router is rejecting.' \
        'set it as the RAILWAY_TOKEN GitHub Actions secret' \
        'rotate or verify a third-party credential' \
        'blocked on the Worker secret only the owner can set' \
        'blocked on the Doppler secret SENTRY_AUTH_TOKEN, which only the owner can set' \
        'the RAILWAY_TOKEN Actions secret, which only the owner can rotate' \
        'blocked on a secret only the owner can set' \
        'blocked on a secret only the owner has' 'blocked on a secret only the owner holds' \
        'blocked on a secret only the owner knows' 'blocked on credentials only the maintainer controls' \
        'blocked on a secret only the owner can access' 'blocked on a secret only the owner can change' \
        'blocked on a secret only the owner can fix' 'blocked on a secret only the owner can supply' \
        'blocked on a secret only the owner can see' 'blocked on a secret only the owner can view' \
        'blocked on a secret only the owner can retrieve' 'blocked on a secret only the owner can reset' \
        'the upstream API key is rejected by the provider' \
        'an invalid third-party API key' \
        'configure the secrets manager access for the deploy' \
        'blocked on the third-party account only the owner has' \
        'blocked on the upstream API key only the owner holds'; do
        [ "$(severity_tier 1 "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
        [ "$(severity_tier '' "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
    done
}

# #305's own wording ("has to be rotated") and other passive-voice owner
# actions stayed tier 2: the modal clause required a bare verb form directly
# after it, never "be" plus a participle (#305 R1).
@test "a passive-voice owner-held-secret blocker is tier 3 (#305 R1)" {
    local text
    for text in \
        'Not done: blocked on the owner: Requesty returns 403 Invalid authorization token; the UR_REQUESTY_KEY Worker secret has to be rotated.' \
        'Not done: blocked on the Worker secret UR_REQUESTY_KEY, which must be rotated.' \
        'Not done: blocked on the owner: the Worker secret needs to be rotated.' \
        'blocked on the Doppler secret SENTRY_AUTH_TOKEN, which needs to be set'; do
        [ "$(severity_tier 1 "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
        [ "$(severity_tier '' "$text")" = 3 ] || { echo "not raised: $text"; return 1; }
    done
}

@test "a router that rejects (not just rejected/rejecting) a secret is tier 3 (#305 R1)" {
    [ "$(severity_tier '' "Requesty.ai's router rejects the Cloudflare secret UR_REQUESTY_KEY forwarded by the worker.")" = 3 ]
}

@test "the floor never lowers a tier" {
    [ "$(severity_tier 3 'GDPR')" = 3 ]
}

@test "ordinary words near the categories stay below 3" {
    local text
    for text in 'truncate the log line' 'add a schema migration' 'fix the button visibility' \
            'the Claude account ran out' 'illegal state exception' 'rotate the logs' \
            'read the API key from env in the client' 'the session token expires too early' \
            'the secret binding name is misspelled in code' \
            'the workflow reads repository secrets correctly' 'the secrets manager stores them correctly' \
            'it reads third-party API keys correctly' 'it validates the upstream credentials correctly' \
            'the Worker secret was already set' \
            'the credentials check passed and only the maintainer can merge the fix' \
            'the secrets manager stores them correctly, and only the maintainer can merge this' \
            'the credentials check passed; only the owner has to merge it' \
            'the secrets check passed and only the maintainer merges the fix' \
            'the credentials check passed and only the owner can fix the flaky test' \
            'the credentials check passed and only the maintainer can change the branch protection' \
            'the credentials check passed and only the owner can see the deploy logs' \
            'the secrets check passed and only the maintainer can view the CI dashboard' \
            'the credentials check passed and only the maintainer can supply a review' \
            'the secrets scan passed, only the owner knows why the test flakes' \
            'the credentials check passed and only the owner has the merge rights'; do
        [ "$(severity_tier 1 "$text")" = 1 ] || { echo "raised: $text"; return 1; }
    done
}

# The secret floor settle reads for owner_secret: a keystore or signing key the
# run is blocked on counts only when the verdict says the owner holds it (#458).
@test "a keystore or signing key the run is blocked on is an owner-held secret only when the owner holds it (#458)" {
    local text
    for text in \
        'Not done: blocked on the release keystore. Only the owner holds it.' \
        'Not done: blocked on the release keystore: only the owner holds it.' \
        'Not done: blocked on the release keystore file. Only the owner holds it.' \
        'Not done: blocked on the release keystore password. Only the owner holds it.' \
        'Not done: blocked on the release keystore and its password. Only the owner holds them.' \
        'Not done: blocked on the release keystore (owner-held).' \
        'Not done: blocked on the release keystore, which is not in the repository and only the owner can upload.' \
        'Not done: blocked on the Android release keystore (KEYSTORE_BASE64), which is not in this repo and must be added by the owner.' \
        'Not done: blocked on the release keystore that the owner keeps offline; the owner has to supply it.' \
        "Not done: blocked on the Play upload signing key, which lives only on the owner's machine." \
        "Not done: blocked on the app's release keystore. Only the owner holds it." \
        "Not done: blocked on the owner's v2 release keystore." \
        'Not done: blocked on access to the release keystore.' \
        'Not done: blocked on the release keystore, which the owner holds'; do
        grep -qiwE "$SEVERITY_SECRET_RE" <<<"$text" || { echo "not owner-held: $text"; return 1; }
    done
    for text in \
        'Not done: blocked on the keystore step. No secret is decoded, used or exposed; the keystore itself never executes in this fork.' \
        'Not done: blocked on the keystore. No secret is decoded and the owner need do nothing.' \
        'Not done: blocked on the keystore. No secret is decoded and the owner has nothing to do.' \
        'Not done: blocked on the keystore decode step, which never runs; no secret is decoded and the owner need not act.' \
        "Not done: blocked on the owner's keystore step. No secret is decoded." \
        'Not done: blocked on access to the keystore step. No secret is decoded.' \
        'Not done: blocked on Impact: none for an attacker, the keystore-decode step never executes in this fork, so no secret is decoded. Likelihood: zero. Options: delete it (recommended).' \
        'Not done: blocked on the keystore step. No secret is decoded, so the unused file can be deleted by the owner.' \
        'Not done: blocked on the keystore step. No secret is decoded, so nothing needs to be done by the owner.' \
        'Not done: blocked on the keystore step. No owner-held secret is involved.' \
        'Not done: blocked on the keystore step. The owner holds no secret here and nothing is decoded.' \
        'Not done: blocked on the keystore step. It never runs in the fork the owner controls, so no secret is decoded.' \
        'Not done: blocked on the keystore step. No secret is decoded in the fork the owner controls.' \
        'Not done: blocked on the keystore step. No secret is decoded, so the file should be removed by the maintainer.' \
        'Not done: blocked on the keystore step. No secret is decoded and nothing needs to be done by the owner.'; do
        ! grep -qiwE "$SEVERITY_SECRET_RE" <<<"$text" || { echo "owner-held: $text"; return 1; }
    done
}

@test "matching ignores case" {
    [ "$(severity_tier 1 'Force-Pushed to main')" = 3 ]
}

@test "owner_only_blocker matches a step only the owner can take" {
    local text
    for text in 'Not done: blocked on The fix is splitting RAILWAY_TOKEN into separate GitHub environment-scoped secrets (staging vs production) and turning on required reviewers on the production environment — a Railway-console and GitHub-repo-settings action with no git-tracked representation, which the issue itself calls a human step and which CLAUDE.md'\''s Railway Token Rotation section independently places outside agent reach..' \
            'Not done: blocked on Provisioning the two RAILWAY_PROJECT_TOKEN secrets (Railway dashboard tokens stored under the staging/production GitHub environments) is a Railway-console + GitHub-settings action with no git-tracked representation' \
            'What remains is purely human administration: creating the two Railway project tokens' \
            'a Railway-console and GitHub-repo-settings action' \
            'a Railway-console + GitHub-settings action' \
            'Railway/GitHub console administration' \
            'which the issue itself calls a human step' \
            'places outside agent reach' \
            'a human-only step CLAUDE.md places elsewhere' \
            'the owner creating a Sentry auth token' \
            'the owner storing the key in Doppler' \
            'the owner has to create the deploy key' \
            'a hand merge of ops/cron/lib/trust.sh' \
            'PR #186, which needs a hand merge of ops/cron/lib/trust.sh' \
            'an owner-gated merge path' \
            'a step only the owner can take' \
            'a token only the owner can obtain' \
            'turning on branch protection' \
            'a step in Doppler' \
            'a change in the Railway dashboard' \
            'a Cloudflare dashboard step' \
            'PR #5, merged by hand' \
            'an environment-secrets change for staging' \
            'which needs a manual step' \
            'the run is not authorised to merge it' \
            'an owner-only change to the Railway project' \
            'the owner has to upgrade the Railway plan before the quota lifts' \
            'only the owner can pay for the Stripe subscription increase' \
            'the owner authorizing the plan upgrade' \
            'blocked on an account action the owner must take' \
            'a billing action that only the owner can approve' \
            'an owner-only plan upgrade' \
            'an owner-gated payment method change' \
            'owner-only account verification' \
            'an operator-only action against infrastructure this repo'\''s IaC deliberately preserves' \
            'is a Railway-dashboard-only check' \
            'is an operator-only check against the Railway dashboard' \
            'is a Railway-dashboard-only fact'; do
        owner_only_blocker "$text" || { echo "missed: $text"; return 1; }
    done
}

@test "owner_only_blocker leaves dependency and code blockers alone" {
    local text
    for text in '#8 landing first' \
            'PR #8' \
            'Owner-level product decision: keep the documented tradeoff' \
            'the console logging refactor in #14' \
            'the settings screen redesign (#31)' \
            'the dashboard page component from #44' \
            '#122 (owner sign-in) and the Owner-only scene editor' \
            'PR #8, which the owner should review' \
            'PR #8, which the owner must approve' \
            '#8 (the Doppler client wrapper) landing first' \
            '#8 landing first; the repro was confirmed by hand' \
            'the Sentry dashboard widget in #31' \
            '#12, the GitHub environments work' \
            '#9, the manual steps checklist feature' \
            '#44, the admin-dashboard rewrite landing first' \
            'the new web-console component' \
            '#31 (the environment settings page)' \
            '#8 (repo settings UI)' \
            '#8, moving config to Doppler' \
            '#8 which adds two-factor login' \
            '#8 (the admin permissions model)' \
            '#8, where users are not authorized to edit' \
            'a bug in the Sentry dashboard' \
            '#8 (the owner settings page) landing first' \
            '#8, the owner setup wizard' \
            '#31, the owner creation flow' \
            '#12, the owner approval workflow' \
            '#8 which adds the maintainer'\''s settings screen' \
            '#44 (the human approval queue) landing first' \
            '#9, the owner storage quota' \
            '#9, the owner configuration API' \
            '#8, where only the owner can edit a scene' \
            '#8, the branch protection check script' \
            '#8, the required reviewers list in CODEOWNERS' \
            'Not done: blocked on PR #8.' \
            'Not done: blocked on #8 landing first.' \
            '#8 (the GitHub settings page)' \
            '#8, the owner-only settings changes screen' \
            '#9, the billing dashboard widget' \
            '#9, the account verification flow in the signup form' \
            '#12, the payment method UI component' \
            '#31 (the billing page redesign)' \
            'the quota increase feature for teams' \
            '#8, the plan upgrade screen redesign' \
            '#8, the operator-only dashboard page' \
            '#12, the Railway dashboard-only toggle component' \
            'Owner must choose among three mutually exclusive directions for the token store'; do
        ! owner_only_blocker "$text" || { echo "matched: $text"; return 1; }
    done
}

# ── Plain risk framing on security findings (#357) ──────────────────────────

# The question the owner could not decide (reli#1802, 2026-11-28), abridged.
RELI_1802_VERDICT='Not done: planning stopped on calls it cannot make itself. Blocked on two owner decisions. Fixing #1802 needs the limiter to recognise the connector grant without breaking three invariants.
- Q1: choose the literal ordering, HMAC-tagged refresh tokens, or another option.
- Q2: may issued refresh tokens be invalidated by the token-format redesign?'

RISK_INLINE='Not done: planning stopped on calls it cannot make itself. Two owner calls on the rate-limit lockout.
- Impact: one anonymous caller sending ~11 requests a minute can keep the connector refresh refused; no data is exposed and it stops when they stop. Likelihood: low for a one-user app; the attacker must find this deploy and sustain the flood. Options: (a) accept the risk, no effort, nothing breaks, the nuisance remains (recommended); (b) HMAC-tagged refresh tokens, a day of work, breaks issued tokens. Detail: invariants 1-3 and the token-format redesign are in plan.md.'

RISK_BOLD='Not done: blocked on an owner call.
**Impact:** an attacker can read other users data.
**Likelihood:** high, the endpoint is public and needs no account.
**Options:**
- (a) patch the query, an hour, nothing breaks (recommended)
- (b) disable the endpoint
**Detail:** the query builder invariants.'

@test "risk_framing_missing names every part the real reli#1802 question lacked" {
    [ "$(risk_framing_missing "$RELI_1802_VERDICT")" = impact,likelihood,options ]
}

@test "risk_framing_missing passes a question carrying the three plain parts, inline or as bold lines" {
    [ -z "$(risk_framing_missing "$RISK_INLINE")" ]
    [ -z "$(risk_framing_missing "$RISK_BOLD")" ]
}

@test "risk_framing_missing rejects options with none recommended and an impact that says nothing about data" {
    [ "$(risk_framing_missing 'Not done: blocked on x. Impact: lockout only, no data exposed at all. Likelihood: low for this one-user app. Options: a, b or c, each with costs.')" = options ]
    [[ "$(risk_framing_missing 'Not done: blocked on x. Impact: an attacker can lock users out. Likelihood: low for this one-user app. Options: (a) accept it, no effort (recommended).')" == impact ]]
    [[ "$(risk_framing_missing 'Not done: blocked on x. Impact: no data. Likelihood: low. Options: (a) accept it, no effort (recommended).')" == impact,likelihood ]]
}

@test "risk_framing_parts prints impact, likelihood and options in order, without the detail" {
    run risk_framing_parts "$RISK_INLINE"
    [ "${#lines[@]}" -eq 3 ]
    [[ "${lines[0]}" == "Impact: one anonymous caller"* ]]
    [[ "${lines[1]}" == "Likelihood: low for a one-user app"* ]]
    [[ "${lines[2]}" == "Options: (a) accept the risk"* ]]
    [[ "$output" != *invariants* ]]

    run risk_framing_parts "$RISK_BOLD"
    [[ "$output" == *$'Options: \n- (a) patch the query, an hour, nothing breaks (recommended)\n- (b) disable the endpoint' ]]
    [[ "$output" != *invariants* ]]
}

@test "risk_framing_parts drops the list and code markup the direction's own format uses" {
    run risk_framing_parts $'Not done: blocked on x.\n- `Impact:` an attacker can lock the owner out; no data is exposed.\n- `Likelihood:` low, a one-user app behind login.\n- **Options:** (a) accept it (recommended); (b) redesign tokens.\n- `Detail:` the invariants.'
    [ "$output" = $'Impact: an attacker can lock the owner out; no data is exposed.\nLikelihood: low, a one-user app behind login.\nOptions: (a) accept it (recommended); (b) redesign tokens.' ]
}

@test "risk_framing_missing reads a label only where a line or sentence starts, not mid-sentence" {
    [ -z "$(risk_framing_missing 'The impact: an attacker can lock out users. Impact: a nuisance outage, no data exposed. Likelihood: low for a one user app. Options: accept the risk (recommended), or fix.')" ]
    [ "$(risk_framing_missing 'Not done: x. The real impact: no data exposed, a short outage. Likelihood: low for this one-user app. Options: (a) accept it, no effort (recommended).')" = impact ]
}

@test "risk_framing_missing does not take \"not recommended\" for a recommendation" {
    [ "$(risk_framing_missing 'Impact: an attacker can access data. Likelihood: low for this app. Options: A fix it; B accept it, not recommended.')" = options ]
}

@test "security_finding reads the security label or a [Security] title" {
    security_finding $'bug\nsecurity' 'x'
    security_finding $'bug\nSecurity' 'x'
    security_finding '' '[Security] SEC-002: x'
    run security_finding 'security-review' 'Security docs'
    [ "$status" -eq 1 ]
    run security_finding '' 'Fix the [Security] page'
    [ "$status" -eq 1 ]
}

@test "severity.sh passes shellcheck" {
    command -v shellcheck >/dev/null || skip "shellcheck not installed"
    cd "$(dirname "$BATS_TEST_FILENAME")/.."
    run shellcheck -x lib/severity.sh
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}
