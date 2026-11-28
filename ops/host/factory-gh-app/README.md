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

Not wired yet: archon's `gh`/git still use the owner token. Next steps: a gh/git
credential helper calling `factory-gh-token`, trust gates (ops-self-update, the
public-repo trust gate, Lachesis) accepting `<slug>[bot]`, then a one-repo pilot.
