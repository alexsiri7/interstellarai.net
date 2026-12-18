# Rulings

This project's rulings: answers its owner has already given. They replace the SDLC
pack's default rulings document (`.shared/policy/rulings.md` in the workflow pack)
whole. Plan and review read them before they stop for a person, and a question one of
them answers is settled.

- **A change lands here.** When a change could land in this repository (a
  project-local override under `.archon/`, a script under `ops/`) or in a shared
  repository such as the SDLC pack in alexsiri7/Archon, it lands here and the shared
  repository stays unchanged. It is not a person's call. Rests on the owner's comment
  on #259 (2026-11-07, the decision; #259 itself closed 2026-11-08) and on #270.
- **A part blocked on another issue is split off, not asked about.** Triage splits an
  item whose part waits on an open issue ([`triage.md`](triage.md), "Scope and
  ownership calls are the factory's"). A later node that finds such a part names it
  and stops without calling it a person's call; settle runs the item again and its
  triage splits it. Rests on #270.
- **A production setting the morning pass read is confirmed.** A security finding
  that waits only on a non-secret setting's value in production is settled, without
  the owner, by the morning pass's record of that value from the app's own startup
  logs, when every startup it covers shows the value the finding needs and the
  finding's code and documentation changes are merged: triage declares it in the
  fixed form [`triage.md`](triage.md) gives ("Closing without a person") and settle
  checks the record. Without such a record, the owner is asked as before. Owner
  decision of 2026-12-18, #455.
