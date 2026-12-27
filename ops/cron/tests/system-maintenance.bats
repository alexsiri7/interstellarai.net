#!/usr/bin/env bats
# End-to-end tests for ops/cron/system-maintenance.sh with stubbed sudo,
# apt-get, apt, snap, journalctl, smartctl, lsblk and curl.
#
# Run: bunx bats ops/cron/tests/system-maintenance.bats

setup() {
    export T="$BATS_TMPDIR/system-maintenance-$$"
    mkdir -p "$T/bin" "$T/state"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    SCRIPT="$CRON_DIR/system-maintenance.sh"
    export PATH="$T/bin:$PATH"
    export HOME="$T"
    export SYSTEM_MAINT_STATE_DIR="$T/state"
    export SYSTEM_MAINT_REBOOT_REQUIRED="$T/reboot-required"
    export ARCHON_CRON_SECRETS="$T/secrets.env"
    echo 'NTFY_TOPIC=test-topic' > "$T/secrets.env"
    export STUB_ARGV="$T/argv"        # every privileged command, one per line
    export NTFY_LOG="$T/ntfy"         # one line per ntfy: "<title> | <body>"
    export STUB_SMART_FAIL=""         # device names whose smartctl -H is not PASSED
    export STUB_SMART_USB=""          # device names behind a USB bridge plain smartctl cannot query
    export STUB_SMART_USB_TYPE=""     # the one -d type that queries those devices (empty: none does)
    export STUB_SMART_GONE=""         # device names smartctl cannot open at all (no USB bridge involved)
    export STUB_SMART_ATTR=""         # device names whose bridge rejects the SMART status opcode
    export STUB_SMART_ATTR_RC=4       # smartctl's exit status for those devices
    export STUB_SMART_ATTR_WARN=1     # 0: they omit the "based on an Attribute check" warning
    export STUB_SMART_ATTR_FAIL=0     # 1: their attribute check reports FAILED! instead of PASSED
    export STUB_SUDO_REFUSE=0         # 1: sudo -n behaves as if no sudoers entry matched
    export STUB_APT_KEPT_BACK=""      # packages still upgradable after full-upgrade, "kept back"
    export STUB_APT_PHASED=""         # packages still upgradable after full-upgrade, deferred by phasing
    export STUB_SNAP_FAIL=""          # snap names whose `snap remove` fails
    export STUB_SNAP_LIST_FAIL=0      # 1: `snap list` fails
    export SNAP_REMOVED="$T/snap-removed"   # one line per removed revision: "<rev> <name>"
    export SUDOERS_MATCH="$CRON_DIR/tests/sudoers-match.bash"
    SUDOERS="$CRON_DIR/../host/sudoers-archon-cron"
    # shellcheck source=sudoers-match.bash
    source "$SUDOERS_MATCH"
    SHAPES=$(sudoers_shapes "$SUDOERS"); export SHAPES

    # sudo: refuses what the repo's sudoers file does not grant. The script calls
    # full paths (/usr/bin/apt-get ...): re-dispatch on the basename so the stubs
    # on PATH answer, and log the exact argv.
    cat > "$T/bin/sudo" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "-n" ] && shift
source "$SUDOERS_MATCH"
if [ "${STUB_SUDO_REFUSE:-0}" = "1" ] || ! sudoers_allows "$SHAPES" "$*"; then echo "sudo: a password is required" >&2; exit 1; fi
printf '%s\n' "$*" >> "$STUB_ARGV"
cmd=$(basename "$1"); shift
exec "$cmd" "$@"
STUB
    cat > "$T/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-s "*)   # simulation (never through sudo): the shape real apt-get prints
        echo "NOTE: This is only a simulation!"
        echo "Reading package lists..."
        [ -n "$STUB_APT_KEPT_BACK" ] && printf 'The following packages have been kept back:\n  %s\n' "$STUB_APT_KEPT_BACK"
        [ -n "$STUB_APT_PHASED" ] && printf 'The following upgrades have been deferred due to phasing:\n  %s\n' "$STUB_APT_PHASED"
        echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
        exit 0 ;;
    *full-upgrade*) touch "$T/upgraded" ;;
esac
exit "${STUB_APT_RC:-0}"
STUB
    cat > "$T/bin/apt" <<'STUB'
