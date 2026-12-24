#!/usr/bin/env bash
# Backup Annie, Reli, FilmDuel, Kindred (+ its Supabase Auth users), Lachesis,
# Muse & Mingle, Kith, Punland (pg_dump, one schema per entry of PG_BACKUP_PROJECTS)
# - Local: /mnt/steam-slow/backups/<project>/ (7-day rotation)
# - Remote: Google Drive via rclone (if configured) — only the age-encrypted
#   copy (<archive>.age) and the .meta sidecar, never the plaintext
#
# The verified archive is encrypted with age to the recipient of
# BACKUP_AGE_IDENTITY (Doppler factory/prd, the private key; it never leaves
# this process). The plaintext stays local. A project whose archive cannot be
# encrypted is a FAILED backup: its verified plaintext is kept locally and
# nothing of it is uploaded (ops/cron/README.md, Encrypted backups).
#
# Every backup is verified before it counts: the pg_dump on PATH must be at
# least the server's major version, the schema must exist, the archive must
# be a non-trivial gzip containing the project's sanity table, and a row
# count of that table must succeed. Anything else is a FAILED backup: the
# artifact is deleted, the project is reported in the exit status / log /
# ntfy, and the status file read by pipeline-health-cron.sh records the
# failure. Every pg_dump and psql check has a time limit (lib/pg-backup.sh); one
# that hangs is a FAILED backup and the run goes on to the next project.
# A verified archive gets a `<archive>.meta` sidecar (rows=, table=)
# that restore-test.sh (weekly) checks a restore of the archive against.
#
# pg_dump comes from the user-level PostgreSQL 17 client in
# ~/.local/opt/postgresql-17 (symlinked into ~/.local/bin, put first on PATH
# below); the distro's postgresql-client is v16 and too old for the servers.
# No docker involved — see ops/cron/README.md for install/upgrade.
#
# History: until 2026-09-10 (#64) this script dumped --schema=<project> while
# every project keeps its tables in `public`, and ran a v16 pg_dump against
# v17 servers. Both errors produced 20-byte empty gzips that were rotated and
# rclone'd as if they were backups. Until 2026-09-19 the v17 client was the
# postgres:17-alpine docker image; docker is gone from the host.

set -euo pipefail
# The local dumps are plaintext: only the owner may read them.
umask 077

# cron's PATH is /usr/bin:/bin — ~/.local/bin (pg_dump 17) must come first.
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"

CRON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pg-backup.sh
. "$CRON_DIR/lib/pg-backup.sh"
# Secrets: every URL variable of PG_BACKUP_PROJECTS, the age identity the
# archives are encrypted to (+ optional NTFY_TOPIC), from Doppler factory/prd.
# shellcheck source=lib/secrets.sh
. "$CRON_DIR/lib/secrets.sh"
mapfile -t url_vars < <(pg_backup_url_vars)
secrets_load NTFY_TOPIC BACKUP_AGE_IDENTITY "${url_vars[@]}"

BACKUP_ROOT="${BACKUP_ROOT:-/mnt/steam-slow/backups}"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
KEEP_DAYS=7
RCLONE_REMOTE="gdrive:backups/gas-town"
LOG_TAG="[db-backup]"
# Shared with pipeline-health-cron.sh, which alerts when no successful run
# has landed recently (see check_db_backup there).
DB_BACKUP_STATE_DIR="${DB_BACKUP_STATE_DIR:-$HOME/.archon/pipeline-health-state}"
STATUS_FILE="$DB_BACKUP_STATE_DIR/db-backup-status"
# Seconds after which an earlier run counts as stuck: just under the 3 hours
# between two runs in ops/cron/crontab, so the next run already reports it.
BACKUP_RUN_LIMIT_S="${BACKUP_RUN_LIMIT_S:-10200}"

# project | URL variable | schema | sanity table — PG_BACKUP_PROJECTS in
# lib/pg-backup.sh, shared with restore-test.sh.
PROJECTS=("${PG_BACKUP_PROJECTS[@]}")

log() { echo "$LOG_TAG $(date '+%Y-%m-%d %H:%M:%S') $*"; }

# The public recipient is derived from the identity, so the two can never
# diverge; the identity itself is dropped right after and never reaches argv
# or the log (printf is a builtin).
AGE_RECIPIENT="" AGE_ERROR=""
if [ -z "${BACKUP_AGE_IDENTITY:-}" ]; then
    AGE_ERROR="BACKUP_AGE_IDENTITY is not set in Doppler factory/prd (ops/cron/README.md, Encrypted backups)"
