#!/usr/bin/env bats
# Layout tests for ops/cron/README.md — each script keeps one short Script index
# row and, unless that row says everything (ROW_ONLY), its description in a
# wrapped `### <script>` section, so PRs that change different scripts' docs
# never rewrite the same line.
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

# Rows that already say everything, so they have no section.
# shellcheck disable=SC2016 # backticks are literal Markdown
ROW_ONLY='`generate-android-keystore.sh`
`logrotate.conf`
`lib/archon-projects.sh`
`lib/github-origin.sh`
`lib/workflow-run-flags.sh`
`screen-bridge-issues.sh`
`lib/ci-skip.sh`
`lib/markdown.sh`
`doppler-push.sh`
`archon-projects.txt`
`lib/run-as.sh`, `lib/archon-shim/archon`'

@test "Scripts sections are well-formed" {
    local scripts
    scripts="$(section_lines "Script index" | awk -F' [|] ' '/^\| / && !/^\| Script \|/ { sub(/^\| /, "", $1); print $1 }')"
    run awk -v scripts="$scripts" -v row_only="$ROW_ONLY" '
        BEGIN {
            n = split(scripts, s, "\n"); for (i = 1; i <= n; i++) known[s[i]] = 1
            m = split(row_only, r, "\n"); for (i = 1; i <= m; i++) exempt[r[i]] = 1
        }
        /^### / { name = substr($0, 5); seen[name] = 1; if (!(name in known)) print "no index row: " name; next }
        /^([-+*>|] |[0-9]+[.)] )/ { print "block syntax: " substr($0, 1, 60) }
        END {
            for (i = 1; i <= n; i++)
                if (!(s[i] in seen) && !(s[i] in exempt)) print "no section: " s[i]
            for (i = 1; i <= m; i++)
                if (r[i] in seen) print "row-only script has a section: " r[i]
        }
    ' < <(section_lines "Scripts")
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
