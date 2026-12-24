#!/usr/bin/env bash
# Helpers for ops/cron/backup-dbs.sh and ops/cron/restore-test.sh. Sourced,
# never executed.
#
# The helpers never print a connection URL or password. Credentials travel
# to pg_dump/psql through the libpq PG* environment (PGHOST, PGUSER,
# PGPASSWORD, ...) so they never show up in `ps`.
#
# pg_dump/psql are whatever is first on PATH. backup-dbs.sh puts
# ~/.local/bin first, where a user-level PostgreSQL 17 client lives
# (~/.local/opt/postgresql-17, see ops/cron/README.md). No docker.
#
# Tunables (override from the environment before sourcing):
#   PG_BACKUP_MIN_BYTES  smallest compressed archive accepted as a backup
#   PG_BACKUP_DUMP_TIMEOUT_S, PG_BACKUP_QUERY_TIMEOUT_S
#                        seconds one pg_dump / one psql check may take
#
# The byte floor only catches the ~20-byte gzip of a dump that produced
# nothing. Whether a dump is real is decided by its content: a CREATE TABLE,
# the project's sanity table, and a row count of it. The floor was 1024 until
# 2026-10-27; a new project's valid but nearly empty dump (punland: three
# tables, one row, ~955 bytes) failed every run below it (interstellarai.net#226).

: "${PG_BACKUP_MIN_BYTES:=256}"

# A pg_dump on a connection that stopped answering waited 34 hours and held up
# the host's reboot (interstellarai.net#585). The largest dump is ~70 MB, so 15
# minutes is far above a healthy one, and even a run in which every project
# hits its limits ends before the next 3-hourly run starts.
: "${PG_BACKUP_DUMP_TIMEOUT_S:=900}"
: "${PG_BACKUP_QUERY_TIMEOUT_S:=60}"

# Passed as pg_dump's/psql's -d: libpq has no environment variable for the
# keepalives, and the system default sends the first one after two hours. The
# host, credentials and database still come from the PG* environment.
PG_KEEPALIVES="keepalives=1 keepalives_idle=60 keepalives_interval=15 keepalives_count=4"

# The backed-up projects, shared by backup-dbs.sh (dump + verify) and
# restore-test.sh (restore the archive somewhere else and re-verify):
#   project | URL variable | schema | sanity table (quoted as SQL needs it)
# Each entry dumps exactly one schema (pg_dump --schema=<schema>) through the
# URL in Doppler factory/prd (lib/secrets.sh). backup-dbs.sh verifies the schema
# exists on the server at runtime, so a line pointing at the wrong schema
# fails loudly instead of silently producing an empty dump.
#
# Database consolidation (2026-09): the apps are moving one at a time into
# Kindred's Supabase project, each in its own schema reached through its own
# role's URL. Until an app moves, its line keeps pointing at its old project
# (`public` schema). When an app moves, its line changes to
#   <app>|<APP>_DB_URL|<app>|<table>
# and Doppler's <APP>_DB_URL is switched to the new role's URL, in the
# same step. Lachesis moved (2026-09-26) into schema `lachesis`, reached
# through role `lachesis`; FilmDuel moved the same day into schema `filmduel`
# (role `filmduel`), Word Coach Annie into schema `annie` (role `annie`), and
# Reli into schema `reli` (role `reli`). Muse & Mingle (formerly Thaleia; role
# `musenmingle`) was born there (schema
# `events`). Kith was born there too (2026-10-18): schema `kith`, role
# `kith_app`, KITH_DB_URL = that role on the session pooler.
# Punland was born there (2026-10-24): schema `punland`, role `punland`,
# PUNLAND_DB_URL = that role on the session pooler (NEW_PUNLAND_DB_URL_SESSION in
# ~/.config/archon-cron/consolidated-db.env). The schema stays empty until
# punland#10 (autosave) creates tables, so leave PUNLAND_DB_URL unset until then
# (the line SKIPs); switch the sanity table to the save table if #10 uses no Alembic.
# `kindred-auth` backs up the Supabase Auth users of that project (schema
# `auth`), which a `--schema=public` dump never contains.
# shellcheck disable=SC2034  # consumed by the sourcing scripts
PG_BACKUP_PROJECTS=(
    'annie|ANNIE_DB_URL|annie|"Project"'
    'reli|RELI_DB_URL|reli|things'
    'filmduel|FILMDUEL_DB_URL|filmduel|users'
    'kindred|KINDRED_DB_URL|public|entries'
    'lachesis|LACHESIS_DB_URL|lachesis|lachesis_backlog'
    'musenmingle|MUSENMINGLE_DB_URL|events|sources'
    'kith|KITH_DB_URL|kith|users'
    'punland|PUNLAND_DB_URL|punland|alembic_version'
    'kindred-auth|KINDRED_DB_URL|auth|users'
)