elif ! command -v age >/dev/null || ! command -v age-keygen >/dev/null; then
    AGE_ERROR="age is not installed (sudo apt-get install age; ops/cron/README.md, Encrypted backups)"
elif ! AGE_RECIPIENT=$(printf '%s\n' "$BACKUP_AGE_IDENTITY" | age-keygen -y - 2>/dev/null) \
        || ! [[ "$AGE_RECIPIENT" =~ ^age1[0-9a-z]+$ ]]; then
    AGE_RECIPIENT=""
    AGE_ERROR="BACKUP_AGE_IDENTITY is not a single age identity"
fi
unset BACKUP_AGE_IDENTITY
[ -z "$AGE_ERROR" ] || log "ERROR: $AGE_ERROR — every backup this run stays local only"

# encrypt_archive FILE → 0 with FILE.age written, 1 with the reason on stdout
# and no FILE.age left behind.
encrypt_archive() {
    local file="$1" err
    if [ -n "$AGE_ERROR" ]; then echo "$AGE_ERROR"; return 1; fi
    if err=$(age -r "$AGE_RECIPIENT" -o "$file.age" "$file" 2>&1) && [ -s "$file.age" ]; then
        return 0
    fi
    rm -f "$file.age"
    echo "${err%%$'\n'*}"
    return 1
}

# backup_due <name>: 0 when the project's newest archive is older than its
# PG_BACKUP_EVERY_HOURS interval (less a 30-minute slack for cron jitter), or
# when it has no interval, an unreadable one, or no archive yet.
backup_due() {
    local name="$1" every newest age_min
    every=$(pg_backup_every_hours "$name") || return 0
    [ -n "$every" ] || return 0
    newest=$(find "$BACKUP_ROOT/$name" -maxdepth 1 -name '*.sql.gz' -printf '%T@\n' 2>/dev/null | sort -rn | head -1)
    [ -n "$newest" ] || return 0
    age_min=$(( ( $(date +%s) - ${newest%.*} ) / 60 ))
    [ "$age_min" -ge $(( every * 60 - 30 )) ]
}

notify() {
    local title="$1" msg="$2" priority="${3:-default}" tags="${4:-robot}"
    if [ -z "${NTFY_TOPIC:-}" ]; then
        log "WARNING: NTFY_TOPIC not set — cannot ntfy: $title"
        return 0
    fi
    curl -K <(printf 'url = "https://ntfy.sh/%s"\n' "$NTFY_TOPIC") -s -o /dev/null \
        -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags" \
        -d "$msg" 2>/dev/null || true
}

# report_stuck_runs — log and ntfy the earlier runs of this script that are
# still going past BACKUP_RUN_LIMIT_S. This run then backs up as usual. The
# process match is the one safe-reboot waits on (JOBS_RE there).
report_stuck_runs() {
    local job_re='^(/usr)?(/bin/)?(ba|da)?sh( -[A-Za-z]+)* [^ ]*ops/cron/backup-dbs\.sh( |$)'
    local pid age args stuck=""
    while read -r pid age args; do
        if [[ "$args" =~ $job_re ]] && [ "$age" -ge "$BACKUP_RUN_LIMIT_S" ]; then
            stuck+="${stuck:+, }pid $pid ($(( age / 3600 ))h)"
        fi
    done < <(ps -ww -eo pid=,etimes=,args=)
    [ -n "$stuck" ] || return 0
    log "WARNING: an earlier backup run is still running: $stuck — it holds up the host's reboot until it is ended"
    notify "DB backup run stuck: $stuck" \
        "An earlier backup-dbs.sh on $(hostname) is still running: $stuck. The nightly reboot waits for it. Look at it with: ps -ef --forest; then end it and its pg_dump." \
        high floppy_disk
}

rotate_backups() {
    local dir="$1" pattern="$2" name="$3"
    find "$dir" \( -name "$pattern" -o -name "$pattern.meta" -o -name "$pattern.age" \) -mtime +"$KEEP_DAYS" -delete 2>/dev/null || true
    log "Rotated $name backups older than ${KEEP_DAYS} days"
}

# Strip anything that looks like a connection URL from tool output before it
# reaches the log (pg tools do not echo passwords, but never rely on that).
scrub() { sed -E 's#(postgres(ql)?://)[^[:space:]]*#\1***#g'; }

FAILED=()
OK=()
SKIPPED=()

