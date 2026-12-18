#!/usr/bin/env bash
# tests/age-stub.bash — fake `age` and `age-keygen` for the backup suites, so
# they run where age is not installed. Load with `load age-stub`, then
# `age_stub <bindir>` and put <bindir> first on PATH. Tests that prove the
# real crypto remove both stubs and use the installed binaries.
#
# An "identity" is any stdin with a line starting AGE-SECRET-KEY-; its
# recipient is always age1stubrecipient. `age -r R -o OUT IN` writes a header
# line followed by IN's bytes (with AGE_STUB_FAIL set it fails and writes
# nothing; with AGE_STUB_EMPTY set it exits 0 but writes an empty OUT, as a
# real `age` can on a tool outage); `age -d -i - -o OUT IN` writes IN minus
# that header line. Every age call appends its argv to $AGE_STUB_ARGV.

age_stub() {
    mkdir -p "$1"
    cat > "$1/age-keygen" <<'STUB'
#!/usr/bin/env bash
if [ "$*" = "-y -" ] && grep -q '^AGE-SECRET-KEY-'; then
    echo age1stubrecipient; exit 0
fi
echo "age-keygen: error: failed to parse input" >&2
exit 1
STUB
    cat > "$1/age" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AGE_STUB_ARGV:-/dev/null}"
decrypt="" out="" in=""
while [ $# -gt 0 ]; do
    case "$1" in
        -d) decrypt=1 ;;
        -r|-i) shift ;;
        -o) out="$2"; shift ;;
        *) in="$1" ;;
    esac
    shift
done
if [ -n "$decrypt" ]; then
    if ! grep -q '^AGE-SECRET-KEY-'; then
        echo "age: error: no identity matched any of the recipients" >&2; exit 1
    fi
    tail -n +2 "$in" > "$out"
    exit 0
fi
if [ -n "${AGE_STUB_FAIL:-}" ]; then
    echo "age: error: stub failure" >&2; exit 1
fi
if [ -n "${AGE_STUB_EMPTY:-}" ]; then
    : > "$out"; exit 0
fi
{ echo age-encryption.org/v1; cat "$in"; } > "$out"
STUB
    chmod +x "$1/age" "$1/age-keygen"
}

# age_stub_seal FILE — FILE.age encrypted by the stub `age` (so age_stub's
# bindir must be on PATH), with FILE's mtime: an archive backup-dbs.sh would
# have encrypted.
age_stub_seal() {
    age -r age1stubrecipient -o "$1.age" "$1"
    touch -r "$1" "$1.age"
}

# age_hide — rewrite $PATH so neither `age` nor `age-keygen` resolves at all,
# even where the real binaries are installed system-wide (CI apt-installs
# age). Any PATH directory holding either name is replaced by a symlink
# mirror of its other entries, so the rest of PATH still works. Tests proving
# the "age is not installed" diagnosis call this after removing any stub.
age_hide() {
    local dir shadow entry base newpath=
    local IFS=:
    for dir in $PATH; do
        if [ -e "$dir/age" ] || [ -e "$dir/age-keygen" ]; then
            shadow="$(mktemp -d "${BATS_TMPDIR:-${TMPDIR:-/tmp}}/age-hidden-XXXXXX")"
            for entry in "$dir"/*; do
                base="${entry##*/}"
                [ "$base" = age ] && continue
                [ "$base" = age-keygen ] && continue
                [ -e "$entry" ] && ln -s "$entry" "$shadow/$base"
            done
            dir="$shadow"
        fi
        newpath="${newpath:+$newpath:}$dir"
    done
    PATH="$newpath"
    hash -r
}
