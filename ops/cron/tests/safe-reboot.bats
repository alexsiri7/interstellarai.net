#!/usr/bin/env bats
# ops/host/safe-reboot/safe-reboot, run as a normal user against stubs
# (SAFE_REBOOT_TEST=1 skips the root check; every path is a SAFE_REBOOT_*
# override): the window, the busy checks (hold file, maintenance jobs, archon
# runs, active Claude transcripts), the lameduck (pre-drain before the window,
# undone when it closes), the drain/record/reboot sequence, the 72h deadline
# with its warning, cold mode (RTC wake + power off) and the restore after boot.
#
# Run: bunx bats ops/cron/tests/safe-reboot.bats

setup() {
    export T="$BATS_TMPDIR/safe-reboot-$$"
    rm -rf "$T"
    mkdir -p "$T/bin" "$T/state" "$T/home/.claude/projects/p" "$T/home/.claude/sessions" \
             "$T/home/.config/archon-cron" "$T/home/.config/systemd/user" "$T/work"
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../host/safe-reboot" && pwd)/safe-reboot"
    export PATH="$T/bin:$PATH"
    export SAFE_REBOOT_TEST=1
    export SAFE_REBOOT_OWNER="$(id -un)"
    export SAFE_REBOOT_OWNER_HOME="$T/home"
    export SAFE_REBOOT_HOMES="$T/home"
    export SAFE_REBOOT_REQUIRED="$T/reboot-required"
    export SAFE_REBOOT_STATE_DIR="$T/state"
    export SAFE_REBOOT_NTFY_QUEUE="$T/state/ntfy-queue"
    export SAFE_REBOOT_BOOT_ID_FILE="$T/boot_id"
    export SAFE_REBOOT_BUN="$T/bin/bun"
    export SAFE_REBOOT_REBOOT_CMD="$T/bin/reboot-stub"
    export SAFE_REBOOT_POWEROFF_CMD="$T/bin/poweroff-stub"
    export SAFE_REBOOT_RTC_WAKEALARM="$T/wakealarm"
    export SAFE_REBOOT_CONF="$T/safe-reboot.conf"     # absent: never the host's /etc/default/safe-reboot
    unset SAFE_REBOOT_MODE SAFE_REBOOT_WAKE_S SAFE_REBOOT_LAMEDUCK SAFE_REBOOT_PREDRAIN_MIN
    export SAFE_REBOOT_WAIT_S=2
    export SAFE_REBOOT_NOW="$(date -d 'today 03:00' +%s)"
    FLAG="$T/home/.config/archon-cron/run-as"
    printf '# Written by ops/host/archon-user/install.sh — read by ops/cron/lib/run-as.sh\nARCHON_RUN_AS=asiri\n' > "$FLAG"
    chmod 600 "$FLAG"
    echo boot-1 > "$T/boot_id"
    echo "NTFY_TOPIC=test-topic" > "$T/home/.config/archon-cron/secrets.env"
    echo 0 > "$T/runs.running"; echo 0 > "$T/runs.paused"; echo 0 > "$T/bun.calls"
    # An old transcript: nobody is working.
    touch -d '3 hours ago' "$T/home/.claude/projects/p/old.jsonl"

    # bun (archon CLI as the owner): runs from $T/runs.<status>; after
    # $T/bun.busy-after calls, one running run appears (the drain race).
    cat > "$T/bin/bun" <<STUB
#!/usr/bin/env bash
n=\$(( \$(cat "$T/bun.calls") + 1 )); echo \$n > "$T/bun.calls"
[ -e "$T/bun.fail" ] && exit 1
st=""; while [ \$# -gt 0 ]; do [ "\$1" = --status ] && st=\$2; shift; done
c=\$(cat "$T/runs.\$st")
if [ -e "$T/bun.busy-after" ] && [ "\$n" -gt "\$(cat "$T/bun.busy-after")" ] && [ "\$st" = running ]; then c=1; fi
printf '{"runs": ['; for ((i = 0; i < c; i++)); do [ \$i -gt 0 ] && printf ,; printf '{"id":"r%s"}' \$i; done; printf ']}'
STUB
    # pgrep -af: the "<pid> <cmdline>" lines of $T/pgrep.jobs / $T/pgrep.apt (a
    # fake process table) whose cmdline matches the pattern, as pgrep -f does.
    cat > "$T/bin/pgrep" <<STUB
#!/usr/bin/env bash
re=\${*: -1}
filter() { [ -e "\$1" ] || return 0; while IFS= read -r l; do grep -qE -- "\$re" <<<"\${l#* }" && printf '%s\n' "\$l"; done < "\$1"; }
case "\$*" in
    *backup-dbs*) filter "$T/pgrep.jobs" ;;
    *dpkg*) filter "$T/pgrep.apt" ;;
    *"workflow run"*) cat "$T/pgrep.runs" 2>/dev/null || echo 0 ;;