# backup_project NAME URL_VAR SCHEMA TABLE → 0 on a verified backup, 1 on
# failure (artifact removed), 2 when skipped (URL not configured).
backup_project() {
    local name="$1" url_var="$2" schema="$3" table="$4"
    local dir="$BACKUP_ROOT/$name" out errfile rc reason
    local url="${!url_var:-}"
    local server_major client_major found rows

    if [ -z "$url" ]; then
        log "SKIP: $name — $url_var not set (add it to Doppler factory/prd)"
        return 2
    fi

    mkdir -p "$dir"
    [ "$(stat -c %a "$dir")" = 700 ] || chmod 700 "$dir" || log "WARNING: cannot make $dir private"
    out="$dir/${name}-${TIMESTAMP}.sql.gz"
    errfile=$(mktemp)

    fail() {
        log "ERROR: $name backup FAILED — $1"
        rm -f "$out" "$out.meta" "$errfile"
        pg_clear_env
        return 1
    }

    if ! pg_url_to_env "$url" 2>"$errfile"; then
        fail "$url_var is not a parseable postgresql:// URL ($(scrub < "$errfile"))"; return 1
    fi

    if ! server_major=$(pg_server_major 2>"$errfile") || [ -z "$server_major" ]; then
        fail "cannot reach the server or read its version ($(scrub < "$errfile" | head -1))"; return 1
    fi
    if ! client_major=$(pg_check_client "$server_major" 2>"$errfile"); then
        fail "no usable pg_dump for a v$server_major server: $(scrub < "$errfile" | tr '\n' ' ')"; return 1
    fi

    found=$(pg_query \
        "SELECT 1 FROM information_schema.schemata WHERE schema_name = '$schema'" 2>"$errfile") || found=""
    if [ "$found" != "1" ]; then
        fail "schema '$schema' not found on the server ($(scrub < "$errfile" | head -1))"; return 1
    fi

    rc=0
    pg_dump_schema "$schema" 2>"$errfile" | gzip > "$out" || rc=$?
    if [ "$rc" -eq 124 ]; then
        fail "pg_dump timed out after ${PG_BACKUP_DUMP_TIMEOUT_S}s"; return 1
    elif [ "$rc" -ne 0 ]; then
        fail "pg_dump (v$client_major client, v$server_major server) exited non-zero: $(scrub < "$errfile" | head -2 | tr '\n' ' ')"; return 1
    fi
    if [ -s "$errfile" ]; then
        log "WARNING: $name pg_dump stderr: $(scrub < "$errfile" | head -3 | tr '\n' ' ')"
    fi

    if ! reason=$(pg_validate_archive "$out"); then
        fail "$reason"; return 1
    fi
    if [ "$(pg_archive_count_tables "$out" "${schema}.${table}")" -lt 1 ]; then
        fail "archive does not contain ${schema}.${table} — wrong schema or truncated dump"; return 1
    fi

    rows=$(pg_query "SELECT count(*) FROM ${schema}.${table}" 2>"$errfile") || rows=""
    if ! [[ "$rows" =~ ^[0-9]+$ ]]; then
        fail "row-count query on ${schema}.${table} failed ($(scrub < "$errfile" | head -1))"; return 1
    fi

    # Sidecar read by restore-test.sh: the row count this archive was
    # verified against, so the restore can be checked for the same number.
    if ! printf 'rows=%s\ntable=%s.%s\n' "$rows" "$schema" "$table" > "$out.meta"; then
        fail "cannot write $out.meta"; return 1
    fi

    # Not fail(): the verified plaintext stays, so a key or tool outage loses
    # no local backup, and backup_due still sees it (Supabase egress budget).
    if ! reason=$(encrypt_archive "$out"); then
        log "ERROR: $name backup FAILED — cannot encrypt for Google Drive: $reason; the verified $out stays local only, nothing uploaded"
        rm -f "$errfile"
        pg_clear_env
        return 1
    fi

    # restore-test.sh parses this line up to the closing parenthesis.
    log "OK: $name backed up: $out ($(du -h "$out" | cut -f1), $rows rows in ${schema}.${table}, pg_dump v$client_major from $(command -v pg_dump), server v$server_major), encrypted to $out.age"
    if [ "$rows" = "0" ]; then
        log "WARNING: $name backup has 0 rows in ${schema}.${table} — possible data loss!"
    fi
    rm -f "$errfile"
    pg_clear_env
    return 0
}

report_stuck_runs

