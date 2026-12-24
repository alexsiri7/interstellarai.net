#!/usr/bin/env bats
# Unit tests for ops/cron/lib/pg-backup.sh (URL → libpq env, client/server
# version guard, archive validation).
#
# Run: bunx bats ops/cron/tests/pg-backup.bats

setup() {
    export T="$BATS_TMPDIR/pg-backup-$$"
    mkdir -p "$T/bin"
    CRON_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
    export PATH="$T/bin:$PATH"
    export STUB_ARGV="$T/argv"
    # shellcheck disable=SC1091
    source "$CRON_DIR/lib/pg-backup.sh"
    pg_clear_env
}

teardown() {
    rm -rf "$T"
}

stub_local_pg_dump() {
    cat > "$T/bin/pg_dump" <<STUB
#!/usr/bin/env bash
echo "pg_dump (PostgreSQL) $1"
STUB
    chmod +x "$T/bin/pg_dump"
}

# ── pg_url_to_env ────────────────────────────────────────────────────────────

@test "pg_url_to_env exports host/port/user/password/database" {
    pg_url_to_env "postgresql://alice:s3cret@db.example.com:6543/postgres"
    [ "$PGHOST" = "db.example.com" ]
    [ "$PGPORT" = "6543" ]
    [ "$PGUSER" = "alice" ]
    [ "$PGPASSWORD" = "s3cret" ]
    [ "$PGDATABASE" = "postgres" ]
}

@test "pg_url_to_env percent-decodes user, password and database" {
    pg_url_to_env "postgres://postgres.proj%2Dref:p%40ss%25w%3Ard@h/my%20db"
    [ "$PGUSER" = "postgres.proj-ref" ]
    [ "$PGPASSWORD" = 'p@ss%w:rd' ]
    [ "$PGDATABASE" = "my db" ]
    [ -z "${PGPORT:-}" ]
}

@test "pg_url_to_env keeps backslashes in passwords literal" {
    pg_url_to_env 'postgresql://u:a\nb@h/d'
    [ "$PGPASSWORD" = 'a\nb' ]
}

@test "pg_url_to_env maps sslmode and options query parameters" {
    pg_url_to_env "postgresql://u:p@h:5432/d?sslmode=require&options=-c%20search_path%3Dpublic"
    [ "$PGSSLMODE" = "require" ]
    [ "$PGOPTIONS" = "-c search_path=public" ]
    [ "$PGDATABASE" = "d" ]
}

@test "pg_url_to_env rejects non-postgres URLs and URLs without a host" {
    run pg_url_to_env "mysql://u:p@h/d"
    [ "$status" -eq 1 ]
    run pg_url_to_env "postgresql:///d"
    [ "$status" -eq 1 ]
}

@test "pg_url_to_env never prints the URL or password" {
    run pg_url_to_env "postgresql://u:hunter2@h/d?bogus=1"
    [ "$status" -eq 0 ]
    [[ "$output" != *hunter2* ]]
    [[ "$output" == *"ignoring unsupported URL parameter 'bogus'"* ]]
}

# ── version parsing / client guard ───────────────────────────────────────────

@test "pg_major_of parses pg_dump --version and SHOW server_version output" {
    [ "$(pg_major_of 'pg_dump (PostgreSQL) 17.6')" = "17" ]
    [ "$(pg_major_of '16.15 (Ubuntu 16.15-0ubuntu0.24.04.1)')" = "16" ]
    [ "$(pg_major_of '17.6')" = "17" ]
    run pg_major_of "garbage"
    [ "$status" -eq 1 ]
}

@test "pg_client_major reads the pg_dump first on PATH" {
    stub_local_pg_dump 17.11
    [ "$(pg_client_major)" = "17" ]
}

@test "pg_check_client accepts a pg_dump whose major is >= the server's and prints it" {
    stub_local_pg_dump 17.2
    [ "$(pg_check_client 16)" = "17" ]
    [ "$(pg_check_client 17)" = "17" ]
}

@test "pg_check_client fails loudly when pg_dump is older than the server" {
    stub_local_pg_dump 16.15
    run pg_check_client 17
    [ "$status" -eq 1 ]
    [[ "$output" == *"local pg_dump is v16, server is v17"* ]]
    [[ "$output" == *"upgrade ~/.local/opt/postgresql-17"* ]]
}

@test "pg_check_client fails loudly when there is no pg_dump on PATH at all" {
    PATH="$T/bin" run pg_check_client 17
    [ "$status" -eq 1 ]
    [[ "$output" == *"no pg_dump on PATH"* ]]
    [[ "$output" == *"postgresql-17"* ]]
}

@test "pg_check_client fails when pg_dump --version is unparseable" {
    printf '#!/usr/bin/env bash\necho garbage\n' > "$T/bin/pg_dump"; chmod +x "$T/bin/pg_dump"
    run pg_check_client 17
    [ "$status" -eq 1 ]
    [[ "$output" == *"local pg_dump is v?, server is v17"* ]]
}

# ── pg_validate_archive ──────────────────────────────────────────────────────

@test "pg_validate_archive rejects the 20-byte empty gzip the old script produced" {
    : | gzip > "$T/empty.sql.gz"
    [ "$(stat -c %s "$T/empty.sql.gz")" -le 32 ]
    run pg_validate_archive "$T/empty.sql.gz"
    [ "$status" -eq 1 ]
    [[ "$output" == *"below the 256B minimum"* ]]
}

