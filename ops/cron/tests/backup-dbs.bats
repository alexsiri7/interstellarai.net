#!/usr/bin/env bats
# End-to-end tests for ops/cron/backup-dbs.sh with stubbed pg_dump/psql.
# Covers the #64 regressions: empty dump rejected and deleted, wrong/missing
# schema rejected before dumping, client older than server rejected; and the
# PATH ordering that makes cron pick the ~/.local/bin pg_dump 17 over the
# distro's v16. And the age encryption: only .age + .meta reach Google
# Drive, and an archive that cannot be encrypted is a FAILED backup.
#
# Run: bunx bats ops/cron/tests/backup-dbs.bats

load doppler-stub
load age-stub

setup() {
    export T="$BATS_TMPDIR/backup-dbs-$$"
    mkdir -p "$T/bin" "$T/backups" "$T/state"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    SCRIPT="$CRON_DIR/backup-dbs.sh"
    export PATH="$T/bin:$PATH"
    # The script prepends $HOME/.local/bin to PATH (that is where the real
    # pg_dump 17 lives). Point HOME at the sandbox so the stubs win.
    export HOME="$T"
    export BACKUP_ROOT="$T/backups"
    export DB_BACKUP_STATE_DIR="$T/state"
    export STUB_ARGV="$T/argv"
    export STUB_ENV="$T/env"
    export ARCHON_CRON_SECRETS="$T/secrets.env"
    # Only reli configured; the others must be reported as skipped, not failed.
    printf '%s\n' 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=AGE-SECRET-KEY-1STUB' > "$T/secrets.env"
    export NTFY_TOPIC=""
    # The script puts ~/.local/bin and /usr/local/bin before the inherited
    # PATH, so stubs that must beat a host install go in $T/.local/bin.
    age_stub "$T/.local/bin"
    export AGE_STUB_ARGV="$T/age.argv"

    # rclone: no gdrive remote → SKIP branch.
    printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/rclone"
    # curl: record ntfy calls.
    printf '#!/usr/bin/env bash\necho "$*" >> "%s/ntfy-called"\n' "$T" > "$T/bin/curl"

    cat > "$T/bin/pg_dump" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "pg_dump (PostgreSQL) ${STUB_PG_DUMP_VERSION:-17.6}"; exit 0; fi
printf '%s ' "$@" >> "$STUB_ARGV"; echo >> "$STUB_ARGV"
env | grep '^PG' > "$STUB_ENV"
case " $* " in *" --schema=${STUB_DUMP_HANGS:-none} "*)
    printf 'pg_dump: warning: %s\n' one two three >&2; echo "CREATE TABLE partial ("; exec sleep 60 ;; esac
if [ -n "${STUB_DUMP_DIR:-}" ]; then        # one dump file per --schema
    for a in "$@"; do case "$a" in --schema=*) cat "$STUB_DUMP_DIR/${a#--schema=}.sql" ;; esac; done
elif [ -n "${STUB_DUMP_FILE:-}" ]; then cat "$STUB_DUMP_FILE"; fi
exit "${STUB_DUMP_RC:-0}"
STUB

    cat > "$T/bin/psql" <<'STUB'
#!/usr/bin/env bash
q="$*"
[ -z "${STUB_PSQL_HANGS:-}" ] || [[ "$q" != *"$STUB_PSQL_HANGS"* ]] || exec sleep 60
case "$q" in
    *server_version*) echo "${STUB_SERVER_VERSION:-17.6}" ;;
    *information_schema.schemata*) printf '%s\n' "${STUB_SCHEMA_FOUND-1}" ;;
    *"count(*)"*)
        if [ "${STUB_ROWS:-224}" = "ERR" ]; then echo 'ERROR: relation "reli.things" does not exist' >&2; exit 1; fi
        echo "${STUB_ROWS:-224}" ;;
    *) exit 1 ;;
