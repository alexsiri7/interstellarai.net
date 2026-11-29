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
url=""
for a in "$@"; do [[ "$a" == http*://* ]] && url="$a"; done
case "$url" in
    */app/installations) echo '[{"id":4242,"account":{"login":"good-login"}}]' ;;
    */app/installations/4242/access_tokens) echo '{"token":"ghs_realtoken","expires_at":"2099-01-01T00:00:00Z"}' ;;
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
    [ "$output" = ghs_realtoken ]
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
    [ "$output" = ghs_realtoken ]
}