for entry in "${PROJECTS[@]}"; do
    IFS='|' read -r name url_var schema table <<< "$entry"
    if ! backup_due "$name"; then
        log "SKIP: $name not due (backs up every ${PG_BACKUP_EVERY_HOURS}; saves Supabase egress)"
        SKIPPED+=("$name"); continue
    fi
    rc=0
    backup_project "$name" "$url_var" "$schema" "$table" || rc=$?
    case "$rc" in
        0) OK+=("$name") ;;
        2) SKIPPED+=("$name") ;;
        *) FAILED+=("$name") ;;
    esac
done

# --- Rotate old backups ---
for entry in "${PROJECTS[@]}"; do
    name="${entry%%|*}"
    [ -d "$BACKUP_ROOT/$name" ] && rotate_backups "$BACKUP_ROOT/$name" "*.sql.gz" "$name"
done

# --- Google Drive sync (if rclone configured) ---
# Only the encrypted archives and their PII-free .meta sidecars, and nothing
# of a project that failed this run.
if command -v rclone &>/dev/null && grep -q "^gdrive:" <<< "$(rclone listremotes 2>/dev/null)"; then
    for entry in "${PROJECTS[@]}"; do
        name="${entry%%|*}"
        if [[ " ${FAILED[*]-} " == *" $name "* ]]; then
            log "SKIP: $name not uploaded — backup failed this run"; continue
        fi
        [ -d "$BACKUP_ROOT/$name" ] || continue

        # A .meta goes up only alongside its own .age: an archive whose
        # encryption failed on an earlier run leaves an orphaned .meta next
        # to it, and that sidecar must never reach Drive without the archive
        # it describes.
        if ! files_from=$(mktemp); then
            log "ERROR: $name upload skipped — cannot create a temp file-list"
            new_ok=()
            for n in "${OK[@]}"; do
                [ "$n" = "$name" ] || new_ok+=("$n")
            done
            OK=("${new_ok[@]}")
            FAILED+=("$name")
            continue
        fi
        while IFS= read -r age_file; do
            rel="${age_file#"$BACKUP_ROOT/$name/"}"
            printf '%s\n' "$rel" >> "$files_from"
            if [ -f "${age_file%.age}.meta" ]; then
                printf '%s\n' "${rel%.age}.meta" >> "$files_from"
            fi
        done < <(find "$BACKUP_ROOT/$name" -maxdepth 1 -name '*.sql.gz.age' -mtime -2)

        if [ ! -s "$files_from" ]; then
            rm -f "$files_from"; continue
        fi

        rc=0
        rclone copy "$BACKUP_ROOT/$name" "$RCLONE_REMOTE/$name" -q --files-from "$files_from" || rc=$?
        rm -f "$files_from"
        if [ "$rc" -ne 0 ]; then
            log "ERROR: $name upload to Google Drive FAILED (rclone exit $rc)"
            new_ok=()
            for n in "${OK[@]}"; do
                [ "$n" = "$name" ] || new_ok+=("$n")
            done
            OK=("${new_ok[@]}")
            FAILED+=("$name")
        fi
    done
    log "Synced encrypted archives to Google Drive ($RCLONE_REMOTE)"
else
    log "SKIP: rclone/gdrive not configured, local backup only"
fi

# --- Status for pipeline-health-cron.sh + exit code ---
mkdir -p "$DB_BACKUP_STATE_DIR"
now=$(date +%s)
last_ok=$(grep -s '^last_ok=' "$STATUS_FILE" | cut -d= -f2 || true)
failed_csv=$(IFS=,; echo "${FAILED[*]-}")
if [ ${#FAILED[@]} -eq 0 ]; then
    last_ok="$now"; run_status=ok
else
    run_status=failed
fi
{
    echo "last_run=$now"
    echo "last_run_status=$run_status"
    echo "last_run_failed=$failed_csv"
    echo "last_ok=${last_ok:-0}"
} > "$STATUS_FILE.tmp" && mv "$STATUS_FILE.tmp" "$STATUS_FILE"

if [ ${#FAILED[@]} -gt 0 ]; then
    log "ERROR: backup FAILED for: $failed_csv (ok: ${OK[*]-none}; skipped: ${SKIPPED[*]-none})"
    notify "DB backup FAILED: $failed_csv" \
        "backup-dbs.sh could not produce, encrypt or upload a verified backup for $failed_csv. See ${ARCHON_CRON_LOG_DIR:-$HOME/.local/state/archon-cron/logs}/db-backup.log on $(hostname)." \
        high floppy_disk
    exit 1
fi
log "Backup complete (ok: ${OK[*]-none}; skipped: ${SKIPPED[*]-none})"
