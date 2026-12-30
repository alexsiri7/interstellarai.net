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
    REAL_TIMEOUT=$(command -v timeout); export REAL_TIMEOUT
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
    # $T/outage: the repositories GitHub answers with a 502, one per line
    : > "$T/github"; : > "$T/outage"
    stub gh 'echo "gh $*" >> "$CALLS"
r="${2#repos/}"
if grep -qixF "$r" "$T/outage"; then echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; fi
row=$(grep -i "^$r " "$T/github" | tail -n 1)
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
  *" repo-probe "*) [ ! -e "$T/fail/probe-unanswered" ] || { echo "no answer" >&2; exit 75; }; [ ! -e "$T/fail/probe" ] || { echo "cannot write" >&2; exit 1; } ;;
  *" ensure-clones "*) [ ! -e "$T/fail/ensure" ] || { echo "fatal: no space left" >&2; echo "FAILED ${@: -1}"; exit 1; } ;;
  *) exit 64 ;;
esac'
    # a limit that is reached: any allowance is one second here
    stub timeout 'shift; exec "$REAL_TIMEOUT" 1 "$@"'
    stub curl '[ ! -e "$T/fail/ntfy" ] || exit 22
while [ $# -gt 0 ]; do case "$1" in -H) case "$2" in Title:*) t="$2" ;; esac; shift ;; --data-raw) d="$2"; shift ;; esac; shift; done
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
# the tick that creates the list: it says so, and nothing else is sent
first_tick() { tick; [ "$(ntfys)" -eq 1 ]; grep -q "^Title: Project list created | " "$T/ntfy"; : > "$T/ntfy"; }

@test "a new project: every step in order, listed last, announced once, and the next tick does nothing" {
    first_tick; : > "$CALLS"
    register alexsiri7/newproj
    tick
    [ "$(grep -v '^gh' "$CALLS" | sed -E 's# [^ ]*/\.onboard\.[A-Za-z0-9]+/clone$##')" = "sudo -u archon /usr/local/bin/archon-as-archon repo-probe alexsiri7/newproj
git clone -q https://github.com/alexsiri7/newproj.git
sudo project-add alexsiri7/newproj
sudo -u archon /usr/local/bin/archon-as-archon ensure-clones alexsiri7/newproj" ]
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
    first_tick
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
    first_tick
    for s in paused cancelled pasued; do echo "own-$s $s" >> "$ARCHON_PROJECTS_FILE"; register "alexsiri7/own-$s"; done
    before=$(cat "$ARCHON_PROJECTS_FILE")
    tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ ! -s "$CALLS" ]
}

@test "a foreign owner or a malformed name reaches no path and no command, and is reported once" {
    first_tick
    register evil/proj
    register 'alexsiri7/../../etc'
    register 'alexsiri7/a b'
    register alexsiri7/-rf
    register alexsiri7/x.git
    tick; tick
    [ ! -s "$CALLS" ]
    [ "$(ntfys)" -eq 5 ]
    [ "$(grep -c "failed at step 'owner'" "$T/ntfy")" -eq 5 ]
    ! grep -qE 'evil|etc|-rf' "$ARCHON_PROJECTS_FILE" || false
}

@test "a fork, a repository that moved to a foreign owner and a name in use are refused before the write probe" {
    first_tick
    register alexsiri7/forked;  echo "alexsiri7/forked alexsiri7/forked true" >> "$T/github"
    register alexsiri7/moved;   echo "alexsiri7/moved evil/moved false" >> "$T/github"
    register Alex-Siri-ltd/reli; echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli false" >> "$T/github"
    register Alex-Siri-ltd/taken; echo "Alex-Siri-ltd/taken Alex-Siri-ltd/taken false" >> "$T/github"
    tick
    ! grep -qE '^(sudo|git)' "$CALLS" || false
    [ "$(grep -c "failed at step 'repository'" "$T/ntfy")" -eq 4 ]
    ! grep -qE 'forked|moved|taken|Alex-Siri-ltd' "$ARCHON_PROJECTS_FILE" || false
}

@test "each failed step leaves the project unlisted, is reported once by name, and is finished on a later tick" {
    first_tick
    while IFS='|' read -r flag step; do
        : > "$T/ntfy"
        register "alexsiri7/half-$flag"
        touch "$T/fail/$flag"
        tick; tick
        [ -z "$(line "half-$flag")" ]
        [ "$(grep -c "^Title: Project not started: half-$flag | .*failed at step '$step'" "$T/ntfy")" -eq 1 ]
        # the wrapper's list was only added to before the factory clone
        [ "$(grep -c "Factory access added: half-$flag" "$T/ntfy")" -eq "$([ "$flag" = ensure ] && echo 1 || echo 0)" ]
        before=$(ntfys)
        rm "$T/fail/$flag"
        tick
        [ "$(line "half-$flag")" = "half-$flag active" ]
        grep -q "Project started: half-$flag" "$T/ntfy"
        [ "$(ntfys)" -eq $((before + 1)) ]
    done <<<"probe|write access
clone|clone
add|wrapper list
ensure|factory clone"
}

@test "a listed project missing only from the wrapper's list is held from pickup until every step is done" {
    first_tick
    echo halfdone >> "$ARCHON_PROJECTS_FILE"
    register alexsiri7/halfdone
    mkdir -p "$BASE_DIR/halfdone/.git"; echo https://github.com/alexsiri7/halfdone.git > "$BASE_DIR/halfdone/.git/origin"
    touch "$T/fail/ensure"
    tick
    source "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    grep -q '^halfdone' "$ARCHON_GATE_FILE"
    [ -n "$(project_setup_gap halfdone)" ]     # the factory clone is still missing
    rm "$T/fail/ensure"
    tick
    [ -z "$(project_setup_gap halfdone)" ]
    ! grep -q '^git clone' "$CALLS" || false               # the clone that was there is kept
    grep -q "Project started: halfdone" "$T/ntfy"
}

@test "something else at the clone's path is never touched" {
    first_tick
    mkdir -p "$BASE_DIR/archon-home"; echo keep > "$BASE_DIR/archon-home/file"
    register alexsiri7/archon-home
    tick
    [ "$(cat "$BASE_DIR/archon-home/file")" = keep ]
    ! grep -qE '^git clone|project-add' "$CALLS" || false
    grep -q "failed at step 'clone'" "$T/ntfy"
}

@test "an unregistered project is paused, deletes nothing, and starts again when it is registered again" {
    first_tick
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

@test "a stopped project stays as the owner left it when it is unregistered and registered again" {
    first_tick
    sed -i 's/^reli$/reli paused/; s/^kith$/kith cancelled/' "$ARCHON_PROJECTS_FILE"
    before=$(cat "$ARCHON_PROJECTS_FILE")
    unregister alexsiri7/reli; unregister alexsiri7/kith
    tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    register alexsiri7/reli; register alexsiri7/kith
    tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "a transferred repository is listed as Lachesis registers it, from either side of the transfer" {
    first_tick
    printf '%s Alex-Siri-ltd/moved false\n' alexsiri7/moved Alex-Siri-ltd/moved >> "$T/github"
    register alexsiri7/moved
    tick
    [ "$(line moved)" = "moved active" ]
    grep -q 'git clone -q https://github.com/Alex-Siri-ltd/moved.git' "$CALLS"
    grep -q 'repo-probe Alex-Siri-ltd/moved' "$CALLS"
    unregister alexsiri7/moved; register Alex-Siri-ltd/moved
    : > "$T/ntfy"
    tick
    [ "$(line moved)" = "Alex-Siri-ltd/moved active" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "an unregistered project is paused though another repository of its name is registered" {
    first_tick
    unregister alexsiri7/reli; register evil/reli
    unregister alexsiri7/kith; register Alex-Siri-ltd/kith
    echo "Alex-Siri-ltd/kith Alex-Siri-ltd/kith false" >> "$T/github"
    tick; tick
    [ "$(line reli)" = "reli paused unregistered" ]
    [ "$(line kith)" = "kith paused unregistered" ]
    [ "$(grep -c 'Project paused' "$T/ntfy")" -eq 2 ]
    [ "$(grep -c 'Project not started' "$T/ntfy")" -eq 2 ]
    ! grep -qE '^(sudo|git)' "$CALLS" || false
    ! grep -q 'repos/evil' "$CALLS" || false
}

@test "a project is left as it is while GitHub cannot say whether it was transferred" {
    first_tick
    unregister alexsiri7/reli; register Alex-Siri-ltd/reli
    stub gh 'echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1'
    tick
    [ "$(line reli)" = reli ]
    [ "$(ntfys)" -eq 0 ]
}

@test "a foreign repository named like a running project is never looked up" {
    first_tick
    register evil/reli
    tick
    grep -q "Project not started: reli | evil/reli" "$T/ntfy"
    [ ! -s "$CALLS" ]
}

@test "a name clash is never answered by cancelling the project that runs" {
    first_tick
    register Alex-Siri-ltd/reli
    tick
    [ "$(ntfys)" -eq 1 ]
    ! grep -q cancelled "$T/ntfy" || false
}

@test "while a move has both names registered nothing is reported, and a later failure still is" {
    first_tick
    printf '%s Alex-Siri-ltd/reli false\n' alexsiri7/reli Alex-Siri-ltd/reli >> "$T/github"
    register Alex-Siri-ltd/reli
    tick
    [ "$(line reli)" = reli ]
    unregister alexsiri7/reli
    tick
    [ "$(line reli)" = "Alex-Siri-ltd/reli active" ]
    [ "$(ntfys)" -eq 0 ]
    rm -r "$BASE_DIR/reli"; echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli true" >> "$T/github"
    tick
    grep -q "Project not started: reli | .*step 'repository': it is a fork" "$T/ntfy"
}

@test "a name clash that ends is reported again if the project fails later" {
    first_tick
    register Alex-Siri-ltd/reli; echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli false" >> "$T/github"
    tick
    [ "$(ntfys)" -eq 1 ]
    unregister alexsiri7/reli; sed -i 's,^reli$,Alex-Siri-ltd/reli,' "$ARCHON_PROJECTS_FILE"
    tick
    rm -r "$BASE_DIR/reli"; echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli true" >> "$T/github"
    tick
    [ "$(ntfys)" -eq 2 ]
}

@test "a GitHub error is reported with its reason, and does not blame the repository" {
    first_tick
    register alexsiri7/newproj
    cp "$T/bin/gh" "$T/gh.ok"
    stub gh 'echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1'
    tick
    grep -q "step 'repository': GitHub: gh: Bad Gateway (HTTP 502)" "$T/ntfy"
    ! grep -qE 'unregister|cancelled' "$T/ntfy" || false
    cp "$T/gh.ok" "$T/bin/gh"
    tick
    [ "$(line newproj)" = "newproj active" ]
}

blames_nothing() { ! grep -qE 'unregister|cancelled' "$T/ntfy"; }

@test "an outage at any lookup blames nothing, and a refusal found there later is still sent, once" {
    first_tick
    # the other owner's repository of the name
    register Alex-Siri-ltd/org; echo "Alex-Siri-ltd/org Alex-Siri-ltd/org false" >> "$T/github"
    # the repository the list has, for one that was unregistered
    sed -i 's/^reli$/reli paused unregistered/' "$ARCHON_PROJECTS_FILE"
    unregister alexsiri7/reli; register Alex-Siri-ltd/reli
    echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli false" >> "$T/github"
    # the origin of the clone that is there
    register alexsiri7/cloned; mkdir -p "$BASE_DIR/cloned/.git"
    echo https://github.com/alexsiri7/other.git > "$BASE_DIR/cloned/.git/origin"
    printf 'alexsiri7/%s\n' org reli other > "$T/outage"
    tick; tick
    [ "$(ntfys)" -eq 3 ]
    [ "$(grep -c "step '\(repository\|clone\)': GitHub: gh: Bad Gateway" "$T/ntfy")" -eq 3 ]
    blames_nothing
    : > "$T/outage"
    tick
    tick
    [ "$(ntfys)" -eq 6 ]
    grep -q "org is .*step 'repository': alexsiri7/org is a different repository" "$T/ntfy"
    grep -q "reli is .*step 'repository': .* has alexsiri7/reli under that name" "$T/ntfy"
    grep -q "cloned is .*step 'clone': .* is not a clone of" "$T/ntfy"
}

@test "a write probe GitHub did not answer blames nothing, and a real refusal later is still sent" {
    first_tick
    register alexsiri7/newproj; touch "$T/fail/probe-unanswered"
    tick; tick
    [ "$(ntfys)" -eq 1 ]
    grep -q "step 'write access': no answer" "$T/ntfy"
    blames_nothing
    rm "$T/fail/probe-unanswered"; touch "$T/fail/probe"
    tick; tick
    [ "$(ntfys)" -eq 2 ]
    grep -q "step 'write access': cannot write" "$T/ntfy"
}

@test "while a move has both names registered an outage is not reported" {
    first_tick
    register Alex-Siri-ltd/reli
    echo alexsiri7/reli > "$T/outage"
    tick
    [ "$(ntfys)" -eq 0 ]
}

@test "a registered repository GitHub does not have is refused, not taken for an outage" {
    first_tick
    register alexsiri7/gone; echo "alexsiri7/gone missing" >> "$T/github"
    tick
    grep -q "step 'repository': .*unregister or rename" "$T/ntfy"
    echo alexsiri7/gone > "$T/outage"      # says nothing new
    tick
    [ "$(ntfys)" -eq 1 ]
}

@test "a GitHub call or a clone that hangs is cut off, and reported as that" {
    first_tick
    register alexsiri7/newproj
    cp "$T/bin/gh" "$T/gh.ok"
    stub gh 'exec sleep 20'
    tick
    grep -q "step 'repository': GitHub: no answer about alexsiri7/newproj" "$T/ntfy"
    cp "$T/gh.ok" "$T/bin/gh"
    sed -i 's/^mkdir -p "$4/exec sleep 20\n&/' "$T/bin/git"
    tick
    grep -q "step 'clone': git clone timed out" "$T/ntfy"
}

@test "an owner typed in another case reads back as GitHub writes it" {
    source "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    printf 'alex-siri-ltd/Org\nALEXSIRI7/own\n' > "$ARCHON_PROJECTS_FILE"
    [ "$(project_repo org)" = Alex-Siri-ltd/Org ]
    [ "$(project_repo own)" = alexsiri7/own ]
}

@test "one project's success keeps the unsent failure of another whose name extends its own" {
    first_tick
    register alexsiri7/foo; register alexsiri7/foo-web
    touch "$T/fail/ntfy" "$T/fail/clone"
    tick
    rm "$T/fail/clone"
    unregister alexsiri7/foo-web
    tick
    [ "$(line foo)" = "foo active" ]
    rm "$T/fail/ntfy"
    tick
    grep -q "Project not started: foo-web | .*step 'clone'" "$T/ntfy"
    ! grep -q "Project not started: foo |" "$T/ntfy" || false
}

@test "a failed factory clone is reported with its reason" {
    first_tick
    register alexsiri7/newproj; touch "$T/fail/ensure"
    tick
    grep -q "step 'factory clone': fatal: no space left" "$T/ntfy"
}

@test "a repository GitHub has renamed reaches no command and is reported once" {
    first_tick
    register alexsiri7/oldname; echo "alexsiri7/oldname alexsiri7/newname false" >> "$T/github"
    tick; tick
    ! grep -qE '^(sudo|git)' "$CALLS" || false
    ! grep -qE 'oldname|newname' "$ARCHON_PROJECTS_FILE" || false
    [ "$(ntfys)" -eq 1 ]
}

@test "with ARCHON_PROJECTS_FILE unset the crons read the host's own list" {
    mkdir -p "$HOME/.config/archon-cron"
    printf 'only-here\nstopped paused\n' > "$HOME/.config/archon-cron/projects"
    run env -u ARCHON_PROJECTS_FILE -u BATS_TEST_FILENAME bash -c \
        'source "$1"; load_archon_projects P; echo "${P[*]}"' _ "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    [ "$output" = only-here ]
}

@test "a stopped line appended for a project wins over its earlier line" {
    source "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
    printf 'a\nb\nc paused unregistered\nb paused\nc cancelled\n' > "$ARCHON_PROJECTS_FILE"
    load_archon_projects P
    [ "${P[*]}" = a ]
    [ "$(project_entries "$ARCHON_PROJECTS_FILE" | tail -n 1)" = "c alexsiri7/c cancelled" ]
}

@test "a list that disappears during a tick stops it: no paused project is taken for a new one" {
    first_tick
    register alexsiri7/aaa
    # the write probe of the first new project is where the list goes away
    sort -o "$T/registered" "$T/registered"
    sed -i '2i case "$*" in *repo-probe*) rm -f "$ARCHON_PROJECTS_FILE" ;; esac' "$T/bin/sudo"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    ! grep -qE 'punland|word-coach-annie|impackto-ops' "$CALLS" || false
}

@test "a failed or empty list_repos changes nothing" {
    first_tick
    before=$(cat "$ARCHON_PROJECTS_FILE")
    touch "$T/fail/lachesis"; tick
    rm "$T/fail/lachesis"; : > "$T/registered"; tick
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ "$(ntfys)" -eq 0 ]
}

@test "an Alex-Siri-ltd project is listed with its owner, and the crons address it there" {
    first_tick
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
    first_tick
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
    ! grep -qE 'git clone|project-add|ensure-clones' "$CALLS" || false
}

@test "outside ARCHON_RUN_AS=archon it does nothing" {
    register alexsiri7/newproj
    ARCHON_RUN_AS=drain tick
    [ ! -s "$CALLS" ] && [ ! -e "$ARCHON_PROJECTS_FILE" ]
}

@test "a pause or cancel written while a project is being set up is kept, and nothing says it started" {
    first_tick
    register alexsiri7/newproj
    echo halfdone >> "$ARCHON_PROJECTS_FILE"; register alexsiri7/halfdone
    # the factory clone is the long step: the owner edits the list during it
    sed -i '2i case "$*" in *ensure-clones*/newproj) echo "newproj cancelled" >> "$ARCHON_PROJECTS_FILE" ;; *ensure-clones*/halfdone) sed -i "s/^halfdone$/halfdone paused/" "$ARCHON_PROJECTS_FILE" ;; esac' "$T/bin/sudo"
    tick
    [ "$(line newproj)" = "newproj cancelled" ]
    [ "$(line halfdone)" = "halfdone paused" ]
    ! grep -qE "Project started|Project not started" "$T/ntfy" || false
    # the wrapper's list was added to all the same, and that is still said
    [ "$(grep -c "Factory access added" "$T/ntfy")" -eq 2 ]
    [ ! -e "$ONBOARD_STATE_DIR/setup-newproj" ] && [ ! -e "$ONBOARD_STATE_DIR/setup-halfdone" ]
}

@test "a stop written while GitHub is asked about an unregistered or moved project is kept" {
    first_tick
    unregister alexsiri7/reli; register Alex-Siri-ltd/reli
    echo "Alex-Siri-ltd/reli Alex-Siri-ltd/reli false" >> "$T/github"
    unregister alexsiri7/kith; register Alex-Siri-ltd/kith
    printf '%s Alex-Siri-ltd/kith false\n' alexsiri7/kith Alex-Siri-ltd/kith >> "$T/github"
    sed -i '2i case "$*" in *repos/alexsiri7/reli*) sed -i "s/^reli$/reli cancelled/" "$ARCHON_PROJECTS_FILE" ;; *repos/alexsiri7/kith*) sed -i "s/^kith$/kith paused/" "$ARCHON_PROJECTS_FILE" ;; esac' "$T/bin/gh"
    # reli is another repository there (paused unregistered), kith the same one (rewritten)
    sed -i 's#^alexsiri7/reli .*##' "$T/github"
    tick
    [ "$(line reli)" = "reli cancelled" ]
    [ "$(line kith)" = "kith paused" ]
    ! grep -q "Project paused" "$T/ntfy" || false
}

crons_load() {
    env -u ARCHON_PROJECTS_FILE -u BATS_TEST_FILENAME bash -c \
        'source "$1"; load_archon_projects P; echo "${P[*]}"' _ "$BATS_TEST_DIRNAME/../lib/archon-projects.sh"
}

@test "a list that existed and is gone is not rebuilt: reported once, and the crons stop" {
    export ARCHON_PROJECTS_FILE="$HOME/.config/archon-cron/projects"
    first_tick
    sed -i 's/^reli$/reli paused/' "$ARCHON_PROJECTS_FILE"
    mv "$ARCHON_PROJECTS_FILE" "$T/kept"
    : > "$CALLS"
    mkdir -p "$HOME/.local"; ln -sfn "$T/bin" "$HOME/.local/bin"
    run "$SCRIPT"; [ "$status" -eq 1 ]
    run "$SCRIPT"; [ "$status" -eq 1 ]
    [ ! -e "$ARCHON_PROJECTS_FILE" ] && [ ! -s "$CALLS" ]
    [ "$(ntfys)" -eq 1 ]
    grep -q "^Title: Project onboarding is failing | .*step 'list': .* is gone" "$T/ntfy"
    run crons_load
    [ "$status" -eq 1 ]
    [[ "$output" == *"file not found: $ARCHON_PROJECTS_FILE"* ]]
    mv "$T/kept" "$ARCHON_PROJECTS_FILE"
    tick
    [ "$(line reli)" = "reli paused" ]
}

@test "a lost list is reported on its first tick, whatever list failures came before it" {
    first_tick
    unregister alexsiri7/reli
    chmod a-w "$T/config"
    tick; tick; tick; tick
    chmod u+w "$T/config"
    [ "$(ntfys)" -eq 1 ]
    grep -q "step 'list': cannot write" "$T/ntfy"
    mv "$ARCHON_PROJECTS_FILE" "$T/kept"
    : > "$T/ntfy"
    run "$SCRIPT"; [ "$status" -eq 1 ]
    [ "$(ntfys)" -eq 1 ]
    grep -q "step 'list': .* is gone" "$T/ntfy"
    # Back, then lost again with no good tick between: reported anew.
    mv "$T/kept" "$ARCHON_PROJECTS_FILE"
    touch "$T/fail/lachesis"; tick
    mv "$ARCHON_PROJECTS_FILE" "$T/kept"
    run "$SCRIPT"; [ "$status" -eq 1 ]
    run "$SCRIPT"; [ "$status" -eq 1 ]
    [ "$(ntfys)" -eq 2 ]
}

@test "removing list-seen has a lost list created from the seed again, with a notice" {
    first_tick
    rm "$ARCHON_PROJECTS_FILE" "$ONBOARD_STATE_DIR/list-seen"
    first_tick
    [ "$(line reli)" = reli ]
}

@test "ARCHON_PROJECTS_FILE naming a missing file beside the default list changes nothing" {
    mkdir -p "$HOME/.config/archon-cron"
    echo "reli paused" > "$HOME/.config/archon-cron/projects"
    mkdir -p "$HOME/.local"; ln -sfn "$T/bin" "$HOME/.local/bin"
    run "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -e "$ARCHON_PROJECTS_FILE" ] && [ ! -s "$CALLS" ]
    grep -q "step 'list': ARCHON_PROJECTS_FILE names" "$T/ntfy"
}

@test "list_repos failing tick after tick is reported once, and counted anew after a good tick" {
    first_tick
    touch "$T/fail/lachesis"
    tick; tick
    [ "$(ntfys)" -eq 0 ]
    tick; tick
    [ "$(ntfys)" -eq 1 ]
    grep -q "^Title: Project onboarding is failing | .*step 'list_repos'" "$T/ntfy"
    rm "$T/fail/lachesis"; tick
    touch "$T/fail/lachesis"; tick; tick
    [ "$(ntfys)" -eq 1 ]
    tick
    [ "$(ntfys)" -eq 2 ]
}

@test "a list that cannot be written tick after tick is reported, and left as it is" {
    first_tick
    unregister alexsiri7/reli
    before=$(cat "$ARCHON_PROJECTS_FILE")
    chmod a-w "$T/config"
    tick; tick; tick
    chmod u+w "$T/config"
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
    [ "$(ntfys)" -eq 1 ]
    grep -q "step 'list': cannot write" "$T/ntfy"
}

@test "an unreadable list is not rewritten" {
    first_tick
    echo "mine paused" >> "$ARCHON_PROJECTS_FILE"
    before=$(cat "$ARCHON_PROJECTS_FILE")
    chmod a-r "$ARCHON_PROJECTS_FILE"
    mkdir -p "$HOME/.local"; ln -sfn "$T/bin" "$HOME/.local/bin"
    run "$SCRIPT"
    chmod u+r "$ARCHON_PROJECTS_FILE"
    [ "$status" -eq 1 ]
    [ "$(cat "$ARCHON_PROJECTS_FILE")" = "$before" ]
}
