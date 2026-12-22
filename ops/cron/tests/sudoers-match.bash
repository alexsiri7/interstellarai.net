# Matches a command line against ops/host/sudoers-archon-cron the way sudo does,
# without root. Sourced by system-maintenance.bats and by its sudo stub.

# sudoers_shapes <file>: the ARCHON_MAINT commands as sudo parses them, one per line.
sudoers_shapes() { cvtsudoers -f json "$1" | jq -r '.Command_Aliases.ARCHON_MAINT[].command'; }

# sudoers_allows <shapes> <full command line>: 0 when one of the shapes matches.
sudoers_allows() {
    local shape want have=""
    [[ "$2" == *" "* ]] && have="${2#* }"
    while IFS= read -r shape; do
        [ "${shape%% *}" = "${2%% *}" ] || continue
        [[ "$shape" == *" "* ]] || return 0          # no argument list: any arguments
        want="${shape#* }"
        case "$want" in
            '""')  [ -z "$have" ] && return 0 ;;     # no arguments allowed
            ^*\$)  [[ "$have" =~ $want ]] && return 0 ;;
            *)     # an unquoted glob: sudo's `*` matches spaces and slashes too
                   # shellcheck disable=SC2053
                   [[ "$have" == $want ]] && return 0 ;;
        esac
    done <<<"$1"
    return 1
}