# Egress budget. Supabase's free plan allows 5.5 GB of egress a month and every
# dump counts against it. Musenmingle's schema (thumbnails and embeddings,
# ~70 MB a dump) taken every 3h was ~0.5 GB a day and blew the quota in
# November 2026. Projects listed here back up once a day; the rest every run.
# Format: "name=hours name=hours". restore-test.sh widens its archive-age
# limit for these projects by the same interval (interstellarai.net#314).
: "${PG_BACKUP_EVERY_HOURS=musenmingle=24}"

# pg_backup_every_hours NAME → prints NAME's PG_BACKUP_EVERY_HOURS interval,
# nothing when it backs up every run. Fails when the interval is not a whole
# number of hours: callers do arithmetic on it, and a bad operand makes bash
# abandon the rest of the run while still exiting 0.
pg_backup_every_hours() {
    local name="$1" pair every=""
    for pair in $PG_BACKUP_EVERY_HOURS; do
        [ "${pair%%=*}" = "$name" ] && every="${pair#*=}"
    done
    case "$every" in
        *[!0-9]*) echo "pg_backup_every_hours: $name's interval '$every' in PG_BACKUP_EVERY_HOURS is not a whole number of hours" >&2; return 1 ;;
    esac
    # Base 10: bash arithmetic reads a leading zero as octal, so '08' would end the run.
    [ -z "$every" ] || every=$((10#$every))
    printf '%s' "$every"
}

# pg_backup_url_vars — the URL variable names PG_BACKUP_PROJECTS reads, once each.
pg_backup_url_vars() {
    printf '%s\n' "${PG_BACKUP_PROJECTS[@]}" | cut -d'|' -f2 | sort -u
}

# pg_url_percent_decode STRING → prints STRING with %XX sequences decoded.
pg_url_percent_decode() {
    local s="$1"
    s="${s//\\/\\\\}"     # keep literal backslashes literal through printf %b
    s="${s//%/\\x}"
    printf '%b' "$s"
}

# pg_url_to_env URL
# Parses postgres://[user[:pass]@]host[:port][/db][?k=v&...] and exports the
# matching libpq variables (PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE and
# PGSSLMODE / PGOPTIONS / PGAPPNAME from the query string). Returns 1 on a
# URL it cannot parse. Never echoes the URL.
pg_url_to_env() {
    local url="$1" rest auth hostport query="" user="" pass="" host port="" db=""
    case "$url" in
        postgresql://*|postgres://*) rest="${url#*://}" ;;
        *) echo "pg_url_to_env: not a postgresql:// URL" >&2; return 1 ;;
    esac
    if [[ "$rest" == *\?* ]]; then query="${rest#*\?}"; rest="${rest%%\?*}"; fi
    if [[ "$rest" == *@* ]]; then auth="${rest%@*}"; rest="${rest##*@}"; else auth=""; fi
    if [[ "$rest" == */* ]]; then db="${rest#*/}"; hostport="${rest%%/*}"; else hostport="$rest"; fi
    if [[ "$auth" == *:* ]]; then user="${auth%%:*}"; pass="${auth#*:}"; else user="$auth"; fi
    if [[ "$hostport" == \[*\]* ]]; then            # [ipv6]:port
        host="${hostport%%]*}"; host="${host#[}"
        [[ "$hostport" == *]:* ]] && port="${hostport##*:}"
    elif [[ "$hostport" == *:* ]]; then
        host="${hostport%%:*}"; port="${hostport##*:}"
    else
        host="$hostport"
    fi
    if [ -z "$host" ]; then echo "pg_url_to_env: URL has no host" >&2; return 1; fi

    unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSSLMODE PGOPTIONS PGAPPNAME
    export PGHOST="$host"
    [ -n "$port" ] && export PGPORT="$port"
    [ -n "$user" ] && export PGUSER="$(pg_url_percent_decode "$user")"
    [ -n "$pass" ] && export PGPASSWORD="$(pg_url_percent_decode "$pass")"
    [ -n "$db" ] && export PGDATABASE="$(pg_url_percent_decode "$db")"

    local kv k v
    IFS='&' read -r -a _pg_kvs <<< "$query"
    for kv in "${_pg_kvs[@]}"; do
        [ -z "$kv" ] && continue
        k="${kv%%=*}"; v="$(pg_url_percent_decode "${kv#*=}")"
        case "$k" in
            sslmode) export PGSSLMODE="$v" ;;
            options) export PGOPTIONS="$v" ;;
            application_name) export PGAPPNAME="$v" ;;
            *) echo "pg_url_to_env: ignoring unsupported URL parameter '$k'" >&2 ;;
        esac
    done
    return 0
}

# pg_clear_env — drop the credentials from the environment again.
pg_clear_env() { unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSSLMODE PGOPTIONS PGAPPNAME; }

# pg_major_of "pg_dump (PostgreSQL) 17.6" → 17 ; "16.15 (Ubuntu ...)" → 16
pg_major_of() {
    local s="$1"
    s="${s#*(PostgreSQL) }"
    s="${s%%.*}"
    s="${s%% *}"
    [[ "$s" =~ ^[0-9]+$ ]] && printf '%s' "$s" && return 0
    return 1
}

# pg_client_major — major version of the pg_dump found on PATH.
pg_client_major() {
    local out
    out=$(pg_dump --version 2>/dev/null) || return 1
    pg_major_of "$out"
}

# pg_limited SECONDS COMMAND... → COMMAND's exit status, or 124 with a line on
# stderr when SECONDS ran out. The KILL is needed: on TERM pg_dump first asks
# the server to cancel, which can hang like the dump did. After a KILL timeout
# exits 137, as it does for a command something else killed, so the clock
# decides which it was.
pg_limited() {
    local limit="$1" start=$SECONDS rc=0
    shift
    timeout -k 10 "$limit" "$@" || rc=$?
    if [ "$rc" -ne 0 ] && [ $(( SECONDS - start )) -ge "$limit" ]; then
        echo "$1 timed out after ${limit}s" >&2
        return 124
    fi
    return "$rc"
}

# pg_query SQL → the bare result of SQL on the server the PG* env points at.
pg_query() {
    pg_limited "$PG_BACKUP_QUERY_TIMEOUT_S" psql -X -Atq -d "$PG_KEEPALIVES" -c "$1"
}

# pg_dump_schema SCHEMA → SCHEMA as SQL on stdout, 124 when it timed out.
pg_dump_schema() {
    pg_limited "$PG_BACKUP_DUMP_TIMEOUT_S" pg_dump -d "$PG_KEEPALIVES" --no-owner --no-acl --schema="$1"
}

# pg_server_major — major version of the server the PG* env points at.
# Any psql can ask the version, so the system one is fine here.
pg_server_major() {
    local out
    command -v psql >/dev/null 2>&1 || return 1
    out=$(pg_query "SHOW server_version") || return 1
    pg_major_of "$out"
}

# pg_check_client SERVER_MAJOR → prints the pg_dump major version when the
# pg_dump on PATH is at least as new as the server; otherwise fails with a
# reason on stderr. pg_dump aborts on any server newer than itself, and that
# abort used to become a 20-byte empty archive (#64) — so refuse up front.
pg_check_client() {
    local server_major="$1" m
    if ! command -v pg_dump >/dev/null 2>&1; then
        echo "pg_check_client: no pg_dump on PATH — install the PostgreSQL client into ~/.local/opt/postgresql-17 (see ops/cron/README.md)" >&2
        return 1
    fi
    m=$(pg_client_major) || m=""
    if [ -n "$m" ] && [ "$m" -ge "$server_major" ]; then printf '%s' "$m"; return 0; fi
    echo "pg_check_client: local pg_dump is v${m:-?}, server is v$server_major (pg_dump refuses older clients) — upgrade ~/.local/opt/postgresql-17 (see ops/cron/README.md)" >&2
    return 1
}

# pg_validate_archive FILE → 0 when FILE looks like a real pg_dump archive:
# at least PG_BACKUP_MIN_BYTES compressed and containing a CREATE TABLE.
# Prints the reason on stdout when it rejects.
pg_validate_archive() {
    local f="$1" size
    if [ ! -s "$f" ]; then echo "archive missing or zero bytes"; return 1; fi
    size=$(stat -c %s "$f")
    if [ "$size" -lt "$PG_BACKUP_MIN_BYTES" ]; then
        echo "archive is ${size}B, below the ${PG_BACKUP_MIN_BYTES}B minimum (empty dump)"; return 1
    fi
    if ! gzip -t "$f" 2>/dev/null; then echo "archive is not a valid gzip stream"; return 1; fi
    if [ "$(pg_archive_count_tables "$f")" -lt 1 ]; then
        echo "archive contains no CREATE TABLE statement"; return 1
    fi
    return 0
}

# pg_archive_count_tables FILE [SCHEMA.TABLE] → number of CREATE TABLE
# statements in the gzip'd dump (for the one table when given). Uses grep -c
# rather than grep -q: with pipefail, -q closing the pipe early makes zcat
# fail with SIGPIPE on any dump larger than the pipe buffer.
pg_archive_count_tables() {
    local f="$1" name="${2:-}" n
    if [ -n "$name" ]; then
        n=$(zcat "$f" | grep -c "^CREATE TABLE ${name} (" || true)
    else
        n=$(zcat "$f" | grep -c '^CREATE TABLE ' || true)
    fi
    printf '%s' "${n:-0}"
}
