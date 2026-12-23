#!/usr/bin/env bash
# The `archon workflow run` flags that take a value, for telling the message
# from a flag's value.
#
# Sourced straight from this checkout by lib/quota-pause.sh; installed to
# /usr/local/lib/archon-user/workflow-run-flags.sh (ops/host/archon-user/
# install.sh step 7) for archon-as-archon, which accepts exactly these.

# shellcheck disable=SC2034 # read by the scripts that source this file
WORKFLOW_RUN_VALUE_FLAGS="--cwd --branch -b --from --from-branch --base --input --model --adopt --supersedes --conversation-id"
