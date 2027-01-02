#!/usr/bin/env bash
# Shared predicate: is a checkout's origin a plain
# https://github.com/<owner>/<repo>[.git] URL? The origin, not a fixed owner,
# names a project's real repo — a repo can move (filmduel to Alex-Siri-ltd,
# #399/#412/#417).
#
# Sourced straight from this checkout by lib/project-repo.sh and
# pipeline-health-cron.sh; installed to /usr/local/lib/archon-user/github-origin.sh
# (ops/host/archon-user/install.sh step 7) for archon-as-archon, which cannot
# source an uninstalled repo path — the same split app-env.sh uses
# (interstellarai.net#362 review R5, interstellarai.net#440 review R1).

[ -n "${_GITHUB_ORIGIN_SH:-}" ] && return 0
_GITHUB_ORIGIN_SH=1

# github_origin_of <dir> — <dir>'s origin URL, printed only when it is a
# plain https://github.com/<owner>/<repo>[.git] URL.
github_origin_of() {
    local url
    url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
    [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
    printf '%s\n' "$url"
}

# github_repo_of <dir> — <owner>/<repo> of <dir>'s origin (see
# github_origin_of). The one place this strip happens, so
# pipeline-health-cron.sh and archon-as-archon's worktree-trim can't drift
# apart on how a validated origin URL turns into owner/repo
# (interstellarai.net#440 review R1).
github_repo_of() {
    local url
    url=$(github_origin_of "$1") || return 1
    url=${url#https://github.com/}
    printf '%s\n' "${url%.git}"
}
