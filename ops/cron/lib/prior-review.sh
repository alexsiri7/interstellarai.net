#!/usr/bin/env bash
# What pr-review-cron.sh may reuse of the review a PR already has, instead of
# reviewing the whole PR again: nothing left to review, or a report to continue.
#
#   source "$SCRIPT_DIR/lib/run-as.sh"; source "$SCRIPT_DIR/lib/trust.sh"
#   source "$SCRIPT_DIR/lib/archon-active-runs.sh"
#   source "$SCRIPT_DIR/lib/prior-review.sh"
#   prior_review_plan <project> <pr> <head sha> <base branch> <head branch>
#
# Prints one line:
#   skip <why>       the review report on the PR already covers this head
#   continue <path>  the published report archon-review takes as `prior_report`:
#                    it checks that report's findings and reviews only the delta
#   full <why>       review the whole PR
# Anything unreadable is `full`: the worst a failure here costs is a review.

[ -n "${_PRIOR_REVIEW_SH:-}" ] && return 0
_PRIOR_REVIEW_SH=1

# shellcheck source=lib/project-repo.sh
source "$(dirname "${BASH_SOURCE[0]}")/project-repo.sh"

# Where archon keeps its workspaces: the factory user's home in archon mode.
_prior_review_archon_dir() {
  if [ -n "${PRIOR_REVIEW_ARCHON_DIR:-}" ]; then echo "$PRIOR_REVIEW_ARCHON_DIR"
  elif runas_archon; then echo "${ARCHON_HOME_DIR:-/mnt/ext-fast/archon-home}/.archon"
  else echo "$HOME/.archon"; fi
}

# prior_review_stamp <project> <pr> — "<sha> <ready|not-ready> <archon|owner>"
# from the PR's newest trusted review report (by updated_at: a run rewrites its
# one comment each round). Only the stamp the publisher writes in the first
# lines counts, never the report's prose: archon-review's marker is line 1, a
# block report's is line 3, under its heading (#471). `archon` is archon-review's own report
# (it alone stamps "Contract:"); `owner` is a block report by ops-pr-review.sh
# or held-pr-review.sh, which no published artifact holds. Exit 1 without one.
prior_review_stamp() {
  local rows login type b64 body sha verdict by
  rows=$(gh api --paginate "repos/$(project_repo "$1")/issues/$2/comments" \
    --jq '.[] | select((.body // "") | split("\n")[:3] | any(startswith("<!-- archon-review-report -->"))) | [(.updated_at // .created_at // ""), (.user.login // ""), (.user.type // ""), (.body | @base64)] | @tsv' \
    2>/dev/null) || return 1
  while IFS=$'\t' read -r _ login type b64; do
    [ -n "$b64" ] || continue
    trust_comment_author_ok "$login" "$type" || continue
    body=$(printf '%s' "$b64" | base64 -d 2>/dev/null | tr -d '\r' \
      | sed -n '/^<!-- archon-review-report -->/,$p') || return 1
    sha=$(sed -nE '2s/^Reviewed commit: `([0-9a-f]{40})`$/\1/p' <<<"$body")
    verdict=$(sed -nE '3s/^Verdict: (ready|not ready)$/\1/p' <<<"$body")
    [ -n "$sha" ] && [ -n "$verdict" ] || return 1
    by=owner
    [ -z "$(sed -n '4{/^Contract: /p}' <<<"$body")" ] || by=archon
    echo "$sha ${verdict/ /-} $by"
    return 0
  done < <(printf '%s\n' "$rows" | sort -r)
  return 1
}

# _prior_review_diff <project> <base branch> <sha> — the PR diff as of <sha>
# (from its merge base), less what a moved base alone changes: blob ids and hunk
# positions. Whitespace stays: it is code. Exit 1 when it cannot be read, is
# empty, or holds a binary file, whose content the diff does not show.
_prior_review_diff() {
  local diff
  diff=$(gh api -H 'Accept: application/vnd.github.diff' \
    "repos/$(project_repo "$1")/compare/$2...$3" 2>/dev/null) || return 1
  [ -n "$diff" ] || return 1
  ! grep -qE '^(Binary files |GIT binary patch)' <<<"$diff" || return 1
  sed -E '/^index [0-9a-f]+\.\.[0-9a-f]+/d; s/^@@ -[0-9,]+ \+[0-9,]+ @@.*/@@/' <<<"$diff"
}

# _prior_review_same_diff <project> <base branch> <old sha> <new sha>
_prior_review_same_diff() {
  local old new
  old=$(_prior_review_diff "$1" "$2" "$3") || return 1
  new=$(_prior_review_diff "$1" "$2" "$4") || return 1
  [ "$old" = "$new" ]
}

# _prior_review_failed_run <head branch> — true unless this tick can tell that no
# failed run left the branch. pr-maintenance merges such a PR only on a ready
# report at its current head, so that head needs a report of its own.
_prior_review_failed_run() {
  archon_failed_runs_snapshot
  archon_failed_runs_known || return 0
  archon_branch_failed_run "$1" >/dev/null
}

# _prior_review_report <project> <sha> — the newest published report on <sha>,
# with the findings archon-review reads beside it. Exit 1 when there is none
# (archon retires a run's artifacts after its retention days).
_prior_review_report() {
  local recorded dir repo
  local -a runs=()
  for repo in $(project_repo_names "$1"); do
    runs+=("$(_prior_review_archon_dir)/workspaces/$repo/artifacts/runs")
  done
  while IFS= read -r recorded; do
    [ -n "$recorded" ] || continue
    dir=$(dirname "$recorded")
    [ -r "$dir/report.md" ] && [ -r "$dir/findings.json" ] || continue
    echo "$dir/report.md"
    return 0
  done < <(find "${runs[@]}" \
             -mindepth 4 -maxdepth 4 -path '*/review/published/reviewed-head' \
             -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2- \
           | while IFS= read -r f; do
               [ "$(cat "$f" 2>/dev/null)" != "$2" ] || printf '%s\n' "$f"
             done)
  return 1
}

prior_review_plan() {
  local project="$1" pr="$2" head="$3" base="$4" branch="$5" stamp sha verdict by report
  if ! stamp=$(prior_review_stamp "$project" "$pr"); then
    echo "full no earlier review report"; return 0
  fi
  read -r sha verdict by <<<"$stamp"
  if [ "$sha" = "$head" ]; then
    echo "skip its review report is already on this head ($verdict)"; return 0
  fi
  # Only a ready report covers a later head: pr-maintenance corrects a not-ready
  # one only at the head the report names, so skipping would strand the PR.
  if [ "$verdict" = ready ] && _prior_review_same_diff "$project" "$base" "$sha" "$head" \
      && ! _prior_review_failed_run "$branch"; then
    echo "skip reviewed ready at ${sha:0:10}, and the PR's diff has not changed since"; return 0
  fi
  if [ "$by" != archon ]; then
    echo "full its latest report is not archon-review's"; return 0
  fi
  if ! report=$(_prior_review_report "$project" "$sha"); then
    echo "full the report on ${sha:0:10} is no longer on disk"; return 0
  fi
  # archon-review refuses a head that does not descend from the reviewed commit.
  if [ "$(gh api "repos/$(project_repo "$project")/compare/$sha...$head" --jq .status 2>/dev/null)" != ahead ]; then
    echo "full the head does not build on ${sha:0:10} (rebased?)"; return 0
  fi
  echo "continue $report"
}
