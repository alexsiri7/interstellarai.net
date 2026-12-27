#!/usr/bin/env bats
# Tests for ops/cron/restore-test.sh: newest encrypted archive per project and
# its decryption (age is a stub; one test uses the real age), age limit,
# recorded-row-count sources (.meta sidecar, db-backup log fallback), the
# Supabase shim + NOT VALID foreign-key rewrite, verification after restore,
# status file, ntfy, and cluster teardown on every path. The server binaries
# (initdb/pg_ctl/psql) are stubs; the last tests use the real PostgreSQL 17
# tree in ~/.local/opt/postgresql-17 when it is installed.
#
# Run: bunx bats ops/cron/tests/restore-test.bats

load age-stub

setup() {
    # Short path on purpose: it becomes the unix-socket directory.
    export T="$BATS_TMPDIR/rt-$$"
    mkdir -p "$T/bin" "$T/backups/reli" "$T/state" "$T/share/extension"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    SCRIPT="$CRON_DIR/restore-test.sh"
    export PG_BIN="$T/bin"
    export PATH="$T/bin:$PATH"
    export BACKUP_ROOT="$T/backups"
    export DB_BACKUP_STATE_DIR="$T/state"
    export DB_BACKUP_LOG="$T/db-backup.log"
    export RESTORE_TEST_TMP_ROOT="$T"
    export ARCHON_CRON_SECRETS="$T/secrets.env"
    # Only reli configured; the others must be reported as skipped.
    only_configured 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres'
    export NTFY_TOPIC=""
    export STUB_ROWS=224
    age_stub "$T/bin"

    printf '#!/usr/bin/env bash\ntouch "%s/ntfy-called"\n' "$T" > "$T/bin/curl"
    printf '#!/usr/bin/env bash\necho "postgres (PostgreSQL) 17.11"\n' > "$T/bin/postgres"

    cat > "$T/bin/initdb" <<'STUB'
#!/usr/bin/env bash
printf '%s ' "$@" >> "$T/initdb.argv"; echo >> "$T/initdb.argv"
while [ $# -gt 0 ]; do [ "$1" = "-D" ] && mkdir -p "$2"; shift; done
[ "${STUB_INITDB_RC:-0}" = 0 ] || echo "initdb: error: could not create directory" >&2
exit "${STUB_INITDB_RC:-0}"
STUB

    cat > "$T/bin/pg_ctl" <<'STUB'
#!/usr/bin/env bash
printf '%s ' "$@" >> "$T/pg_ctl.argv"; echo >> "$T/pg_ctl.argv"
d=""; while [ $# -gt 1 ]; do [ "$1" = "-D" ] && d="$2"; shift; done
case "${!#}" in
    start) [ "${STUB_PGCTL_RC:-0}" = 0 ] && echo 1234 > "$d/postmaster.pid"; exit "${STUB_PGCTL_RC:-0}" ;;
    stop)  rm -f "$d/postmaster.pid"; echo "stop $d" >> "$T/pg_ctl.stops" ;;
esac
STUB

    cat > "$T/bin/psql" <<'STUB'
#!/usr/bin/env bash
printf '%s ' "$@" >> "$T/psql.argv"; echo >> "$T/psql.argv"
q=""; db=""
while [ $# -gt 0 ]; do
    case "$1" in -c) q="$2"; shift ;; -d|-Atd) db="$2"; shift ;; esac
    shift
done
if [ -z "$q" ]; then                     # the restore stream on stdin
    cat > "$T/restored-$db.sql"
    if [ "${STUB_RESTORE_RC:-0}" != 0 ]; then echo 'ERROR:  type "extensions.vector" does not exist' >&2; fi
    exit "${STUB_RESTORE_RC:-0}"
fi
case "$q" in
    "CREATE DATABASE"*|"CREATE ROLE"*) exit 0 ;;
    *information_schema.schemata*) printf '%s\n' "${STUB_SCHEMA_FOUND-1}" ;;
    *to_regclass*) printf '%s\n' "${STUB_TABLE_FOUND-t}" ;;
    *"FROM pg_tables"*) echo 9 ;;
    *"count(*)"*) echo "$STUB_ROWS" ;;
    *) exit 1 ;;