#!/usr/bin/env bash
echo "Listing..."
if [ ! -f "$T/upgraded" ]; then
    echo "libc6/noble-updates 2.39-0ubuntu8.6 amd64 [upgradable from: 2.39-0ubuntu8.4]"
    echo "nodejs/nodistro 22.20.0-1nodesource1 amd64 [upgradable from: 20.20.2-1nodesource1]"
    echo "vim/noble-updates 2:9.1.0016-1ubuntu7.9 amd64 [upgradable from: 2:9.1.0016-1ubuntu7.8]"
fi
for p in $STUB_APT_KEPT_BACK $STUB_APT_PHASED; do
    echo "$p/noble-updates 2.0-1 amd64 [upgradable from: 1.0-1]"
done
STUB
    cat > "$T/bin/snap" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "remove" ]; then
    case " $STUB_SNAP_FAIL " in *" $3 "*) echo "error: cannot remove $3" >&2; exit 1 ;; esac
    echo "${2#--revision=} $3" >> "$SNAP_REMOVED"
elif [ "$1" = "list" ]; then
[ "$STUB_SNAP_LIST_FAIL" = 1 ] && { echo "error: cannot list snaps" >&2; exit 1; }
touch "$SNAP_REMOVED"
awk 'NR == FNR && FILENAME != "-" {gone[$2, $1]; next} !(($1, $3) in gone)' "$SNAP_REMOVED" - <<'LIST'
Name       Version   Rev    Tracking       Publisher    Notes
astral-uv  0.12.6    1682   latest/stable  lengau       classic
astral-uv  0.12.3    1662   latest/stable  lengau       disabled,classic
core22     20260410  2437   latest/stable  canonical**  base
core22     20260225  2411   latest/stable  canonical**  base,disabled
LIST
fi
exit 0
STUB
    sed "s|^SNAP=.*|SNAP=$T/bin/snap|" "$CRON_DIR/../host/snap-prune-disabled" > "$T/bin/snap-prune-disabled"
    cat > "$T/bin/journalctl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "--disk-usage" ] && echo "Archived and active journals take up 2.5G in the file system."
exit 0
STUB
    cat > "$T/bin/lsblk" <<'STUB'
#!/usr/bin/env bash
printf 'loop0 loop\nsda disk\nsdb disk\nnvme0n1 disk\n'
STUB
    cat > "$T/bin/smartctl" <<'STUB'
#!/usr/bin/env bash
type=""; [ "$1" = "-d" ] && { type="$2"; shift 2; }
dev="${2##/dev/}"
case " $STUB_SMART_GONE " in
    *" $dev "*) echo "Smartctl open device: /dev/$dev failed: No such device"; exit 2 ;;
esac
case " $STUB_SMART_USB " in
    *" $dev "*)
        if [ -z "$type" ]; then
            echo "/dev/$dev: Unknown USB bridge [0x0634:0x5606 (0x000)]"
            echo "Please specify device type with the -d option."
            exit 1
        fi
        if [ "$type" != "$STUB_SMART_USB_TYPE" ]; then
            echo "Read Device Identity failed: scsi error unsupported field in scsi command"
            exit 2
        fi ;;
esac
case " $STUB_SMART_ATTR " in
    *" $dev "*)
        echo "SMART Status command failed: scsi error unsupported scsi opcode"
        if [ "$STUB_SMART_ATTR_FAIL" = 1 ]; then
            echo "SMART overall-health self-assessment test result: FAILED!"
        else
            echo "SMART overall-health self-assessment test result: PASSED"
        fi
        [ "$STUB_SMART_ATTR_WARN" = 1 ] && echo "Warning: This result is based on an Attribute check."
        exit "$STUB_SMART_ATTR_RC" ;;
esac
case " $STUB_SMART_FAIL " in
    *" $dev "*) echo "SMART overall-health self-assessment test result: FAILED!"; echo "Drive failure expected in less than 24 hours. SAVE ALL DATA."; exit 8 ;;
esac
echo "SMART overall-health self-assessment test result: PASSED"
STUB
    cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
title=""; body=""
while [ $# -gt 0 ]; do
    case "$1" in
        -H) case "$2" in Title:*) title="${2#Title: }" ;; esac; shift ;;
        --data-raw) body="$2"; shift ;;
    esac
    shift
