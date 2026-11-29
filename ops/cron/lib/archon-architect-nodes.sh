# nodes <workflow or fixture file> — every node but validate, as written.
#
# Shared by ops/cron/tests/architect-sweep-workflow.bats (diffs the checked-in
# fixture against the shipped sweep workflow) and
# ops/host/archon-user/install.sh (diffs the engine's live
# $AH/.archon/workflows/archon-architect.yaml override against that same
# fixture, at install time, since that is the only place the live override is
# actually readable with the real comparison mattering; #352/R1) — one
# definition so the two comparisons can't drift from each other.
nodes() { awk '/^  - id: /{cur=$3} /^  #/ || /^[^ ]/{cur=""} cur!="" && cur!="validate"' "$1"; }
