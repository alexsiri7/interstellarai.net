#!/usr/bin/env bats
# ops/cron/onboard-projects.sh (#572): the real script and libs, with Lachesis,
# gh, git, sudo and curl stubbed. $T/calls records what reached them.
#
# Run: bunx bats ops/cron/tests/onboard-projects.bats

setup() {
    T="$BATS_TEST_TMPDIR"
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/onboard-projects.sh"
    CALLS="$T/calls"; : > "$CALLS"
    export T CALLS HOME="$T/home" BASE_DIR="$T/base" ARCHON_RUN_AS=archon NTFY_TOPIC=test
    export ARCHON_PROJECTS_FILE="$T/config/projects" ARCHON_GATE_FILE="$T/gate" ONBOARD_STATE_DIR="$T/state"
    export ARCHON_PROJECT_ADD=project-add LACHESIS_CALL_CMD="$T/bin/lachesis"
    mkdir -p "$HOME" "$BASE_DIR" "$T/bin" "$T/config" "$T/fail"
    # every seed project is registered; the active ones are set up already
    : > "$T/registered"; : > "$ARCHON_GATE_FILE"
    local name state
    while read -r name state; do
        echo "alexsiri7/$name" >> "$T/registered"
        [ -n "$state" ] || listed_and_set_up "$name"
    done < <(grep -v '^#' "$BATS_TEST_DIRNAME/../archon-projects.seed")

    stub lachesis '[ ! -e "$T/fail/lachesis" ] || exit 2
jq -Rn "[inputs | {repo_name: .}]" "$T/registered"'
    # $T/github: "<asked owner/repo> <full_name> <fork>"; alexsiri7/* exists unless listed otherwise
    : > "$T/github"
    stub gh 'echo "gh $*" >> "$CALLS"
r="${2#repos/}"; row=$(grep -i "^$r " "$T/github" | tail -n 1)
if [ -z "$row" ]; then case "$r" in alexsiri7/*) row="$r $r false" ;; esac; fi
if [ -z "$row" ] || [[ "$row" == *" missing" ]]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
read -r _ full fork <<<"$row"
case "$4" in .full_name) echo "$full" ;; *) printf "%s\t%s\n" "$full" "$fork" ;; esac'
    stub git 'case "$*" in *remote\ get-url*) cat "$2/.git/origin"; exit ;; esac
echo "git $*" >> "$CALLS"
[ ! -e "$T/fail/clone" ] || { echo "fatal: clone broke" >&2; exit 128; }
mkdir -p "$4/.git"; echo "$3" > "$4/.git/origin"'
    stub sudo 'shift; echo "sudo $*" >> "$CALLS"
case "$*" in
  "project-add "*) [ ! -e "$T/fail/add" ] || { echo "add broke" >&2; exit 1; }; echo "${2##*/}  # $2" >> "$ARCHON_GATE_FILE" ;;
  *" repo-probe "*) [ ! -e "$T/fail/probe" ] || { echo "cannot write" >&2; exit 1; } ;;
  *" ensure-clones "*) [ ! -e "$T/fail/ensure" ] || { echo "FAILED" ; exit 1; } ;;
  *) exit 64 ;;
esac'
    stub curl '[ ! -e "$T/fail/ntfy" ] || exit 22
while [ $# -gt 0 ]; do case "$1" in -H) case "$2" in Title:*) t="$2" ;; esac; shift ;; -d) d="$2"; shift ;; esac; shift; done
echo "$t | $d" >> "$T/ntfy"'
    : > "$T/ntfy"
    export PATH="$T/bin:$PATH"
}

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
listed_and_set_up() {
    mkdir -p "$BASE_DIR/$1/.git"; echo "https://github.com/alexsiri7/$1.git" > "$BASE_DIR/$1/.git/origin"
    echo "$1" >> "$ARCHON_GATE_FILE"
}
register() { echo "$1" >> "$T/registered"; }
unregister() { grep -vxF "$1" "$T/registered" > "$T/r"; mv "$T/r" "$T/registered"; }
# The script prepends its own PATH entries; put the stubs where it looks first.
tick() { mkdir -p "$HOME/.local"; ln -sfn "$T/bin" "$HOME/.local/bin"; run "$SCRIPT" "$@"; echo "$output"; [ "$status" -eq 0 ]; }
line() { grep -E "^([A-Za-z-]+/)?$1( |\$)" "$ARCHON_PROJECTS_FILE"; }
ntfys() { wc -l < "$T/ntfy"; }