done
echo "$title | $body" >> "$NTFY_LOG"
STUB
    chmod +x "$T"/bin/*
}

teardown() {
    rm -rf "$T"
}

status_field() { grep "^$1=" "$T/state/system-maintenance-status" | cut -d= -f2-; }

@test "all good: every step runs through sudo -n, status ok, no ntfy" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field last_run_failed)" = "" ]
    [ "$(status_field last_ok)" = "$(status_field last_run)" ]
    [[ "$output" == *"apt: 3 package(s) upgradable before"* ]]
    [[ "$output" == *"apt: 0 package(s) upgradable after (was 3)"* ]]
    grep -qx '/usr/bin/apt-get update' "$STUB_ARGV"
    grep -qx '/usr/bin/apt-get -y -o Dpkg::Options::=--force-confold full-upgrade' "$STUB_ARGV"
    ! grep -q 'apt-get.* upgrade' "$STUB_ARGV" || false     # plain `upgrade` leaves dep-changing updates kept back
    grep -qx '/usr/bin/apt-get -y autoremove' "$STUB_ARGV"
    [ "$(status_field last_run_kept_back)" = "" ]
    [[ "$output" != *"KEPT BACK"* ]]
    [ "$(grep snap "$STUB_ARGV")" = '/usr/local/sbin/snap-prune-disabled' ]
    [ "$(cat "$SNAP_REMOVED")" = "$(printf '%s\n' '1662 astral-uv' '2411 core22')" ]   # never an active revision
    [[ "$output" == *"snap: removed 2 disabled revision(s)"* ]]
    grep -qx '/usr/bin/journalctl --vacuum-size=500M' "$STUB_ARGV"
    grep -qx '/usr/sbin/smartctl -H /dev/sda' "$STUB_ARGV"
    grep -qx '/usr/sbin/smartctl -H /dev/sdb' "$STUB_ARGV"
    grep -qx '/usr/sbin/smartctl -H /dev/nvme0n1' "$STUB_ARGV"
    ! grep -q 'loop0' "$STUB_ARGV" || false
    [[ "$output" == *"smart: checked 3 disk(s), 3 PASSED"* ]]
    ! grep -q 'smartctl -d' "$STUB_ARGV" || false   # disks plain -H can query are never retried
    ! grep -qv '^/usr/' "$STUB_ARGV"        # nothing privileged ran without a full path
}

@test "the sudoers grant refuses extra options and other targets, and its -d types are the ones the job tries" {
    local cmd types granted
    while IFS= read -r cmd; do
        if sudoers_allows "$SHAPES" "$cmd"; then echo "granted: $cmd"; false; fi
    done <<'REFUSED'
/usr/bin/journalctl --vacuum-size=500M --rotate
/usr/bin/journalctl --vacuum-size=1 --directory=/x
/usr/bin/journalctl --vacuum-size=
/usr/sbin/smartctl -H /dev/sda -s off
/usr/sbin/smartctl -H /dev/sda -t long
/usr/sbin/smartctl -d sat -H /dev/sda -s off
/usr/sbin/smartctl -A /dev/sda -s off
/usr/sbin/smartctl -H /dev/../etc/shadow
/usr/sbin/smartctl -d scsi -H /dev/sda
/usr/sbin/smartctl -H /dev/sda /dev/sdb
/usr/bin/snap remove --revision=1 firefox
/usr/bin/snap remove --revision=1 --purge firefox
/usr/local/sbin/snap-prune-disabled firefox
REFUSED

    types=$(sed -n 's/^SMART_USB_TYPES="\(.*\)"$/\1/p' "$SCRIPT")
    [ -n "$types" ]
    granted=$(grep -o -- '-d [^ ]*' <<<"$SHAPES" | sed 's/^-d //' | tr -d '()' | tr '|' '\n' | sort)
    [ "$granted" = "$(tr ' ' '\n' <<<"$types" | sort)" ]
    sudoers_allows "$SHAPES" "/usr/sbin/smartctl -A /dev/sda"
    sudoers_allows "$SHAPES" "/usr/bin/journalctl --vacuum-size=1.5G"
}

@test "one snap revision that cannot be removed: the others still are, step snap failed" {
    export STUB_SNAP_FAIL="astral-uv"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(cat "$SNAP_REMOVED")" = "2411 core22" ]
    [ "$(status_field last_run_failed)" = "snap" ]
    [[ "$output" == *"snap: removed 1 disabled revision(s)"* ]]
}

@test "snap list failing: step snap failed, nothing reported as removed" {
    export STUB_SNAP_LIST_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_failed)" = "snap" ]
    [[ "$output" == *"snap: removed 0 disabled revision(s)"* ]]
}

@test "a host without snap: the snap step is skipped, run ok" {
    command() { [ "$*" != "-v snap" ] && builtin command "$@"; }
    export -f command
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q snap "$STUB_ARGV"
}

@test "snap-prune-disabled is installed at the path the sudoers file grants, and refuses arguments" {
    local installed
    installed=$(sed -n 's/^SNAP_PRUNE_BIN=\([^ ]*\).*/\1/p' "$CRON_DIR/../host/install.sh")
    sudoers_allows "$SHAPES" "$installed"

    run snap-prune-disabled firefox
    [ "$status" -eq 2 ]
    [ ! -e "$SNAP_REMOVED" ]
}