esac
exit 0
STUB
    # ps -o etimes= -p <pid>: the age in $T/etimes.<pid>, 60s by default.
    cat > "$T/bin/ps" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2 \$3" = "-o etimes= -p" ]; then cat "$T/etimes.\$4" 2>/dev/null || echo "     60"; exit 0; fi
exec /bin/ps "\$@"
STUB
    # curl: ntfy posts are logged; anything else is archon-serve answering 200.
    cat > "$T/bin/curl" <<STUB
#!/usr/bin/env bash
title=""; body=""; prio=""
while [ \$# -gt 0 ]; do
    case "\$1" in -H) case "\$2" in Title:*) title=\${2#Title: } ;; Priority:*) prio=\${2#Priority: } ;; esac; shift ;;
                  --data-raw) body=\$2; shift ;; -w) printf 200 ;; esac
    shift
done
[ -n "\$title" ] && printf '%s|%s|%s\n' "\$prio" "\$title" "\$body" >> "$T/ntfy.log"
[ -n "\$title" ] && [ -e "$T/ntfy.refuse" ] && exit 22
exit 0
STUB
    # systemctl --user: running units from $T/units.running, properties from $T/unit.<name>.<prop>.
    cat > "$T/bin/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$T/systemctl.log"
args=(); for a in "\$@"; do case "\$a" in --user|--no-block|-q|--quiet|--no-legend|--plain|--value) ;; -M) ;; *@) ;; *) args+=("\$a") ;; esac; done
case "\${args[0]}" in
    list-units) case "\$*" in *running,activating*) cat "$T/units.running" 2>/dev/null ;; esac ;;
    show) u=\${args[1]}; p=\${args[3]}; cat "$T/unit.\$u.\$p" 2>/dev/null ;;
    is-system-running) echo running ;;
    is-active) exit 1 ;;
esac
exit 0
STUB
    cat > "$T/bin/tmux" <<STUB
#!/usr/bin/env bash
echo "tmux \$*" >> "$T/tmux.log"
case "\$1" in
    list-panes) printf '%%5\tmain\t2\twork\n' ;;
    has-session) [ -e "$T/tmux.up" ] ;;
    list-windows) printf '0 work\n' ;;
esac
STUB
    cat > "$T/bin/systemd-run" <<STUB
