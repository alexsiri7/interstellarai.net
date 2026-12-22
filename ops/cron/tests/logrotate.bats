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

@test "a per-run log goes 30 days after its last write, and nothing newer or beside it" {
    [ -x /usr/sbin/logrotate ] || skip "logrotate is not installed"
    local r="$BATS_TEST_TMPDIR" logs f
    logs="$r/home/asiri/.local/state/archon-cron/logs"
    local clone="$r/mnt/ext-fast/reli"
    mkdir -p "$logs" "$clone/.archon-logs"
    local -a old=("$logs/archon-update-v0.1.0-test.log" "$clone/.archon-logs/cron-issue-7-20260101-000000.log")
    local -a kept=("$logs/archon-update.log" "$logs/archon-update-v0.2.0-test.log" \
        "$clone/.archon-logs/cron-issue-8-20260101-000000.log" "$clone/app.log")
    for f in "${old[@]}" "${kept[@]}"; do echo x > "$f"; done
    touch -d '31 days ago' "${old[@]}" "$logs/archon-update.log" "$clone/app.log"
    touch -d '29 days ago' "${kept[1]}" "${kept[2]}"
    sed -E "s#^/(home/asiri|mnt/ext-fast)/#$r/\1/#" "$BATS_TEST_DIRNAME/../logrotate.conf" > "$r/conf"
    # logrotate dates a log it has not seen before as rotated now, so `daily`
    # acts from the next day: date the logs as seen long ago.
    { echo "logrotate state -- version 2"; for f in "${old[@]}" "${kept[@]}"; do echo "\"$f\" 2026-1-1-0:0:0"; done; } > "$r/state"
    chmod 600 "$r/state"; chmod 644 "$r/conf"
    /usr/sbin/logrotate --state "$r/state" "$r/conf"
    for f in "${old[@]}"; do [ ! -e "$f" ] || { echo "kept: $f"; return 1; }; done
    for f in "${kept[@]}"; do [ -s "$f" ] || { echo "removed: $f"; return 1; }; done
}