@test "packages kept back after full-upgrade: named in the log and status file, run still ok" {
    export STUB_APT_KEPT_BACK="fwupd nvidia-driver-595-open"
    export STUB_APT_PHASED="dnsmasq-base"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field last_run_failed)" = "" ]
    [ "$(status_field last_run_kept_back)" = "fwupd,nvidia-driver-595-open" ]
    [[ "$output" == *"apt: 3 package(s) upgradable after (was 6)"* ]]
    [[ "$output" == *"apt: KEPT BACK after full-upgrade"*"fwupd nvidia-driver-595-open"* ]]
    [[ "$output" == *"apt: deferred by phasing (left alone): dnsmasq-base"* ]]
    [[ "$output" == *"done (apt 6 -> 3 upgradable, KEPT BACK: fwupd nvidia-driver-595-open,"* ]]
    # the simulation is read-only and is not a sudoers shape: never through sudo
    ! grep -q -- 'apt-get -s' "$STUB_ARGV"
}

@test "only phased updates left after full-upgrade: nothing kept back, status field empty" {
    export STUB_APT_PHASED="dnsmasq-base libnetplan1"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(status_field last_run_kept_back)" = "" ]
    [[ "$output" == *"apt: 2 package(s) upgradable after (was 5)"* ]]
    [[ "$output" == *"apt: deferred by phasing (left alone): dnsmasq-base libnetplan1"* ]]
    [[ "$output" != *"KEPT BACK"* ]]
}

@test "SMART FAILED on one disk: urgent ntfy naming the device, run marked failed" {
    export STUB_SMART_FAIL="sdb"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^SMART: /dev/sdb not PASSED' "$NTFY_LOG"
    grep -q 'FAILED' "$NTFY_LOG"
    ! grep -q '/dev/sda' "$NTFY_LOG" || false
    [ "$(status_field last_run_status)" = "failed" ]
    [[ "$(status_field last_run_failed)" == *"smart:/dev/sdb"* ]]
    [[ "$output" == *"smart: /dev/sda PASSED"* ]]
    [[ "$output" == *"smart: /dev/nvme0n1 PASSED"* ]]
}

@test "SMART on a USB bridge plain -H cannot query: retried with -d types until one answers" {
    export STUB_SMART_USB="sdb" STUB_SMART_USB_TYPE="sntjmicron"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(grep '/dev/sdb' "$STUB_ARGV")" = "$(printf '%s\n' \
        '/usr/sbin/smartctl -H /dev/sdb' \
        '/usr/sbin/smartctl -d sat -H /dev/sdb' \
        '/usr/sbin/smartctl -d sntasmedia -H /dev/sdb' \
        '/usr/sbin/smartctl -d sntjmicron -H /dev/sdb')" ]
    [[ "$output" == *"smart: /dev/sdb PASSED (-d sntjmicron)"* ]]
    [[ "$output" == *"smart: checked 3 disk(s), 3 PASSED"* ]]
}

@test "SMART FAILED verdict reached through a -d type: still a failure with an urgent ntfy" {
    export STUB_SMART_USB="sdb" STUB_SMART_USB_TYPE="sat" STUB_SMART_FAIL="sdb"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^SMART: /dev/sdb not PASSED.*smartctl -d sat -H /dev/sdb (exit 8)' "$NTFY_LOG"
    [[ "$(status_field last_run_failed)" == "smart:/dev/sdb" ]]
    ! grep -q 'sntasmedia' "$STUB_ARGV"
}

