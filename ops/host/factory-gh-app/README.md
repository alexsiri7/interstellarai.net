# ops/host/factory-gh-app — the factory acts as a GitHub App, not as the owner

Why: since 2026-10-17 the factory has acted on GitHub with the owner's own token.
Round-the-clock PRs, reviews, merges and comments from a personal account look like
spam to GitHub's anti-abuse system, which flagged the factory machine user
(2026-10-13) and then the owner's account (2026-11-28), stopping everything.
An App acts as `<slug>[bot]`, has its own rate limits and short-lived tokens, and
a restriction on it does not take the owner's account down.

| File | What |
| :--- | :--- |
| `setup` | Owner-run, interactive (works over SSH). Creates the App under the org via a pre-filled link, stores its id + private key in archon's `~/.config/factory-gh-app/` (0600), guides the install, then checks a token per owner. `setup --check` re-runs only the check. |
| `factory-gh-token` | Runs as archon. Signs a JWT with openssl and prints an installation token for `--owner LOGIN` (cached until 10 min before expiry). `--installations`, `--jwt` for debugging. Only owners in `FACTORY_APP_OWNERS` get a token. |

```bash
ops/host/factory-gh-app/setup 2>&1 | tee ~/.local/state/claude-cmd/factory-gh-app-setup.log
```

Permissions: contents, pull_requests, issues, workflows, actions = write; checks,
statuses, metadata = read. No administration, secrets or members. Webhooks off.
The App is installable on any account so it can reach the owner's personal repos
until they move to the org; set it back to "Only on this account" after the move.

## Switching the factory over

`setup --enable` (only after `setup --check` passes) writes `FACTORY_APP_ENABLED=1`
to archon's `app.env`. `setup --disable` removes it. With it on:

- **Archon runs** (`archon-as-archon`'s `factory_app_env`) get `GITHUB_APP_ID`,
  `GITHUB_APP_SLUG` and `GITHUB_APP_PRIVATE_KEY_PATH`. Archon's built-in App mode
  then mints a per-repository installation token for each run and installs its own
  `gh` shim and git credential helper, so PRs, comments and pushes come from
  `alex-siri-ltd-factory[bot]`. Commits are authored by the bot too
  (`GIT_AUTHOR_*`/`GIT_COMMITTER_*`). Archon fails a run whose token cannot be
  resolved rather than fall back to the owner, which is why this is a switch.
  Installation tokens expire after an hour. A cron run is a standalone CLI with
  no server (no `ARCHON_PORT`), so until the engine served the refresh endpoint
  itself (alexsiri7/Archon `fix/cli-app-token-refresh`, 2026-12-03) every run
  that outlived its first token failed at publish: forge/`gh` 401s and pushes
  refused with "Invalid username or token". With that fix the CLI starts a
  loopback-only, key-guarded endpoint for the run's repository, and git is
  pointed at `git-credential-archon` instead of `~/.gitconfig`'s
  `gh auth git-credential`, which only echoes the expired `GH_TOKEN`. In the
  logs, `workflow.gh_token_refresh_unavailable` means a run is on its dispatch
  token again.
- **pipeline-health / issue-pickup's gh-factory gate** probes the App: a minted
  token's rate limit, identity `<slug>[bot]`, and the *owner's* profile (a flagged
  owner still hides the repos and stops Actions). Any way the mint itself can fail
  — not installed, a bad key, an owner off the allow-list, or a plain network blip
  hitting GitHub during the mint — holds launches, deliberately as durable as
  "not installed": a run that cannot mint a token cannot open a PR either way. The
  hosts.yml owner switch is skipped in App mode (there is no stored gh account to
  switch).
- **Trust gates** already list `alex-siri-ltd-factory[bot]` in `TRUSTED_AUTHORS`
  (also in `~/.config/archon-cron/trust.env`). `ops-self-update.sh` treats bot PRs
  like any non-owner PR: held for `--approve`/ops-pr-review.

Not covered yet (phase 2): the crons that run as asiri with the owner's own gh
(pr-maintenance merges, ops-pr-review, labels, review comments) still act as the
owner. They can use `factory-gh-token` the same way once phase 1 is proven.
`archon-serve.service` (webhook server) does not get the App env either.

Pilot after the App is installed: `setup --check`, `setup --enable`, watch one
factory run end to end (issue → bot PR → CI → merge), then leave it on.
