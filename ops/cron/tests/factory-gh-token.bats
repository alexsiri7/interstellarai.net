#!/usr/bin/env bats
# ops/host/factory-gh-app/factory-gh-token: mints a GitHub App installation
# token. The App is installable on any account (it has to reach the owner's
# personal repos until they move to the org -- see ./setup), so
# FACTORY_APP_OWNERS is the only thing stopping it from handing a token for
# an unapproved account to any caller that asks (review R3). This runs the
# real script, not a stub, with curl/openssl faked underneath it.
#
# Run: bunx bats ops/cron/tests/factory-gh-token.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/factory-gh-app" && pwd)/factory-gh-token"
    mkdir -p "$T/bin" "$T/app" "$T/cache"
    export ARGV="$T/argv"
    : > "$ARGV"

    # curl: GET .../app/installations -> one installation, for good-login;
    # POST .../app/installations/4242/access_tokens -> a token. Any other
    # URL means the script reached further than this test expects.
    cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARGV"
url="" fails="${STUB_FAILS:-}" headers="" prev=""
for a in "$@"; do [ "$prev" != -D ] || headers="$a"; prev="$a"; done
if [ -n "${STUB_STATUS:-}" ]; then   # GitHub answers with this status
    printf 'HTTP/2 %s \r\n%s\r\n' "$STUB_STATUS" "${STUB_HEADER:-x-ratelimit-remaining: 4999}" > "$headers"
    printf '%s' "${STUB_BODY:-}"
    exit 22
fi
for a in "$@"; do [[ "$a" == http*://* ]] && url="$a"; done
[ -z "$fails" ] || [[ "$url" != *"$fails" ]] || exit 22
case "$url" in
    */app/installations)
        if [ -n "${STUB_INSTALLATIONS:-}" ]; then printf '%s' "$STUB_INSTALLATIONS"
        else echo '[{"id":4242,"account":{"login":"good-login"}}]'
        fi ;;
    */app/installations/*/access_tokens)
        id="${url##*/installations/}"; id="${id%/access_tokens}"
        printf '{"token":"ghs_realtoken_for_%s","expires_at":"2099-01-01T00:00:00Z"}' "$id" ;;
    *) echo "curl stub: unexpected URL $url" >&2; exit 1 ;;
esac
STUB
    # openssl: real base64/dgst throughout, except -sign (there is no real
    # key behind $T/app/key.pem) returns fixed bytes -- nothing here checks
    # the JWT's signature, only that signing "succeeds" so jwt() reaches the
    # allow-list check below it.
    cat > "$T/bin/openssl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = dgst ] && { printf 'fake-signature-bytes'; exit 0; }
exec /usr/bin/openssl "$@"
STUB
    chmod +x "$T/bin/curl" "$T/bin/openssl"
    export PATH="$T/bin:$PATH"

    echo dummy > "$T/app/key.pem"
    export FACTORY_APP_DIR="$T/app" FACTORY_APP_CACHE="$T/cache" GITHUB_API="http://test-api.invalid"
}

app_env() {  # app_env <space-separated FACTORY_APP_OWNERS>
    printf 'FACTORY_APP_ID=123456\nFACTORY_APP_OWNERS="%s"\nFACTORY_APP_SLUG=alex-siri-ltd-factory\n' "$*" \
        > "$T/app/app.env"
}

@test "an owner on the allow-list gets a token" {
    app_env good-login
    run "$SCRIPT" --owner good-login
    [ "$status" -eq 0 ]
    [ "$output" = ghs_realtoken_for_4242 ]
    grep -q '/app/installations ' "$ARGV"
    grep -q '/app/installations/4242/access_tokens' "$ARGV"
}

@test "an owner not on the allow-list is refused before any installation lookup, no token-shaped output" {
    app_env good-login
    run "$SCRIPT" --owner evil-login
    [ "$status" -ne 0 ]
    [[ "$output" == *"owner 'evil-login' is not in FACTORY_APP_OWNERS"* ]]
    [[ "$output" != *ghs_* ]]
    ! grep -q 'app/installations' "$ARGV"
}

@test "the allow-list match is case-insensitive on both sides" {
    app_env Good-Login
    run "$SCRIPT" --owner GOOD-LOGIN
    [ "$status" -eq 0 ]
    [ "$output" = ghs_realtoken_for_4242 ]
}

@test "a cache entry outside the 10-minute refresh margin is reused, no mint round-trip" {
    app_env good-login
    export FACTORY_APP_NOW=1700000000
    printf '{"token":"ghs_cached","expires_at":"%s"}' \
        "$(date -u -d @1700001000 +%Y-%m-%dT%H:%M:%SZ)" > "$T/cache/good-login.json"
    run "$SCRIPT" --owner good-login
    [ "$status" -eq 0 ]
    [ "$output" = ghs_cached ]
    ! grep -q 'app/installations' "$ARGV"
}

@test "a cache entry inside the 10-minute refresh margin is not reused" {
    app_env good-login
    export FACTORY_APP_NOW=1700000000
    printf '{"token":"ghs_stale","expires_at":"%s"}' \
        "$(date -u -d @1700000300 +%Y-%m-%dT%H:%M:%SZ)" > "$T/cache/good-login.json"
    run "$SCRIPT" --owner good-login
    [ "$status" -eq 0 ]
    [ "$output" = ghs_realtoken_for_4242 ]
    grep -q '/app/installations ' "$ARGV"
}

@test "two installations for two owners: the token request goes to the matching owner's installation, never the other (R3)" {
    app_env "alpha-login beta-login"
    export STUB_INSTALLATIONS='[{"id":1001,"account":{"login":"alpha-login"}},{"id":2002,"account":{"login":"beta-login"}}]'
    run "$SCRIPT" --owner beta-login
    [ "$status" -eq 0 ]
    [ "$output" = ghs_realtoken_for_2002 ]
    grep -q '/app/installations/2002/access_tokens' "$ARGV"
    ! grep -q '/app/installations/1001/access_tokens' "$ARGV"
}

@test "a failed request to GitHub does not exit like a missing installation" {
    app_env "good-login other-login"
    run "$SCRIPT" --owner other-login
    [ "$status" -eq 1 ]
    for path in /app/installations /access_tokens; do
        STUB_FAILS="$path" run "$SCRIPT" --owner good-login
        [ "$status" -eq 22 ]
    done
}

@test "a request GitHub refuses exits like a missing installation; a rate limit or its own error does not" {
    app_env "good-login"
    for status in 401 403 404 422; do
        STUB_STATUS="$status" run "$SCRIPT" --owner good-login
        [ "$status" -eq 1 ] || { echo "not a refusal: $output"; return 1; }
    done
    STUB_STATUS=429 run "$SCRIPT" --owner good-login
    [ "$status" -eq 22 ]
    STUB_STATUS=502 run "$SCRIPT" --owner good-login
    [ "$status" -eq 22 ]
    STUB_STATUS=403 STUB_HEADER='x-ratelimit-remaining: 0' run "$SCRIPT" --owner good-login
    [ "$status" -eq 22 ]
    STUB_STATUS=403 STUB_HEADER='retry-after: 60' run "$SCRIPT" --owner good-login
    [ "$status" -eq 22 ]
    STUB_STATUS=403 STUB_BODY='{"message":"You have exceeded a secondary rate limit."}' run "$SCRIPT" --owner good-login
    [ "$status" -eq 22 ]
}