@test "SMART on a bridge that rejects the status opcode: exit 4 with an attribute check is PASSED" {
    export STUB_SMART_ATTR="sda"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [ "$(status_field last_run_status)" = "ok" ]
    [[ "$output" == *"smart: /dev/sda PASSED (attribute check)"* ]]
    [[ "$output" == *"smart: checked 3 disk(s), 3 PASSED"* ]]
}

@test "SMART attribute check with any other exit bit set, or exit 4 without one: still a failure" {
    export STUB_SMART_ATTR="sda"
    for rc in 8 16 32 20; do
        rm -f "$NTFY_LOG"
        export STUB_SMART_ATTR_RC="$rc"
        run "$SCRIPT"
        [ "$status" -eq 1 ]
        [[ "$(status_field last_run_failed)" == "smart:/dev/sda" ]]
        grep -q "^SMART: /dev/sda not PASSED.*(exit $rc)" "$NTFY_LOG"
    done
    rm -f "$NTFY_LOG"
    export STUB_SMART_ATTR_RC=4 STUB_SMART_ATTR_WARN=0
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^SMART: /dev/sda not PASSED.*(exit 4)' "$NTFY_LOG"
}

@test "SMART attribute check at exit 4 reporting FAILED!: still a failure, never logged PASSED" {
    export STUB_SMART_ATTR="sda" STUB_SMART_ATTR_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$(status_field last_run_failed)" == "smart:/dev/sda" ]]
    grep -q '^SMART: /dev/sda not PASSED.*(exit 4).*FAILED!' "$NTFY_LOG"
    [[ "$output" != *"smart: /dev/sda PASSED"* ]]
}

@test "SMART on a USB bridge no -d type can query: health unknown, not a failure" {
    export STUB_SMART_USB="sdb"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [ "$(status_field last_run_status)" = "ok" ]
    [ "$(status_field last_run_failed)" = "" ]
    grep -qx '/usr/sbin/smartctl -d sntrealtek -H /dev/sdb' "$STUB_ARGV"
    [[ "$output" == *"smart: /dev/sdb health unknown (unsupported USB bridge"* ]]
    [[ "$output" == *"smart: checked 3 disk(s), 2 PASSED, health unknown: sdb"* ]]
    [[ "$output" == *"2 of 3 disk(s) PASSED, health unknown: sdb) ==="* ]]
}

@test "SYSTEM_MAINT_SMART_DEVTYPE pins a disk to one -d type, skipping the plain probe" {
    export STUB_SMART_USB="sdb" STUB_SMART_USB_TYPE="sntrealtek"
    export SYSTEM_MAINT_SMART_DEVTYPE="sdb=sntrealtek"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep '/dev/sdb' "$STUB_ARGV")" = '/usr/sbin/smartctl -d sntrealtek -H /dev/sdb' ]
    [[ "$output" == *"smart: /dev/sdb PASSED (-d sntrealtek)"* ]]
}

@test "SYSTEM_MAINT_SMART_DEVTYPE is read from secrets.env" {
    export STUB_SMART_USB="sdb" STUB_SMART_USB_TYPE="sntasmedia"
    echo 'SYSTEM_MAINT_SMART_DEVTYPE="sdb=sntasmedia"' >> "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep '/dev/sdb' "$STUB_ARGV")" = '/usr/sbin/smartctl -d sntasmedia -H /dev/sdb' ]
}

@test "SYSTEM_MAINT_SMART_DEVTYPE pin that cannot query the disk: a failure, not unknown" {
    export STUB_SMART_USB="sdb" STUB_SMART_USB_TYPE="sat"
    export SYSTEM_MAINT_SMART_DEVTYPE="sdb=sntrealtek"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$(status_field last_run_failed)" == "smart:/dev/sdb" ]]
    grep -q '^SMART: /dev/sdb not PASSED.*smartctl -d sntrealtek -H /dev/sdb' "$NTFY_LOG"
    [[ "$output" != *"health unknown"* ]]
}

@test "a disk plain -H cannot open, with no USB bridge named: a failure, no -d retries" {
    export STUB_SMART_GONE="sdb"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$(status_field last_run_failed)" == "smart:/dev/sdb" ]]
    grep -q '^SMART: /dev/sdb not PASSED.*No such device' "$NTFY_LOG"
    ! grep -q 'smartctl -d' "$STUB_ARGV" || false
    [[ "$output" != *"health unknown"* ]]
}