esac
STUB
    chmod +x "$T"/bin/*

    make_archive "reli" "reli-20260919-091701" 224
}

teardown() {
    rm -rf "$T"
}

# make_archive PROJECT BASENAME ROWS [EXTRA_SQL_FILE] — a plausible plain dump
# (> 1 KB compressed, sanity table present) plus its .meta sidecar and its
# stub-encrypted .age; prints the plaintext path. The schema is the
# project's: `reli` for reli, `public` otherwise.
make_archive() {
    local dir="$T/backups/$1" f="$T/backups/$1/$2.sql.gz" s=public
    # reli lives in its own schema of the consolidated project (2026-09-26).
    [ "$1" = reli ] && s=reli
    mkdir -p "$dir"
    { echo "-- PostgreSQL database dump"; echo "CREATE SCHEMA $s;"
      echo "CREATE TABLE $s.things ("; echo "    id integer"; echo ");"
      [ -n "${4:-}" ] && cat "$4"
      head -c 3000 /dev/urandom | base64 | sed 's/^/-- /'; } | gzip > "$f"
    printf 'rows=%s\ntable=%s.things\n' "$3" "$s" > "$f.meta"
    age_stub_seal "$f"
    echo "$f"
}

# make_schema_archive PROJECT BASENAME ROWS SCHEMA.TABLE SQL_FILE — an
# archive of one non-public schema: SQL_FILE is the dump body, padded past
# the 1 KB minimum, plus its .meta sidecar and its stub-encrypted .age.
make_schema_archive() {
    local dir="$T/backups/$1" f="$T/backups/$1/$2.sql.gz"
    mkdir -p "$dir"
    { echo "-- PostgreSQL database dump"; cat "$5"
      head -c 3000 /dev/urandom | base64 | sed 's/^/-- /'; } | gzip > "$f"
    printf 'rows=%s\ntable=%s\n' "$3" "$4" > "$f.meta"
    age_stub_seal "$f"
    echo "$f"
}

# A pg_dump --schema=auth of Supabase Auth, cut down: it brings its own
# auth.users / auth.uid() and FKs inside auth.
auth_dump_sql() {
    cat <<'SQL'
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
CREATE TABLE auth.users (
    id uuid NOT NULL,
    email character varying(255)
);
CREATE TABLE auth.identities (
    id uuid NOT NULL,
    user_id uuid NOT NULL
);
COPY auth.users (id, email) FROM stdin;
00000000-0000-0000-0000-000000000001	a@example.com
00000000-0000-0000-0000-000000000002	b@example.com
\.
ALTER TABLE ONLY auth.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);
ALTER TABLE ONLY auth.identities
    ADD CONSTRAINT identities_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
SQL
}

# A pg_dump --schema=events (Muse & Mingle on the consolidated project).
events_dump_sql() {
    cat <<'SQL'
CREATE SCHEMA events;
CREATE TABLE events.sources (
    id bigint NOT NULL,
    key text NOT NULL
);
CREATE TABLE events.events (
    id uuid DEFAULT gen_random_uuid() NOT NULL
);
COPY events.sources (id, key) FROM stdin;
1	ticketmaster
2	barbican
\.
SQL
}

only_configured() {
    printf '%s\n' "$@" 'BACKUP_AGE_IDENTITY=AGE-SECRET-KEY-1STUB' > "$T/secrets.env"
}

cluster_dirs() { find "$T" -maxdepth 1 -name 'restore-test.*' 2>/dev/null; }

@test "newest archive restores into a socket-only throwaway cluster, matches the recorded count, exits 0" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Throwaway cluster up: $T/restore-test."* ]]
    [[ "$output" == *"OK: reli restored: $T/backups/reli/reli-20260919-091701.sql.gz.age (224 rows in reli.things = backup count, 9 tables in reli,"* ]]
    [[ "$output" == *"SKIP: annie"* ]]
    [[ "$output" == *"Restore test complete (ok: reli; skipped: annie filmduel kindred lachesis musenmingle kith punland kindred-auth gut-tracker)"* ]]
    grep -q -- '-A trust' "$T/initdb.argv"
    grep -q -- "-k $T/restore-test\." "$T/pg_ctl.argv"
    grep -q -- "listen_addresses=''" "$T/pg_ctl.argv"
    grep -q -- '-w ' "$T/pg_ctl.argv"
    grep -q -- "-v ON_ERROR_STOP=1 -h $T/restore-test\..* -d restore_reli" "$T/psql.argv"
    grep -q -- '-c CREATE ROLE authenticated' "$T/psql.argv"
    ! grep -q 'DROP SCHEMA public' "$T/restored-restore_reli.sql"
    grep -q '^CREATE FUNCTION auth.uid()' "$T/restored-restore_reli.sql"
    grep -q '^CREATE TABLE reli.things ($' "$T/restored-restore_reli.sql"
    ! grep -q 'CREATE EXTENSION vector' "$T/restored-restore_reli.sql"
    grep -q '^last_run_status=ok$' "$T/state/restore-test-status"
    grep -q '^last_ok=[1-9]' "$T/state/restore-test-status"
    grep -q "^reli=ok $T/backups/reli/reli-20260919-091701.sql.gz.age rows=224 tables=9 ms=" "$T/state/restore-test-status"
    grep -q '^annie=skipped$' "$T/state/restore-test-status"
    [ ! -f "$T/ntfy-called" ]
    [ -f "$T/pg_ctl.stops" ]
    [ -z "$(cluster_dirs)" ]
}

@test "the newest archive by mtime is the one restored" {
    make_archive reli reli-20260919-061701 200 > /dev/null
    touch -d '4 hours ago' "$T/backups/reli/reli-20260919-061701.sql.gz.age"
    make_archive reli reli-20260918-231701 150 > /dev/null   # older name, newest mtime
    touch "$T/backups/reli/reli-20260918-231701.sql.gz.age"
    touch -d '1 hour ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    export STUB_ROWS=150
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli restored: $T/backups/reli/reli-20260918-231701.sql.gz.age (150 rows"* ]]
}

@test "row count after restore differing from the recorded count fails, ntfys, tears the cluster down" {
    export STUB_ROWS=200 NTFY_TOPIC=t
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli restore FAILED — reli.things has 200 rows after restore, backup recorded 224"* ]]
    [[ "$output" == *"ERROR: restore test FAILED for: reli (ok: none; skipped: annie filmduel kindred lachesis musenmingle kith punland kindred-auth gut-tracker)"* ]]
    grep -q '^last_run_status=failed$' "$T/state/restore-test-status"
    grep -q '^last_run_failed=reli$' "$T/state/restore-test-status"
    grep -q '^last_ok=0$' "$T/state/restore-test-status"
    grep -q '^reli=failed .*200 rows after restore' "$T/state/restore-test-status"
    [ -f "$T/ntfy-called" ]
    [ -f "$T/pg_ctl.stops" ]
    [ -z "$(cluster_dirs)" ]
}

@test "a failed run preserves the previous last_ok" {
    printf 'last_run=1\nlast_run_status=ok\nlast_run_failed=\nlast_ok=1700000000\n' > "$T/state/restore-test-status"
    export STUB_ROWS=200
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '^last_ok=1700000000$' "$T/state/restore-test-status"
}

@test "newest archive older than 6h fails before anything is restored" {
    touch -d '7 hours ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"newest archive $T/backups/reli/reli-20260919-091701.sql.gz.age is 7h old (limit 6h)"* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]
}

@test "a project with a 24h backup interval may be up to 30h old; older fails" {
    export PG_BACKUP_EVERY_HOURS="reli=24"
    touch -d '29 hours ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli restored"* ]]
    touch -d '31 hours ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is 31h old (limit 30h)"* ]]
}

@test "a malformed backup interval fails that project instead of ending the run" {
    export PG_BACKUP_EVERY_HOURS="reli=24h"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"reli restore FAILED — pg_backup_every_hours: reli's interval '24h' in PG_BACKUP_EVERY_HOURS is not a whole number of hours"* ]]
    [[ "$output" == *"restore test FAILED for: reli"* ]]
}

@test "a leading-zero interval is read as decimal, not octal (#318 R1)" {
    export PG_BACKUP_EVERY_HOURS="reli=08"
    touch -d '13 hours ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"value too great for base"* ]]
    [[ "$output" == *"OK: reli restored"* ]]
}

@test "musenmingle's default 24h interval: a 10h-old archive restores (#314)" {
    unset PG_BACKUP_EVERY_HOURS
    only_configured 'MUSENMINGLE_DB_URL=postgresql://u:p@h/d'
    events_dump_sql > "$T/events.sql"
    make_schema_archive musenmingle musenmingle-20260919-091701 2 events.sources "$T/events.sql" > /dev/null
    touch -d '10 hours ago' "$T/backups/musenmingle/musenmingle-20260919-091701.sql.gz.age"
    export STUB_ROWS=2
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: musenmingle restored"* ]]
}

@test "no archive at all fails" {
    rm -rf "$T/backups/reli"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli restore FAILED — no reli-*.sql.gz.age under $T/backups/reli (is backup-dbs.sh encrypting?"* ]]
    grep -q '^reli=failed no-archive' "$T/state/restore-test-status"
}

@test "an archive that fails backup validation (too small) is not restored" {
    printf 'CREATE TABLE reli.things (\n' | gzip > "$T/backups/reli/reli-20260919-091701.sql.gz"
    age_stub_seal "$T/backups/reli/reli-20260919-091701.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"below the 256B minimum"* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]
}

@test "without a .meta sidecar the count comes from the db-backup log line for that archive" {
    rm "$T/backups/reli/reli-20260919-091701.sql.gz.meta"
    {
        echo "[db-backup] 2026-09-19 06:17:11 OK: reli backed up: $T/backups/reli/reli-20260919-061701.sql.gz (16K, 21 rows in reli.things, pg_dump v17 from /x/pg_dump, server v17)"
        echo "[db-backup] 2026-09-19 09:17:11 OK: reli backed up: $T/backups/reli/reli-20260919-091701.sql.gz (16K, 224 rows in reli.things, pg_dump v17 from /x/pg_dump, server v17), encrypted to $T/backups/reli/reli-20260919-091701.sql.gz.age"
    } > "$T/db-backup.log"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"224 rows in reli.things = backup count"* ]]
}

@test "no .meta and no log line for the archive fails (never guesses a count)" {
    rm "$T/backups/reli/reli-20260919-091701.sql.gz.meta"
    echo "[db-backup] OK: reli backed up: $T/backups/reli/reli-20260919-061701.sql.gz (16K, 21 rows in reli.things, x)" > "$T/db-backup.log"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no recorded row count: $T/backups/reli/reli-20260919-091701.sql.gz.meta missing and no OK line for the archive in $T/db-backup.log"* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]
}

@test ".meta naming a different table than the project's sanity table fails" {
    printf 'rows=224\ntable=reli.other\n' > "$T/backups/reli/reli-20260919-091701.sql.gz.meta"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"records table reli.other, expected reli.things"* ]]
}

@test "psql aborting on the archive (ON_ERROR_STOP) is a failure with the first error quoted" {
    export STUB_RESTORE_RC=3
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *'psql -v ON_ERROR_STOP=1 aborted: ERROR:  type "extensions.vector" does not exist'* ]]
    [ -f "$T/pg_ctl.stops" ]
    [ -z "$(cluster_dirs)" ]
}

@test "sanity table missing after the restore fails even when psql succeeded" {
    export STUB_TABLE_FOUND=f
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"table reli.things missing after restore"* ]]
}

@test "foreign keys into the stub auth schema are added NOT VALID and counted; in-schema ones untouched" {
    cat > "$T/extra.sql" <<'SQL'
ALTER TABLE ONLY reli.entries
    ADD CONSTRAINT entries_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE ONLY reli.entries
    ADD CONSTRAINT entries_thing_id_fkey FOREIGN KEY (thing_id) REFERENCES reli.things(id);
SQL
    make_archive reli reli-20260919-091701 224 "$T/extra.sql" > /dev/null
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *", 1 foreign keys into auth/extensions added NOT VALID)"* ]]
    grep -q '^    ADD CONSTRAINT entries_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;$' "$T/restored-restore_reli.sql"
    grep -q '^    ADD CONSTRAINT entries_thing_id_fkey FOREIGN KEY (thing_id) REFERENCES reli.things(id);$' "$T/restored-restore_reli.sql"
}

@test "an archive using extensions.vector needs pgvector: fails when absent, creates the extension when present" {
    echo "CREATE TABLE reli.e (embedding extensions.vector(1536));" > "$T/extra.sql"
    make_archive reli reli-20260919-091701 224 "$T/extra.sql" > /dev/null
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"uses extensions.vector but pgvector is not installed in $T/bin/.."* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]

    touch "$T/share/extension/vector.control"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^CREATE EXTENSION vector SCHEMA extensions;$' "$T/restored-restore_reli.sql"
}

@test "an auth-schema archive (kindred-auth) restores without the auth stub, into a hyphen-free database, FKs inside auth untouched" {
    only_configured 'KINDRED_DB_URL=postgresql://u:p@h/d'
    auth_dump_sql > "$T/auth.sql"
    make_schema_archive kindred-auth kindred-auth-20260919-091701 2 auth.users "$T/auth.sql" > /dev/null
    make_archive kindred kindred-20260919-091701 224 > /dev/null
    sed -i 's/^table=public.things$/table=public.entries/' "$T/backups/kindred/kindred-20260919-091701.sql.gz.meta"
    export STUB_ROWS=2
    run "$SCRIPT"
    [[ "$output" == *"OK: kindred-auth restored: $T/backups/kindred-auth/kindred-auth-20260919-091701.sql.gz.age (2 rows in auth.users = backup count, 9 tables in auth, "*"ms)"* ]]
    [[ "$output" != *"kindred-auth restored:"*"NOT VALID"* ]]
    grep -q -- '-d restore_kindred_auth' "$T/psql.argv"
    f="$T/restored-restore_kindred_auth.sql"
    [ -f "$f" ]
    # The archive's own CREATE SCHEMA auth / auth.users / auth.uid() are the only ones.
    [ "$(grep -c '^CREATE SCHEMA auth;$' "$f")" -eq 1 ]
    [ "$(grep -c '^CREATE TABLE auth.users ' "$f")" -eq 1 ]
    [ "$(grep -c '^CREATE FUNCTION auth.uid()' "$f")" -eq 1 ]
    ! grep -q 'DROP SCHEMA public' "$f"
    grep -q '^CREATE SCHEMA extensions;$' "$f"
    grep -q '^    ADD CONSTRAINT identities_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;$' "$f"
    # kindred's public archive still gets the full shim.
    grep -q '^DROP SCHEMA public CASCADE;$' "$T/restored-restore_kindred.sql"
    grep -q '^CREATE TABLE auth.users (id uuid PRIMARY KEY);$' "$T/restored-restore_kindred.sql"
}

@test "a non-public schema archive (musenmingle/events) keeps public and gets the auth stub" {
    only_configured 'MUSENMINGLE_DB_URL=postgresql://u:p@h/d'
    events_dump_sql > "$T/events.sql"
    make_schema_archive musenmingle musenmingle-20260919-091701 2 events.sources "$T/events.sql" > /dev/null
    export STUB_ROWS=2
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: musenmingle restored: $T/backups/musenmingle/musenmingle-20260919-091701.sql.gz.age (2 rows in events.sources = backup count, 9 tables in events,"* ]]
    [[ "$output" == *"Restore test complete (ok: musenmingle; skipped: annie reli filmduel kindred lachesis kith punland kindred-auth gut-tracker)"* ]]
    f="$T/restored-restore_musenmingle.sql"
    ! grep -q 'DROP SCHEMA public' "$f"
    grep -q '^CREATE FUNCTION auth.uid()' "$f"
    grep -q '^CREATE TABLE events.sources ($' "$f"
}

@test "missing server binaries fail every project loud and name the README" {
    rm "$T/bin/initdb"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: $T/bin/initdb missing"* ]]
    [[ "$output" == *"ERROR: restore test FAILED for: annie,reli,filmduel,kindred,lachesis,musenmingle,kith,punland,kindred-auth,gut-tracker"* ]]
    grep -q '^reli=failed cluster-not-started$' "$T/state/restore-test-status"
    grep -q '^last_run_status=failed$' "$T/state/restore-test-status"
}

@test "pg_ctl failing to start fails every project and removes the temp dir" {
    export STUB_PGCTL_RC=1
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: pg_ctl start failed"* ]]
    [ -z "$(cluster_dirs)" ]
}

@test "only an encrypted archive counts: a newer plaintext-only archive is not restored" {
    make_archive reli reli-20260919-121701 99 > /dev/null
    rm "$T/backups/reli/reli-20260919-121701.sql.gz.age"
    touch -d '1 hour ago' "$T/backups/reli/reli-20260919-091701.sql.gz.age"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli restored: $T/backups/reli/reli-20260919-091701.sql.gz.age (224 rows"* ]]
}

@test "the restore reads the decrypted .age, not the local plaintext beside it" {
    printf 'not a gzip\n' > "$T/backups/reli/reli-20260919-091701.sql.gz"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^CREATE TABLE reli.things ($' "$T/restored-restore_reli.sql"
}

@test "BACKUP_AGE_IDENTITY missing fails the project before anything is restored" {
    echo 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli restore FAILED — BACKUP_AGE_IDENTITY is not set in Doppler factory/prd"* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]
    [ -z "$(cluster_dirs)" ]
}

@test "age not installed: the specific diagnosis is reported (#444 R2)" {
    rm "$T/bin/age" "$T/bin/age-keygen"
    age_hide
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR: reli restore FAILED — age is not installed (sudo apt-get install age)"* ]]
    [ ! -f "$T/restored-restore_reli.sql" ]
    [ -z "$(cluster_dirs)" ]
}

@test "an archive the identity cannot decrypt fails with age's reason, the key never shown" {
    printf '%s\n' 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres' \
        'BACKUP_AGE_IDENTITY=SOME-OTHER-KEY' > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot decrypt $T/backups/reli/reli-20260919-091701.sql.gz.age: age: error: no identity matched any of the recipients"* ]]
    [[ "$output" != *"SOME-OTHER-KEY"* ]]
    run grep -q 'SOME-OTHER-KEY' "$T/state/restore-test-status"
    [ "$status" -ne 0 ]
    [ ! -f "$T/restored-restore_reli.sql" ]
}

# ── leftovers of a killed run ───────────────────────────────────────────────

# killed_run NAME PID — the directory a SIGKILLed run leaves.
killed_run() {
    mkdir -p "$T/$1/data"
    echo secret > "$T/$1/reli.sql.gz.AAAAAA"
    echo "$2" > "$T/$1/data/postmaster.pid"
    touch -d '1 hour ago' "$T/$1"
}

@test "a killed run's directory is removed and its surviving server stopped" {
    mkdir -p "$T/restore-test.KILLED/data"
    ( cd "$T/restore-test.KILLED/data" && exec sleep 60 ) 3>&- &
    server=$!
    killed_run restore-test.KILLED "$server"
    until [ "/proc/$server/cwd" -ef "$T/restore-test.KILLED/data" ]; do sleep 0.05; done
    run "$SCRIPT"
    kill "$server"
    [ "$status" -eq 0 ]
    [ ! -e "$T/restore-test.KILLED" ]
    grep -q "^stop $T/restore-test.KILLED/data$" "$T/pg_ctl.stops"
}

@test "a killed run's pid now held by another process is not signalled" {
    killed_run restore-test.KILLED "$$"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$T/restore-test.KILLED" ]
    [ "$(grep -c KILLED "$T/pg_ctl.stops")" -eq 0 ]
}

@test "a restore test still running keeps its directory; once SIGKILLed the next run removes it" {
    # The live run blocks inside its restore. Its server outlives it.
    mv "$T/bin/psql" "$T/bin/psql.stub"
    printf '#!/usr/bin/env bash\necho $$ > "$T/psql.pid"\nexec sleep 60\n' > "$T/bin/psql"
    mv "$T/bin/pg_ctl" "$T/bin/pg_ctl.stub"
    cat > "$T/bin/pg_ctl" <<'STUB'
#!/usr/bin/env bash
[ "${!#}" != start ] || { sleep 60 > /dev/null 2>&1 3>&- & echo $! > "$T/server.pid"; }
exec "$T/bin/pg_ctl.stub" "$@"
STUB
    chmod +x "$T/bin/psql" "$T/bin/pg_ctl"
    "$SCRIPT" > /dev/null 2>&1 3>&- &
    live=$!
    until [ -s "$T/psql.pid" ]; do sleep 0.05; done
    dir=$(cluster_dirs)
    touch -d '1 hour ago' "$dir"
    mv "$T/bin/psql.stub" "$T/bin/psql"
    mv "$T/bin/pg_ctl.stub" "$T/bin/pg_ctl"

    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir" ]

    kill -9 "$live" "$(cat "$T/psql.pid")"
    wait "$live" || true
    run "$SCRIPT"
    kill "$(cat "$T/server.pid")"
    [ "$status" -eq 0 ]
    [ ! -e "$dir" ]
}

# ── real binaries ───────────────────────────────────────────────────────────

REAL_PG_BIN="$HOME/.local/opt/postgresql-17/bin"

real_setup() {
    [ -x "$REAL_PG_BIN/initdb" ] || skip "no PostgreSQL 17 server tree at $REAL_PG_BIN"
    export PG_BIN="$REAL_PG_BIN"
    rm -f "$T/bin/initdb" "$T/bin/pg_ctl" "$T/bin/psql" "$T/bin/postgres"
    cat > "$T/real.sql" <<'SQL'
CREATE TABLE reli.owners (
    id uuid NOT NULL
);
INSERT INTO reli.things VALUES (1), (2), (3);
ALTER TABLE ONLY reli.owners
    ADD CONSTRAINT owners_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE reli.owners ENABLE ROW LEVEL SECURITY;
CREATE POLICY "owners select" ON reli.owners FOR SELECT TO authenticated USING ((auth.uid() = id));
SQL
    make_archive reli reli-20260919-091701 3 "$T/real.sql" > /dev/null
}

@test "real cluster: a generated archive restores, the count matches, nothing is left behind" {
    real_setup
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Throwaway cluster up: $T/restore-test."*"postgres (PostgreSQL) 17"* ]]
    [[ "$output" == *"OK: reli restored: "*"(3 rows in reli.things = backup count, 2 tables in reli, "*"ms, 1 foreign keys into auth/extensions added NOT VALID)"* ]]
    grep -q '^last_run_status=ok$' "$T/state/restore-test-status"
    [ -z "$(cluster_dirs)" ]
    ! pgrep -f "postgres.*-k $T/restore-test" > /dev/null
}

@test "real cluster: a recorded count the restore does not reproduce fails" {
    real_setup
    printf 'rows=4\ntable=reli.things\n' > "$T/backups/reli/reli-20260919-091701.sql.gz.meta"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"reli.things has 3 rows after restore, backup recorded 4"* ]]
    [ -z "$(cluster_dirs)" ]
}

@test "real cluster: an auth-schema archive (kindred-auth) restores with its own auth.users and internal FKs" {
    real_setup
    only_configured 'KINDRED_DB_URL=postgresql://u:p@h/d'
    auth_dump_sql > "$T/auth.sql"
    make_schema_archive kindred-auth kindred-auth-20260919-091701 2 auth.users "$T/auth.sql" > /dev/null
    run "$SCRIPT"
    echo "$output"
    # KINDRED_DB_URL also configures `kindred` (public) and `gut-tracker`, which have
    # no archive here and fail; only kindred-auth is under test.
    [[ "$output" == *"ERROR: restore test FAILED for: kindred,gut-tracker (ok: kindred-auth;"* ]]
    [[ "$output" == *"OK: kindred-auth restored: "*"(2 rows in auth.users = backup count, 2 tables in auth, "*"ms)"* ]]
    [ -z "$(cluster_dirs)" ]
}

@test "real cluster: a non-public schema archive (musenmingle/events) restores" {
    real_setup
    only_configured 'MUSENMINGLE_DB_URL=postgresql://u:p@h/d'
    events_dump_sql > "$T/events.sql"
    make_schema_archive musenmingle musenmingle-20260919-091701 2 events.sources "$T/events.sql" > /dev/null
    run "$SCRIPT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: musenmingle restored: "*"(2 rows in events.sources = backup count, 2 tables in events, "*"ms)"* ]]
    [ -z "$(cluster_dirs)" ]
}

@test "real age: an archive encrypted to the identity in secrets decrypts and is restored" {
    rm "$T/bin/age" "$T/bin/age-keygen"; hash -r
    command -v age >/dev/null && command -v age-keygen >/dev/null || skip "age not installed"
    age-keygen -o "$T/identity" 2>/dev/null
    f="$T/backups/reli/reli-20260919-091701.sql.gz"
    age -r "$(age-keygen -y "$T/identity")" -o "$f.age" "$f"
    { echo 'RELI_DB_URL=postgresql://alice:p%40ss@db.example.com:5432/postgres'
      printf "BACKUP_AGE_IDENTITY='%s'\n" "$(cat "$T/identity")"; } > "$T/secrets.env"
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK: reli restored: $f.age (224 rows"* ]]
    grep -q '^CREATE TABLE reli.things ($' "$T/restored-restore_reli.sql"
    [[ "$output" != *"AGE-SECRET-KEY"* ]]
    [ -z "$(cluster_dirs)" ]
}