@test "pg_validate_archive accepts a small but real dump of a new project (#226)" {
    { printf -- '--\n-- PostgreSQL database dump\n--\n\n'
      printf 'SET statement_timeout = 0;\nSET lock_timeout = 0;\nSET client_encoding = %s;\nSET standard_conforming_strings = on;\n' "'UTF8'"
      printf 'CREATE SCHEMA punland;\n\n'
      printf 'CREATE TABLE punland.alembic_version (\n    version_num character varying(32) NOT NULL\n);\n\n'
      printf 'CREATE TABLE punland.conversations (\n    player_id text NOT NULL,\n    "character" text NOT NULL,\n    state jsonb NOT NULL,\n    updated_at timestamp with time zone NOT NULL\n);\n\n'
      printf 'CREATE TABLE punland.saves (\n    player_id text NOT NULL,\n    game jsonb NOT NULL,\n    updated_at timestamp with time zone NOT NULL\n);\n\n'
      printf 'COPY punland.alembic_version (version_num) FROM stdin;\n0001_initial\n\\.\n\n'
      printf -- '--\n-- PostgreSQL database dump complete\n--\n'; } | gzip > "$T/small.sql.gz"
    [ "$(stat -c %s "$T/small.sql.gz")" -lt 1024 ]
    run pg_validate_archive "$T/small.sql.gz"
    [ "$status" -eq 0 ]
    [ "$(pg_archive_count_tables "$T/small.sql.gz" punland.alembic_version)" -eq 1 ]
}

@test "pg_validate_archive rejects a gzip'd pg_dump error message" {
    printf 'pg_dump: error: aborting because of server version mismatch\npg_dump: detail: server version: 17.6; pg_dump version: 16.15\n' \
        | gzip > "$T/err.sql.gz"
    run pg_validate_archive "$T/err.sql.gz"
    [ "$status" -eq 1 ]
}

@test "pg_validate_archive rejects a large archive with no CREATE TABLE" {
    head -c 8000 /dev/urandom | base64 | gzip > "$T/notables.sql.gz"
    [ "$(stat -c %s "$T/notables.sql.gz")" -ge 1024 ]
    run pg_validate_archive "$T/notables.sql.gz"
    [ "$status" -eq 1 ]
    [[ "$output" == *"no CREATE TABLE"* ]]
}

@test "pg_validate_archive rejects a missing file and a corrupt gzip" {
    run pg_validate_archive "$T/nope.sql.gz"
    [ "$status" -eq 1 ]
    head -c 4096 /dev/urandom > "$T/corrupt.sql.gz"
    run pg_validate_archive "$T/corrupt.sql.gz"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not a valid gzip"* ]]
}

@test "pg_validate_archive accepts a real-looking dump larger than the pipe buffer" {
    set -o pipefail   # backup-dbs.sh runs with pipefail; a grep -q here once SIGPIPE'd zcat
    { echo "-- PostgreSQL database dump"; echo "CREATE TABLE public.things ("; echo "    id integer"; echo ");";
      head -c 300000 /dev/urandom | base64; } | gzip > "$T/good.sql.gz"
    run pg_validate_archive "$T/good.sql.gz"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(pg_archive_count_tables "$T/good.sql.gz")" -eq 1 ]
    [ "$(pg_archive_count_tables "$T/good.sql.gz" public.things)" -eq 1 ]
    [ "$(pg_archive_count_tables "$T/good.sql.gz" public.other)" -eq 0 ]
}

# ── time limits ──────────────────────────────────────────────────────────────

@test "a command that ignores TERM at its time limit is killed, and says so (#585)" {
    printf '#!/usr/bin/env bash\ntrap "" TERM\nexec sleep 5\n' | tee "$T/bin/psql" > "$T/bin/pg_dump"
    chmod +x "$T/bin/psql" "$T/bin/pg_dump"
    PG_BACKUP_QUERY_TIMEOUT_S=1 PG_BACKUP_DUMP_TIMEOUT_S=1 PG_BACKUP_KILL_AFTER_S=1
    for cmd in pg_query pg_dump_schema; do
        run "$cmd" x
        [ "$status" -eq 137 ]
        [[ "$output" == *"timeout: sending signal KILL"* ]]
    done
}

# ── PG_BACKUP_PROJECTS ───────────────────────────────────────────────────────

@test "PG_BACKUP_PROJECTS: four fields per entry, unique names, musenmingle and kindred-auth present" {
    local e name url_var schema table extra names=()
    for e in "${PG_BACKUP_PROJECTS[@]}"; do
        IFS='|' read -r name url_var schema table extra <<< "$e"
        [ -n "$name" ] && [ -n "$schema" ] && [ -n "$table" ] && [ -z "$extra" ]
        [[ "$url_var" =~ ^[A-Z]+_DB_URL$ ]]
        names+=("$name")
    done
    [ "$(printf '%s\n' "${names[@]}" | sort | uniq -d)" = "" ]
    [[ " ${PG_BACKUP_PROJECTS[*]} " == *" musenmingle|MUSENMINGLE_DB_URL|events|sources "* ]]
    [[ " ${PG_BACKUP_PROJECTS[*]} " == *" kindred-auth|KINDRED_DB_URL|auth|users "* ]]
    [[ " ${PG_BACKUP_PROJECTS[*]} " == *" kith|KITH_DB_URL|kith|users "* ]]
}
