#!/usr/bin/env bats
# The ntfy topic is the topic's only credential (#481): no script may put it
# on a command line, where any local user reads it from /proc/<pid>/cmdline.
# Every ntfy call hands curl its explicit https:// URL in a config file instead:
#   curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") ...

setup() {
    REPO="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
}

@test "no ops script or workflow passes an ntfy.sh topic URL on curl's argv" {
    run grep -rnIE --exclude-dir=tests --exclude='*.md' --exclude='*.py' \
        'ntfy\.sh/\$' "$REPO/ops" "$REPO/.github/workflows"
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
}

@test "every ntfy.sh URL in ops scripts and workflows names https://" {
    run grep -rnIE --exclude-dir=tests --exclude='*.md' --exclude='*.py' \
        '(^|[^/])ntfy\.sh/|http://ntfy\.sh/' "$REPO/ops" "$REPO/.github/workflows"
    [ "$status" -eq 1 ] || { echo "$output"; return 1; }
}