#!/usr/bin/env bash
echo "systemd-run \$*" >> "$T/systemd-run.log"; touch "$T/tmux.up"
STUB
    printf '#!/usr/bin/env bash\necho reboot >> "%s/reboot.log"\nexit "${STUB_REBOOT_RC:-0}"\n' "$T" > "$T/bin/reboot-stub"
    printf '#!/usr/bin/env bash\necho poweroff >> "%s/poweroff.log"\nexit "${STUB_POWEROFF_RC:-0}"\n' "$T" > "$T/bin/poweroff-stub"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/sync"
    chmod +x "$T"/bin/*
}

teardown() { rm -rf "$T"; }

flag() { sed -n 's/^ARCHON_RUN_AS=//p' "$FLAG"; }
set_flag() { printf '# Written by ops/host/archon-user/install.sh — read by ops/cron/lib/run-as.sh\nARCHON_RUN_AS=%s\n' "$1" > "$FLAG"; }
pending() { touch "$T/reboot-required"; }
at() { export SAFE_REBOOT_NOW="$(date -d "$1" +%s)"; }

# A live interactive claude session (this test's own shell stands in for it)
# in tmux pane %5, plus one factory (sdk-ts) session that must be ignored.
add_sessions() {
    local start; start=$(awk '{print $22}' "/proc/$$/stat")
    printf '{"pid":%s,"sessionId":"11111111-2222-3333-4444-555555555555","cwd":"%s","procStart":"%s","kind":"interactive","entrypoint":"cli","tmux":"main:@1.%%5"}' \
        "$$" "$T/work" "$start" > "$T/home/.claude/sessions/$$.json"
    printf '{"pid":%s,"sessionId":"99999999-0000-0000-0000-000000000000","cwd":"/x","procStart":"%s","kind":"interactive","entrypoint":"sdk-ts"}' \
        "$$" "$start" > "$T/home/.claude/sessions/1.json"
}
# A transient unit (the NAS first run) whose ExecStart matches a persistent one.
add_units() {
    echo "cloud-mirror-firstrun.service loaded active running x" > "$T/units.running"
    echo "archon-serve.service loaded active running x" >> "$T/units.running"
    echo "/run/user/1000/systemd/transient/cloud-mirror-firstrun.service" > "$T/unit.cloud-mirror-firstrun.service.FragmentPath"
    echo transient > "$T/unit.cloud-mirror-firstrun.service.UnitFileState"
    echo "{ path=/opt/cm.sh ; argv[]=/opt/cm.sh ; ignore_errors=no }" > "$T/unit.cloud-mirror-firstrun.service.ExecStart"
    touch "$T/home/.config/systemd/user/cloud-mirror.service"
    echo "{ path=/opt/cm.sh ; argv[]=/opt/cm.sh ; ignore_errors=no }" > "$T/unit.cloud-mirror.service.ExecStart"
}

@test "no reboot pending: nothing happens" {
    run "$SCRIPT" gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"no reboot pending"* ]]
    [ ! -e "$T/reboot.log" ]
    [ "$(flag)" = asiri ]
}

@test "pending but outside the window: no reboot; one daily ntfy from 07:00" {
    pending
    at 'today 01:00'
    run "$SCRIPT" gate
    [[ "$output" == *"outside the window"* ]]
    [ ! -e "$T/reboot.log" ]
    [ ! -e "$T/ntfy.log" ]
    at 'today 09:00'
    run "$SCRIPT" gate
    [ "$(grep -c 'Reboot pending on' "$T/ntfy.log")" -eq 1 ]
    run "$SCRIPT" gate
    [ "$(grep -c 'Reboot pending on' "$T/ntfy.log")" -eq 1 ]
}

@test "idle in the window: drain, record, ntfy, reboot" {
    pending; add_sessions; add_units
    run "$SCRIPT" gate
    [ "$status" -eq 0 ]
    [[ "$output" == *"decision: reboot now"* ]]
    [ "$(cat "$T/reboot.log")" = reboot ]
    [ "$(flag)" = drain ]
    grep -q safe-reboot "$FLAG"
    [ "$(stat -c %a "$FLAG")" = 600 ]
    grep -qx 'flag_prev=asiri' "$T/state/restore/meta"
    grep -qx 'flag_written=1' "$T/state/restore/meta"
    # transient NAS run -> its persistent twin; archon-serve is handled separately
    [ "$(cat "$T/state/restore/services.tsv")" = "$(printf 'cloud-mirror-firstrun.service\tstart\tcloud-mirror.service')" ]
    # the cli session with its tmux place; the sdk-ts one is not recorded
    [ "$(wc -l < "$T/state/restore/sessions.tsv")" -eq 1 ]
    IFS=$'\t' read -r _ sid cwd ts widx wname _ < "$T/state/restore/sessions.tsv"
    [ "$sid" = 11111111-2222-3333-4444-555555555555 ]
    [ "$cwd" = "$T/work" ] && [ "$ts" = main ] && [ "$widx" = 2 ] && [ "$wname" = work ]
    grep -q '^default|Rebooting' "$T/ntfy.log"
}

@test "the hold file blocks, even past the deadline" {
    pending; mkdir -p "$T/home/.config/safe-reboot"; echo "demo tomorrow" > "$T/home/.config/safe-reboot/hold"
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 100 * 3600 ))" > "$T/state/pending-since"
    run "$SCRIPT" gate
    [[ "$output" == *"hold file"*"demo tomorrow"* ]]
    [[ "$output" == *"hard blocker"* ]]
    [ ! -e "$T/reboot.log" ]
    [ "$(flag)" = asiri ]
}

@test "a DB backup or apt run blocks, even past the deadline" {
    pending
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 100 * 3600 ))" > "$T/state/pending-since"
    echo "123 /bin/bash /mnt/ext-fast/interstellarai.net/ops/cron/backup-dbs.sh" > "$T/pgrep.jobs"
    run "$SCRIPT" gate
    [[ "$output" == *"maintenance job running"*"backup-dbs.sh"* ]]
    [ ! -e "$T/reboot.log" ]
    rm "$T/pgrep.jobs"; echo "456 /usr/bin/dpkg --configure -a" > "$T/pgrep.apt"
    run "$SCRIPT" gate
    [[ "$output" == *"apt/dpkg running"* ]]
    [ ! -e "$T/reboot.log" ]
}

@test "a process that merely mentions a job script does not block" {
    pending
    P=/mnt/ext-fast/interstellarai.net/ops/cron
    cat > "$T/pgrep.jobs" <<PROCS
2575357 claude --permission-mode auto look at $P/archon-update.sh and fix it
2001 vim ops/cron/archon-update.sh
2002 tail -f /home/asiri/.local/state/archon-cron/logs/archon-update.log
2003 grep archon-update.sh $P/crontab
2004 bash -c vim $P/backup-dbs.sh
2005 bash $P/pipeline-health-cron.sh
2006 bash $P/archon-update.sh.bak
PROCS
    run "$SCRIPT" status
    [[ "$output" != *"maintenance job"* ]]
    [[ "$output" == *"decision: reboot now"* ]]
    run "$SCRIPT" gate
    [ -e "$T/reboot.log" ]
}

@test "a real job script run blocks hard: bash, /bin/sh -c, shell flags, --trim" {
    pending
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 100 * 3600 ))" > "$T/state/pending-since"
    P=/mnt/ext-fast/interstellarai.net/ops/cron
    for cmd in "bash $P/archon-update.sh" "/bin/sh -c $P/restore-test.sh >> /x.log 2>&1" \
               "/usr/bin/bash -x $P/system-maintenance.sh" "sh $P/backup-dbs.sh" \
               "bash $P/pipeline-health-cron.sh --trim"; do
        echo "777 $cmd" > "$T/pgrep.jobs"
        run "$SCRIPT" status
        [[ "$output" == *"hard:maintenance job running: 777 $cmd"* ]]
        run "$SCRIPT" gate
        [[ "$output" == *"hard blocker"* ]]
        [ ! -e "$T/reboot.log" ]
    done
}

@test "a job running longer than SAFE_REBOOT_JOB_MAX_H is soft (stuck): the deadline overrides it" {
    pending
    echo "777 bash /mnt/ext-fast/interstellarai.net/ops/cron/archon-update.sh" > "$T/pgrep.jobs"
    echo "  $(( 13 * 3600 ))" > "$T/etimes.777"
    run "$SCRIPT" status
    [[ "$output" == *"soft:maintenance job running for over 12h, looks stuck: 777 bash"*"archon-update.sh (running 13h)"* ]]
    [[ "$output" != *"hard:"* ]]
    run "$SCRIPT" gate
    [ ! -e "$T/reboot.log" ]
    # past the deadline: warning tick, then forced through after the grace period
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 100 * 3600 ))" > "$T/state/pending-since"
    run "$SCRIPT" gate
    [[ "$output" == *"warning now"* ]]
    [ ! -e "$T/reboot.log" ]
    export SAFE_REBOOT_NOW=$(( SAFE_REBOOT_NOW + 700 ))
    run "$SCRIPT" gate
    [[ "$output" == *"forcing the reboot"* ]]
    [ -e "$T/reboot.log" ]
}

@test "SAFE_REBOOT_JOB_MAX_H applies to apt/dpkg too; a younger one stays hard" {
    pending
    echo "456 /usr/bin/dpkg --configure -a" > "$T/pgrep.apt"; echo 7300 > "$T/etimes.456"
    SAFE_REBOOT_JOB_MAX_H=2 run "$SCRIPT" status
    [[ "$output" == *"soft:apt/dpkg running for over 2h, looks stuck: 456 /usr/bin/dpkg"* ]]
    run "$SCRIPT" status
    [[ "$output" == *"hard:apt/dpkg running: 456 /usr/bin/dpkg"* ]]
}

@test "soft blockers: an active transcript, a running archon run, a process, an unreadable run list" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [[ "$output" == *"Claude session active"*"now.jsonl"* ]]
    [[ "$output" == *"busy, not overdue"* ]]
    rm "$T/home/.claude/projects/p/now.jsonl"
    echo 1 > "$T/runs.running"
    run "$SCRIPT" gate
    [[ "$output" == *"soft:archon: 1 running run(s)"* ]]
    echo 0 > "$T/runs.running"; echo 2 > "$T/pgrep.runs"
    run "$SCRIPT" gate
    [[ "$output" == *"soft:2 'archon workflow run' process(es)"* ]]
    rm "$T/pgrep.runs"; touch "$T/bun.fail"
    run "$SCRIPT" gate
    [[ "$output" == *"query failed"* ]]
    [ ! -e "$T/reboot.log" ]
    # in the window the factory is held drained (the lameduck), not rebooted
    [ "$(flag)" = drain ]
}

@test "paused archon runs do not block; status lists them as info" {
    pending
    echo 3 > "$T/runs.paused"
    run "$SCRIPT" status
    [[ "$output" == *"info: archon paused run(s): 3"*"not a blocker"* ]]
    [[ "$output" != *"soft:"*"paused"* ]]
    [[ "$output" == *"decision: reboot now"* ]]
    run "$SCRIPT" gate
    [[ "$output" != *"paused"* ]]
    [ -e "$T/reboot.log" ]
}

@test "a drain someone else set is left alone and restored as drain" {
    pending
    printf '# Written by ops/host/archon-user/install.sh — read by ops/cron/lib/run-as.sh\nARCHON_RUN_AS=drain\n' > "$FLAG"
    cp "$FLAG" "$T/flag.before"
    run "$SCRIPT" gate
    [ -e "$T/reboot.log" ]
    cmp "$FLAG" "$T/flag.before"
    grep -qx 'flag_written=0' "$T/state/restore/meta"
    echo boot-2 > "$T/boot_id"
    run "$SCRIPT" restore
    cmp "$FLAG" "$T/flag.before"
}

@test "archon run launched between the check and the drain: flag put back, no reboot" {
    pending
    export SAFE_REBOOT_LAMEDUCK=0         # the drain at the moment of rebooting
    echo 1 > "$T/bun.busy-after"          # the pre-drain query is idle
    run "$SCRIPT" gate
    [[ "$output" == *"archon became busy after the drain"* ]]
    [ ! -e "$T/reboot.log" ]
    [ "$(flag)" = asiri ]
    [ ! -e "$T/state/restore" ]
}

@test "reboot command fails: flag put back, ntfy" {
    pending
    SAFE_REBOOT_LAMEDUCK=0 STUB_REBOOT_RC=1 run "$SCRIPT" gate
    [ "$(flag)" = asiri ]
    grep -q 'Reboot FAILED' "$T/ntfy.log"
}

@test "under the lameduck an aborted or failed reboot keeps the drain for the window-close undo" {
    pending
    echo 1 > "$T/bun.busy-after"
    run "$SCRIPT" gate
    [[ "$output" == *"archon became busy after the drain"* ]]
    [ "$(flag)" = drain ] && [ -e "$T/state/lameduck" ] && [ ! -e "$T/state/restore" ]
    rm "$T/bun.busy-after"
    STUB_REBOOT_RC=1 run "$SCRIPT" gate
    [ "$(flag)" = drain ] && [ -e "$T/state/lameduck" ]
    grep -q 'Reboot FAILED.*lameduck drain stays' "$T/ntfy.log"
    at 'today 06:30'
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
}

@test "deadline: warn first, wait the grace period, then force through soft blockers" {
    pending
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 73 * 3600 ))" > "$T/state/pending-since"
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [[ "$output" == *"warning now"* ]]
    grep -q '^urgent|Forcing reboot' "$T/ntfy.log"
    [ ! -e "$T/reboot.log" ]
    export SAFE_REBOOT_NOW=$(( SAFE_REBOOT_NOW + 300 ))
    run "$SCRIPT" gate
    [[ "$output" == *"grace period"* ]]
    [ ! -e "$T/reboot.log" ]
    export SAFE_REBOOT_NOW=$(( SAFE_REBOOT_NOW + 600 ))
    run "$SCRIPT" gate
    [[ "$output" == *"forcing the reboot"* ]]
    [ -e "$T/reboot.log" ]
    grep -qx 'forced=1' "$T/state/restore/meta"
}

@test "restore after boot: flag back, services and sessions restarted, health ntfy" {
    pending; add_sessions; add_units
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    echo boot-2 > "$T/boot_id"; rm -f "$T/systemctl.log" "$T/ntfy.log"
    run "$SCRIPT" restore
    [ "$status" -eq 0 ]
    [ "$(flag)" = asiri ]
    grep -q 'start archon-serve.service' "$T/systemctl.log"
    grep -q 'start --no-block cloud-mirror.service' "$T/systemctl.log"
    grep -q 'Type=forking /usr/bin/tmux new-session -d -s main -n work -c '"$T/work" "$T/systemd-run.log"
    grep -q 'send-keys -t =main:0 unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SSE_PORT; claude --resume 11111111-2222-3333-4444-555555555555 Enter' "$T/tmux.log"
    grep -q 'back up after reboot|Back up after reboot. flag back to asiri; restored services: cloud-mirror.service; Claude sessions: main:work' "$T/ntfy.log"
    [ ! -e "$T/state/restore" ] && [ -d "$T/state/restored.last" ]
    # consumed: a second run (or an unplanned boot) replays nothing
    rm -f "$T/tmux.log"
    run "$SCRIPT" restore
    [[ "$output" == *"nothing recorded"* ]]
    [ ! -e "$T/tmux.log" ]
}

@test "restore leaves a flag the owner changed by hand" {
    pending
    run "$SCRIPT" gate
    printf 'ARCHON_RUN_AS=archon\n' > "$FLAG"
    echo boot-2 > "$T/boot_id"
    run "$SCRIPT" restore
    [ "$(flag)" = archon ]
    [[ "$output" == *"changed by hand"* ]]
}

@test "a recorded reboot that never happened undoes the drain on the next tick" {
    pending
    STUB_REBOOT_RC=0 run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    touch -d '30 minutes ago' "$T/state/restore/meta"
    export SAFE_REBOOT_NOW=$(date +%s)
    # Needs real wall-clock NOW for the meta-age check above, but that makes
    # the window check below flaky (true only during 02:30-06:30): pin the
    # window to this instant so it is reliably outside it.
    export SAFE_REBOOT_WINDOW="$(date -d "@$SAFE_REBOOT_NOW" +%H:%M)-$(date -d "@$SAFE_REBOOT_NOW" +%H:%M)"
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ]
    grep -q 'Reboot did not happen' "$T/ntfy.log"
}

@test "status changes nothing and sends nothing" {
    pending; add_sessions
    run "$SCRIPT" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"decision: reboot now"* ]]
    [[ "$output" == *"would resume Claude sessions"*"11111111-2222-3333-4444-555555555555"* ]]
    [ ! -e "$T/reboot.log" ] && [ ! -e "$T/ntfy.log" ]
    [ "$(flag)" = asiri ]
    [ -z "$(ls -A "$T/state")" ]
}

@test "restore never ran after the reboot: the next gate tick puts the flag back (only the flag) and ntfys" {
    pending; add_sessions; add_units
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    echo boot-2 > "$T/boot_id"; rm -f "$T/reboot-required" "$T/tmux.log" "$T/ntfy.log"
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ]
    grep -q '^high|safe-reboot restore did not run' "$T/ntfy.log"
    [ ! -e "$T/state/restore" ] && [ -d "$T/state/restored.last" ]
    [ ! -e "$T/tmux.log" ]
}

@test "restore skips a session whose directory is gone" {
    pending; add_sessions
    run "$SCRIPT" gate
    rmdir "$T/work"; echo boot-2 > "$T/boot_id"
    run "$SCRIPT" restore
    [[ "$output" == *"is gone — not resuming 11111111-2222-3333-4444-555555555555"* ]]
    ! grep -q 'send-keys' "$T/tmux.log" 2>/dev/null
}

# ------------------------------------------------------------- lameduck ----

@test "lameduck: starts SAFE_REBOOT_PREDRAIN_MIN before the window, one low ntfy" {
    pending
    at 'today 01:29'
    run "$SCRIPT" gate
    [[ "$output" == *"lameduck: starts at 01:30"* ]]
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ] && [ ! -e "$T/ntfy.log" ]
    at 'today 01:30'
    run "$SCRIPT" gate
    [[ "$output" == *"outside the window"* ]]
    [ "$(flag)" = drain ]
    grep -q 'safe-reboot lameduck' "$FLAG"
    [ "$(stat -c %a "$FLAG")" = 600 ]
    grep -qx 'flag_prev=asiri' "$T/state/lameduck"
    [ ! -e "$T/reboot.log" ]
    [ "$(grep -c '^low|Draining the factory' "$T/ntfy.log")" -eq 1 ]
    at 'today 02:00'
    run "$SCRIPT" status
    [[ "$output" == *"lameduck: active since"*"was asiri"* ]]
    run "$SCRIPT" gate
    [ "$(grep -c 'Draining the factory' "$T/ntfy.log")" -eq 1 ]
    # a shorter pre-drain starts later
    rm -f "$T/state/lameduck"; set_flag asiri
    SAFE_REBOOT_PREDRAIN_MIN=20 run "$SCRIPT" gate
    [ "$(flag)" = asiri ]
    at 'today 02:10'
    SAFE_REBOOT_PREDRAIN_MIN=20 run "$SCRIPT" gate
    [ "$(flag)" = drain ]
}

@test "lameduck: past the deadline it still waits for the pre-drain, not all day" {
    pending
    at 'today 14:00'
    printf '%s boot-1\n' "$(( SAFE_REBOOT_NOW - 73 * 3600 ))" > "$T/state/pending-since"
    run "$SCRIPT" gate
    [[ "$output" == *"outside the window"* ]]
    [[ "$output" == *"lameduck: starts at 01:30"* ]]
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
    at 'tomorrow 01:30'
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    [ ! -e "$T/reboot.log" ]
}

@test "lameduck: undone when the window closes, drained again the next night" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"      # keeps the gate from rebooting
    run "$SCRIPT" gate
    [ "$(flag)" = drain ] && [ ! -e "$T/reboot.log" ]
    at 'today 06:15'
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    at 'today 06:30'
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
    grep -q 'lameduck ended: window closed' "$FLAG"
    at 'tomorrow 01:45'
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    # one ntfy for the pending reboot, not one a night
    [ "$(grep -c 'Draining the factory' "$T/ntfy.log")" -eq 1 ]
}

@test "lameduck: a flag changed during it is left alone at window close and not re-drained" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    set_flag drain                                     # someone else's drain now (no safe-reboot mark)
    cp "$FLAG" "$T/flag.before"
    at 'today 06:30'
    run "$SCRIPT" gate
    cmp "$FLAG" "$T/flag.before"
    [ ! -e "$T/state/lameduck" ]
    # the owner flips it back by hand mid-window: not drained again that night
    at 'tomorrow 03:00'; set_flag asiri
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    set_flag archon
    at 'tomorrow 03:15'
    run "$SCRIPT" gate
    [[ "$output" == *"flag changed by hand"* ]]
    [ "$(flag)" = archon ]
    at 'tomorrow 06:30'
    run "$SCRIPT" gate
    [ "$(flag)" = archon ] && [ ! -e "$T/state/lameduck" ]
}

@test "lameduck: a drain someone else set is never taken over" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"
    set_flag drain; cp "$FLAG" "$T/flag.before"
    run "$SCRIPT" gate
    [[ "$output" == *"flag already drain (not set by the lameduck)"* ]]
    [ ! -e "$T/state/lameduck" ]
    at 'today 06:30'
    run "$SCRIPT" gate
    cmp "$FLAG" "$T/flag.before"
}

@test "lameduck: ends when the reboot is no longer pending or the hold file appears" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    mkdir -p "$T/home/.config/safe-reboot"; touch "$T/home/.config/safe-reboot/hold"
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
    rm "$T/home/.config/safe-reboot/hold"
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    rm "$T/reboot-required"
    run "$SCRIPT" gate
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
}

@test "lameduck: the reboot carries its saved flag into the restore" {
    pending
    run "$SCRIPT" gate
    [ -e "$T/reboot.log" ]
    grep -qx 'flag_prev=asiri' "$T/state/restore/meta"
    grep -qx 'flag_written=1' "$T/state/restore/meta"
    grep -qx 'lameduck=1' "$T/state/restore/meta"
    echo boot-2 > "$T/boot_id"
    run "$SCRIPT" restore
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
}

@test "lameduck: a boot the gate did not cause puts the flag back at restore" {
    pending
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    echo boot-2 > "$T/boot_id"
    run "$SCRIPT" restore
    [[ "$output" == *"nothing recorded"* ]]
    [ "$(flag)" = asiri ] && [ ! -e "$T/state/lameduck" ]
}

@test "lameduck: a recorded reboot that never happened keeps the drain inside the window" {
    pending
    run "$SCRIPT" gate
    [ "$(flag)" = drain ]
    touch -d '30 minutes ago' "$T/state/restore/meta"
    export SAFE_REBOOT_NOW=$(date +%s)
    # the window around the real clock, so the check above and in_window agree
    export SAFE_REBOOT_WINDOW="$(date -d '-1 hour' +%H:%M)-$(date -d '+1 hour' +%H:%M)"
    touch "$T/home/.claude/projects/p/now.jsonl"
    run "$SCRIPT" gate
    [[ "$output" == *"the lameduck drain stays until the window closes"* ]]
    [ "$(flag)" = drain ] && [ -e "$T/state/lameduck" ] && [ ! -e "$T/state/restore" ]
}

# ------------------------------------------------------------ cold mode ----

@test "cold mode: arms the RTC wake alarm, checks it, powers off instead of rebooting" {
    pending
    export SAFE_REBOOT_MODE=cold SAFE_REBOOT_WAKE_S=120
    before=$(date +%s)
    run "$SCRIPT" gate
    [ "$status" -eq 0 ]
    [ -e "$T/poweroff.log" ] && [ ! -e "$T/reboot.log" ]
    w=$(cat "$T/wakealarm")
    [ "$w" -ge $(( before + 120 )) ] && [ "$w" -le $(( $(date +%s) + 120 )) ]
    [[ "$output" == *"RTC wake alarm set"* ]]
    grep -qx 'mode=cold' "$T/state/restore/meta"
    grep -q 'cold: power off + RTC wake' "$T/ntfy.log"
}

@test "cold mode: an alarm that cannot be armed or does not read back falls back to warm" {
    pending
    export SAFE_REBOOT_MODE=cold
    SAFE_REBOOT_RTC_WAKEALARM="$T/no/such/dir/wakealarm" run "$SCRIPT" gate
    [[ "$output" == *"cannot write"* ]]
    [[ "$output" == *"falling back to a warm reboot"* ]]
    [ -e "$T/reboot.log" ] && [ ! -e "$T/poweroff.log" ]
    grep -qx 'mode=warm' "$T/state/restore/meta"
    # writes accepted, nothing reads back (the RTC ignored it)
    rm -rf "$T/state/restore" "$T/reboot.log"
    SAFE_REBOOT_RTC_WAKEALARM=/dev/null run "$SCRIPT" gate
    [[ "$output" == *"not armed"* ]]
    [ -e "$T/reboot.log" ] && [ ! -e "$T/poweroff.log" ]
}

@test "cold mode: set in the config file (grepped, not sourced), reported by status" {
    pending
    printf '# test\nSAFE_REBOOT_MODE=cold  # attended test passed\nSAFE_REBOOT_WAKE_S=180\n' > "$T/safe-reboot.conf"
    run "$SCRIPT" status
    [[ "$output" == *"mode cold"* ]]
    [[ "$output" == *"arm the RTC wake alarm ($T/wakealarm, +180s), $T/bin/poweroff-stub"* ]]
    [ ! -e "$T/wakealarm" ] && [ ! -e "$T/poweroff.log" ]
    # default is warm
    rm "$T/safe-reboot.conf"
    run "$SCRIPT" status
    [[ "$output" == *"mode warm"* ]]
}

@test "cold mode: EnvironmentFile value with a trailing comment still means cold" {
    # systemd passes the whole remainder of the line, comment included.
    pending
    export SAFE_REBOOT_MODE='cold  # attended test passed 2026-11-06 09:18:19 (back after 323s)'
    export SAFE_REBOOT_WAKE_S='180 # seconds'
    run "$SCRIPT" status
    [[ "$output" == *"mode cold"* ]]
    [[ "$output" == *"+180s"* ]]
    [[ "$output" != *"neither warm nor cold"* ]]
}

@test "cold mode: power-off failure clears the alarm and reports" {
    pending
    export SAFE_REBOOT_MODE=cold
    STUB_POWEROFF_RC=1 run "$SCRIPT" gate
    [ "$(cat "$T/wakealarm")" = 0 ]
    grep -q 'Reboot FAILED' "$T/ntfy.log"
}

@test "an undelivered high ntfy is queued; status leaves it alone and the next gate sends it (#599)" {
    pending; set_flag drain
    # A reboot recorded on this boot 20+ minutes ago: the gate ntfys high.
    mkdir -p "$T/state/restore"
    printf 'boot_id=boot-1\nflag_prev=asiri\nflag_written=0\n' > "$T/state/restore/meta"
    at 'today 09:00'
    touch -d '2 days ago' "$T/state/restore/meta"
    touch "$T/ntfy.refuse"
    run "$SCRIPT" gate
    [ "$(ls "$T/state/ntfy-queue" | wc -l)" -eq 1 ]

    # Still refused: the next gate tries again and keeps it.
    rm -f "$T/ntfy.log" "$T/reboot-required"
    run "$SCRIPT" gate
    grep -q '(delayed, first sent ' "$T/ntfy.log"
    [ "$(ls "$T/state/ntfy-queue" | wc -l)" -eq 1 ]

    rm -f "$T/ntfy.refuse" "$T/ntfy.log"
    run "$SCRIPT" status
    [ ! -e "$T/ntfy.log" ]
    [ "$(ls "$T/state/ntfy-queue" | wc -l)" -eq 1 ]

    run "$SCRIPT" gate
    grep -q '^high|Reboot did not happen on .*|(delayed, first sent ' "$T/ntfy.log"
    [ "$(ls "$T/state/ntfy-queue" | wc -l)" -eq 0 ]
}

@test "two different reboot failures with one title are both queued (#599)" {
    pending; touch "$T/ntfy.refuse"
    SAFE_REBOOT_LAMEDUCK=0 STUB_REBOOT_RC=1 run "$SCRIPT" gate
    STUB_REBOOT_RC=1 run "$SCRIPT" gate
    [ "$(cat "$T/state/ntfy-queue"/* | grep -c '^Reboot FAILED on ')" -eq 2 ]
    grep -q 'flag put back' "$T/state/ntfy-queue"/*
    grep -q 'lameduck drain stays' "$T/state/ntfy-queue"/*
}

# smart_alert <message>: smartd reports it for /dev/sda.
smart_alert() {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/logger"; chmod +x "$T/bin/logger"
    SMARTD_NTFY_SECRETS="$T/home/.config/archon-cron/secrets.env" SMARTD_NTFY_QUEUE="$T/state/ntfy-queue" \
        SMARTD_FAILTYPE=Health SMARTD_DEVICE=/dev/sda SMARTD_FULLMESSAGE="$1" \
        run "${SCRIPT%/safe-reboot/*}/smartd-ntfy"
}

@test "two different SMART alerts for one disk are both sent by the next gate (#599)" {
    touch "$T/ntfy.refuse"
    smart_alert "8 pending sectors"
    smart_alert "9 pending sectors"
    rm -f "$T/ntfy.refuse" "$T/ntfy.log"
    run "$SCRIPT" gate
    grep -q ' 8 pending sectors$' "$T/ntfy.log"
    grep -q ' 9 pending sectors$' "$T/ntfy.log"
}

@test "a SMART alert smartd-ntfy cannot post is sent by the next gate (#599)" {
    touch "$T/ntfy.refuse"
    smart_alert $'disk failing\nsave data'
    [ "$status" -eq 1 ]
    rm -f "$T/ntfy.refuse" "$T/ntfy.log"
    run "$SCRIPT" gate
    grep -q '^urgent|SMART Health: /dev/sda on .*|(delayed, first sent .*) disk failing$' "$T/ntfy.log"
    grep -qx 'save data' "$T/ntfy.log"
}

@test "smartd-ntfy queues where the gate reads by default, wherever the state directory is (#599)" {
    default() { sed -nE "s/^$2=\"\\$\{$3:-([^}]*)\}\"\$/\1/p" "$1"; }
    queue=$(default "$SCRIPT" NTFY_QUEUE SAFE_REBOOT_NTFY_QUEUE)
    [[ "$queue" == /* ]]
    [ "$queue" = "$(default "${SCRIPT%/safe-reboot/*}/smartd-ntfy" QUEUE SMARTD_NTFY_QUEUE)" ]
}