@test "SYSTEM_MAINT_SMART_DEVTYPE with a type outside the sudoers shapes: fails without running it" {
    export SYSTEM_MAINT_SMART_DEVTYPE="sdb=scsi"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -q '/dev/sdb' "$STUB_ARGV" || false
    [[ "$(status_field last_run_failed)" == "smart:/dev/sdb" ]]
    [[ "$output" == *"type 'scsi' is not one of the sudoers shapes"* ]]
}

@test "sudo refusing the -d retry (sudoers not yet updated): a failure naming the fix, never unknown" {
    export STUB_SMART_USB="sdb"
    # a sudo that only knows the old shapes: anything with -d is refused
    cat > "$T/bin/sudo" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "-n" ] && shift
case " $* " in *" -d "*) echo "sudo: a password is required" >&2; exit 1 ;; esac
printf '%s\n' "$*" >> "$STUB_ARGV"
cmd=$(basename "$1"); shift
exec "$cmd" "$@"
STUB
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$(status_field last_run_failed)" == "smart:/dev/sdb" ]]
    [[ "$output" == *"sudo -n refused 'smartctl -d sat -H /dev/sdb'"*"ops/host/install.sh"* ]]
    [[ "$output" != *"health unknown"* ]]
}

@test "sudo -n refusing (no sudoers entry): fails loud, status failed, ntfy names the fix" {
    export STUB_SUDO_REFUSE=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"sudo -n refused"* ]]
    [[ "$output" == *"ops/host/install.sh"* ]]
    [ "$(status_field last_run_status)" = "failed" ]
    [ "$(status_field last_ok)" = "0" ]
    failed=$(status_field last_run_failed)
    [[ "$failed" == *"apt"* ]]
    [[ "$failed" == *"snap"* ]]
    [[ "$failed" == *"journal"* ]]
    [[ "$failed" == *"smart:/dev/sda"* ]]
    grep -q '^System maintenance FAILED' "$NTFY_LOG"
    # apt update refused → upgrade/autoremove are not attempted
    [ ! -f "$T/upgraded" ]
}

@test "a failed run keeps the previous last_ok" {
    printf 'last_run=100\nlast_run_status=ok\nlast_run_failed=\nlast_ok=100\n' > "$T/state/system-maintenance-status"
    export STUB_APT_RC=100
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(status_field last_run_status)" = "failed" ]
    [ "$(status_field last_ok)" = "100" ]
    [[ "$(status_field last_run_failed)" == "apt"* ]]
}

@test "reboot-required: one ntfy, second run on the same kernel is silent, cleared when it goes away" {
    touch "$T/reboot-required"
    echo linux-image-7.0.0-32-generic > "$T/reboot-required.pkgs"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^Reboot pending' "$NTFY_LOG")" -eq 1 ]
    grep -q 'reboot pending; safe-reboot reboots in the next idle' "$NTFY_LOG"
    grep -q 'linux-image-7.0.0-32-generic' "$NTFY_LOG"
    [ "$(cat "$T/state/system-maintenance-reboot-notified")" = "$(uname -r)" ]

    rm -f "$NTFY_LOG"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    [[ "$output" == *"already notified for running kernel"* ]]

    # a different kernel was running when the marker was written → notify again
    echo "0.0.0-previous" > "$T/state/system-maintenance-reboot-notified"
    run "$SCRIPT"
    [ "$(grep -c '^Reboot pending' "$NTFY_LOG")" -eq 1 ]

    rm -f "$NTFY_LOG" "$T/reboot-required"
    run "$SCRIPT"
    [ ! -f "$NTFY_LOG" ]
    [ ! -f "$T/state/system-maintenance-reboot-notified" ]
    [[ "$output" == *"marker cleared"* ]]
}

@test "SYSTEM_MAINT_SMART_SKIP leaves a disk out of the SMART check" {
    export SYSTEM_MAINT_SMART_SKIP="sda"
    export STUB_SMART_FAIL="sda"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$NTFY_LOG" ]
    ! grep -q '/dev/sda' "$STUB_ARGV" || false
    [[ "$output" == *"smart: /dev/sda skipped"* ]]
}

@test "missing NTFY_TOPIC fails before doing anything" {
    : > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -f "$STUB_ARGV" ]
}