esac
STUB
    chmod +x "$T"/bin/*

    # A plausible dump: > 1 KB compressed, sanity table near the top, and
    # larger than the 64 KiB pipe buffer (a grep -q that closes the pipe early
    # used to SIGPIPE zcat and fail validation on every real-sized dump).
    { echo "-- PostgreSQL database dump"; echo "CREATE SCHEMA reli;"; echo "CREATE TABLE reli.things ("; echo "    id integer"; echo ");";
      head -c 300000 /dev/urandom | base64; } > "$T/good.sql"
    export STUB_DUMP_FILE="$T/good.sql"
}

teardown() {
    rm -rf "$T"
}

archives() { find "$T/backups/reli" -name '*.sql.gz' 2>/dev/null; }
encrypted() { find "$T/backups/reli" -name '*.sql.gz.age' 2>/dev/null; }

# rclone_gdrive — an rclone with a gdrive: remote whose `copy` records
# "copy <src> <dst>" plus the sorted --files-from contents (one file per
# line) in $T/rclone.copies, and exits $STUB_RCLONE_RC.
rclone_gdrive() {
    cat > "$T/.local/bin/rclone" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    listremotes) echo gdrive: ;;
    copy)
        shift
        src="$1" dst="$2"; shift 2
        files=""
        while [ "$#" -gt 0 ]; do
            [ "$1" = "--files-from" ] && files="$2"
            shift
        done
        { echo "copy $src $dst"; [ -n "$files" ] && sort "$files"; } >> "$T/rclone.copies"
        exit "${STUB_RCLONE_RC:-0}"
        ;;
esac
STUB
    chmod +x "$T/.local/bin/rclone"
}

@test "with no secrets.env, Doppler supplies the URL of every PG_BACKUP_PROJECTS entry" {
    rm "$T/secrets.env"
    doppler_stub "$T/bin"
    echo '{"RELI_DB_URL":"postgresql://alice:p%40ss@db.example.com:5432/postgres","BACKUP_AGE_IDENTITY":"AGE-SECRET-KEY-1STUB"}' > "$T/doppler.json"
    export DOPPLER_STUB_JSON="$T/doppler.json"
    echo dp.st.fake > "$T/doppler.token"
    export ARCHON_CRON_DOPPLER_TOKEN="$T/doppler.token"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli backed up"* ]]
    [[ "$output" == *"SKIP: annie — ANNIE_DB_URL not set (add it to Doppler factory/prd)"* ]]
}

@test "verified backup: dumps --schema=reli, keeps the archive, exits 0, records last_ok" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli backed up"* ]]
    [[ "$output" == *"224 rows in reli.things"* ]]
    [[ "$output" == *"pg_dump v17 from $T/bin/pg_dump, server v17"* ]]
    [[ "$output" == *"SKIP: annie"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    grep -q -- '--schema=reli' "$STUB_ARGV"
    ! grep -q -- '--schema=public' "$STUB_ARGV" || false
    grep -q 'keepalives_idle=60' "$STUB_ARGV"
    grep -q '^last_run_status=ok$' "$T/state/db-backup-status"
    grep -q '^last_ok=[1-9]' "$T/state/db-backup-status"
    [ ! -f "$T/ntfy-called" ]
}

@test "credentials reach pg_dump through the environment, not argv, and are decoded" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^PGPASSWORD=p@ss$' "$STUB_ENV"
    grep -q '^PGUSER=alice$' "$STUB_ENV"
    grep -q '^PGHOST=db.example.com$' "$STUB_ENV"
    ! grep -q 'alice\|p@ss\|p%40ss\|postgresql://' "$STUB_ARGV" || false
    [[ "$output" != *"p@ss"* ]]
    [[ "$output" != *"postgresql://"* ]]
}

@test "empty dump (20-byte gzip) is a FAILED backup: artifact deleted, exit 1, ntfy" {
    export STUB_DUMP_FILE="/dev/null"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli backup FAILED"* ]]
    [[ "$output" == *"below the 256B minimum"* ]]
    [[ "$output" == *"ERROR: backup FAILED for: reli"* ]]
    [ "$(archives | wc -l)" -eq 0 ]
    grep -q '^last_run_status=failed$' "$T/state/db-backup-status"
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
    grep -q '^last_ok=0$' "$T/state/db-backup-status"
}

@test "failed run preserves the previous last_ok in the status file" {
    printf 'last_run=1\nlast_run_status=ok\nlast_run_failed=\nlast_ok=1700000000\n' > "$T/state/db-backup-status"
    export STUB_DUMP_FILE="/dev/null"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^last_ok=1700000000$' "$T/state/db-backup-status"
}

@test "pg_dump exiting non-zero is a FAILED backup even if it wrote output" {
    export STUB_DUMP_RC=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"pg_dump (v17 client, v17 server) exited non-zero"* ]]
    [ "$(archives | wc -l)" -eq 0 ]
}

@test "dump missing the sanity table is rejected (wrong schema dumped)" {
    { echo "CREATE TABLE reli.other ("; echo ");"; head -c 300000 /dev/urandom | base64; } > "$T/wrong.sql"
    export STUB_DUMP_FILE="$T/wrong.sql"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not contain reli.things"* ]]
    [ "$(archives | wc -l)" -eq 0 ]
}

@test "schema not present on the server fails before pg_dump runs" {
    export STUB_SCHEMA_FOUND=""
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"schema 'reli' not found"* ]]
    [ ! -f "$STUB_ARGV" ]
    [ "$(archives | wc -l)" -eq 0 ]
}

@test "local pg_dump older than the server fails loud and names the upgrade path" {
    export STUB_PG_DUMP_VERSION=16.15
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli backup FAILED"* ]]
    [[ "$output" == *"no usable pg_dump for a v17 server"* ]]
    [[ "$output" == *"local pg_dump is v16, server is v17"* ]]
    [[ "$output" == *"upgrade ~/.local/opt/postgresql-17"* ]]
    [ ! -f "$STUB_ARGV" ]
    [ "$(archives | wc -l)" -eq 0 ]
    grep -q '^last_run_status=failed$' "$T/state/db-backup-status"
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
}

@test "~/.local/bin pg_dump wins over an older one earlier on the inherited PATH (cron has no ~/.local/bin)" {
    # $T/bin (first on the inherited PATH) carries a v16 stub; $HOME/.local/bin
    # carries the v17 one. The script must prepend $HOME/.local/bin.
    export STUB_PG_DUMP_VERSION=16.15
    mkdir -p "$T/.local/bin"
    sed 's/STUB_PG_DUMP_VERSION:-17.6/STUB_LOCAL_PG_DUMP_VERSION:-17.11/; s#>> "\$STUB_ARGV"#>> "$STUB_ARGV"; touch "$T/local-bin-used"#' \
        "$T/bin/pg_dump" > "$T/.local/bin/pg_dump"
    chmod +x "$T/.local/bin/pg_dump"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"pg_dump v17 from $T/.local/bin/pg_dump"* ]]
    [ -f "$T/local-bin-used" ]
    [ "$(archives | wc -l)" -eq 1 ]
}

@test "failing row-count sanity query is a FAILED backup" {
    export STUB_ROWS=ERR
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"row-count query on reli.things failed"* ]]
    [ "$(archives | wc -l)" -eq 0 ]
}

@test "zero rows is a warning, not a failure" {
    export STUB_ROWS=0
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING: reli backup has 0 rows"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
}

@test "failure sends an ntfy when NTFY_TOPIC is set" {
    export NTFY_TOPIC="t"
    export STUB_DUMP_FILE="/dev/null"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ -f "$T/ntfy-called" ]
}

@test "verified backup writes a .meta sidecar with the row count restore-test.sh checks against" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    meta=$(archives | head -1).meta
    [ -f "$meta" ]
    grep -q '^rows=224$' "$meta"
    grep -q '^table=reli.things$' "$meta"
}

@test "a FAILED backup leaves no .meta sidecar behind" {
    export STUB_ROWS=ERR
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(find "$T/backups/reli" -name '*.meta' 2>/dev/null | wc -l)" -eq 0 ]
}

@test "rotation removes the .meta sidecar and the .age copy together with their archive" {
    mkdir -p "$T/backups/reli"
    old="$T/backups/reli/reli-20260901-001701.sql.gz"
    printf 'old' > "$old"
    printf 'rows=1\ntable=reli.things\n' > "$old.meta"
    printf 'old' > "$old.age"
    touch -d '10 days ago' "$old" "$old.meta" "$old.age"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$old" ]
    [ ! -f "$old.meta" ]
    [ ! -f "$old.age" ]
    [ "$(archives | wc -l)" -eq 1 ]
    [ "$(encrypted | wc -l)" -eq 1 ]
}

@test "kindred-auth dumps --schema=auth, gut-tracker --schema=gut_tracker and musenmingle --schema=events through their own URLs, each verified on its sanity table" {
    printf '%s\n' 'KINDRED_DB_URL=postgresql://kindred:k@kindred.example.com:5432/postgres' \
        'MUSENMINGLE_DB_URL=postgresql://musenmingle:t@shared.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=AGE-SECRET-KEY-1STUB' > "$T/secrets.env"
    mkdir -p "$T/dumps"
    pad() { head -c 300000 /dev/urandom | base64; }
    { echo "CREATE TABLE public.entries ("; echo ");"; pad; } > "$T/dumps/public.sql"
    { echo "CREATE SCHEMA auth;"; echo "CREATE TABLE auth.users ("; echo ");"; pad; } > "$T/dumps/auth.sql"
    { echo "CREATE SCHEMA events;"; echo "CREATE TABLE events.sources ("; echo ");"; pad; } > "$T/dumps/events.sql"
    { echo "CREATE SCHEMA gut_tracker;"; echo "CREATE TABLE gut_tracker.migrations ("; echo ");"; pad; } > "$T/dumps/gut_tracker.sql"
    export STUB_DUMP_DIR="$T/dumps" STUB_ROWS=4
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: kindred backed up"*"4 rows in public.entries"* ]]
    [[ "$output" == *"OK: kindred-auth backed up: $T/backups/kindred-auth/kindred-auth-"*"4 rows in auth.users"* ]]
    [[ "$output" == *"OK: musenmingle backed up: $T/backups/musenmingle/musenmingle-"*"4 rows in events.sources"* ]]
    [[ "$output" == *"Backup complete (ok: kindred musenmingle kindred-auth gut-tracker; skipped: annie reli filmduel lachesis kith punland)"* ]]
    grep -q -- '--no-owner --no-acl --schema=auth' "$STUB_ARGV"
    grep -q -- '--no-owner --no-acl --schema=events' "$STUB_ARGV"
    grep -q -- '--no-owner --no-acl --schema=gut_tracker' "$STUB_ARGV"
    grep -q '^table=gut_tracker.migrations$' "$T"/backups/gut-tracker/*.meta
    grep -q '^table=auth.users$' "$T"/backups/kindred-auth/*.meta
    grep -q '^table=events.sources$' "$T"/backups/musenmingle/*.meta
    ! grep -q 'kindred:k\|musenmingle:t\|postgresql://' "$STUB_ARGV"
}

@test "a project with an interval is skipped while its newest archive is younger than it" {
    export PG_BACKUP_EVERY_HOURS="reli=24"
    mkdir -p "$T/backups/reli"
    echo x | gzip > "$T/backups/reli/reli-recent.sql.gz"
    touch -d '-2 hours' "$T/backups/reli/reli-recent.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"SKIP: reli not due"* ]]
    [ ! -s "$STUB_ARGV" ]
}

@test "a project with an interval backs up once its newest archive is older than it" {
    export PG_BACKUP_EVERY_HOURS="reli=24"
    mkdir -p "$T/backups/reli"
    echo x | gzip > "$T/backups/reli/reli-old.sql.gz"
    touch -d '-24 hours' "$T/backups/reli/reli-old.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli backed up"* ]]
}

@test "a project with a malformed interval backs up every run, with a warning" {
    export PG_BACKUP_EVERY_HOURS="reli=24h"
    mkdir -p "$T/backups/reli"
    echo x | gzip > "$T/backups/reli/reli-recent.sql.gz"
    touch -d '-2 hours' "$T/backups/reli/reli-recent.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"reli's interval '24h' in PG_BACKUP_EVERY_HOURS is not a whole number of hours"* ]]
    [[ "$output" == *"OK: reli backed up"* ]]
}

@test "a leading-zero interval is read as decimal, not octal (#318 R1)" {
    export PG_BACKUP_EVERY_HOURS="reli=08"
    mkdir -p "$T/backups/reli"
    echo x | gzip > "$T/backups/reli/reli-recent.sql.gz"
    touch -d '-9 hours' "$T/backups/reli/reli-recent.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"value too great for base"* ]]
    [[ "$output" == *"OK: reli backed up"* ]]
}

@test "musenmingle backs up daily by default; other projects every run" {
    unset PG_BACKUP_EVERY_HOURS
    grep -q ': "${PG_BACKUP_EVERY_HOURS=musenmingle=24}"' "$CRON_DIR/lib/pg-backup.sh"
    mkdir -p "$T/backups/reli"
    echo x | gzip > "$T/backups/reli/reli-recent.sql.gz"
    run "$SCRIPT"
    [[ "$output" == *"OK: reli backed up"* ]]
}

@test "a verified backup is age-encrypted beside the plaintext, to the identity's recipient, the key never shown" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    a=$(archives)
    [ -f "$a" ]
    [ "$(encrypted)" = "$a.age" ]
    [ -f "$a.meta" ]
    grep -qx -- "-r age1stubrecipient -o $a.age $a" "$AGE_STUB_ARGV"
    [[ "$output" == *"OK: reli backed up: $a ("*"server v17), encrypted to $a.age"* ]]
    [[ "$output" != *"AGE-SECRET-KEY"* ]]
    ! grep -q 'AGE-SECRET-KEY' "$AGE_STUB_ARGV"
}

@test "BACKUP_AGE_IDENTITY missing: the backup FAILED, its verified plaintext kept locally, exit 1, ntfy" {
    echo 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' > "$T/secrets.env"
    export NTFY_TOPIC=t
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli backup FAILED — cannot encrypt for Google Drive: BACKUP_AGE_IDENTITY is not set"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    [ -f "$(archives).meta" ]
    [ "$(encrypted | wc -l)" -eq 0 ]
    grep -q '^last_run_status=failed$' "$T/state/db-backup-status"
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
    [ -f "$T/ntfy-called" ]
}

@test "age not installed: the specific diagnosis is reported, not the malformed-identity one (#444 R1)" {
    rm "$T/.local/bin/age" "$T/.local/bin/age-keygen"
    age_hide
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli backup FAILED — cannot encrypt for Google Drive: age is not installed (sudo apt-get install age; ops/cron/README.md, Encrypted backups)"* ]]
    [[ "$output" != *"is not a single age identity"* ]]
    [ "$(encrypted | wc -l)" -eq 0 ]
}

@test "an identity age-keygen cannot read fails the backup without encrypting anything" {
    printf '%s\n' 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=not-a-key' > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot encrypt for Google Drive: BACKUP_AGE_IDENTITY is not a single age identity"* ]]
    [[ "$output" != *"not-a-key"* ]]
    [ ! -f "$AGE_STUB_ARGV" ]
    [ "$(encrypted | wc -l)" -eq 0 ]
}

@test "age failing to encrypt fails the project, leaves no .age, keeps the plaintext" {
    export AGE_STUB_FAIL=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot encrypt for Google Drive: age: error: stub failure"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    [ "$(encrypted | wc -l)" -eq 0 ]
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
}

@test "age exiting 0 with an empty .age fails the project, leaves no .age, keeps the plaintext" {
    export AGE_STUB_EMPTY=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli backup FAILED — cannot encrypt for Google Drive:"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    [ "$(encrypted | wc -l)" -eq 0 ]
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
}

@test "only .age and .meta are uploaded, and only for projects that did not fail" {
    rclone_gdrive
    printf '%s\n' 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' \
        'KITH_DB_URL=postgresql://kith:k@db.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=AGE-SECRET-KEY-1STUB' > "$T/secrets.env"
    # kith's dump lacks its sanity table, so kith fails; reli is fine.
    mkdir -p "$T/dumps" "$T/backups/kith"
    cp "$T/good.sql" "$T/dumps/reli.sql"
    { echo "CREATE TABLE kith.other ("; echo ");"; head -c 300000 /dev/urandom | base64; } > "$T/dumps/kith.sql"
    # A plaintext-only kith archive from an earlier run must not go up either.
    echo x | gzip > "$T/backups/kith/kith-earlier.sql.gz"
    export STUB_DUMP_DIR="$T/dumps"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: backup FAILED for: kith"* ]]
    [[ "$output" == *"SKIP: kith not uploaded — backup failed this run"* ]]
    [ "$(grep -c '^copy ' "$T/rclone.copies")" -eq 1 ]
    grep -qx -- "copy $T/backups/reli gdrive:backups/gas-town/reli" "$T/rclone.copies"
    a="$(basename "$(archives)")"
    grep -qx -- "$a.age" "$T/rclone.copies"
    grep -qx -- "$a.meta" "$T/rclone.copies"
    # Exactly the "copy ..." line plus those two files — no plaintext line.
    [ "$(wc -l < "$T/rclone.copies")" -eq 3 ]
    ! grep -qx -- "$a" "$T/rclone.copies"
}

@test "a .meta orphaned by an earlier failed encryption is not uploaded without its .age" {
    rclone_gdrive
    mkdir -p "$T/backups/reli"
    # Left behind by a run whose encryption failed: the plaintext and its
    # sidecar exist, but there is no .age to pair the sidecar with.
    echo x | gzip > "$T/backups/reli/reli-orphan.sql.gz"
    printf 'rows=1\ntable=reli.things\n' > "$T/backups/reli/reli-orphan.sql.gz.meta"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    a="$(basename "$(archives | grep -v orphan)")"
    grep -qx -- "$a.age" "$T/rclone.copies"
    grep -qx -- "$a.meta" "$T/rclone.copies"
    ! grep -qx -- "reli-orphan.sql.gz.meta" "$T/rclone.copies"
}

@test "an rclone copy failure is a FAILED backup with a status file, not an aborted run" {
    rclone_gdrive
    export STUB_RCLONE_RC=1 NTFY_TOPIC=t
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli upload to Google Drive FAILED (rclone exit 1)"* ]]
    grep -q '^last_run_status=failed$' "$T/state/db-backup-status"
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
    [ -f "$T/ntfy-called" ]
    # #444 R1: a project whose upload fails must not also be reported OK.
    [[ "$output" == *"ERROR: backup FAILED for: reli (ok: none; skipped: annie filmduel kindred lachesis musenmingle kith punland kindred-auth gut-tracker)"* ]]
}

@test "mktemp failing for the upload file-list is a FAILED backup, not a silent OK (#444 R1)" {
    rclone_gdrive
    export NTFY_TOPIC=t
    # The second mktemp call in a reli-only run is the upload loop's
    # files_from; the first is backup_project's own errfile=$(mktemp).
    real_mktemp="$(command -v mktemp)"
    cat > "$T/bin/mktemp" <<STUB
#!/usr/bin/env bash
n_file="$T/mktemp-count"
n=0
[ -f "\$n_file" ] && n=\$(cat "\$n_file")
n=\$((n + 1))
echo "\$n" > "\$n_file"
[ "\$n" -eq 2 ] && exit 1
exec "$real_mktemp" "\$@"
STUB
    chmod +x "$T/bin/mktemp"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli upload skipped — cannot create a temp file-list"* ]]
    [[ "$output" == *"ERROR: backup FAILED for: reli"* ]]
    [[ "$output" != *"ok: reli"* ]]
    grep -q '^last_run_status=failed$' "$T/state/db-backup-status"
    grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
    [ -f "$T/ntfy-called" ]
    [ ! -f "$T/rclone.copies" ]
}

@test "real age: the uploaded .age decrypts, with the identity from secrets, to the verified archive" {
    rm "$T/.local/bin/age" "$T/.local/bin/age-keygen"
    command -v age >/dev/null && command -v age-keygen >/dev/null || skip "age not installed"
    age-keygen -o "$T/identity" 2>/dev/null
    { echo 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres'
      printf "BACKUP_AGE_IDENTITY='%s'\n" "$(cat "$T/identity")"; } > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    a=$(archives)
    [ "$(head -1 "$a.age")" = "age-encryption.org/v1" ]
    age -d -i "$T/identity" -o "$T/decrypted.sql.gz" "$a.age"
    cmp "$a" "$T/decrypted.sql.gz"
    [[ "$output" != *"AGE-SECRET-KEY"* ]]
}

@test "real age: an identity holding two keys is refused, nothing encrypted, key never shown" {
    rm "$T/.local/bin/age" "$T/.local/bin/age-keygen"
    command -v age >/dev/null && command -v age-keygen >/dev/null || skip "age not installed"
    age-keygen -o "$T/one" 2>/dev/null
    age-keygen -o "$T/two" 2>/dev/null
    { echo 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres'
      printf "BACKUP_AGE_IDENTITY='%s'\n" "$(cat "$T/one" "$T/two")"; } > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot encrypt for Google Drive: BACKUP_AGE_IDENTITY is not a single age identity"* ]]
    [ "$(archives | wc -l)" -eq 1 ]
    [ "$(encrypted | wc -l)" -eq 0 ]
    [[ "$output" != *"AGE-SECRET-KEY"* ]]
}

@test "dumps are owner-only, and an existing project directory is made private" {
    mkdir -m 755 "$T/backups/reli"
    umask 022
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$T/backups/reli")" = 700 ]
    [ "$(find "$T/backups/reli" -type f | wc -l)" -eq 3 ]
    [ -z "$(find "$T/backups/reli" -type f ! -perm 600)" ]
}

@test "a pg_dump that hangs is a FAILED backup, and the next project is still backed up and uploaded (#585)" {
    rclone_gdrive
    printf '%s\n' 'ANNIE_DB_URL=postgresql://annie:a@db.example.com:5432/postgres' \
        'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=AGE-SECRET-KEY-1STUB' > "$T/secrets.env"
    export STUB_DUMP_HANGS=annie PG_BACKUP_DUMP_TIMEOUT_S=1 NTFY_TOPIC=t
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: annie backup FAILED — "*"timeout: sending signal TERM"*"pg_dump"* ]]
    [[ "$output" == *"OK: reli backed up"* ]]
    [ -z "$(find "$T/backups/annie" -type f)" ]
    grep -q '^last_run_failed=annie$' "$T/state/db-backup-status"
    [ -f "$T/ntfy-called" ]
    [ "$(grep '^copy ' "$T/rclone.copies")" = "copy $T/backups/reli gdrive:backups/gas-town/reli" ]
}

@test "a psql check that hangs is a FAILED backup that says it timed out (#585)" {
    export PG_BACKUP_QUERY_TIMEOUT_S=1
    for STUB_PSQL_HANGS in server_version information_schema 'count(*)'; do
        export STUB_PSQL_HANGS
        run "$SCRIPT"
        [ "$status" -eq 1 ]
        [[ "$output" == *"ERROR: reli backup FAILED"*"timeout: sending signal TERM"*"psql"* ]]
        [ "$(archives | wc -l)" -eq 0 ]
        grep -q '^last_run_failed=reli$' "$T/state/db-backup-status"
    done
}

@test "an earlier run still going past the limit is reported once, and this run backs up as usual (#585)" {
    export NTFY_TOPIC=t
    mkdir -p "$T/ops/cron"
    printf '#!/usr/bin/env bash\necho $$ > "%s/old.pid"\nsleep 30\n' "$T" > "$T/ops/cron/backup-dbs.sh"
    chmod +x "$T/ops/cron/backup-dbs.sh"
    # The command line cron gives it: the wrapper shell stays, and is not a second run.
    /bin/sh -c "$T/ops/cron/backup-dbs.sh >> $T/old.log 2>&1" 3>&- &
    wrapper=$!
    # Only names the script.
    tail -f --pid="$wrapper" "$T/ops/cron/backup-dbs.sh" > /dev/null 2>&1 3>&- &
    bystander=$!
    sleep 2
    old=$(cat "$T/old.pid")

    run "$SCRIPT"
    [[ ! "$output" =~ still\ running.*[^0-9]$old[^0-9] ]]

    export BACKUP_RUN_LIMIT_S=1
    run "$SCRIPT"
    pkill -P "$old"; wait "$wrapper" || true
    [ "$status" -eq 0 ]
    [[ "$output" =~ still\ running.*[^0-9]$old[^0-9] ]]
    [[ ! "$output" =~ still\ running.*[^0-9]$wrapper[^0-9] ]]
    [[ ! "$output" =~ still\ running.*[^0-9]$bystander[^0-9] ]]
    [[ "$output" == *"OK: reli backed up"* ]]
    # Sent before any backup: without a limit a silent ntfy.sh would stop them all.
    grep -q -- '--max-time' "$T/ntfy-called"
}
