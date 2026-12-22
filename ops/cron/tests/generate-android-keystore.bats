#!/usr/bin/env bats
# ops/cron/generate-android-keystore.sh with stubbed keytool and gh: the
# keystore password reaches keytool in its environment, never in its arguments,
# which every user on the host can read.
#
# Run: bunx bats ops/cron/tests/generate-android-keystore.bats

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME/bin"
    cat > "$HOME/bin/keytool" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HOME/keytool-argv"
env >> "$HOME/keytool-env"
prev=""
for a in "$@"; do [ "$prev" = -keystore ] && touch "$a"; prev="$a"; done
echo "SHA256: AA:BB"
STUB
    printf '#!/usr/bin/env bash\n[ "$1" != secret ] || cat > "$HOME/secret-$3"\n' > "$HOME/bin/gh"
    chmod +x "$HOME/bin/keytool" "$HOME/bin/gh"
    export PATH="$HOME/bin:$PATH"
}

@test "keytool gets the password from its environment, not its arguments" {
    run "$BATS_TEST_DIRNAME/../generate-android-keystore.sh" alexsiri7/game <<<y
    [ "$status" -eq 0 ]
    local password
    password=$(sed -n 's/^KEYSTORE_STORE_PASSWORD=//p' "$HOME/keystores/game-release.creds.txt")
    [ -n "$password" ]
    [ "$(cat "$HOME/secret-KEYSTORE_STORE_PASSWORD")" = "$password" ]
    [ "$(grep -c -- '-storepass:env KEYSTORE_PASSWORD' "$HOME/keytool-argv")" -eq 2 ]
    [ "$(grep -cxF "KEYSTORE_PASSWORD=$password" "$HOME/keytool-env")" -eq 2 ]
    ! grep -qF -- "$password" "$HOME/keytool-argv"
}
