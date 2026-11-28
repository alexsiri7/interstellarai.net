#!/usr/bin/env bats
# Layout tests for ops/cron/README.md — each script keeps one short Script index
# row and its description in a wrapped `### <script>` section, so PRs that
# change different scripts' docs never rewrite the same line.
#
# Run: bunx bats ops/cron/tests/readme-layout.bats

setup() {
    SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    README="$SCRIPT_DIR/README.md"
}

# Lines strictly between `## <title>` and the next `## ` heading.
section_lines() {
    awk -v title="## $1" '
        $0 == title { inside = 1; next }
        /^## / { inside = 0 }
        inside
    ' "$README"
}

@test "every Script index row is short" {
    run awk 'length($0) > 200 { print length($0) ": " substr($0, 1, 60) }' \
        < <(section_lines "Script index" | grep '^| ')
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "Scripts sections are wrapped" {
    [ -n "$(section_lines "Scripts")" ]
    run awk 'length($0) > 100 { print NR ": " substr($0, 1, 60) }' \
        < <(section_lines "Scripts")
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "Scripts sections are well-formed" {
    local scripts
    scripts="$(section_lines "Script index" | awk -F' [|] ' '/^\| / && !/^\| Script \|/ { sub(/^\| /, "", $1); print $1 }')"
    run awk -v scripts="$scripts" '
        BEGIN { n = split(scripts, s, "\n"); for (i = 1; i <= n; i++) known[s[i]] = 1 }
        /^### / { name = substr($0, 5); if (!(name in known)) print "no index row: " name; next }
        /^([-+*>|] |[0-9]+[.)] )/ { print "block syntax: " substr($0, 1, 60) }
    ' < <(section_lines "Scripts")
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
