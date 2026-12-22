#!/usr/bin/env bats
# Tests for ops/cron/ops-self-update.sh (SEC-01): a guarded ops/** range must
# never fast-forward just because GitHub says the merged PR's author is
# OPS_OWNER (alexsiri7) — archon holds a token for that same account
# (lib/gh-factory.sh), so PR authorship is not proof of owner approval. Only
# --approve (console) or --approve-reviewed (ops-pr-review.sh) may release a
# guarded range.
#
# Run: npx bats@1.13.0 ops/cron/tests/ops-self-update.bats

bats_require_minimum_version 1.5.0

SCRIPT="$BATS_TEST_DIRNAME/../ops-self-update.sh"

setup() {
    export T="$BATS_TEST_TMPDIR"
    export HOME="$T/home"
    STUB_BIN="$HOME/.local/bin"
    mkdir -p "$STUB_BIN"
    export ARCHON_RUN_AS=archon
    export OPS_APPROVED_FILE="$T/approved"
    export OPS_SELF_UPDATE_STATE="$T/state"
    export OPS_PROMOTE="$T/promote"
    export OPS_USER_INSTALL="$T/user-install"
    export OPS_HOST_INSTALL="$T/host-install"
    export NTFY_TOPIC=""

    # gh: would answer repos/*/commits/*/pulls with the owner's login, were
    # it ever called — the point of this test is that it is NOT called.
    cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$T/gh-argv"
echo alexsiri7
STUB
    printf '#!/usr/bin/env bash\nprintf "promote %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$OPS_PROMOTE"
    printf '#!/usr/bin/env bash\nprintf "user-install %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$OPS_USER_INSTALL"
    printf '#!/usr/bin/env bash\nprintf "host-install %%s\\n" "$*" >> "%s/argv"\n' "$T" > "$OPS_HOST_INSTALL"
    chmod +x "$STUB_BIN/gh" "$OPS_PROMOTE" "$OPS_USER_INSTALL" "$OPS_HOST_INSTALL"
    export PATH="$STUB_BIN:$PATH"
    : > "$T/argv"
    : > "$T/gh-argv"

    git init -q -b main --bare "$T/origin.git"
    git clone -q "$T/origin.git" "$T/work" 2>/dev/null
    git -C "$T/work" config user.email t@t
    git -C "$T/work" config user.name t
    echo base > "$T/work/README"
    git -C "$T/work" add README
    git -C "$T/work" commit -q -m init
    git -C "$T/work" push -q origin main

    git clone -q "$T/origin.git" "$T/live"
    export OPS_CHECKOUT="$T/live"
    LIVE_HEAD="$(git -C "$T/live" rev-parse HEAD)"
    export LIVE_HEAD

    # Simulate a guarded ops/** change landing on origin/main, as the merge
    # of a PR GitHub reports as opened by alexsiri7 — archon holds that same
    # account's token, so this must still hold, not fast-forward.
    mkdir -p "$T/work/ops"
    echo change > "$T/work/ops/thing.sh"
    git -C "$T/work" add ops/thing.sh
    git -C "$T/work" commit -q -m "ops: guarded change (PR by alexsiri7)"
    git -C "$T/work" push -q origin main
    TARGET="$(git -C "$T/work" rev-parse HEAD)"
    export TARGET
}

@test "ops-self-update: a guarded range holds even if GitHub reports the merging PR as owner-authored" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]

    # Holds, doesn't fast-forward: HEAD on the live checkout is unchanged.
    [ "$(git -C "$OPS_CHECKOUT" rev-parse HEAD)" = "$LIVE_HEAD" ]

    # A held-<target> marker was written.
    [ -e "$OPS_SELF_UPDATE_STATE/held-$TARGET" ]

    # Nothing was approved, no install ran.
    [ ! -s "$OPS_APPROVED_FILE" ] || ! grep -qxF "$TARGET" "$OPS_APPROVED_FILE"
    [ ! -s "$T/argv" ]

    # There is no owner_authored fast path left to call gh at all.
    [ ! -s "$T/gh-argv" ]
}

@test "ops-self-update: --approve still releases a guarded range" {
    run bash -c "yes y | '$SCRIPT' --approve"
    [ "$status" -eq 0 ]
    [ "$(git -C "$OPS_CHECKOUT" rev-parse HEAD)" = "$TARGET" ]
    grep -qxF "$TARGET" "$OPS_APPROVED_FILE"
}

@test "ops-self-update: --approve <sha> releases exactly that commit, unasked, and no other" {
    run "$SCRIPT" --approve "$LIVE_HEAD" </dev/null
    [ "$status" -eq 1 ]
    [ "$(git -C "$OPS_CHECKOUT" rev-parse HEAD)" = "$LIVE_HEAD" ]
    run "$SCRIPT" --approve nonsense </dev/null
    [ "$status" -eq 2 ]
    run "$SCRIPT" --approve "$TARGET" </dev/null
    [ "$status" -eq 0 ]
    [ "$(git -C "$OPS_CHECKOUT" rev-parse HEAD)" = "$TARGET" ]
}

@test "ops-self-update: the host installer runs last, and only for what only it installs" {
    printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "$STUB_BIN/sudo"   # sudo -n <cmd>
    chmod +x "$STUB_BIN/sudo"
    push() { # push <path>
        mkdir -p "$T/work/$(dirname "$1")"; echo "$RANDOM" > "$T/work/$1"
        git -C "$T/work" add -A; git -C "$T/work" commit -q -m x; git -C "$T/work" push -q origin main
        : > "$T/argv"
        run "$SCRIPT" --approve "$(git -C "$T/work" rev-parse HEAD)"
        [ "$status" -eq 0 ]
    }
    push ops/host/archon-user/install.sh
    [ "$(tr '\n' ' ' < "$T/argv")" = "promote  user-install  " ]
    push ops/host/README.md
    [ "$(tr '\n' ' ' < "$T/argv")" = "promote  user-install  " ]
    push ops/host/sudoers-archon-cron
    [ "$(tr '\n' ' ' < "$T/argv")" = "promote  user-install  host-install  " ]
    push ops/cron/x.sh
    [ ! -s "$T/argv" ]
}
