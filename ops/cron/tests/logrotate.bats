#!/usr/bin/env bats
# Every log a crontab line appends to must be listed in logrotate.conf, or it
# grows without bound.
#
# Run: bunx bats ops/cron/tests/logrotate.bats

@test "every crontab log is listed in logrotate.conf" {
    cd "$BATS_TEST_DIRNAME/.."
    local log missing=""
    local -a logs
    mapfile -t logs < <(grep -v '^#' crontab | grep -oE '>> [^ ]+\.log' | cut -d' ' -f2 | sort -u)
    [ "${#logs[@]}" -gt 0 ]
    for log in "${logs[@]}"; do
        grep -qxF "$log" logrotate.conf || missing+=" $log"
    done
    [ -z "$missing" ] || { echo "not rotated:$missing"; return 1; }
}
