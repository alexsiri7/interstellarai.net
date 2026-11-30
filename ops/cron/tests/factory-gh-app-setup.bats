#!/usr/bin/env bats
# ops/host/factory-gh-app/setup --check / --enable / --disable: runs the real
# script (FACTORY_APP_RUNAS="" -- no sudo, acts on $HOME directly), with
# curl/openssl faked underneath it the same way factory-gh-token.bats does.
#
# Run: bunx bats ops/cron/tests/factory-gh-app-setup.bats

bats_require_minimum_version 1.5.0

setup() {
    export T="$BATS_TEST_TMPDIR"
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/factory-gh-app" && pwd)/setup"
    mkdir -p "$T/bin" "$T/home/.config/factory-gh-app"
    export HOME="$T/home"
    export ARGV="$T/argv"
    : > "$ARGV"

    # curl: GET .../app/installations -> one installation for good-login
    # (or none, when STUB_NO_INSTALL is set); POST .../access_tokens -> a
    # token; GET .../installation/repositories (setup's own repo-count
    # check) -> a count. Any other URL means the script reached further
    # than this test expects.
    cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ARGV"
url=""
for a in "$@"; do [[ "$a" == http*://* ]] && url="$a"; done
case "$url" in
    */app/installations)
        if [ -n "${STUB_NO_INSTALL:-}" ]; then echo '[]'
        else echo '[{"id":4242,"account":{"login":"good-login"}}]'
        fi ;;
    */app/installations/4242/access_tokens)
        echo '{"token":"ghs_realtoken","expires_at":"2099-01-01T00:00:00Z"}' ;;
    */installation/repositories*) echo '{"total_count":3}' ;;
    *) echo "curl stub: unexpected URL $url" >&2; exit 1 ;;
esac
STUB
    # openssl: same fake-signature stub as factory-gh-token.bats.
    cat > "$T/bin/openssl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = dgst ] && { printf 'fake-signature-bytes'; exit 0; }
exec /usr/bin/openssl "$@"
STUB
    chmod +x "$T/bin/curl" "$T/bin/openssl"
    export PATH="$T/bin:$PATH"

    echo dummy > "$T/home/.config/factory-gh-app/key.pem"
    printf 'FACTORY_APP_ID=123456\nFACTORY_APP_OWNERS="good-login"\nFACTORY_APP_SLUG=alex-siri-ltd-factory\nFACTORY_APP_BOT_ID=999\n' \
        > "$T/home/.config/factory-gh-app/app.env"

    export FACTORY_APP_RUNAS="" FACTORY_APP_OWNERS="good-login"
}

@test "--enable only switches on after check passes" {
    run "$SCRIPT" --enable
    [ "$status" -eq 0 ]
    grep -qx FACTORY_APP_ENABLED=1 "$T/home/.config/factory-gh-app/app.env"
}

@test "--enable with no installation on the owner fails check and never writes FACTORY_APP_ENABLED=1 (R2)" {
    export STUB_NO_INSTALL=1
    run "$SCRIPT" --enable
    [ "$status" -ne 0 ]
    [[ "$output" == *"not every owner works yet"* ]]
    ! grep -q FACTORY_APP_ENABLED "$T/home/.config/factory-gh-app/app.env"
}

@test "--enable dies, does not report success, when app.env cannot be written (R1)" {
    chmod 500 "$T/home/.config/factory-gh-app"
    run "$SCRIPT" --enable
    chmod 700 "$T/home/.config/factory-gh-app"
    [ "$status" -ne 0 ]
    [[ "$output" != *"Enabled"* ]]
    ! grep -q FACTORY_APP_ENABLED "$T/home/.config/factory-gh-app/app.env"
}

@test "--disable dies, does not report success, when app.env cannot be written (R1)" {
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    chmod 500 "$T/home/.config/factory-gh-app"
    run "$SCRIPT" --disable
    chmod 700 "$T/home/.config/factory-gh-app"
    [ "$status" -ne 0 ]
    [[ "$output" != *"Disabled"* ]]
    grep -qx FACTORY_APP_ENABLED=1 "$T/home/.config/factory-gh-app/app.env"
}

@test "--disable removes the switch" {
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    run "$SCRIPT" --disable
    [ "$status" -eq 0 ]
    ! grep -q FACTORY_APP_ENABLED "$T/home/.config/factory-gh-app/app.env"
}

@test "--check alone does not enable" {
    run "$SCRIPT" --check
    [ "$status" -eq 0 ]
    ! grep -q FACTORY_APP_ENABLED "$T/home/.config/factory-gh-app/app.env"
}

@test "a full re-run (no arguments) preserves an already-set FACTORY_APP_ENABLED=1 (R1)" {
    printf 'FACTORY_APP_ENABLED=1\n' >> "$T/home/.config/factory-gh-app/app.env"
    openssl genrsa -out "$T/new-key.pem" 2048 2>/dev/null

    run "$SCRIPT" <<EOF

123456
alex-siri-ltd-factory
$T/new-key.pem

EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"already enabled"* ]]
    [[ "$output" != *"nothing uses it yet"* ]]
    grep -qx FACTORY_APP_ENABLED=1 "$T/home/.config/factory-gh-app/app.env"
}

@test "a full re-run (no arguments) starting disabled still reports disabled (R1)" {
    openssl genrsa -out "$T/new-key.pem" 2048 2>/dev/null

    run "$SCRIPT" <<EOF

123456
alex-siri-ltd-factory
$T/new-key.pem

EOF
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing uses it yet"* ]]
    ! grep -q FACTORY_APP_ENABLED "$T/home/.config/factory-gh-app/app.env"
}
