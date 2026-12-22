# Triage policy

The factory's triage policy for this project. It replaces the SDLC pack's default
(`.shared/policy/triage.md` in the workflow pack) whole. Owner decision of 2026-11-08
(interstellarai.net #259): the factory may close any item when it can say why.

- **Scope.** Judge whether an item is in scope against this repository's own
  documents: [`README.md`](../../../README.md), [`ops/cron/README.md`](../../../ops/cron/README.md)
  and [`requirements/`](../../../requirements). When none of them settles it, say so
  rather than invent its scope.
- **Closing without a person.** An item may be closed without the owner whenever the
  verdict can give the reason and the evidence for it:
  - it duplicates an open issue (name it), or a merged change already delivered its
    outcome (name the change);
  - it is an alert whose condition is false now (say what was checked and when);
  - it is a false positive or a duplicate of a closed issue, or a closed issue
    superseded it: name that closed issue by `#N` as the precedent (not when that
    closed issue is itself closed as a duplicate of this one, or when the error is
    still recurring, #305);
  - the owner already decided in the thread: say that the owner decided, and quote the
    owner's own comment (not one the factory posted);
  - the spec already decides it: cite the spec file and line (`path:line`);
  - it is feedback that describes no defect: say so, and thank the sender;
  - it is a MEDIUM or LOW security finding (the `security` label or a `[Security]`
    title, and the `**Severity:**` line the security audit files it with) that waits
    only on a production setting's value, and the morning pass recorded that value on
    the issue from the app's own startup log (a comment opening `Production setting
    read in the app's startup logs (morning pass, <date>)`, with the setting, the
    value, only the part of each log line naming the setting and its value, and the
    dates and number of startups covered), the setting is not a secret, every startup
    shows the value the finding needs, and the finding needs nothing else: its code and
    documentation changes are merged (#455). Declare `BLOCKED` with `blocked_reason`
    exactly, and nothing else in it,
    ``a confirmed production setting: `<SETTING>` = `<value the finding needs>`; merged: #<PR>, #<PR>``,
    naming every merged pull request of the finding. Settle counts the record only
    when the owner's own account posted it in that form, and closes only on that exact
    `blocked_reason`: a verdict that adds another open blocker after the fixed wording
    still asks the owner, the same text from anyone else counts for nothing, and the
    `lachesis:automated` marker is no proof. When the startups disagree, the value is
    another one, the setting is a secret, the finding is CRITICAL or HIGH severity (or
    states none) or anything else is owed, state the stop in ordinary prose (never this
    form), so the owner is asked.
  The pack's `NO_ACTION` closure can only carry the first two. For the others, declare
  `BLOCKED` with `blocked_reason` stating the reason and the evidence in the words
  above; `ops/cron/lib/settle-ship-outcome.sh` checks the evidence on GitHub, closes
  the item with that reason in its comment and labels it `factory-closed`, so the
  owner can read the closures and reopen any that are wrong.
- **Scope and ownership calls are the factory's (#270).** Never ask the owner where
  a change lands or whether to split an item:
  - *Land it here.* When the outcome can be delivered by a change in this repository
    (a project-local override under `.archon/`, a script under `ops/`) and could also
    land in a shared repository the run has not checked out (the SDLC pack in
    alexsiri7/Archon, another project), route it as work for this repository and say
    so in the assessment. Never `BLOCKED` on where to land. `BLOCKED` on another
    repository only when nothing here can deliver the outcome: say the fix belongs in
    `owner/repo`, and name its issue as `owner/repo#N` when one already tracks it.
    (Owner's comment on #259, 2026-11-07 — the same decision the opening paragraph
    cites by #259's 2026-11-08 close date.) When that repository is registered with
    Lachesis, `ops/cron/lib/settle-ship-outcome.sh` files the fix there (or links the
    issue that tracks it) and closes this item as tracked there (#370); otherwise the
    owner is asked. A reason that waits on that repository instead ("depends on
    `owner/repo#N`", "a change there must land first", "pending their release") says this item still owes work
    after it, so it is a dependency and is never closed as tracked there.
  - *Split off a blocked part.* When an item bundles an outcome deliverable now with
    one that waits on an open issue in this repository, declare `BLOCKED` with
    `blocked_reason` exactly
    `a split: this issue keeps "<part delivered now>"; "<part that waits>" waits on #<N>`,
    each part one sentence with no double quotes inside it.
    `ops/cron/lib/settle-ship-outcome.sh` files the waiting part as a new issue
    blocked on #N, comments the split here and runs this item again. When the whole
    item waits on the issue, declare `BLOCKED` on it as before.
  - *Accept a decided trade-off, in a fixed grammar.* A MEDIUM or LOW security
    finding (the `security` label or a `[Security]` title) stops only on a
    trade-off a cited requirement or spec already made, with a bound that limits
    the worst case, and no fix of this finding would need to change that
    requirement or extend it to a case it does not cover (#377): declare
    `BLOCKED` with `blocked_reason` exactly
    `an accepted risk: <the requirement or spec, and the trade-off it already
    made, one sentence>; bound: <what bounds the worst case, one sentence>;
    requirement change: none`, each part with no semicolon inside it.
    `ops/cron/lib/settle-ship-outcome.sh` matches this exact form to decide
    alone, without the owner. Use it only once you have decided the requirement
    itself would not need to change; otherwise state the stop in ordinary prose
    (never this form) so the owner is asked. Always phrase a CRITICAL or HIGH
    finding in ordinary prose too.
  - *Accept the bounded rest of a finding whose main fix merged, in a fixed
    grammar.* A LOW security finding (the `security` label; its body states
    `**Severity:** LOW`) whose main fix has merged, where what remains exposes no
    data and an existing limit bounds the harm, and no other reason above applies
    (#427): declare `BLOCKED` with `blocked_reason` exactly
    `a residual risk: <what can still happen, one sentence>; main fix: #<N>
    merged; bound: <the existing limit that bounds the harm, one sentence>; data
    exposed: none`, where `#<N>` is the merged pull request (`owner/repo#<N>` when
    it merged in another repository) and each part has no semicolon inside it.
    `ops/cron/lib/settle-ship-outcome.sh` checks on GitHub that the pull request
    merged, then decides alone. Use it only when all four hold; otherwise state
    the stop in ordinary prose so the owner is asked. Never use it for MEDIUM or
    above.
  - *The factory's own records are direction.* A comment headed
    `Scope (factory split, <date>)` is a split made under this rule: judge the item as
    scoped to what it keeps, as for an owner's dated scope section. A comment headed
    `Decision (factory, <date>): land it here` settles where the change lands. One
    headed `Decision (factory, <date>): accept and document` settles a MEDIUM or LOW
    security finding whose trade-off a requirement already made (#377), or a LOW one
    whose main fix merged and whose rest an existing limit bounds (#427): record it as
    an accepted risk in the project's security notes (what can happen, what bounds the
    worst case, and the requirement that chose it or the merged fix) and close the
    item; never `BLOCKED` on whether to accept it.
- **Everything else goes to the owner.** Ask only when closing would change what the
  project should be (a spec decision: say that the spec would have to change), or when
  no reason above applies and no rule above decides it, or when the item waits on a
  secret or credential only the owner can set (a Worker, Doppler or Actions secret, a
  third-party account): declare `BLOCKED` on it, naming the variable, never close it
  (#305). Give the reason the item looks closable, if any, and what you recommend.