@test "a new project: every step in order, listed last, announced once, and the next tick does nothing" {
    tick; [ "$(ntfys)" -eq 0 ]; : > "$CALLS"
    register alexsiri7/newproj
    tick
    [ "$(grep -v '^gh' "$CALLS" | sed -E 's# [^ ]*/\.onboard\.[A-Za-z0-9]+/clone$##')" = "sudo -u archon /usr/local/bin/archon-as-archon repo-probe alexsiri7/newproj
git clone -q https://github.com/alexsiri7/newproj.git
sudo project-add alexsiri7/newproj
sudo -u archon /usr/local/bin/archon-as-archon ensure-clones newproj" ]
    [ -d "$BASE_DIR/newproj/.git" ]
    [ -z "$(find "$BASE_DIR" -maxdepth 1 -name '.onboard*')" ]
    [ "$(line newproj)" = "newproj active" ]
    [ "$(tail -n 1 "$ARCHON_PROJECTS_FILE")" = "newproj active" ]
    [ "$(ntfys)" -eq 1 ]
    grep -q "^Title: Project started: newproj | alexsiri7/newproj .*has started" "$T/ntfy"
    : > "$CALLS"
    tick
    [ ! -s "$CALLS" ]
    [ "$(ntfys)" -eq 1 ]
}

@test "paused and cancelled projects are not started by the first run, with no list yet" {
    tick
    [ "$(line punland)" = "punland paused" ]
    [ "$(line word-coach-annie)" = "word-coach-annie paused" ]
    [ "$(line impackto-ops)" = "impackto-ops cancelled" ]
    [ "$(line reli)" = reli ]
    [ ! -s "$CALLS" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "a list that only leaves the stopped projects out keeps them stopped, and any other seed project it omits" {
    printf '# mine\ncosmic-match  # keep me\nreli\n' > "$ARCHON_PROJECTS_FILE"
    tick
    [ "$(line punland)" = "punland paused" ]
    [ "$(line word-coach-annie)" = "word-coach-annie paused" ]
    [ "$(line impackto-ops)" = "impackto-ops cancelled" ]
    [ "$(line kith)" = "kith paused" ]
    [ "$(head -n 3 "$ARCHON_PROJECTS_FILE")" = "$(printf '# mine\ncosmic-match  # keep me\nreli')" ]
    [ ! -s "$CALLS" ]
    before=$(cat "$ARCHON_PROJECTS_FILE")
    tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
}

@test "a project the owner paused, cancelled or mistyped the state of is left alone" {
    tick
    for s in paused cancelled pasued; do echo "own-$s $s" >> "$ARCHON_PROJECTS_FILE"; register "alexsiri7/own-$s"; done
    before=$(cat "$ARCHON_PROJECTS_FILE")
    tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ ! -s "$CALLS" ]
}

@test "a foreign owner or a malformed name reaches no path and no command, and is reported once" {
    tick
    register evil/proj
    register 'alexsiri7/../../etc'
    register 'alexsiri7/a b'
    register alexsiri7/-rf
    register alexsiri7/x.git
    tick; tick
    [ ! -s "$CALLS" ]
    [ "$(ntfys)" -eq 5 ]
    [ "$(grep -c "failed at step 'owner'" "$T/ntfy")" -eq 5 ]
    ! grep -qE 'evil|etc|-rf' "$ARCHON_PROJECTS_FILE"
}

@test "a fork, a repository that moved to a foreign owner and a name in use are refused before the write probe" {
    tick
    register alexsiri7/forked;  echo "alexsiri7/forked alexsiri7/forked true" >> "$T/github"
    register alexsiri7/moved;   echo "alexsiri7/moved evil/moved false" >> "$T/github"
    register Alex-Siri-ltd/reli; echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli false" >> "$T/github"
    register Alex-Siri-ltd/taken; echo "Alex-Siri-ltd/taken Alex-Siri-ltd/taken false" >> "$T/github"
    tick
    ! grep -qE '^(sudo|git)' "$CALLS"
    [ "$(grep -c "failed at step 'repository'" "$T/ntfy")" -eq 4 ]
    ! grep -qE 'forked|moved|taken|Alex-Siri-ltd' "$ARCHON_PROJECTS_FILE"
}

@test "each failed step leaves the project unlisted, is reported once by name, and is finished on a later tick" {
    tick
    while IFS='|' read -r flag step; do
        : > "$T/ntfy"
        register "alexsiri7/half-$flag"
        touch "$T/fail/$flag"
        tick; tick
        [ -z "$(line "half-$flag")" ]
        [ "$(ntfys)" -eq 1 ]
        grep -q "^Title: Project not started: half-$flag | .*failed at step '$step'" "$T/ntfy"
        rm "$T/fail/$flag"
        tick
        [ "$(line "half-$flag")" = "half-$flag active" ]
        grep -q "Project started: half-$flag" "$T/ntfy"
        [ "$(ntfys)" -eq 2 ]
    done <<<"probe|write access
clone|clone
add|wrapper list
ensure|factory clone"
}

@test "a listed project missing only from the wrapper's list is held from pickup until every step is done" {
    tick
    echo gut-tracker >> "$ARCHON_PROJECTS_FILE"
    register alexsiri7/gut-tracker
    mkdir -p "$BASE_DIR/gut-tracker/.git"; echo https://github.com/alexsiri7/gut-tracker.git > "$BASE_DIR/gut-tracker/.git/origin"
    touch "$T/fail/ensure"
    tick
    source "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    grep -q '^gut-tracker' "$ARCHON_GATE_FILE"
    [ -n "$(project_setup_gap gut-tracker)" ]     # the factory clone is still missing
    rm "$T/fail/ensure"
    tick
    [ -z "$(project_setup_gap gut-tracker)" ]
    ! grep -q '^git clone' "$CALLS"               # the clone that was there is kept
    grep -q "Project started: gut-tracker" "$T/ntfy"
}

@test "something else at the clone's path is never touched" {
    tick
    mkdir -p "$BASE_DIR/archon-home"; echo keep > "$BASE_DIR/archon-home/file"
    register alexsiri7/archon-home
    tick
    [ "$(cat "$BASE_DIR/archon-home/file")" = keep ]
    ! grep -qE '^git clone|project-add' "$CALLS"
    grep -q "failed at step 'clone'" "$T/ntfy"
}

@test "an unregistered project is paused, deletes nothing, and starts again when it is registered again" {
    tick
    sed -i 's/^reli$/reli  # my note/' "$ARCHON_PROJECTS_FILE"
    unregister alexsiri7/reli
    tick; tick
    [ "$(line reli)" = "reli paused unregistered  # my note" ]
    [ -d "$BASE_DIR/reli/.git" ]
    [ "$(ntfys)" -eq 1 ]
    register alexsiri7/reli
    tick
    [ "$(line reli)" = "reli active  # my note" ]
}

@test "a list that disappears during a tick stops it: no paused project is taken for a new one" {
    tick
    register alexsiri7/aaa
    # the write probe of the first new project is where the list goes away
    sort -o "$T/registered" "$T/registered"
    sed -i '2i case "$*" in *repo-probe*) rm -f "$ARCHON_PROJECTS_FILE" ;; esac' "$T/bin/sudo"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -qE 'punland|word-coach-annie|impackto-ops' "$CALLS"
}

@test "a failed or empty list_repos changes nothing" {
    tick
    before=$(cat "$ARCHON_PROJECTS_FILE")
    touch "$T/fail/lachesis"; tick
    rm "$T/fail/lachesis"; : > "$T/registered"; tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "an Alex-Siri-ltd project is listed with its owner, and the crons address it there" {
    tick
    register Alex-Siri-ltd/orgproj
    printf 'Alex-Siri-ltd/orgproj Alex-Siri-ltd/orgproj false\nalexsiri7/orgproj missing\n' >> "$T/github"
    tick
    [ "$(line orgproj)" = "Alex-Siri-ltd/orgproj active" ]
    grep -q 'project-add Alex-Siri-ltd/orgproj' "$CALLS"
    source "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    [ "$(project_repo orgproj)" = Alex-Siri-ltd/orgproj ]
    [ "$(project_repo reli)" = alexsiri7/reli ]
}

@test "an undelivered ntfy goes out on a later tick" {
    tick
    register alexsiri7/newproj
    touch "$T/fail/ntfy"; tick
    [ "$(line newproj)" = "newproj active" ]
    rm "$T/fail/ntfy"; tick; tick
    [ "$(ntfys)" -eq 1 ]
}

@test "--dry-run says what would start and pause, and writes nothing" {
    register alexsiri7/newproj
    unregister alexsiri7/reli
    tick --dry-run
    [[ "$output" == *"would start alexsiri7/newproj"* ]]
    [[ "$output" == *"reli: no longer registered"* ]]
    [[ "$output" != *"would start alexsiri7/punland"* ]]
    [ ! -e "$ARCHON_PROJECTS_FILE" ] && [ ! -e "$ONBOARD_STATE_DIR" ] && [ ! -e "$BASE_DIR/newproj" ]
    [ "$(ntfys)" -eq 0 ]
    ! grep -qE 'git clone|project-add|ensure-clones' "$CALLS"
}

@test "outside ARCHON_RUN_AS=archon it does nothing" {
    register alexsiri7/newproj
    ARCHON_RUN_AS=drain tick
    [ ! -s "$CALLS" ] && [ ! -e "$ARCHON_PROJECTS_FILE" ]
}
