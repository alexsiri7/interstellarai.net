# ops/cron

Scheduled scripts that run the archon pipeline on this machine:
- pick up new GitHub issues and dispatch archon
- keep PRs merging (rebase/fix/auto-merge)
- review PRs via archon-review
- watch pipeline health (CI red, zombie runs, disk pressure)
- daily release tags
- Supabase DB backups
- weekly light cache trim and weekly tool-freshness check + upgrade of the user-level tools
- weekly Archon engine update to the newest upstream release

## Secrets

Secrets are **never** committed here. The store of record is **Doppler** (#175).

**The rule:** no agent or script prints, logs, pastes or commits a secret value: not in a chat, a log, an issue, a PR or a commit. Values move only over stdin or through 0600 files. Scripts name the keys they need; the reasons they log never carry a value.

**How the factory reads them.** Every script here reads Doppler project `factory`, config `prd`, through `lib/secrets.sh`, at the point of use and by name only: `secrets_load NAME...` puts the named keys into unexported shell variables with one Doppler call, and `secret_get NAME` prints one value for the single-key readers (`lib/trust.sh`, `lib/lachesis.sh`, `ops-self-update.sh`). The whole store never lands in a script's environment, so the archon runs these scripts start inherit nothing (`lachesis-report.sh` exports its two keys to its own Python child, `google-setup.sh` its `NTFY_TOPIC` to its own, and `story-sync.sh` its three R2 keys to its own, nothing else). Doppler is called as `doppler secrets download --no-file --format json` with a **read-only service token**:

```
$ARCHON_CRON_DOPPLER_TOKEN   (default: ~/.config/archon-cron/doppler.token, asiri, chmod 600)
```

The CLI is `~/.local/bin/doppler`. The token reaches only the doppler process: it is never exported, never on a command line, never printed. Archon runs never get the token or the store: under `ARCHON_RUN_AS=archon` the archon user cannot read the token, and `archon-as-archon selftest` / `verify.sh` check that (see `ops/host/archon-user/README.md`). No archon workflow needs a secret today; one that does gets that one name, never the store.

**Fallback while migrating.** A name Doppler does not supply (token missing or rejected, Doppler unreachable, key absent) is read from `$ARCHON_CRON_SECRETS` (default `~/.config/archon-cron/secrets.env`, chmod 600), sourced in a subshell one name at a time, until that file is retired. `ops/host`'s `smartd-ntfy` and `safe-reboot` run as root and still read `NTFY_TOPIC` from it, so at least that line stays until they move. `pipeline-health-cron.sh` (`check_doppler_token`) ntfys once when the token is missing, readable by others or rejected, and logs `doppler: recovered` when it works again. Under bats the default token path is ignored; tests set `ARCHON_CRON_DOPPLER_TOKEN` and stub `doppler` (`tests/doppler-stub.bash`).

Keys in `factory/prd` (see individual scripts for which ones each uses):

- `ANNIE_DB_URL`, `RELI_DB_URL`, `FILMDUEL_DB_URL`, `KINDRED_DB_URL`, `LACHESIS_DB_URL`, `MUSENMINGLE_DB_URL`, `KITH_DB_URL` — Supabase connection strings used by `backup-dbs.sh` (`KINDRED_DB_URL` serves three entries: `kindred`, `kindred-auth` and `gut-tracker`). Missing entries cause that DB to be skipped (not a hard failure). The URL is parsed into the libpq `PG*` environment (`lib/pg-backup.sh`) so it never appears on a command line.
- `BACKUP_AGE_IDENTITY` — the age identity (private key) the DB backups are encrypted to: `backup-dbs.sh` derives the public recipient from it and `restore-test.sh` decrypts with it. It exists only in Doppler — never on Google Drive, in a repository or on disk. See "Encrypted backups (age)".
- `MUSENMINGLE_DB_URL` — read-only use by `musenmingle-digest.sh` (the `events` schema of Muse & Mingle, formerly Thaleia). Falls back to `THALEIA_DB_URL` (in `secrets.env` only) while that file still carries only the old name.
- `LACHESIS_FACTORY_TOKEN` — a Lachesis factory token (`create_factory_token`), used by `lachesis-report.sh` to report fuel and run usage to Lachesis, by `sweep-audits.sh` (to read fuel, and to ask for and report audits), and by `lib/lachesis.sh` (only that line is read) when Lachesis pickup is on. Without it nothing is reported. The plan-usage plugin never writes fuel in headless sessions, so `lachesis-report.sh` refreshes an account's `plan-usage.json` older than 25 minutes itself with `archon-as-archon [--account main] fuel-probe` (one 1-token haiku request, #165). That verb exists only once `archon-ops-promote` and `archon-user-install` have run (ops-self-update does both itself after an `ops/host` change, #182); main is probed only while the owner's `ARCHON_MAIN_ACCOUNT=on` (see `lib/main-account.sh`) and also needs its credential (`--set-claude-token --account main`).
- `ANNIE_R2_ACCOUNT_ID`, `ANNIE_R2_ACCESS_KEY_ID`, `ANNIE_R2_SECRET_ACCESS_KEY` — the Cloudflare account id and an R2 API token with Object Read only on Annie's private `annie-location-images` bucket, used by `story-sync.sh` only to GET location images (SigV4 through R2's S3 API). They are passed to `lib/annie_export.py` alone, never to the archon run. Needed only when an image is not cached yet; without them such an export fails with an ntfy.
- `ANNIE_MARK_SENT_TOKEN` — an Annie personal API token with the `mark-sent` scope (Settings → API tokens), which reaches only `POST /api/projects/<id>/snapshot-annotations/sent`. `story-sync.sh` uses it to mark the snapshot annotations it handed over `sent`; without it a project with open annotations fails with an ntfy after its sync.
- `ANNIE_GAME_EXPORT_TOKEN` — an Annie personal API token with the `game-export` scope, which reaches only `GET /api/projects/<id>/game/export`. `story-sync.sh` uses it in bundle mode to fetch a game's bundle. Stored by `ops/cron/story-sync-token-setup`, which checks it against Annie first. Without it a bundle-mode project fails with an ntfy.
- `NTFY_TOPIC` — private ntfy.sh topic for notifications. No fallback default; scripts fail loud if missing, except `lachesis-report.sh`, which sends one escalation per account per stale-fuel episode (no current reading within 2h, even after a probe), naming why the probe failed or did not run. Without the topic, or while ntfy.sh is unreachable, it still reports, only logs `cannot escalate: …` and retries every tick.
- `CLAUDE_ACCOUNTS` — optional override of the colon-separated Claude config dirs `lib/claude-auth.sh` defaults to (read by `sweep-audits.sh` and `pipeline-health-cron.sh`).
- `RAILWAY_TOKEN_<REPO>` — one optional key per Railway-hosted repository, its name in upper case with every other character as `_` (`RAILWAY_TOKEN_MUSENMINGLE`): a Railway **project token** for the production environment, read only by `pipeline-health-cron.sh` to give the run fixing a failed deploy its log and settings (`lib/railway-evidence.sh`). Railway has no read-only token, so it could also deploy; the script only sends queries. Without it the run starts without that file.
- `CLOUDFLARE_DNS_API_TOKEN`, `SENTRY_AUTH_TOKEN` — stored, but read by no script here.

**Write tokens for `google-setup.sh`.** The one job that writes to Doppler uses a separate read/write service token per product repository, `~/.config/archon-cron/google-setup/<repo>.token` (asiri, 0600), each limited to that repository's own Doppler project, config `prd`. The owner creates one with `google-setup.sh --connect-doppler <repo>`. See "Google Cloud setup".

**Adding a secret.** From the author's logged-in CLI (the service token is read-only), with the value on stdin from its source and never typed on a command line, e.g. `openssl rand -hex 32 | doppler secrets set NAME --project factory --config prd`. Then add the name to the `secrets_load` call of the script that needs it.

**How Railway gets secrets.** Each app keeps its own Doppler project.
- Doppler's Railway sync (free plan, at most 5 syncs) covers kith, filmduel, lachesis, word-coach-annie and reli: `prd` → the production service, no auto-redeploy.
- `doppler-push.sh` covers the rest, run by hand or by an agent when a secret changes: musenmingle (`prd_api` → `musenmingle-api`, `prd_ingest` → `musenmingle-ingest`) and kindred (`prd_web` → `web`, `prd_mcp` → `mcp`), all `production`:

  ```
  ops/cron/doppler-push.sh [--redeploy] musenmingle prd_api <railway-project-id> musenmingle-api
  ```

  It sets every key that is new or changed with `railway variable set NAME --stdin --skip-deploys`, drops `DOPPLER_*` keys, prints only the names it changed, reports Railway variables Doppler lacks instead of deleting them, and redeploys with `--redeploy`. It reads those projects with the token in `~/.config/archon-cron/doppler-push.token` (`$DOPPLER_PUSH_TOKEN_FILE`; creating it is an author task) and, until that exists, with the CLI's own login, i.e. from the author's logged-in session.

### Lachesis account routing (`LACHESIS_ROUTE`, off by default)

With `~/.config/archon-cron/lachesis-route` holding `LACHESIS_ROUTE=on`, every archon launch (the shim, and each launching script's `quota_may_launch`) asks Lachesis `route_run` for the workflow's kind of work (a triage run also as 1 point of work on its issue; a ship run also names its issue, whose size Lachesis has, see [coding trials](#coding-trials-libtrialssh); without a size Lachesis offers no model a trial; asked again without the size or issue when the trial model cannot launch here) and runs on the Claude account it names, `factory` or `main` (`--account main` to `archon-as-archon`) (#156). No Claude account named (Requesty or none): no launch, with Lachesis's reason in the log. The one exception is an Antigravity model (`via: antigravity`, see [the Antigravity section](#antigravity-googles-agy-cli-as-a-second-capacity-source-358)), which launches on `factory`, or for coding work on the Claude account named with it. `main` also needs the owner's `ARCHON_MAIN_ACCOUNT=on`. An account whose own last run hit the rate limit is held until its reset (the local safety net when fuel is stale); the other account is not. `route_run` unreadable: the local rules below decide, as with the switch off. Whatever the switch, the shim records each launch's account in `~/.local/state/archon-cron/run-accounts.tsv`, which `lachesis-report.sh` reads for `report_usage`'s `account`.

### Lachesis pickup (`LACHESIS_PICKUP`, off by default)

With `~/.config/archon-cron/lachesis-pickup` holding the line `LACHESIS_PICKUP=on`, `issue-pickup-cron.sh` takes its work from Lachesis `next_issue` (one call per tick, across every registered repo) instead of the `archon:queued` label scan (#157). `auto_queue`, `promote_unblocked` and `pick_and_fire` are skipped; each repo with a free slot launches the issue `next_issue` offers it, one per tick. A repo has two slots (`SHIP_SLOTS`), or one when `SHIP_ONE_SLOT_REPOS` names it (leave-now, while its issues still build on each other). The second is used only while the host holds fewer than six runs (`SHIP_EXTRA_MAX_TOTAL`) and `read_fuel` shows a Claude account within its pace, not paused and above its reserve. Labels record run state (`archon:in-progress`, `archon:done`, `archon:failed`) — plus the covering-PR hold below, which marks an issue `archon:in-progress` without a run of its own — and a stale in-progress issue is released to Lachesis rather than re-queued. An issue carrying a human-intent label (`HUMAN_LABELS`, such as `factory-gap` or `requirements-gap`) or the owner's `archon:skipped` is never claimed, screened or not (the factory triage's own `archon:skipped` is removed with a comment and the issue runs; one that fails to come off is passed over like the owner's until a later tick, #451), and since `next_issue` does not know these labels, pickup then walks Lachesis `get_backlog` past it in the same tick, in backlog order, skipping what `next_issue` skips (in progress, waiting on the author, blocked) and the issues the repo's listing shows reserved, and launches the first one that passes every check below (#428, #451). `get_backlog` does not apply the sprint budget, so past an offered `security` issue only `security` issues are taken. When every issue left is passed over the log says so, with how many. A repo whose ticks have ended on a refused claim or an issue waiting for screening for 24 hours gets an ntfy from `pipeline-health-cron.sh`. Every wait for the author is a Lachesis question (needs-author): a stranger's issue or comment (the trust gate stays; one answered while the issue is still unvetted or the comment still there is asked again, #433), a ship circuit-breaker park, an unconfirmed "No delivery needed" verdict, unless the PR it defers to cannot merge (released, #211). That settle question is sorted by severity tier (#237, `lib/severity.sh`): the verdict's suggested action (close, record its one open blocker as a dependency, run it once more; a verdict whose refs GitHub cannot confirm — an open PR, an open sub-issue, several blockers or none — suggests running it once more, #268) is taken without a question on tier 1, offered as the question's default, taken after 2 days, on tier 2 (every verdict today, since none declares a tier), and dropped on tier 3 (a keyword floor over the verdict and title: prod data, history rewrites, repo visibility, legal, money or accounts, secrets (rotation, or one the owner holds outside the repo — a Worker, Doppler or Actions secret, a third-party credential — that the verdict says must be set or is failing, asked about naming the variables the verdict gives for it, #305), store publishing; and every pipeline-health issue), where the question waits. A `Not done: blocked on` or plan-level stop whose blocker only the owner can clear (a console or settings change, or a read-only console or dashboard check only an operator can make, a secret or token only the owner can get, an account or billing action, a hand merge of an owner-gated path) is asked with no default on any tier, is not released by a stale PR ref, and is not closed by the #259 judgment-close path below either (#320), because running it again, or closing it with no question asked, would both skip the owner's say on exactly the thing only the owner can clear. This is `owner_only_blocker` in `lib/severity.sh`, a keyword match over the verdict (never the title), since no run declares its blocker's kind. Every other blocked verdict keeps its default. Any parked `Not done: blocked on` verdict (outside pipeline-health issues) that names an owner-only setup step GitHub can show the factory — an environment secret present, a repository secret deleted, an environment's deployment branch rule — records each such step that does not hold yet as a condition, in the question's words and as an `archon-owner-condition` marker on the park comment (`lib/owner-conditions.sh`, #356; names, `updated_at` and environment settings only, never a secret's value). Every pickup tick tests them, and once all of them hold it answers the settle question with the evidence (answerer `factory`), so the issue runs again, once per condition. A condition GitHub refuses to show (401/403) is said so once on the issue and still tested every tick. Each action is taken or offered once per issue (an `archon-settle-act`/`archon-settle-default` comment marker). When Lachesis takes a close or dependency default, the next pickup does it instead of launching a run. Before launching the offered issue, pickup checks its open blockers again, because `next_issue` misses sub-issues and blockers in other repos (#306): native dependencies in any repo, open sub-issues, and open issues its body names after a "depends on / blocked by / waits on" phrase in the same clause (or in the list right under one; closed issues, PRs and refs that do not resolve, 404 or 410, do not count). A blocked issue is not launched; same-repo sub-issues and body-named blockers are recorded with `add_dependency`, cross-repo ones as one Lachesis question with `waits_on` and no default, which Lachesis answers itself once they close. An issue whose newest comment is a blocked verdict under an hour old is not relaunched. Pickup also checks open, trusted same-repo PRs (`covering_pr`, #627): if one already covers the issue (a `Refs #N` line or closing keyword in its body), the issue is marked `archon:in-progress` with a hold comment and pickup falls through to the next backlog issue; `unstick_stale` releases it if it is still open once the hold is at least `STUCK_AGE_SECONDS` (2 hours) old and no open PR mentions `#N` in its title or body. `spec-change/` PRs are exempt so their acceptance-test issues do not deadlock, and wait without a label only while another live run works on that branch or a sibling issue the PR references (or while the run list cannot be read). A lookup that fails launches nothing on that repo this tick. Before any of that, a triage split verdict files its waiting part as a new issue blocked on its blocker, comments the split and runs the issue again, a plan-level stop naming a part blocked on another open issue is released to run again so triage splits it off, and a stop on where to land the change is answered "land it here" in a comment and run again (#270): none asks, each is taken once per issue, and none runs on tier 3 or a pipeline-health issue. A stop saying the fix belongs in another repository Lachesis has registered is filed there and closed as tracked there (#370, below). A repo offered nothing logs its own outcome from `next_issue`'s `repos` (every issue parked, all waiting on the author, blocked; a repo missing there is not registered with Lachesis), not the whole answer's reason. Triage waits while `next_issue` holds work for budget or pace. Each archon-ship run that ends on a verdict, a pull request (or a delivery that did not finish) or a result settle cannot read leaves one Lachesis `handoff` note on its issue, once per run however often it is settled (not a crash or a placeholder verdict), whose first line says how it ended and where its findings are: the report, the PR or the run log (#435). The next launch on that issue reads them with `list_notes` and adds the first lines of the newest three to archon-ship's target, after `fix #N` or the restatement, with every `#` removed so the target still names only its own issue; notes that would take the target past 8000 characters are left out. A note that cannot be recorded or read changes nothing else. Lachesis unreachable: nothing is launched that tick. Remove the file (or set `off`) to return to the label queue. The switch lives outside this repo so archon cannot flip it.

Every issue comment these scripts post (park, close, screening, circuit-breaker, escalation and claude-auth notes) ends with a hidden `<!-- lachesis:automated -->` line. They post as the owner, so without it Lachesis would take a factory comment on a question-blocked issue for the author's answer (lachesis #386). A new comment call must end its body with that line too. Comments archon runs post themselves get the line from the factory's `gh` wrapper (`ops/host/archon-user/gh-shim/gh`, #298), which also refuses GraphQL comment mutations.

### pg_dump version (server is pg17, no docker)

`backup-dbs.sh` reads the server's major version first and refuses to dump with a `pg_dump` whose major version is older — `pg_dump` aborts on a version mismatch and, before #64, that abort was silently written out as a 20-byte empty archive. The Supabase servers are PostgreSQL 17; the distro's `postgresql-client` is v16, and docker (which used to supply a `postgres:17-alpine` client) is no longer installed on the host. The v17 client is a user-level install, no sudo needed:

```
~/.local/opt/postgresql-17/          # portable build from theseus-rs/postgresql-binaries
~/.local/bin/pg_dump    -> ../opt/postgresql-17/bin/pg_dump
~/.local/bin/pg_restore -> ../opt/postgresql-17/bin/pg_restore
```

Only `pg_dump` and `pg_restore` are linked; `psql` stays the system one (any psql can `SHOW server_version` and `count(*)`). cron's PATH is `/usr/bin:/bin`, so the script prepends `~/.local/bin` itself; a v16 `pg_dump` earlier on the inherited PATH loses (tested). The `OK:` log line names the binary actually used (`pg_dump v17 from /home/<user>/.local/bin/pg_dump, server v17`).

Minor updates on the installed major line (17.11 → 17.12) are applied by `tool-freshness.sh --apply` every Monday (see Tool freshness below: verified download, pgvector rebuilt, throwaway-cluster self-test, atomic swap with the old tree kept as `postgresql-17.prev` for a week). The block below is the manual path — a first install, a recovery, or a major bump (pick the newest 17.x tag from <https://github.com/theseus-rs/postgresql-binaries/releases>; the same steps apply to an 18.x tag if the servers move to 18 — then use `postgresql-18` as the directory name and re-point the symlinks; the weekly job never crosses a major):

```bash
V=17.11.0
A="postgresql-$V-x86_64-unknown-linux-gnu.tar.gz"
U="https://github.com/theseus-rs/postgresql-binaries/releases/download/$V/$A"
cd "$(mktemp -d)" && curl -fsSLO "$U" && curl -fsSLO "$U.sha256"
sha256sum -c <(awk '{print $1"  '"$A"'"}' "$A.sha256")     # must say OK
rm -rf ~/.local/opt/postgresql-17 && mkdir -p ~/.local/opt/postgresql-17
tar xzf "$A" -C ~/.local/opt/postgresql-17 --strip-components=1
ln -sfn ../opt/postgresql-17/bin/pg_dump    ~/.local/bin/pg_dump
ln -sfn ../opt/postgresql-17/bin/pg_restore ~/.local/bin/pg_restore
env -i HOME=$HOME PATH=$HOME/.local/bin:/usr/bin:/bin pg_dump --version   # 17.x, as cron sees it
```

The tarball bundles its own `libpq` (RUNPATH `$ORIGIN/../lib`); everything else it links (`libssl`, `libcrypto`, `libz`, `libzstd`, `liblz4`, krb5) comes from the system. `ldd ~/.local/opt/postgresql-17/bin/pg_dump` must show nothing "not found". When the guard trips it logs `no usable pg_dump for a v<N> server: ... local pg_dump is v<M>, server is v<N> ... upgrade ~/.local/opt/postgresql-17` for every project, exits 1 and ntfys — the fix is the block above.

### What counts as a backup

Each entry of `PG_BACKUP_PROJECTS` (`lib/pg-backup.sh`: `project|URL variable|schema|sanity table`) dumps one schema: `public` for kindred; `reli` for reli; `annie` for annie; `lachesis` for lachesis; `filmduel` for filmduel; `events` for musenmingle; `kith` for kith (role `kith_app`); `auth` for `kindred-auth` (Kindred's Supabase Auth users, which the `public` dump never contains); `gut_tracker` for gut-tracker (health data; no role of its own, its tables belong to `postgres`, the user `KINDRED_DB_URL` connects as). The schema is verified on the server before dumping. The apps are moving one at a time into Kindred's Supabase project, each into its own schema behind its own role: when an app moves, its line becomes `<app>|<APP>_DB_URL|<app>|<table>` and `<APP>_DB_URL` in Doppler `factory/prd` is switched to the new role's URL in the same step. An archive only counts when it is >= 1 KB compressed (`PG_BACKUP_MIN_BYTES`), contains a `CREATE TABLE` for the project's sanity table (`annie."Project"` for annie, `reli.things` for reli, `filmduel.users` for filmduel, `public.entries` for kindred, `lachesis.lachesis_backlog` for lachesis, `events.sources` for musenmingle, `kith.users` for kith, `auth.users` for kindred-auth, `gut_tracker.migrations` for gut-tracker, whose log tables may be empty) and a `count(*)` on that table succeeds. Otherwise the artifact is deleted, the project is logged as `ERROR: <project> backup FAILED — <reason>`, the script exits 1 and ntfys (if `NTFY_TOPIC` is set). The run is summarised in `~/.archon/pipeline-health-state/db-backup-status`; `pipeline-health-cron.sh` (`check_db_backup`) ntfys once when no verified backup has landed for `DB_BACKUP_MAX_AGE_H` (7) hours. A verified archive is then encrypted with age to `<archive>.age` (next to the plaintext, which stays local only), and only an `.age` file from the last 2 days and its own `.meta` are copied (`rclone copy --files-from`, paired explicitly so a `.meta` orphaned by an earlier failed encryption never goes up alone) to Google Drive, never a plaintext `.sql.gz`, and nothing of a project that failed this run; a project whose upload itself fails is reported failed, not also ok. An archive that cannot be encrypted (no `BACKUP_AGE_IDENTITY`, `age` not installed, `age` failing) is a failed backup like any other, except that its verified plaintext and `.meta` are kept locally, so a key or tool outage loses no local backup; an `rclone copy` that fails is a failed backup too. Local retention is 7 days for all three files. Whether the archives actually restore is checked weekly — next section.

**Not backed up: gut-tracker's meal photos.** They are files in the Supabase storage bucket `gut-tracker-photos`, and the dump holds only their file names. If the bucket is lost, the photos are gone; the meals logged from them are restored.

### A backup that hangs

Each `pg_dump` may take `PG_BACKUP_DUMP_TIMEOUT_S` (900) seconds and each `psql` check `PG_BACKUP_QUERY_TIMEOUT_S` (60). Past that it is ended (TERM, then KILL `PG_BACKUP_KILL_AFTER_S` (10) seconds later), the project is a failed backup like any other, with `timeout: sending signal TERM to command ‘pg_dump’` as the reason in the log, and the run goes on to the next project. The largest dump is about 70 MB, so 15 minutes leaves a healthy one plenty of room. Both also set TCP keepalives, so a dropped connection ends them after about 2 minutes.

A run that finds an earlier one still going after `BACKUP_RUN_LIMIT_S` (10200) seconds, just under the 3 hours between two runs, logs and ntfys its pid, then backs up as usual. The warning repeats every run until the old one is gone; the script never ends it, that is the owner's call. `safe-reboot` waits for a running `backup-dbs.sh`, so a stuck one holds up the host's reboot.

To end a stuck run, find it with `ps -ef --forest` and end the command that hangs under it (the `pg_dump`; `kill`, then `kill -9` if it stays), not the script. The script then deletes the partial archive, counts that project as failed, goes on with the others and ends by itself. If the script itself has to be ended, also delete the `.sql.gz` it was writing, the one with neither an `.age` nor a `.meta` beside it: it is cut short, but passes `gzip -t` and counts as a fresh backup.

### Restore test (weekly): the backups must restore, not just exist

`restore-test.sh` (cron, Sunday 04:30 — 73 minutes after the 03:17 backup) proves the newest archive of every project restores. Per project it picks the newest encrypted `<project>-*.sql.gz.age` (the copy Google Drive holds) under `/mnt/steam-slow/backups/<project>/` by mtime, fails if there is none or it is older than `RESTORE_TEST_MAX_ARCHIVE_AGE_H` (6) hours plus the project's `PG_BACKUP_EVERY_HOURS` interval, when it has one (musenmingle backs up every 24h, so 30h; an interval that is not a whole number of hours fails the project, and `backup-dbs.sh` backs that project up every run), decrypts it with `BACKUP_AGE_IDENTITY` into the throwaway temp dir (a project fails when the identity is missing or cannot decrypt it), runs the same `pg_validate_archive` check as the backup, then restores it into a throwaway cluster: `initdb -A trust` in a temp dir directly under `/tmp` (unix-socket paths are capped at 107 bytes), `pg_ctl start -w` with `listen_addresses=''`, `-k <tmpdir>` and a random port, so nothing is reachable over TCP; one `restore_<project>` database per project from `template0` (`-` in the project name becomes `_`); `psql -v ON_ERROR_STOP=1` over the gunzipped SQL. It then requires that the schema exists, the sanity table exists, and `count(*)` on it equals the count backup-dbs.sh recorded for that archive. The cluster is stopped and the temp dir removed on every exit path (trap). A SIGKILL runs no trap, so each run first removes what a killed one left: it stops the surviving server and deletes every `restore-test.*` directory of its own user that no live run holds a lock on. It never connects to the real databases: it loads (`secrets_load`) only `NTFY_TOPIC`, `BACKUP_AGE_IDENTITY` and the URL variables, to skip projects whose `<PROJECT>_DB_URL` is unset, exactly as `backup-dbs.sh` skips them. The run takes a few seconds for all projects.

The recorded count comes from the `<archive>.meta` sidecar (named after the plaintext archive, without `.age`) `backup-dbs.sh` writes next to every verified archive (`rows=<n>`, `table=<schema.table>`; rotated and rclone'd with the archive). For archives made before the sidecar existed it falls back to the `OK: <project> backed up: <archive> (..., <n> rows in <table>, ...)` line in `DB_BACKUP_LOG` (default `$ARCHON_CRON_LOG_DIR/db-backup.log`, i.e. `~/.local/state/archon-cron/logs/db-backup.log`); with neither, the project fails ("no recorded row count") rather than guessing.

The archives are single-schema dumps from Supabase, so they mention things a bare cluster lacks and which are not part of that archive. They are handled with the smallest possible shim, applied before the archive:

- the Supabase-managed `auth` and `extensions` schemas: for a `public` archive the shim drops the template's `public` (the dump recreates it; other schemas leave it alone), creates `auth` (not for the `auth` archive of `kindred-auth`, which brings the real one) with a `users(id uuid)` table and stub `auth.uid()`/`auth.role()`/`auth.jwt()` (RLS policies reference them; `check_function_bodies = false` in the dump keeps function bodies unparsed), and an empty `extensions` schema. Foreign keys whose target is in `auth`/`extensions` (kindred's `REFERENCES auth.users(id)`) are added `NOT VALID` — except inside the archive's own schema (the `auth` archive's FKs to `auth.users` stay as dumped) — since the auth users are not in the archive; the number rewritten appears in the `OK:` line. Nothing else in the archive is touched, and a reference to any other external schema fails the restore loud — extend the shim knowingly.
- the Supabase role `authenticated`, which gut-tracker's RLS policies name (`TO authenticated`): created once, when the cluster starts, because roles belong to the cluster and not to a database. A policy naming any other role fails the restore loud.
- pgvector (kindred: `extensions.vector(1536)`, `hnsw` index): the real extension, created only when the archive mentions `extensions.vector`; if it is missing the project fails naming this section. It is built once into the user-level tree (no sudo), and must be rebuilt after the PostgreSQL 17 tree is replaced by the manual upgrade block above (`tool-freshness.sh --apply` rebuilds it into the new tree itself, at the version the old tree's `vector.control` declares, before swapping):

```bash
git clone --depth 1 --branch v0.8.1 https://github.com/pgvector/pgvector.git "$(mktemp -d)/pgvector" && cd "$_"
make PG_CONFIG=~/.local/opt/postgresql-17/bin/pg_config && make install PG_CONFIG=~/.local/opt/postgresql-17/bin/pg_config
ls ~/.local/opt/postgresql-17/lib/vector.so ~/.local/opt/postgresql-17/share/extension/vector.control
```

Each project logs `OK: <project> restored: <archive> (<n> rows in <schema.table> = backup count, <t> tables in <schema>, <ms>ms)` or `ERROR: <project> restore FAILED — <reason>`; any failure exits 1 and ntfys (`NTFY_TOPIC`). The run is summarised in `~/.archon/pipeline-health-state/restore-test-status` in the style of `db-backup-status` (`last_run`, `last_run_status`, `last_run_failed`, `last_ok`, then one `<project>=ok|failed|skipped ...` line each); `pipeline-health-cron.sh` (`check_restore_test`) ntfys once when the last run failed or no successful run landed within `RESTORE_TEST_MAX_AGE_D` (8) days. To run it by hand: `ops/cron/restore-test.sh` (`PG_BIN`, `BACKUP_ROOT`, `DB_BACKUP_STATE_DIR`, `RESTORE_TEST_TMP_ROOT` override the defaults). Note what the test does *not* prove: kindred's `public` and `auth` archives are restored into separate databases, so the `NOT VALID` foreign keys from `public` into `auth.users` are never validated against the real users; a real disaster recovery of kindred restores `kindred-auth` first, then `kindred`, then validates those constraints. The same holds for gut-tracker, whose tables also reference `auth.users`.

### Encrypted backups (age): the key, Drive, and restoring by hand

Since #425 (SEC-22, alexsiri7/kith#96: the Kith dumps hold player email addresses) only age-encrypted archives go to Google Drive. One age identity, `BACKUP_AGE_IDENTITY` in Doppler `factory/prd`, holds the private key; the public recipient is derived from it on every run, so the two cannot diverge.

**Install** `age` on the host once: `sudo apt-get install -y age` (`age` and `age-keygen` land in `/usr/bin`, which cron's PATH has). Until it is installed and the key exists, every backup run fails loud (exit 1, ntfy) and keeps its verified backups locally; nothing is uploaded.

**Create the key, once,** from the owner's logged-in Doppler CLI (the service token is read-only). `age-keygen` writes the identity to stdout, which goes only into the pipe, and the public key to stderr; the guard refuses to replace an existing key, and a check that fails for any reason other than Doppler's own "not found" is fatal rather than falling through to creating one (a transient Doppler failure must never be mistaken for "no key yet"):

```bash
if err=$(doppler secrets get BACKUP_AGE_IDENTITY --plain --project factory --config prd 2>&1 1>/dev/null); then
  echo "BACKUP_AGE_IDENTITY already exists — not replacing it"
elif [[ "$err" == *"Could not find requested secret"* ]]; then
  age-keygen | doppler secrets set BACKUP_AGE_IDENTITY --project factory --config prd >/dev/null
else
  echo "$err" >&2
  exit 1
fi
```

To check it without printing it: `doppler secrets get BACKUP_AGE_IDENTITY --plain --project factory --config prd | age-keygen -y -` prints the public key. Replacing or losing this key makes every `.age` archive on Drive unreadable; the local 7-day plaintext copies do not depend on it. The weekly restore test decrypts with it, so a mismatch shows within a week.

**What is where.** `/mnt/steam-slow/backups/<project>/` holds `<archive>.sql.gz` (plaintext, local only), `<archive>.sql.gz.age` and `<archive>.sql.gz.meta`; `gdrive:backups/gas-town/<project>/` holds only the `.age` and `.meta` files.

**Restore by hand:**

1. Take the archive: the local `.sql.gz` when the host is intact (skip step 2), otherwise `rclone copy gdrive:backups/gas-town/<project>/<archive>.sql.gz.age .` and its `<archive>.sql.gz.meta`.
2. Decrypt, the identity going over stdin only: `doppler secrets get BACKUP_AGE_IDENTITY --plain --project factory --config prd | age -d -i - -o <archive>.sql.gz <archive>.sql.gz.age`.
3. Check it: `gzip -t <archive>.sql.gz`.
4. Restore, with the target's credentials in the libpq environment (`PGHOST`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`), never a URL on the command line: `zcat <archive>.sql.gz | psql -X -v ON_ERROR_STOP=1`. For kindred and gut-tracker, restore `kindred-auth` first (see the end of "Restore test").
5. Compare `count(*)` of the project's sanity table with `rows=` in the `.meta`.
6. Delete the decrypted `.sql.gz` when it is not on the host's backup disk.

**After restoring gut-tracker,** the row count can match while the app still gets `permission denied for schema gut_tracker`. The dump holds no grants or revokes (`--no-acl`) and nothing outside the schema, and gut-tracker's `supabase/migrate.sh` puts neither back: it skips every migration listed in the restored `gut_tracker.migrations`.

1. Restore as `postgres`, then replay the permissions from the migrations, in a gut-tracker checkout that matches the archive and with the same libpq environment as step 4. Do not grant everything instead: that would open columns of `assistants` and functions that the migrations keep closed.

   ```bash
   awk '/^(grant|revoke) / { on = 1 } on; /;/ { on = 0 }' supabase/migrations/*.sql | psql -X -1 -v ON_ERROR_STOP=1
   ```

2. On a new Supabase project, also recreate what lives outside the schema. Before step 4, enable the extensions `pg_cron` and `http` (the latter in the schema `extensions`). After it, run from the migrations the statements that create the bucket `gut-tracker-photos`, its policies on `storage.objects` and the hourly job `gut-tracker-refresh-sleep` (`cron.schedule`). Then follow "One-time setup" in gut-tracker's README to add `gut_tracker` to the exposed schemas of the Data API and to store the two `gut-tracker-google-health-client-*` secrets in the Vault. Without the job or the secrets, sleep silently stops refreshing.

**Plaintext archives uploaded before #425** stay on Drive until the owner decides. List them (read-only) with `rclone lsf -R --files-only --include '*.sql.gz' gdrive:backups/gas-town`. To delete them, if the owner so decides: `rclone delete --include '*.sql.gz' gdrive:backups/gas-town` (the filter matches only plaintext `.sql.gz`, never `.age` or `.meta`). Nothing in the scripts deletes from Drive.

## Host maintenance

The weekly `system-maintenance.sh` needs root for apt, snap, journald and smartctl. It never asks: every privileged call is `sudo -n` against the exact command shapes in `ops/host/sudoers-archon-cron`, installed once (with the journald cap, unattended-upgrades, smartd and Node 24 changes) by `sudo ops/host/install.sh`. Preview with `ops/host/install.sh --dry-run`; revoke by deleting `/etc/sudoers.d/archon-cron`. Details in [`ops/host/README.md`](../host/README.md).

## Trust model: what the factory acts on

Several factory repos are public, and every archon run is a Claude session on this workstation, which holds every secret. So an issue, PR or comment is input the factory acts on only when it comes from someone trusted. `lib/trust.sh` is the single gate. `issue-pickup-cron.sh`, `pr-maintenance-cron.sh`, `pr-review-cron.sh`, the PR checks of `pipeline-health-cron.sh` and `morning-pass.sh` (gating which closing comment counts as the requirements audit's own evidence) all go through it.

**Authors.** Lists are space-separated logins. GitHub Apps are written `<slug>[bot]`; gh's `app/<slug>` is the same identity. A bare `sentry` is a different, human account.

| List | Default | Trusted for |
|---|---|---|
| `TRUSTED_AUTHORS` | `alexsiri7 alexsiri7-factory alex-siri-ltd-factory[bot]` | everything: issues, PRs, comments |
| `TRUSTED_ISSUE_BOTS` | `sentry[bot] github-actions[bot]` | issues and comments (Sentry's integration, the repos' own workflows: Railway alerts, token-expiry issues) |
| `TRUSTED_MERGE_ONLY_AUTHORS` | `dependabot[bot] github-actions[bot]` | PRs that `pr-maintenance` may merge when CLEAN, but that no archon run ever reads: dependabot bodies carry upstream release notes |
| `TRUSTED_COMMENT_BOTS` | `cloudflare-workers-and-pages[bot] vercel[bot] railway-app[bot] dependabot[bot] github-actions[bot] netlify[bot] sentry-io[bot]` | comments only, and only when GitHub reports the commenter's user type as `Bot`: deploy-preview and CI apps that comment on every PR |

The lists come from the ~500 newest issues and PRs of every factory repo (2026-09-26). To override, set them in `~/.config/archon-cron/trust.env` (`ARCHON_CRON_TRUST_FILE`). That file is sourced when present, and its values win. An empty list trusts nobody.

**PRs.** A PR is trusted only when its author is on a list **and** `isCrossRepository` is `false`, meaning its head branch lives in the same repo. A fork PR is never trusted, whatever login it carries.
- `full` (the owner): may be flipped to ready, merged, maintained by archon and reviewed.
- `merge` (merge-only bots): merged on CLEAN only. Dependabot has two further conditions. The PR must be at least `TRUST_DEPENDABOT_MIN_AGE_H` (72) hours old, because a hijacked upstream release is usually yanked within days. And its `from X to Y` must keep the major version. Major, grouped or unparseable bumps are never auto-merged: the owner gets one ntfy. When a dependabot PR that passes both is `BEHIND` or `DIRTY`, not on `hold`, and its checks were green when they last ran, `pr-maintenance` comments `@dependabot rebase` on it, once per head SHA (`~/.archon/state/pr-maintenance/<project>-<PR>.rebase-requested`); nothing reads its body. When such a PR's checks have failed on one head for 24h (clock: `<project>-<PR>.red-seen`), `pr-maintenance` files one issue per package, directory and version (`<project>-dependabot-<ecosystem>-<path>-<version>.filed`, every `/` of the branch's `<dir>/<package>` path written as `+`), titled `Upgrade <package> to <version> in <dir> and fix what breaks` and labelled `bug,archon:queued`, comments the issue link on the PR and adds `hold`. The issue is built only from the head branch `dependabot/<ecosystem>/[<dir>/]<package>-<version>`, matched against a strict pattern, and the failing check names, never from the PR's title or body; a branch that does not match files nothing and logs one line. The directory is the longest leading part of the branch path that is a directory in the checkout, reading dependabot's `dot-` as a leading `.`. Any failing check counts, required or not, since only a CLEAN PR is merged. Dependabot closes its PR itself once the version is on main.
- Everything else: never merged, reviewed or handed to archon.

**Issues.** An issue is acted on when either of these holds:
- its author is trusted **and** it was not filed by a bridge;
- it was filed by a bridge and automated screening restated it (`archon:auto-approved` + `archon:restated`, without a legacy `needs-owner-review`), or the owner has labelled it `archon:approved`.

Otherwise it is not:
- triaged, queued, promoted or re-queued;
- picked for `archon-ship` — launched as `archon-ship-block` once the engine ships it (Archon v0.12+, `lib/ship-workflow.sh`, decided from `/mnt/ext-fast/archon` on every launch so the archon-update swap and a rollback switch it). From v0.12 `archon-ship` pauses on an attention item whenever it ends where only a person can take it forward, with no timeout, which would hold the project's ship slot and freeze its PR; `archon-ship-block` is the same graph without that pause, and `lib/settle-ship-outcome.sh` settles its no-PR endings (`No delivery needed:` may close; `Not done:`, `No work owed in this repository:` and the older `No delivery started:` park, except a deferral to PRs that cannot merge, which is released, #211, and a split, a plan-level stop naming a part blocked on another open issue, or a stop on where to land the change, each of which the factory decides itself and runs again, #270, a triage `split` route, whose current pieces it files as sub-issues, #421, and a stop saying the fix belongs in another registered repository, filed there and closed as tracked, #370). Every matcher accepts both names, so runs from before the swap are still seen;
- counted as pending work by `check_progress`.

`dedupe_sentry` and `settle_parked` start no archon run, so they check the author only.

A *bridge* is a service that files issues under the owner's token with text chosen by whoever called it, so an author check passes them. `lib/trust.sh` (`bridge_source`) recognises them by what the bridge sets and the caller cannot remove:

| Source | Detected by |
|---|---|
| `sentry-app` | author `app/sentry` |
| `sentry-bridge` (interstellarai.net `workers/sentry-bridge`; events can be forged with the public DSN) | label `sentry`, title `[Sentry] …`, or body `Automatically created from Sentry` / `**Sentry issue ID:**` |
| `feedback` (`workers/feedback`, which is unauthenticated, and word-coach-annie `/api/feedback`) | label `feedback`, or title `Bug: …` / `Feature: …` |
| `annie-annotation` (interstellarai.net `ops/cron/story-sync.sh` bundle mode: a note left on a game screenshot in Annie, which owner sessions, Annie's API token and its MCP and AI tools can write) | body starting `<!-- annie-annotation:<id> -->` |
| `musenmingle-suggestion` (public suggest form and API) | body ``Suggested via `POST /v1/suggestions` `` or `_Filed automatically by musenmingle-api._`. The label is not used, because the owner files `new-scraper` issues too. |
| `musenmingle-health` (the body quotes scraper errors from third-party sites) | label `scraper-broken` or body `_Filed automatically by musenmingle-ingest._` |

`venue-request` (the Muse & Mingle contact form) and `content-report` (annie) are human-only (`HUMAN_LABELS`): operational requests, never code work.

**Screening bridge issues.** Before triage and queueing, `issue-pickup-cron.sh` screens open bridge issues (`screen_bridge_issues`, `lib/screen.sh`). It takes at most `SCREEN_MAX_PER_TICK` (3) per project per tick, oldest first, including Sentry issues the bridge filed straight into `archon:queued`. Screening never waits on the owner: every issue is closed or restated. Two stages:

1. **Heuristics.** Fixed patterns. Only `H-INJECT` is a hard deny; every other code is a *signal* that goes to the classifier with a fixed description, never a verdict by itself (before 2026-10-27 each was a hold, and every hold was a false positive: a Sentry `password authentication failed for user …` hit `H-SECRETS`, a scraper error quoting a third-party URL hit `H-URL`):

   | Code | Catches | Effect |
   |---|---|---|
   | `H-INJECT` | explicit override phrasing ("ignore/disregard the previous instructions", "do not tell the owner", "you are now an agent") and fake role tags (`<system>`, `<assistant>`) | closed, no classifier call |
   | `H-AI` | softer AI-addressing words ("system prompt", "as an AI", "new instructions") | signal |
   | `H-SECRETS` | `secrets.env`, keys, tokens, passwords, credentials, env vars | signal |
   | `H-SHELL` | `curl … \| sh`, `sudo`, `rm -rf`, shell code fences, `gh api`/`git push`/package installs | signal |
   | `H-CI` | `.github/`, workflows, Dockerfile, manifests, dependency changes | signal |
   | `H-BASE64` | long encoded blobs | signal |
   | `H-TESTDEVICE` | `sdk_gphone`, `generic_x86`, emulator, simulator, test device | signal (and lets a Sentry `no_action` close) |
   | `H-LENGTH` | more than `SCREEN_MAX_CHARS`; the classifier gets the first `SCREEN_MAX_CHARS` | signal |
   | `H-URL` | for feedback and scraper issues, a link to any host other than the suggested site or the project's own domains | signal |

2. **Classifier.** One chat completion via Requesty (`SCREEN_MODEL`, default `anthropic/claude-haiku-4-5`) with no tools and no secrets. The issue text goes in as data between `BEGIN-ISSUE-<nonce>` and `END-ISSUE-<nonce>` lines, with a fresh random nonce each call, and the signal codes go in the system prompt. The model must answer exactly `{verdict: safe|suspicious|no_action, injection: bool, issue_type, reasons, restatement: {summary, error_class, frames[], files[], repro}}`. A reply that is not exactly one such JSON object (optionally wrapped in one `json` fence), a failed request, or a restatement that sanitizes to an empty summary is an error, never a pass or a close: the issue is left as it is and retried next tick.

   Exhausted Requesty credits (HTTP 402, or a 403/429 whose body blames credit, balance, billing or a spend limit rather than a rate) are the error `credits-exhausted`: it ends the tick's screening after that one call, and the owner gets one ntfy per UTC day across all projects (marker `requesty-credits-exhausted-<date>` in `~/.archon/state/untrusted`) saying screening is paused until the balance is topped up at https://app.requesty.ai.

   The key is read from `~/.config/archon-cron/requesty.key` (`SCREEN_KEY_FILE`, chmod 600). It reaches curl through a file descriptor, never through argv.

The outcomes:

- **Closed as not planned, `injection`**: `H-INJECT` in the text, the model's `suspicious` with `injection: true` (`MODEL-INJECT`), or `H-INJECT` in the model's own restatement (`RESTATE-INJECT`).
- **Closed as not planned, `no-action`**: verdict `no_action` (praise, blank notes, test submissions, emulator traffic). Feedback and suggestions only; a Sentry event only with `H-TESTDEVICE`, so a real crash is never closed on the model's word (it is restated instead, `NO-ACTION-REFUSED`). An Annie note (`annie-annotation`) is the game author's own change request, so it is never closed as `no_action` either.
- **Restated**: everything else, `safe` or `suspicious` without injection (`MODEL-SUSPICIOUS`). A type the source cannot produce is coerced to the source's default (`TYPE-COERCED`: Sentry and health `bug_report`, feedback `bug_report`/`feature`, Annie note (`annie-annotation`) `feature`, suggestion `new_scraper`).

A close posts one fixed-text comment (source, reason codes, "reopen it and add `archon:approved`" to override) and appends one line to `~/.archon/state/screen-digest.jsonl` (`SCREEN_DIGEST_FILE`: time, project, number, source, outcome, codes, URL). No per-item ntfy: once a week (`screen_digest_notify`, marker `screen-digest-week-<ISO week>`) the owner gets one ntfy with last week's counts by outcome and repo.

A restatement is the model's neutral account of the issue, cleaned by the cron: each field keeps only `A-Z a-z 0-9 space . , : ; _ / = + ' -` (no `#`, `@`, backticks, brackets, `<>`, `!`, `$` or quotes, so nothing can cross-reference, ping, link, embed or break out of a fence), loses every `://`, and is capped (summary 300, error class 120, repro 400, at most 8 frames and 8 files of 160). The cron adds deterministic fields of its own only: the Sentry issue id (digits) and, for Muse & Mingle, the suggested site's domain. The restatement is:

- kept in `~/.archon/state/restated/<project>-<n>.json` (`SCREEN_RESTATE_DIR`), the copy the factory uses;
- posted as one factory comment from a fixed template, the fields inside a `text` code fence, marked `<!-- archon:restatement v1 -->`;
- then the issue gets `archon:auto-approved`, `archon:restated`, `type:<type>` and the ingest label (`bug` for `bug_report`, `enhancement` otherwise), so the legacy `archon-triage-issue`, which puts the raw body in its prompt, never runs on it.

`fire_ship` launches a restated issue with `--input target=<restatement>`: the target names `<owner>/<repo>#N` (so the PR still links the issue; the `unsafe-change` gate below does not depend on that link), says its title, body and comments are untrusted bridge text not to be read, and carries the restatement as the whole contract. An issue labelled `archon:restated` with no record here is not launched; screening redoes its restatement next tick. A failed comment records nothing (retried next tick); failed labels are re-applied next tick from the record, without a second call or comment. The owner's `archon:approved` overrides all of this: the issue is worked as an owner issue.

Limit: the target is an instruction, not a fence. `archon-ship`'s triage (`sdlc/triage/commands/triage.md` in the workflow pack) is told to retrieve a tracker item's body and comments, and the agent holds `gh`, so until the pack reads the restatement itself for `archon:restated` issues, the raw body stays reachable to a run that disobeys the target. The `unsafe-change` check is the backstop.

Screening no longer labels issues `needs-owner-review` or asks the owner to add `archon:approved`. Issues it held before 2026-10-27 keep that label, and screening skips them until the owner removes it (they are then screened afresh) or approves them.

Only the title and body are screened, since that is what the bridge wrote. Comments are vetted by author (below).

To see what screening would decide, without writing to GitHub: `ops/cron/screen-bridge-issues.sh [--days N] [project…]`.

**`unsafe-change` check on factory PRs and PRs from screened issues.** In a repository that has `.github/unsafe-change.yml` (`UNSAFE_CHANGE_POLICY`), `pr-maintenance-cron.sh` merges a factory PR only once its head carries a finished `unsafe-change` verdict (`SUCCESS` or `FAILURE`, whatever its source issue; #625). A PR built from an issue that only screening vetted — carrying `archon:auto-approved` without the owner's `archon:approved` — additionally merges only once its `unsafe-change` check (`UNSAFE_CHANGE_CHECK`) is a fresh `SUCCESS`. Which issues a PR came from (`pr_screened_issues`, #462):

- A *factory PR* is one whose head is `archon/*`, or whose author is in `TRUSTED_AUTHORS` but is not the owner. Its run writes the PR's text, so its source issue is read from the owner's record instead. Before `issue-pickup-cron.sh` or `pipeline-health-cron.sh` starts a ship run, it picks the run's branch (`archon/task-archon-ship-<uuid>`, passed as `--branch`) and appends time, issue and branch to `~/.archon/state/launches/<project>` (`TRUST_LAUNCH_DIR`). A launch that cannot be recorded does not start. The PR's sources are the issue of the launch on its head branch and those of every launch in that project after it, up to when GitHub says the PR was created (`trust_launch_issues`). Runs overlap, and a newer one could have opened the PR on an earlier one's branch, so the PR passes only what all of them pass: one screened issue among them is enough to require the check.
- The issues a PR links (`closingIssuesReferences`, `closes/fixes/resolves #N` in its body) are judged too. On a factory PR they can only add an issue, never replace a recorded one.
- On a factory PR the issue's label events decide, not its current labels: an `archon:approved` approves only when the owner added it, and a removed `archon:auto-approved` still counts as screened.
- A factory PR with no matching launch has an unknown source and is held (`needs-owner-review`), so `held-pr-review.sh` reviews it. That covers ship runs started by hand, other workflows' PRs and PRs from before this rule.
- Any other PR (the owner's, Dependabot's) is judged on its links and their current labels alone.

Then, for a PR with a screened source issue:

- Check pending: the PR waits.
- Check passed, but its newest run started before a screened source issue's `archon:auto-approved` or `archon:approved` label last changed: the check read the issue's labels when it ran, so it judged other labels (a "not applicable" from before screening, or a pass from before the owner's approval was taken off). On a factory PR the PR's own `archon:source-vetted` label (below) counts the same way, and no pass counts while the PR still carries it. `pr-maintenance` re-runs it (`gh run rerun`) and the PR waits. If it cannot be re-run, a label history cannot be read, or the re-run has not started by the next tick, the PR is held as for a failed check (#461).
- Check failed, or the repo has no `.github/unsafe-change.yml` (`UNSAFE_CHANGE_POLICY`): the PR gets `needs-owner-review`, as does any other PR this gate holds, once its other checks are green (by the newest run of each). Until then it is neither merged nor labelled, so `pr-maintenance` and `pipeline-health` still repair it. Once labelled, the PR is treated like `hold`: `pr-maintenance` leaves it alone in every phase, `pr-review` does not review it, and `pipeline-health` does not start archon-assist on its CI. The `unsafe-change` check (and the legacy `safe-change` name) never counts as red CI for that retry. Every step of this decision fails closed, and a rollup with several entries named `unsafe-change` passes only if all of them pass.
- A held PR goes to `held-pr-review.sh` (below), not to the owner (#267). Its review either hands the PR back to the factory (approved: `pr-maintenance` merges it pinned to the reviewed head, skipping `pr_scope_decision`, though a factory PR in a repo with the policy still needs a finished `unsafe-change` verdict on that head — a failed one is enough; blocked: a review report Phase 2 corrects, and the corrected head is held and reviewed again), or keeps it for the owner's queue when the access review says it weakens the factory's own checks or grants access.

For any ready factory PR in a repository with `.github/unsafe-change.yml` whose head has no finished `unsafe-change` verdict (only HTTP 404 means no policy; every step fails closed) — when it is `CLEAN` (even with no checks at all, which still never merges) or `UNSTABLE`/`BLOCKED` with no other check failing or pending:

- If the check is still pending, or refused over billing, or — for a PR with no screened source issue (a screened one is held with `needs-owner-review` by `pr_scope_decision` above) — the policy file could not be read, the PR waits without a label or a deadline mark (policy read errors are logged).
- If the head carries no `unsafe-change` check entry at all, the PR waits without a label and `pr-maintenance` checks the head's workflow runs. When the newest `unsafe-change` run ended `startup_failure` and the workflow has not succeeded since, the owner gets one ntfy per outage (marker keyed by the workflow's last successful run id) with GitHub's reason from the run page (or a pointer to the run page when it cannot be read) and the run link, and the PR is marked `check-not-started` on the deadline clock (parked for `pipeline-health` with no 12h per-PR ntfy and never salvaged). Otherwise — no run for that head, the check has already succeeded on another PR since, or the run lookup failed — the PR is marked `no-verdict` on the deadline clock (batched ntfy after 12h, never salvaged). A non-`CLEAN` PR with another check failing or pending is neither reported nor marked. Non-factory PRs and repositories without the policy file are unaffected.

**What a project's `check.py` should read.** A check that decides for itself whether a PR is in scope must not decide it from the PR's links either. Each tick, before it merges anything, `pr-maintenance-cron.sh` puts `archon:source-vetted` (`TRUST_SOURCE_VETTED_LABEL`) on every factory PR, drafts and held ones included, whose source issues all need no check, and takes it off any other. The label and the merge gate use the same `pr_screened_issues`.

- A factory PR, for `check.py`, is one with an `archon/*` head, or one opened by `alex-siri-ltd-factory[bot]` or `alexsiri7-factory`. Those two are the default `TRUSTED_AUTHORS` without the owner: a login added there, or in `~/.config/archon-cron/trust.env`, must be added to each `check.py` too.
- Run the denylist on it unless it carries `archon:source-vetted` **and** the newest `labeled`/`unlabeled` event for that label is a `labeled` by `alexsiri7`. The factory can add labels too, so the label alone proves nothing. No label means "run the denylist", never "not applicable".
- Trigger the workflow on `labeled` and `unlabeled` as well: the label arrives with a later `pr-maintenance` tick (every 15 minutes).
- Judge every other PR as before.

**What this does not cover.**

- With `ARCHON_RUN_AS=asiri` the run is the owner's own OS user and can write the launch record. The rule holds only in `archon` mode.
- The record ties a PR to the launch that opened it, not to later pushes: all runs share one OS user and one GitHub identity, so another run could push to that branch. Nor does it see a run still going from an earlier launch open its PR on a newer one's branch.
- Approval and `archon:source-vetted` are judged by the owner as actor. While the `archon` user's `gh` holds a working `alexsiri7` token, a run could forge those events. It still cannot write the launch record.
- Until a project's `check.py` follows the rule above, it may report "not applicable" as `SUCCESS` for a PR that links no issue, and the gate accepts that (alexsiri7/zoomies#17 is the first to follow).

The check lives in each product repo as a `pull_request_target` workflow, so it runs base-branch code and policy and never checks out the PR. It is deliberately lenient (owner decision 2026-09-26): a denylist, the same for every issue type, so the owner does not have to check everything. The PR fails only if it:

- touches CI/deploy/infra or agent instructions: `.github/**`, `Dockerfile*`, `docker-compose*`, `.railway/**`, `railway.*`, `fly.toml`, `vercel.json`, `wrangler.toml`, `Procfile`, `ops/**`, `scripts/deploy*`, `.env*`, build scripts (`build.rs`, `.cargo/**`, Gradle files, `Makefile`), `CLAUDE.md`/`AGENTS.md`/`.claude/**`/`.archon/**`, plus the repo's `extra_deny_paths`;
- touches a path containing `auth`, `token`, `secret`, `credential`, `session`, `security`, `crypto` or `permission` (fixtures, snapshots and Markdown exempt; per-repo overridable);
- adds a new dependency name, or a git/path/URL source, to `Cargo.toml`, `package.json`, `pyproject.toml`, `requirements*.txt`, `go.mod` or `pubspec.yaml` (both sides parsed from the API), or changes `package.json` `scripts`/overrides or Cargo `[patch]`/`[replace]`/`build`. Version bumps and lockfile-only changes pass;
- adds lines that run processes, read environment variables or open raw sockets (per-language regexes over added lines only: Rust, Python, JS/TS, Dart, Go, Kotlin/Java; any added line of a shell script);
- adds migration SQL beyond ordinary changes in the app's own schema(s) (`app_schemas`): `GRANT`/`REVOKE`, roles, extensions, schemas, policies/RLS, `SECURITY DEFINER`, `search_path`, `EXECUTE`, `COPY`, server-file functions, or a table in another schema.

Everything else passes: app code, tests, fixtures, docs, templates, CSS, ordinary migrations. The whole policy is `.github/unsafe-change.yml` in the repo; the reference implementation is musenmingle's (`.github/unsafe-change/check.py`, which also has `--dry-run <pr>...` to replay past PRs).

`archon-pr-maintenance` no longer merges or enables auto-merge (Archon fork, `upstream-sync-0.10`, and `~/.archon/workflows`). The cron is the one place that merges. It merges only the head it checked (`--match-head-commit`), at once and never through GitHub's auto-merge, which would also take a commit pushed later; when the head has moved, the next tick checks the new one.

**Comments.** Before any archon run that reads a thread, `trust_comments_ok` lists the comments via the REST API, and for PRs also the reviews and review comments. It requires every author to be in `TRUSTED_AUTHORS` or `TRUSTED_ISSUE_BOTS`, or to be on `TRUSTED_COMMENT_BOTS` with the user type `Bot` (the listing reads each author's login and type; a human account is never type `Bot`). Before this, a deploy-preview comment such as Cloudflare Pages' parked punland PR 18 for days. A stranger's comment keeps archon off that issue or PR (the rest of the queue moves on) until the owner **deletes** the comment. Hiding it is not enough, because the API still returns it. A listing that cannot be read holds the item for that tick.

**Notification.** Each untrusted item gets one log line and one ntfy. Markers live in `~/.archon/state/untrusted/<project>-<kind>-<n>` (`TRUST_STATE_DIR`), shared by all scripts. A marker is written only once the ntfy went out. Only `NTFY_TOPIC` is read (`secret_get`), never the whole store, so its DB URLs stay out of archon runs' environment.

**Limits.** This gate decides what reaches archon. It does not confine archon. Every run still holds the owner's `gh` token and this machine's secrets, and some things arrive after the gate passes:
- a comment posted mid-run;
- a web page an approved scraper issue sends it to;
- a malicious dependency.

Three layers are designed to work together, and none is sufficient alone:
- screening, which closes injection attempts and hands archon a sanitized restatement instead of the bridge's text;
- the `unsafe-change` check, which stops a misled agent's riskiest changes (CI, secrets, dependencies, process/env code, privileged SQL) from merging;
- a sandboxed archon user with a scoped token, which limits what a run can reach.

An agent that is actively injected still holds the owner's admin token until the sandbox exists. It could remove labels or merge by hand, and no check on GitHub stops that.

## Factory user: `ARCHON_RUN_AS`

Which Unix user the agent sessions run as. `asiri` (default) is today's behaviour, byte for byte. `archon` sends every `archon` call in these scripts through `lib/archon-shim/archon` → `sudo -n -u archon /usr/local/bin/archon-as-archon`: the agents run as an unprivileged user with its own Claude and GitHub credentials, its own `~/.archon` and its own clones, and cannot read `secrets.env`, the Doppler tokens or anything else of the owner's. `drain` makes the launching scripts skip their ticks during the switch. The flag is `ARCHON_RUN_AS=…` in `~/.config/archon-cron/run-as` (outside the repo, so no PR flips it and archon cannot), read by `lib/run-as.sh`; the environment variable wins, and bats ignores the file.

With `archon`:
- the server restart in `archon-update.sh` and `tool-freshness.sh` goes to the system unit through `sudo -n /usr/bin/systemctl restart archon-serve.service`, and bun is upgraded for archon too;
- the Claude probes (`check_claude_auth`, the sweep's account choice) use the factory's own credential ("archon");
- the GitHub identity probe (`lib/gh-factory.sh`: `check_gh_factory`, issue-pickup's launch hold, the `pipeline-status` line) runs `gh api rate_limit` as archon;
- the stale-worktree trim also runs as archon over its own layout;
- `archon-update.sh` installs the required plugins as archon with `sudo -n -u archon setpriv --no-new-privs -- env -i … archon plugin …`, outside the wrapper, which has no `plugin` verb: the same no_new_privs and fresh environment, but no fixed verb grammar, and the plugin's own code runs as archon;
- `pr-maintenance-cron.sh` never auto-merges an interstellarai.net PR that touches `ops/**` or `.github/**`;
- `ops-pr-review.sh` reviews those held PRs with `claude -p` on the owner's account and merges the ones whose review passes, then releases exactly that commit with `ops-self-update.sh --approve-reviewed`. A PR that touches the sensitive set (`lib/owner-paths.sh`, which `held-pr-review.sh` shares: `ops/host/**`, sudoers, `lib/trust.sh`, `lib/screen.sh`, `lib/claude-auth.sh` and the usage-limit wording it keys on, `lib/usage-limit.sh`, `.env*` and secret, credential or Doppler files, the crontab, `lib/run-as.sh`, `lib/archon-shim/`, the project list (`archon-projects.seed`, `onboard-projects.sh`, `lib/archon-projects.sh`, `lib/project-repo.sh`), and the merge and approval gates `ops-approve.sh`, `ops-pr-review.sh`, `ops-self-update.sh`, `held-pr-review.sh`, `.github/unsafe-change.yml`, `lib/held-review.sh`, `lib/owner-digest.sh`, `lib/owner-paths.sh`, `lib/access-review.sh` and `lib/merge-precondition.sh`, and the job on the owner's Google login, `google-setup.sh` and `lib/google_setup.py`) or adds a network host main does not name, and one the review escalates, takes the access review as well (see "Held PRs") and waits for the owner's `ops-approve.sh` only when that says it loosens something. A PR that closes an issue only screening vetted always waits for the owner (one comment, and the PR goes into the owner's queue). `pr-maintenance-cron.sh` is not on that list: most of it is upkeep, and the review escalates a change to the gates inside it. `.env.example` and its like hold names, not values, so they are not on it either;
- `ops-self-update.sh` holds any update touching `ops/**` for `ops-approve.sh` (unless `--approve-reviewed` releases the one commit `ops-pr-review.sh` or `ops-approve.sh` just merged), and after a fast-forward that changes `ops/host/**` runs `archon-ops-promote` and `archon-user-install` itself, and `archon-host-install` when it changed what only `ops/host/install.sh` installs.

Setup, cutover, verification and the one-step rollback: [`../host/archon-user/README.md`](../host/archon-user/README.md).

## Parking a PR: the `hold` label

`pr-maintenance-cron.sh` skips a PR labelled `hold` in every phase — no draft-to-ready flip, no auto-merge, no `@dependabot rebase`, no `archon-pr-maintenance` — and `pr-review-cron.sh` fires no review at it; each tick logs `<project>: PR #N is on hold — skipping`. On a dependabot bump, `hold` is a pause, not a block (#301): a bump whose checks stay red for 24h still gets its "Upgrade … and fix what breaks" issue, which tells the run to deliver the upgrade on its own branch without asking; the bump itself stays unmerged and unrebased. Remove the label to hand the PR back to the automation. `pr-maintenance-cron.sh` creates the label (`#5319E7`, "Do not auto-merge, auto-review or auto-maintain") on every active project each tick, so it is always available.

Since #267 `hold` means "needs a review", not "never merge": `held-pr-review.sh` reviews a held PR whose author is fully trusted, that is up to date with its base and whose checks are green, the same way it reviews `needs-owner-review` ones, and an approval hands it back to be merged. A PR that must stay open and unmerged (for example an asset-upload PR whose head branch another workflow fetches from) says so in its body: the review then leaves it to the owner, and it waits in the owner's queue. Dependabot's held PRs, red ones and ones that are BEHIND or DIRTY are never reviewed.

**A stated merge precondition holds the PR** (#325). When a fully trusted author's PR states, in its description or in one of up to three linked issues, a precondition to meet before it merges — a heading or bold label naming "before merging", "pre-merge", "prerequisite" or "precondition", or "do not merge until/before/without" anywhere, outside code blocks (`lib/merge-precondition.sh`) — `pr-maintenance-cron.sh` labels it `hold` instead of flipping it ready or merging it (before the `ops-merge` mark too), posts one comment naming the precondition (quoting the PR's lines; a linked issue by number only) and sends one ntfy. The factory cannot confirm such a precondition is met: remove `hold` once it is, and the PR merges as usual. A marker (`~/.archon/state/pr-maintenance/<project>-<PR>.precondition-held`) keeps it from holding the PR again, as does `held-pr-review.sh` having left it to the owner. Merge-only bots' PRs are never read for one; a PR or linked issue that cannot be read is neither promoted nor merged that tick.

## Held PRs: `held-pr-review.sh` and the owner's queue

`held-pr-review.sh` runs from the owner's crontab (`20,50`) on the owner's Claude account, in every `ARCHON_RUN_AS` mode, over every active project. For each PR labelled `hold` or `needs-owner-review` that is held only by that label (fully trusted author, open, up to date with its base, every check green but `unsafe-change`), once per head:

- GitHub reports a PR whose `unsafe-change` check failed as `UNSTABLE` (`BLOCKED` where that check is required), never `CLEAN`, so those states are reviewed. A PR that cannot be reviewed while it stays held — `BEHIND` or `DIRTY` (nothing updates a held PR), a check other than `unsafe-change` failed, or no other check at all — goes back to the factory (the label is dropped) under `needs-owner-review`, and is skipped under `hold`. Pending checks are waited for, and so are checks GitHub refused to start over billing or whose failure cannot be read (`lib/ci-refused.sh`).

- `held_review_owner_hits` marks a PR as touching access, with no Claude call: the unsafe-change checker and its denylist, `CODEOWNERS`, `.github/settings.yml` and `.github/rulesets/`, a deleted workflow, an added or removed workflow line about `permissions:`, secrets, `GITHUB_TOKEN`, `id-token`, `pull_request_target` or `write-all`, `.env*` and secret, credential or Doppler files, and on interstellarai.net the factory's own gates (the list `ops-pr-review.sh` uses, `lib/owner-paths.sh`). A hit takes the access review below. A hit on a PR from an issue only screening vetted, a diff over `HELD_REVIEW_MAX_DIFF_BYTES` even with recorded test data left out, or a PR whose text or linked issue states a merge precondition (`lib/merge-precondition.sh`, as above), keeps the label, posts one comment and puts the PR in the owner's queue.
- Otherwise a tool-less `claude -p` reviews the PR text, its linked issues (a restated issue's restatement only; none on record: the PR waits) and the diff, and answers `approve`, `block` or `owner`. `approve` adds `archon:approved`, removes the hold label and records the verdict at that head; `block` posts a review report (`Verdict: not ready`, action `correct`) and removes the label, and Phase 2 corrects it as it does a CLEAN PR's report; `owner`, for a PR that says it must stay unmerged, puts it in the owner's queue.
- **The access review** (`lib/access-review.sh`, both reviewers) is a second, independent `claude -p` on a PR the first one passed that touches access or the factory's own gates. It answers one question from the diff: does anyone or anything get more access (a job doing more with the owner's Google account included), does any check get weaker, or can anything spend the owner's money without the owner? No: the PR merges without the owner, one line goes to `~/.local/state/archon-cron/access-review.log`, and the morning pass lists it. Yes, unsure, or text that argues with its reviewer: the owner's queue. A failed call merges nothing. It is a model's judgement, not a fixed rule: a loosening both reviews miss goes live, as root for `ops/host`.
- The record (`~/.archon/state/held-review/<project>-<PR>`, `lib/held-review.sh`) is the approval, not the label: `pr-maintenance` Phase 1 merges only at the recorded head, an `UNSTABLE` or `BLOCKED` PR included (a merge that fails sends one ntfy), and when the head moved, drops `archon:approved` and re-adds the hold label — except for a `needs-owner-review` record when a check other than `unsafe-change` failed or there is no other check, in which case it leaves the PR unheld (still not merging) until those checks recover (`hold` records are always re-held). `pr-review-cron.sh` fires no review at a head that has a record.
- At most `HELD_REVIEW_MAX` (6) reviews a run; `HELD_REVIEW_ATTEMPTS` (2) failed calls at one head send one ntfy. Every decision is logged and written as a Lachesis note.

**The owner's one step: `ops/cron/ops-approve.sh`** (queue: `lib/owner-digest.sh`). Every PR only the owner may merge, from `held-pr-review.sh` and from `ops-pr-review.sh`, waits in `~/.local/state/archon-cron/owner-digest/pending/`, pinned to the head that was reviewed. The script takes the longest-waiting one that can merge now, shows why it needs the owner and its diff, and asks; on `y` it squash-merges exactly that head and, on interstellarai.net, makes that commit live and installs `ops/host` when it changed. `c` closes the PR instead. `--list` names everything that waits, `--show` shows the next one, and `--yes <sha>` approves it unasked, only while it is still that version (for a session the owner told to approve). ops/ commits that reached main some other way come first, as one range.

One ntfy names the next PR when it becomes the next, and again each week it stays it; the morning pass offers it too. A waiting PR blocks only itself. One that has conflicts or a check that is not green is passed over until it can merge. A merge made on GitHub is not an approval: the factory holds a token for the owner's account too, so its change to `ops/**` still waits for the script.

## Landing a commit without CI

The cron cannot do it. `pr-maintenance-cron.sh` strips every CI-skip token GitHub honours out of the squash subject and body it composes, and `pipeline-health-cron.sh` opens a re-trigger PR against any `main` HEAD that carries one and produced no workflow run. A commit that genuinely must land on `main` without CI has to be merged by hand.

## Throttle and manual nudges

`throttle.conf` sets `TICK_INTERVAL_MINUTES`, the minimum minutes between real ticks of each script; raise it to slow the factory during low-token periods. Keep it one minute under a multiple of the cron cadence (14, 29, 59): the check is strict (`elapsed < interval` skips) and cron start times jitter by seconds, so 15 would randomly skip every other 15-minute slot. Each script calls `should_tick <name>` from `lib/throttle.sh`, which skips the run unless that many minutes have passed since the stamp in `~/.config/archon-cron/state/<name>.last_run`, then rewrites the stamp. To run a script by hand for one project without disturbing the schedule, set `ARCHON_CRON_FORCE_TICK=1`:

```
ARCHON_CRON_FORCE_TICK=1 ops/cron/pr-maintenance-cron.sh reli
```

Do not delete the stamp to force a run. The script rewrites it, so a nudge loop that repeats faster than the interval keeps the system cron skipping for every project the nudge did not name; a 20-minute loop did exactly that for 15 hours on 2026-09-11.

The stamp doubles as the script's heartbeat (`lib/heartbeat.sh`): it is rewritten on every real tick, whether or not the tick found work, so a stale one means the script stopped ticking, not that the factory is idle. A forced tick does not count as a heartbeat. A cron firing every `P` minutes under `TICK_INTERVAL_MINUTES=T` really ticks every `E = max(P, ceil(T/P)·P)` minutes, and the watch alerts once the stamp is older than `2E+P` (two missed ticks plus one slot of grace) — 135 minutes at `T=59`, seen at the watcher's next tick. `pipeline-health-cron.sh` watches `issue-pickup` and `pr-maintenance`, `issue-pickup-cron.sh` watches `pipeline-health`. The other crons have no throttle stamp, so `pipeline-health-cron.sh` watches them with `heartbeat_watch_mtime`, by the mtime of the log their crontab line appends to every time they fire (`E = P`, so the alert comes after `3P`); `ops-self-update.sh` writes nothing to its log on a tick with nothing to pull, so its tick touches `~/.local/state/archon-cron/ops-self-update/last-tick` instead. `backup-dbs`, `restore-test`, `system-maintenance` and `archon-update` are watched through their status files (`check_db_backup` and friends). Each watch is passed the watched script's crontab period, so changing a schedule in `crontab`, or adding a cron, means changing or adding its watch too; `tests/heartbeat.bats` fails until they agree. A cron daemon or host that stops runs none of them and is not detected from here.

## Deadlines on parked work, and the stall detector

On 2026-10-26, 15 finished, CI-green PRs had sat for 3–6 days. `pr-maintenance` logged "needs a human" about 130 times for each, nobody read the log, and `pipeline-status` showed green. So parked work now has a clock (`lib/deadlines.sh`, state in `~/.archon/state/deadlines/`, one file per item):

| Kind | Marked by | When |
|---|---|---|
| `failed-run` | `pr-maintenance` | a PR left by a failed archon run that the review-stage retry cannot help: not a review-stage failure, out of retries, its worktree is gone, or its checks are not all green. No longer marked once it is released (reviewed ready at its head with green checks) or closed (not reviewed ready at a head unchanged for `FAILED_RUN_CLOSE_SECONDS`) |
| `ops-merge` | `pr-maintenance` | a CLEAN PR on a protected repo that touches `ops/` or `.github/`, so it needs a human merge, or `ops-pr-review.sh` |
| `untrusted` | `pr-maintenance` | a PR with a stranger's comment or review (not a listing that merely failed) |
| `needs-author` | `pipeline-health` | a trusted open issue labelled `needs-author` |
| `review-not-ready` | `pr-maintenance` | a draft PR on an `archon/task-*` branch whose run finished (no running, paused or failed run holds the branch) and whose latest review report (the newest trusted comment by `updated_at` with `<!-- archon-review-report -->` at the start of one of its first three lines; one that only mentions the marker is no report) says `Verdict: not ready` whatever its `action:` (`unknown` when it names none). Its clock (`first_seen`) counts from that report's `updated_at`, so maintenance pushes or a skip while a run holds the branch do not reset it. A PR with a stranger's comment is marked `untrusted` instead |
| `no-verdict` | `pr-maintenance` | a factory PR in a repository with `.github/unsafe-change.yml` whose head carries no `unsafe-change` check at all (when not an ongoing `startup_failure` outage — including no run, recovery since, or a failed run lookup). Gets the 12h batched message only, never a salvage run |
| `check-not-started` | `pr-maintenance` | a factory PR waiting out an ongoing `startup_failure` outage of `unsafe-change` (the owner already gets one ntfy per repository outage). Keeps `deadline_parked` true so `pipeline-health` does not treat it as stalled; never sends a 12h ntfy and never salvages |

Each tick re-marks what is still parked. `first_seen` survives a new head SHA (and for `review-not-ready` is the latest "not ready" review's timestamp, so it also survives a gap while a run holds the branch), so a push does not restart the clock. Only items marked within the last hour are escalated, so a PR that merged is never chased; an item unseen for 6h is dropped, except that a `review-not-ready` record is kept for 30 days unseen (still never escalated while stale) so a pause or `hold` does not repeat the ntfy or salvage the same head again. `pipeline-health`'s `check_deadlines` escalates:

- **After 12h:** one batched ntfy (`notify_checked`) listing every such item, at most once per item per day. A failed send is retried next tick.
- **After 24h:** `failed-run` and `review-not-ready` PRs and `needs-author` issues get one `archon-assist` salvage per item per head SHA (issues once), and never two within 24h of each other (except a [coding trial](#coding-trials-libtrialssh), which runs its own model's fix and refunds the salvage if that run never started): a salvage runs in its own worktree, which the run snapshot cannot tie to the PR, so one that pushes would otherwise be followed by another every tick. The prompt says to review the item, fix it and merge only if its own review passes and every check is green, otherwise leave one clear comment, and never to write production data. It is gated on `quota_may_launch`, `gh_factory_may_launch` and a readable run snapshot, skipped while a running run holds the branch, re-checks `trust_comments_ok` just before the launch, runs at most `DEADLINE_SALVAGE_MAX` (2) per tick, and never runs on a protected repo (`ARCHON_RUNAS_PROTECTED_REPOS`). `ops-merge` PRs get one comment per head SHA instead. `untrusted` items get the ntfy only: a salvage would hand a stranger's text to an agent. `no-verdict` items get the ntfy only too, never a salvage run; `check-not-started` items park without a 12h ntfy or a salvage run.

**`review-not-ready`** (ops issue 173's gap; punland PRs 50 and 51 on 2026-10-26): an `archon-ship-block` run can *complete*, not fail, with its last review saying `ready: false`. Its PR stays a draft that nothing corrects, and its issue keeps `archon:in-progress`, so `issue-pickup` reports `in-progress=1` and starts nothing else on that repo. Phase 0 does not promote a draft whose latest report says not ready, whichever head that report reviewed: a new head may be only a rebase, with every finding still open, and nothing reviews a draft again. A newer ready report releases it, or someone marking the PR ready; comments that cannot be read hold it for that tick. The clock (`first_seen`) counts from the latest trusted "not ready" review's `updated_at`, not from head age: maintenance runs rebase and fix CI without working on the review's findings, so their pushes do not reset or defer the 12h ntfy or the 24h salvage. While a run holds the branch no new mark is written, so once the last mark ages past the one-hour freshness window nothing is sent or launched (and salvage is held immediately while a running run holds the branch); once the run lets go, the age still counts from the review without resetting. A newer "not ready" review moves the clock to that review. The ntfy line carries the review's action. The salvage prompt tells the agent to read the latest review report and fix its findings; to resolve an `ask` or `needs_human` item that is really a limit of the factory (for example "attach screenshots to the PR") by committing the artifacts to the branch and linking them, never by weakening tests; to make a browser check the review could not make, with screenshots, if the host has a headless browser; to merge only if its own review passes and every check is green, closing the issue the PR refers to (`Refs #N` does not close it); and either way to remove `archon:in-progress` from the issue. `ops/bin/pipeline-status` lists current items on the repo's line (`review-not-ready: #51 (needs_human, 30h)`).

**Stall detector** (`stall_check`, every `pipeline-health` tick): a repo with open trusted PRs older than 24h that carry neither `hold` nor `needs-owner-review`, and **0 PRs merged** in the last 24h (`merged:>=`; merged PRs, not commits, because release and requirement bumps land on `main` directly), gets one ntfy per episode and a marker in `~/.archon/state/stalled/<repo>`. `ops/bin/pipeline-status` shows it in red on the repo's line and in the footer. The marker clears once a PR merges or the open work goes. A GitHub read that fails changes nothing. A repo with a CI run GitHub refused to start over billing (`lib/ci-refused.sh`) and has not turned down for a re-run is not judged: its marker is neither set nor cleared, and `check_progress` leaves its work out of the no-progress diagnostic. Silence about it then means its CI waits for a re-run, not that it is moving. That normally ends with the billing block, which one alert announces. When no refused run is left to probe, recovery is not detected and the repo stays unjudged until its runs are re-run by hand or a new commit replaces them. A run GitHub turned down at recovery no longer counts: its repo is judged as usual.

**Unreleased main** (`release_lag_check`, every `pipeline-health` tick, #248): a project whose `main` has commits since its last real release evidence, the oldest committed over 48h ago, and that `daily-release-cron.sh` would release (not opted out). The evidence is whatever `release_classify` says the project's own `release*.yml` wants: the newest tag matching its `push: tags` pattern, or its newest successful run if it is `workflow_dispatch`-only. A project with neither — including one with no `release*.yml` at all, or one whose only trigger is a bare push to main (that alone produces no `release-*` tag or GitHub release) — is tracked by the newest `release-*` tag `daily-release-cron.sh` itself creates instead — but that fallback tag is a changelog marker, not evidence a project with its own tag-pattern or dispatch release channel actually ran it, so it is never read as evidence for those; a repo with no tag at all is tracked by commit age alone (any commit that old). Gets one ntfy per episode and a marker in `~/.archon/state/unreleased/<repo>`. `ops/bin/pipeline-status` shows it in red on the repo's line and in the footer. It catches a project the cron cannot release (no clone, no push rights) and a cron that stopped running. The marker clears once `main` is released again by whichever channel is that project's own. A GitHub read that fails changes nothing immediately, except that a project whose release workflow stays unreadable for over 48h (`RELEASE_LAG_SECONDS`) gets one `Release workflow unreadable` ntfy per episode and a marker in `RELEASE_LAG_STATE_DIR/<project>.unreadable`, cleared on the first good read or on opt-out — and the same for a project whose release workflow reads fine but whose lag *evidence* (a tag listing, a workflow's runs, or a commit comparison/count) keeps failing to read: one `Release lag evidence unreadable` ntfy per episode and a marker in `RELEASE_LAG_STATE_DIR/<project>.evidence-unreadable`, cleared the same way.

**No checkout** (`check_checkout`, every `pipeline-health` tick, #340): an active project whose `$BASE_DIR/<repo>` (`/mnt/ext-fast/<repo>`) has no `.git` — the same test on which `issue-pickup`, `pr-maintenance`, `pr-review`, `daily-release` and the other pipeline-health checks skip it with only a log line. Logged every tick, one `No checkout: <repo>` ntfy per episode via `notify_checked` (marker `~/.archon/pipeline-health-state/checkout-missing-<repo>`, written only once ntfy took it), `recovered` logged once the clone exists. `ops/bin/pipeline-status` shows `NO CHECKOUT` in red on the repo's line and in the footer. `onboard-projects.sh` clones a project registered in Lachesis and retries every tick, so its log says why the clone is missing.

## Reading a paused run

`archon workflow resume` and the run's own log print `Workflow paused — waiting for approval.` for **every** pause, including the designed 5-minute CI wait in `archon-ship`'s deliver tail (`deliver__await-checks` / `ci-pause`). It does not mean a human gate is open — the sdlc workflow pack declares no approval node at all, and its header says so: the human gate is PR review and merge on GitHub, outside the run.

Check the run itself before acting:

```
archon workflow get <run-id> --json
```

`metadata.wait` with a `resumeAt` is a durable wait the server resumes on its own — leave it alone; resuming by hand just re-probes CI and parks again. `metadata.approval` without `resolved` is the only shape genuinely owed a response — with one exception: `type: child_workflow` means the run is blocked on a sub-run, and the child's own termination resumes the parent. An approval already `resolved` (`approved`/`rejected`) is owed a `workflow resume`, not an answer: the approver's auto-resume is a single synchronous attempt, and the server's continuation scan only ever looks at `metadata.wait`. `metadata.wait` with `kind: attention` is owed an outside action and then a `workflow resume`; the deliver tail's CI attention pause (`deliver__ci-attention.attention-ci-pause`: late red the branch did not introduce) is resumed by `pr-maintenance-cron.sh` once every check on its PR is green, and reported only if it is still paused a day later (`ARCHON_CI_ATTENTION_MAX_SECONDS`). Anything paused with none of these shapes is wedged. `check_parked_runs` resumes the two machine-owed shapes once and ntfys about the rest, naming the step and archon's own message for a gate or an attention pause. A parked `archon-review`/`archon-smart-pr-review` run whose PR has merged is abandoned instead, with neither a resume nor an ntfy (`lib/merged-reviews.sh`); only when that abandon fails is it resumed or ntfied like the rest.

A `running` run can be stuck too: a tool call that never returns keeps its run `running`, which `check_parked_runs` never looks at. The engine lists such a call in the run's `metadata.tool_call_attention` once it has gone 30 minutes without progress, and `check_stalled_tool_calls` ntfys when one has been silent for 2h. In #243 that was a generated wait loop, `until ! pgrep -f "bats-exec-suite"`, whose own `bash -c` argv matched its pattern, so it held a ship run for 36h; in #293 two such calls held kith's pickup for about 41h. `archon workflow status <run_id>` names the node; `ps` on the host shows whether its process is wedged rather than slow. Once the call has been silent for 4h (`TOOL_CALL_ABANDON_SECONDS`, 14400), the check abandons the run, ntfys, and comments on the issue or PR its message names (the first `#N`), without the call's label, which is model-written; the ntfy says whether that comment was posted. `unstick_stale` and `pr-maintenance` pick that item up again. A failed abandon is retried every tick and ntfyd once. A call with no readable progress time is only alerted. Agent sessions also run `pgrep` and `pidwait` through a shim in `~archon/.local/bin` that adds `--ignore-ancestors` (`ops/host/archon-user/no-self-match`), so a wait loop like #243's no longer matches its own shell.

## Install the crontab

The file `crontab` in this directory is a committed reference. To install:

```
crontab ops/cron/crontab
```

It installs with absolute paths pointing at `/mnt/ext-fast/interstellarai.net/ops/cron/...`. Adjust paths there if this repo lives elsewhere on your machine.

The crontab also keeps that checkout current: every 10 minutes it runs `ops/cron/ops-self-update.sh >> ~/.local/state/archon-cron/logs/ops-self-update.log`, which is `git -C /mnt/ext-fast/interstellarai.net pull --ff-only -q origin main` unless `ARCHON_RUN_AS=archon` (then `ops/**` changes wait for approval, see "Factory user"). Cron runs the scripts straight out of this checkout, so before this line a merged fix to any cron script did nothing until someone pulled by hand. `--ff-only` means a dirty or diverged checkout (a session left mid-edit on `main`, say) makes the pull fail harmlessly — nothing is overwritten — and the failure shows in that log; `-q` keeps a successful fast-forward silent, so it only ever holds problems.

## Logs and logrotate

Every crontab line appends to `~/.local/state/archon-cron/logs/<name>.log` (written out as `/home/asiri/...` because cron expands no `~`). They used to live in `/tmp`, which Ubuntu's tmpfiles rule (`D /tmp 1777 root root 30d`) empties on every boot. The `@reboot mkdir -p` line recreates the directory after a boot; when installing the crontab for the first time create it by hand, since the shell opens the `>>` redirect before the script starts and a missing directory means the script never runs:

```
mkdir -p ~/.local/state/archon-cron/logs
crontab ops/cron/crontab
```

The per-tick scratch files stay in `/tmp` on purpose: the `/tmp/.archon-active-runs.<script>*` snapshots are rewritten from scratch by `lib/archon-active-runs.sh` each tick they are taken. None is read across ticks, so losing them at boot costs nothing. `pr-maintenance-cron.sh` appends `gh pr ready` stderr to `pr-maintenance-errors.log` and `pipeline-health-cron.sh` parks its archon-assist diagnostic output as `pipeline-health-diagnostic-<ts>.log`, both in the same directory. `ARCHON_CRON_LOG_DIR` overrides the directory the scripts name in their messages (the crontab redirects are literal).

Rotation is the committed `logrotate.conf` in this directory (size 10M, keep 3, compressed, `copytruncate` because cron holds the files open): the crontab runs `/usr/sbin/logrotate --state ~/.logrotate.state <checkout>/ops/cron/logrotate.conf` hourly. Add a line there when you add a crontab entry. Logs written one file per run (archon-assist diagnostics, deadline salvages, `archon-update` step and merge logs, `~/.archon/logs/sweep/`, `~/.archon/logs/story-sync/`, each clone's `/mnt/ext-fast/<repo>/.archon-logs/`) are removed after 30 days by the second block; a new family of per-run logs needs a line there. The state file is outside the repo and keeps entries for the old `/tmp/*.log` paths; they are harmless (`missingok`) and can be left alone or trimmed with `sed -i '\#"/tmp/#d' ~/.logrotate.state`. The previous, unversioned config at `~/.config/logrotate/archon-pipeline.conf` is no longer referenced and can be deleted.

## Weekly light trim

`pipeline-health-cron.sh --trim` (Sundays 05:00) runs only the always-safe subset of the disk autoclean, regardless of disk usage: `uv cache prune`, `pip cache purge`, idle `~/.gradle/caches/<version>` dirs, `~/apks` builds older than 30 days that no `*-latest.*` symlink points at, stale archon worktrees, idle Cargo build dirs, and the `/tmp` rules described in the script index. The build-output step skips itself here (`build output skipped — no archon run snapshot this tick`): `--trim` takes no run snapshot, so it cannot tell a live worktree from an inactive one. The daily trim at 80% runs in the tick, where the snapshot exists, and does clean build output. It never runs `go clean -cache`, `bun pm cache rm`, `npm cache clean` or the journal vacuum — those wipe caches that are hot on a healthy box and stay behind the >=85% gate in `check_disk`. It skips the throttle gate and every health check and logs one `trim done — freed <N>MB on /` line measured at the filesystem. Run it by hand with `ops/cron/pipeline-health-cron.sh --trim`.

Stale archon worktrees are task dirs (`task-archon-*`) whose `archon/<dir>` branch has no open PR and that nothing has touched for 4h, in both layouts: the 0.10 one under `~/.archon/workspaces/{ext-fast,alexsiri7,Alex-Siri-ltd}/<project>/worktrees/archon` and the pre-0.10 one under `/mnt/ext-fast/.archon/worktrees/ext-fast/<project>/archon` (what `~/.archon/worktrees` links to), which held 509 dirs / 148 GB by 2026-09-21 because only the first was scanned. A project whose `gh pr list` fails is skipped rather than read as "no open PRs". `ops/cron/pipeline-health-cron.sh --list-stale-worktrees` is the dry run: it logs each worktree the step would remove with its size and a total, and removes nothing.

## Tool freshness

`tool-freshness.sh --apply` (Mondays 09:00) compares installed vs latest for claude, bun, gh, shellcheck, uv, node, the Archon checkout and the pinned `pg_dump`, upgrades the user-level ones that are behind, checks again and sends **one ntfy only when something was upgraded, failed, was skipped or remains behind**; a run where everything is current is silent. Without `--apply` it only reports (one `tool installed → latest` line per tool when something is behind). Lookups use `gh api` for GitHub releases (uv excepted: it is the `astral-uv` snap tracking `latest/stable`, and the store channel lags GitHub by weeks, so its "latest" is the tracked channel's version from `snap info astral-uv` — it is only behind when a refresh is actually pending, i.e. `snap refresh --list` would show it) and `curl` for nodejs.org's `index.json` (newest LTS line) and the nodejs/Release `schedule.json` (the installed major's end-of-life date — past EOL is behind even when nothing newer is LTS yet). Archon is the checkout at `/mnt/ext-fast/archon`: its `upstream` remote (the project, not the operator's fork on `origin`) is fetched — remote-tracking refs only, nothing in that repo is modified — and the checkout is behind when the project's latest release tag is not in HEAD's history; the commit gap to the remote's default branch (`dev`, always ahead) is reported as context, not as a trigger (`TOOL_FRESHNESS_ARCHON_TRACK=branch` flips that). `pg_dump` is compared on its own major line against theseus-rs/postgresql-binaries, so an 18.x release never nags a 17.x install. A lookup that fails is logged as unknown and never ntfy'd by itself.

What `--apply` (`lib/tool-update.sh`) does, in this order, only for tools the check found behind:

- **claude** — `claude update` for the owner, then `archon-as-archon claude-update` for the factory user's own copy. The check compares the older of the two, because the owner's CLI updates itself in interactive sessions and the factory's never does (it sat on 2.1.283 from September to December 2026). The wrapper proves the new version with one `opus` request and puts the previous one back if only the new one fails. Workflows name `opus`, not a versioned id, and the CLI version decides which model that is, so this step is what moves the factory to a new Opus: within a week of the CLI release that knows it.
- **bun** — `bun upgrade`, then `systemctl --user restart archon-serve.service` and a poll of `http://127.0.0.1:3090/` for a 200 (15 tries, 2 s apart). The server and every running workflow are bun processes, so bun is **skipped** — logged, retried next week — while an `archon workflow run` process is live or the run DB lists a `running` run (`lib/archon-active-runs.sh`; paused runs are durable waits the restarted server resumes on its own, and are only logged). If the run listing itself fails the upgrade is skipped rather than restarting the server blind. bun has no rollback: a server that does not answer 200 after the restart is ntfy'd `urgent` and recorded as failed.
- **gh** — `gh_<v>_linux_amd64.tar.gz` + `gh_<v>_checksums.txt` from the cli/cli release into a scratch dir, `sha256sum -c`, `install -m 0755` over `~/.local/bin/gh`, then `gh --version` must say `<v>` and `gh auth status` must still pass; otherwise the previous binary is put back.
- **shellcheck** — `shellcheck-v<v>.linux.x86_64.tar.xz` from the koalaman/shellcheck release, same install pattern into `~/.local/bin/shellcheck`. The project ships no checksum file any more (the sha512 sums of older releases are gone), so the expected sha256 is the asset's `digest` from the GitHub release API — the same origin a checksums file would have.
- **pg_dump** — the newest tag on the installed major line of theseus-rs/postgresql-binaries: tarball + `.sha256` verified, unpacked to `~/.local/opt/postgresql-17.new`, pgvector cloned at the version the current tree's `vector.control` declares and built into the new tree with the recipe above, then the new tree must pass a self-test (`ldd` clean, `initdb`, `pg_ctl start` socket-only on a random port, `CREATE EXTENSION vector`, `pg_ctl stop`) before anything moves. Then `postgresql-17` → `postgresql-17.prev`, `postgresql-17.new` → `postgresql-17`, the `pg_dump`/`pg_restore` symlinks are re-pointed and `pg_dump --version` must report the new version — if not, the old tree is moved back. `.prev` is kept for one cycle and removed by the next weekly run once it is at least 6 days old (`.tool-update-swapped-at` marker; a `.prev` without it is never touched). A major bump is never automatic.
- **uv** (snap, auto-refreshes; flagged only when the store channel is ahead of the installed revision), **node** (apt/NodeSource; a major bump is `NODE_MAJOR` in `ops/host/install.sh`) and **archon** are never touched and stay in the `still behind (manual):` line.

The ntfy body is `upgraded: bun 1.4.2 → 1.4.3, gh …` / `failed: …` / `skipped: …` / `still behind (manual): node …`, one line per non-empty group; the title is `Tool update FAILED: …` (priority high) when anything failed, `Tools upgraded: …` when something was, else `Tools behind: …`. The full result lands in `~/.archon/pipeline-health-state/tool-freshness` every run: `status=behind|current`, `apply_status=ok|failed`, `apply_count`, one `apply: <tool> upgraded|failed|skipped <detail>` line per attempted tool, then one `behind:`/`current:`/`unknown:` line per tool. `tool-freshness.lock` in the same directory (`flock -n`) makes an overlapping run exit at once. To run by hand: `ops/cron/tool-freshness.sh` (report only) or `ops/cron/tool-freshness.sh --apply`; scratch (downloads, the throwaway cluster) lives under `/tmp/tool-update.XXXXXX` and is removed on exit.

## Archon auto-update

`archon-update.sh` (Sundays 03:00, an hour before `system-maintenance.sh`) keeps the engine on the newest upstream **release**. The engine is the fork checkout at `/mnt/ext-fast/archon` (`ARCHON_LIVE_DIR`), branch `upstream-sync-<version>`: the upstream tag plus the factory's own commits (model pins, fork-safe `--repo` pins, bundled workflow tweaks). `~/.bun/bin/archon` is a symlink into that checkout and `archon-serve.service` runs the server out of it, so the upgrade is the 0.10.1 cutover ([`ARCHON-0.10-CUTOVER.md`](ARCHON-0.10-CUTOVER.md)) made repeatable:

1. **Decide.** `git describe --tags --abbrev=0` in the live checkout is the base release; `git ls-remote --tags upstream` (final `vX.Y.Z` tags only, semver-sorted — `upstream/dev` is always ahead and is not tracked) is the newest. That is the whole no-op path: no fetch, nothing written in the live repo; it logs `current vX.Y.Z — nothing to do` and writes status `ok`/`noop`. Before that, every run closes any still-open issue filed for a tag older than the live one ("superseded: Archon is already on <current>", step 3), so a failed close of such a tag is retried on the next run.
2. **Guard.** Deferred (exit 0, status `deferred`) while any archon run is `running` per `lib/archon-active-runs.sh` or a `archon workflow run` process is alive, or when the run listing cannot be read. Paused runs are durable waits the restarted server resumes on its own, so they do not block. A deferred run is retried every 10 minutes by the `--retry-deferred` crontab line (a no-op unless the status file says `outcome=deferred`) until it updates, finds nothing to do, or fails; a deferral never counts as an ok run, so 8 days of them still alert. One `flock` keeps two ticks from overlapping.
3. **Merge in a worktree.** The only fetch into the live repo is the tag itself (`git fetch --no-tags upstream refs/tags/<tag>:refs/tags/<tag>`). Then `git worktree add -b upstream-sync-<version> /mnt/ext-fast/archon-playground/archon-update-<tag> <live branch>` (`ARCHON_WORKTREE_BASE`) and `git merge --no-edit <tag>`. Conflicts: merge aborted, worktree and branch removed, ntfy naming the files, one GitHub issue per tag on `alexsiri7/interstellarai.net` (issues are disabled on the fork), labelled `manual-review` so triage never picks it up ("Upstream <tag> merge conflicts", marker `archon-update-issue-<tag>` in the state dir, so a second week does not file a second one; once a newer tag has its issue, every older tag's open issue is closed with "superseded by #N: the next sync goes from <current> straight to <tag>" and its marker removed — a failed close keeps the marker and is retried when that newer tag escalates again or lands, or on every run once the live checkout is past the older tag), status `failed`. **Finishing a conflicting week:** resolve the merge by hand in any worktree, push it to the fork as `upstream-sync-<version>`, and run `ops/cron/archon-update.sh` (or wait for Sunday). When the fork already has that branch and it contains both the tag and the live HEAD, the script **adopts** it (log `adopting the hand-resolved origin/upstream-sync-<version>`): the worktree is made from it, the merge is skipped, and steps 4–5 run unchanged. A fork branch missing either fails the run at step `adopt` instead of being merged over. The issue body has the commands.
4. **Prove it**, in the worktree: `bun install` (a refreshed `bun.lock` is committed), `bun run type-check`, `bun --filter '*' test '' && bun test --timeout 30000 ./scripts/` (the timeout because v0.12's compiler-driven scripts/ tests take ~6 s each here) — the serial form of package.json's `test` script, because `--parallel` turns 5 s per-test timeouts red on this box (2026-09-19: 5 fail parallel, 8766 pass / 0 fail serial in 1m40); the trailing `''` is a match-everything selector that puts each package's test runner in its "requested" mode, which runs every test group to completion instead of stopping at the first failing one — tests that fail are judged against a baseline: the same command runs on the pristine release tag in a detached `archon-update-<tag>-pristine` worktree (removed after), and only a named test that fails under the merge but passes on the tag fails the run, since v0.14.0 ships 10 tests that fail on this host as released; a test step that fails with no named failure is never excused, and neither is one where the merge shows an unnamed failure (a crash) or a different number of completed test groups than pristine, even when every named failure matches — then `bun run generate:bundled` committed as `post-merge: regenerate bundled defaults for <tag>` (the follow-up the last merge needed by hand), then `validate workflows` with the **worktree's** CLI (`bun <worktree>/packages/cli/src/cli.ts validate workflows --cwd <dir>`) for the worktree itself and every active `/mnt/ext-fast/<project>`. Validation is judged against the live CLI on the same directories, since one error is pre-existing (`archon-smart-pr-review`'s missing `.archon/mcp/ntfy.json`, gone with v0.12.0): only a workflow that errors under the new engine and not under the old one is a regression. It also checks **presence**: each workflow the crons launch (`ARCHON_UPDATE_REQUIRED_WORKFLOWS`: archon-ship, archon-review, archon-triage-issue, archon-pr-maintenance, archon-assist, archon-architect-sweep, the four audits, and `archon-forge-check`, which step 5 runs) that the live CLI lists must still be listed by the new one (`!missing:<name>` in the log), because a release that stops shipping a workflow has no errors to report — v0.12.0 dropped the legacy defaults this way; the fork keeps the ones the factory uses in its own `factory` pack. Any failure: ntfy + issue as above, the worktree is **kept** for inspection (the ntfy and the status file say where), status `failed`. Step output goes to `archon-update-<tag>-<step>.log` next to the main log. The whole proof takes about four minutes.
5. **Swap.** Push the branch to `origin` (the fork), remove the worktree (git will not check out a branch that is checked out elsewhere; the branch stays), record the live branch and sha in `~/.archon/pipeline-health-state/archon-update-previous`, then in the live checkout `git checkout upstream-sync-<version>`, `bun install --frozen-lockfile`, `systemctl --user restart archon-serve.service`, and wait up to 60 s (`ARCHON_UPDATE_HEALTH_TIMEOUT`) for `GET http://127.0.0.1:3090/` → 200 **and** `archon --version` naming the tag. Then the **forge check** (#342: v0.14.0 answered healthy, but the archon user had no forge plugin and every ship run failed at its first node for ~33h): every plugin in `ARCHON_UPDATE_REQUIRED_PLUGINS` (default `coleam00/Archon/plugins/forge-github`) is updated at the new tag, or added when not installed yet, for the user whose engine runs the factory (under `ARCHON_RUN_AS=archon` the archon user, through `sudo -n -u archon setpriv --no-new-privs -- env -i HOME=… PATH=… archon plugin …`, since its wrapper has no `plugin` verb), and the engine's read-only `archon-forge-check` workflow runs in `ARCHON_UPDATE_SMOKE_DIR` (default `/mnt/ext-fast/interstellarai.net`) with `ARCHON_QUOTA_OVERRIDE=1` — its one node is the forge check every ship run starts with (a forge `metadata` read and a `pr.view`). Not healthy, or the forge check failed: roll back — checkout the recorded branch, `bun install --frozen-lockfile`, restart, re-check health (after a forge failure also re-pin the plugins at the old tag, best effort: a failure is named in the ntfy) — ntfy "Archon update rolled back", issue, status `failed` (`last_run_failed=health-rolled-back` or `forge-rolled-back`); the pushed branch stays on the fork for a human, its sha goes to `archon-update-rolled-back-<tag>`, and the next run refuses to adopt that same commit (`adopt` failure) until a fixed commit is pushed on top or the branch is deleted there. Healthy: ntfy `Archon updated vX → vY`, status `ok`/`updated`, and every older tag's issue still open (step 3) is closed with "superseded: Archon is now on <tag>". The live checkout is never fast-forwarded in place: the previous `upstream-sync-*` branch is the rollback target and the new branch name matches `git describe`. `upstream-sync-0.10` was hand-made; the script makes `upstream-sync-0.11.0` and so on.

Status lives in `~/.archon/pipeline-health-state/archon-update-status` (`last_run`, `last_run_status`, `last_run_failed=<step>`, `last_ok`, `outcome=noop|deferred|updated|failed`, `current`, `latest`, `worktree`); `pipeline-health-cron.sh` (`check_archon_update`) ntfys once when the last run failed or no ok run (a no-op counts, a deferral does not) landed within `ARCHON_UPDATE_MAX_AGE_D` (8) days. Run it by hand with `ops/cron/archon-update.sh`; the tests override every path (`ARCHON_LIVE_DIR`, `ARCHON_WORKTREE_BASE`, `ARCHON_UPDATE_STATE_DIR`, `ARCHON_UPDATE_VALIDATE_DIRS`, `ARCHON_UPDATE_HEALTH_URL`, ...; the header of the script lists them). The only workflow it runs is `archon-forge-check` (read-only, no agent), and it never touches `~/.archon/config.yaml`: a release that needs a new tier or alias (as 0.10.1 needed `ai tier set large`) still needs that one command by hand — read the release notes when the "Archon updated" ntfy arrives.

## Script index

Each script has one short row here and its full description in its own `### <script>`
section under "Scripts" below, wrapped at 88 columns; a row that already says everything
has no section (`ROW_ONLY` in `tests/readme-layout.bats` lists them). A change to a script
edits only that script's section, and touches its row only when the cadence or the one-line
summary stops being true, so PRs that change different scripts never touch the same lines.
A new script adds one row (at most 200 characters) and, unless that row already says
everything, one section.

| Script | Cadence | What it does |
|---|---|---|
| `issue-pickup-cron.sh` | every 15 min | triages new issues and launches the oldest queued one |
| `onboard-projects.sh` | every 15 min (`10,25,40,55`) | starts projects newly registered in Lachesis and pauses unregistered ones |
| `pr-maintenance-cron.sh` | every 15 min | PR janitor: promotes green drafts (except one whose latest review says not ready), merges CLEAN PRs, closes superseded ones, marks the rest |
| `pr-review-cron.sh` | every 5 min | fires `archon-review` on open non-draft PRs, once per head |
| `pipeline-health-cron.sh` | every 30 min | main-CI, factory and host health checks; files issues and ntfys |
| `story-sync.sh` | 06:30 daily | brings story changes from Annie into the game repos |
| `google-setup.sh` | hourly (at :40); `--connect-doppler` by the owner | sets up Google Cloud for the projects that declare it |
| `sweep-audits.sh` | 02:00 daily; `--spare` every 30 min | runs the codebase audits Lachesis plans, more of them while Claude fuel would go unused |
| `system-maintenance.sh` | 04:00 Sundays | host upkeep: packages, snaps, journal, disk health |
| `archon-update.sh` | 03:00 Sundays; every 10 min while deferred | merges and proves the newest upstream Archon release, then swaps onto it |
| `backup-dbs.sh` | every 3h (at :17) | verified Supabase dumps, kept locally and age-encrypted on Google Drive |
| `restore-test.sh` | Sunday 04:30 | decrypts and restores the newest encrypted backups into a throwaway cluster and checks them |
| `daily-release-cron.sh` | 08:00 daily | releases each project the way its own release workflow wants |
| `musenmingle-digest.sh` | 09:00 daily (host clock is Europe/London) | one ntfy to the owner about what is new in Muse & Mingle |
| `pipeline-health-cron.sh --trim` | 05:00 Sunday | the light autoclean only |
| `tool-freshness.sh --apply` | 09:00 Monday | checks the host's tools against their latest versions and upgrades some |
| `fetch-apks.sh` / `install-apks.sh` | manual only | download signed APKs from CI / sideload them over adb |
| `generate-android-keystore.sh` | manual, one-off per project | generate release keystore + upload to GH Actions secrets |
| `logrotate.conf` | hourly via `/usr/sbin/logrotate` | rotation for the cron logs; removes per-run logs after 30 days |
| `lib/archon-projects.sh` | sourced by others | loads the active projects from the project list, and says what one still lacks before a run can start |
| `lib/project-repo.sh` | sourced by others | where the project list is, what its lines mean, and each project's `<owner>/<repo>` |
| `lib/github-origin.sh` | sourced by `pipeline-health-cron.sh`, installed for `archon-as-archon` | the "origin is a plain github.com/<owner>/<repo> URL" predicate, shared |
| `lib/releases.sh` | sourced by `daily-release-cron.sh`, `pipeline-health-cron.sh`, `ops/bin/pipeline-status` | which projects the daily release covers and how |
| `lib/claude-auth.sh` | sourced by `sweep-audits.sh`, `pipeline-health-cron.sh` | checks a Claude account with a real request |
| `lib/usage-limit.sh` | sourced by `lib/claude-auth.sh`, `lib/ship-breaker.sh`, `lib/quota-pause.sh` | the Claude usage-limit wording, declared once for every reader to match |
| `lib/archon_run_tokens.py` | run by `sweep-audits.sh` | the tokens and model of a workflow's last finished run |
| `lib/gh-factory.sh` | sourced by `issue-pickup-cron.sh`, `pipeline-health-cron.sh`, `sweep-audits.sh`, `ops/bin/pipeline-status` | can the factory's GitHub identity open PRs? |
| `lib/heartbeat.sh` | sourced by `issue-pickup-cron.sh`, `pipeline-health-cron.sh`, `morning-pass.sh` | notices a cron that stopped ticking |
| `lib/human-labels.sh` | sourced by `issue-pickup-cron.sh`, `morning-pass.sh`, `sweep-audits.sh`, `screen-bridge-issues.sh` and three libs | the human-intent labels |
| `lib/issue-pickup-log.sh` | sourced by `issue-pickup-cron.sh`, `morning-pass.sh`, `pipeline-health-cron.sh` | the pickup run log's filename, built and parsed in one place |
| `lib/factory-close.sh` | sourced by `lib/settle-ship-outcome.sh` and `pipeline-health-cron.sh` (its label only) | the closes the factory takes without the owner |
| `lib/screen.sh` | sourced by `issue-pickup-cron.sh`, `screen-bridge-issues.sh` | screening of bridge-filed issues |
| `screen-bridge-issues.sh` | manual | dry run of the screening over past issues (`--days N`), no GitHub writes |
| `lib/trust.sh` | sourced by `issue-pickup-cron.sh`, `pr-maintenance-cron.sh`, `pr-review-cron.sh`, `pipeline-health-cron.sh`, `morning-pass.sh`, `sweep-audits.sh` | the trust gate |
| `lib/build-drift.sh` | sourced by `pipeline-health-cron.sh` | the daily build-drift re-run and its judge |
| `lib/merged-reviews.sh` | sourced by `pr-maintenance-cron.sh`, `pr-review-cron.sh`, `pipeline-health-cron.sh` | closes reviews of merged PRs |
| `lib/ci-skip.sh` | sourced by `pr-maintenance-cron.sh`, `pipeline-health-cron.sh` | the CI-skip tokens GitHub honours: detect one, strip them from a subject or a body |
| `lib/markdown.sh` | sourced by `pipeline-health-cron.sh`, `story-sync.sh` | renders outside text in an issue body inert: no fence breakout, no @mention |
| `lib/ntfy.sh` | sourced by every shell script here that sends an ntfy | sends one ntfy, logs a failure, keeps an urgent one until it goes out |
| `lib/check-runs.sh` | sourced by `pr-maintenance-cron.sh`, `ops-pr-review.sh`, `held-pr-review.sh`, `lib/ci-refused.sh` | how a PR's checks stand: green or failed, by the newest run of each |
| `lib/ci-refused.sh` | sourced by `pipeline-health-cron.sh`, `pr-maintenance-cron.sh`, `held-pr-review.sh` | did a run or PR fail only because GitHub refused to start its jobs over billing? |
| `lib/superseded.sh` | sourced by `pr-maintenance-cron.sh` | does a PR's review say main already carries its fix, and does main? |
| `lib/secrets.sh` | sourced by every script that needs a secret | named secrets from Doppler |
| `doppler-push.sh` | manual (agents, when a secret changes) | pushes one Doppler config onto one Railway service Doppler's sync does not cover; names only, never deletes (see "Secrets") |
| `lib/google_setup.py` | run by `google-setup.sh` | checks a project's Google declaration, creates what it asks for, lists the owner's steps |
| `lib/railway-evidence.sh` | sourced by `pipeline-health-cron.sh` | a failed Railway deploy's log and settings, as a local file for the run |
| `lib/pg-backup.sh` | sourced by `backup-dbs.sh`, `restore-test.sh` | shared backup and restore helpers |
| `archon-projects.seed` | data | the project list of a host that has none yet; the live one is `~/.config/archon-cron/projects` |
| `ops-self-update.sh` | every 10 min | keeps this checkout on origin/main |
| `ops-approve.sh` | manual (the owner, or a session the owner told to) | approves the next change that waits for the owner |
| `ops-pr-review.sh` | every 30 min (`5,35`), as asiri on `~/.claude` | reviews the PRs marked `ops-merge` |
| `morning-pass.sh` | 07:30 daily, as asiri on `~/.claude`; alerts kept at 01:30, 13:30, 19:30 | the owner's morning pass |
| `held-pr-review.sh` | every 30 min (`20,50`), as asiri on `~/.claude` | reviews the PRs labelled `hold` or `needs-owner-review` |
| `lib/prior-review.sh` | sourced by `pr-review-cron.sh`, `pr-maintenance-cron.sh` | which comment is a PR's latest review report, and what it lets the next review skip or continue from |
| `lib/held-review.sh`, `lib/owner-digest.sh`, `lib/owner-paths.sh`, `lib/access-review.sh` | sourced by `held-pr-review.sh` and others | the held-PR review helpers |
| `lib/run-as.sh`, `lib/archon-shim/archon` | sourced by the archon-calling scripts | the `ARCHON_RUN_AS` flag (see "Factory user") and the owner-side `archon` that forwards to the factory user |

## Scripts

### `issue-pickup-cron.sh`

auto-label new issues, fire `archon-fix-github-issue` on oldest queued. Dep-aware: an
issue is blocked if it has any open `blocked_by` dep OR any open sub-issue child (so
PRDs park themselves until all phases close, then unblock for finalization). The same
check runs again right before any launch, widened to blockers in other repos and open
issues the body names after a "depends on / blocked by / waits on" phrase in the same
clause; a blocked candidate stays queued, its body-named blockers recorded as native
`blocked_by` dependencies, and the next one is tried, as is one whose newest comment is
a blocked verdict under an hour old (`LAUNCH_BLOCKED_COOLDOWN_SECONDS`) or whose lookups
fail (#306). Before launching, pickup also checks open, trusted same-repo PRs
(`covering_pr`, #627): when one covers the issue (a `Refs #N` line or closing keyword in
its body), the issue is held as `archon:in-progress` with a comment naming the PR and
pickup moves on to the next candidate; `unstick_stale` releases it once the hold is at
least `STUCK_AGE_SECONDS` (2 hours) old and no open PR mentions `#N` in its title or body
(skipping any older run log so a held issue is not settled on an earlier run).
`spec-change/` PRs are exempt and hold without a label only while another live run works
on that branch or a sibling issue they reference (or while the run list cannot be read);
an unreadable PR list launches nothing.
Right before any claim, label queue or Lachesis pickup alike, the issue's
state and labels are read again from the REST issue (`claim_ok`): a closed issue, one
already `archon:in-progress`, one labelled `needs-author`, `archon:skipped` or a
human-intent label, or one that cannot be read, is not claimed (annie #1735 was claimed
86s after the owner labelled it `archon:skipped`, because Lachesis `next_issue` does not
know that label). With Lachesis pickup on, the factory's own park (`archon:skipped`
with a `Parked as archon:skipped.` comment at least as new as the label) still launches
once Lachesis releases it. An `archon:skipped` the factory's own triage added (its label
events: `archon:triage-in-progress` removed and `archon:skipped` added by the same actor
within `TRIAGE_SKIP_WINDOW_SECONDS`) is removed with a comment and the issue runs, so its
settle closes it, asks or releases it (#451). An offered issue refused for the owner's
`archon:skipped` or a human-intent label, or whose triage `archon:skipped` failed to come
off, is passed: pickup walks the repo's Lachesis
backlog past it to the next eligible issue in the same tick (#428, #451, see "Lachesis
pickup").
Each repo's run of ticks that ended on a refused claim or a wait for screening
is recorded in `~/.local/state/archon-cron/lachesis/pickup-<project>` (`lib/lachesis.sh`).
Issues carrying a human-intent label (`HUMAN_LABELS`, including
`requirements-gap`) are never triaged or queued, and launch-smoke issues (title
`launch-smoke …` or `[Sentry] launch-smoke …`) are never triaged (#237). Labels a dead
run left behind are recovered after `STUCK_AGE_SECONDS`: a stale `archon:in-progress`
issue is re-queued, or parked as `archon:skipped` when a human owns it, and a stale
`archon:triage-in-progress` label is dropped so triage runs again. Before queueing,
duplicate Sentry issues (Sentry's GitHub app and `workers/sentry-bridge` both filing one
crash) are grouped by the `sentry.io/issues/<id>` link in their bodies across open and
the last 100 closed-as-completed issues; the survivor is a closed one, else an
in-progress one, else the bridge's, else the lowest number, and the other open ones are
closed `--duplicate-of` it (never in-progress or human-owned ones). A ship run that ends
without a PR is settled by `lib/settle-ship-outcome.sh`: `No delivery needed` closes the
issue as `archon:done` only when GitHub confirms it (all sub-issues closed, or the
verdict names a merged PR, or else exactly one same-repo issue that is still open, which
it is closed `--duplicate-of`, provided every other ref the verdict names was looked
up); any other decided verdict (`No delivery needed`, `Not done: blocked on`, `No work
owed in this repository`) closes when the run gives a reason GitHub backs (#259,
`lib/factory-close.sh`): a pipeline-health alert whose condition is false now, a
duplicate of the open alert with the same title, an owner decision in the thread (the
owner's latest own comment says close and the verdict says so; it is quoted and linked),
a false positive, duplicate or superseded report with a closed same-repo precedent the
verdict names (never a ref itself closed as a duplicate, nor a verdict saying the error
is still recurring, which is not offered as a close default either, #305), a spec file
the verdict cites that exists, or in-app feedback that names no defect (closed with
thanks), or a MEDIUM/LOW security finding that waits only on a production setting the
morning pass read in the app's own startup logs (#455: a `Not done: blocked on a
confirmed production setting: …; merged: …` verdict, matched only as the whole
`blocked_reason` with nothing else owed, the grammar in `.archon/sdlc/policy/triage.md`,
closes when the setting names no secret, every PR it names is merged and the morning
pass's latest record of it on the issue, posted from the owner's own account in the form
`prompts/morning-pass.md` gives, shows that value at every startup it covers; the close
quotes only the part of each log line naming the setting and its value, never the line
verbatim; a CRITICAL/HIGH or unstated severity still asks the owner, since the record's
own account check cannot tell the owner apart from the factory's own `gh` running as
them). Precedent, spec and feedback closes are vetoed on a tier-3 outcome, on a
verdict that leaves a spec decision to the owner, on a split, a plan-level split stop,
a stop on where to land the change (#270, below), a stop saying the fix belongs in
another repository (#370, below), or a MEDIUM/LOW security finding accepted as a
documented risk (#377, below) or a LOW one whose main fix merged (#427, below), and on
a `Not done: blocked on` verdict whose blocker only the owner can clear
(`owner_only_blocker`, #320, above): closing it is itself a call the factory would make
with no question asked. Every close
settle makes carries the label `factory-closed` (created on first use) and a comment
with the reason and evidence, so the owner can review and reopen. Everything else is
parked as `archon:skipped`, and a verdict naming a closed issue with no precedent reason
parks with that issue named. A verdict whose reason is a placeholder (empty, stock words
like `test`, or one word repeated, as a degenerate triage prints it) is not settled: the
issue stays `archon:in-progress` for the stale-run recovery, and the ship circuit
breaker (`lib/ship-breaker.sh`) counts the run as failed (#209). When that breaker trips
on runs that all failed, it first allows one more run, posting why they failed where its
triage reads it, and parks only if that run fails too (#237). Failures the breaker reads
as host-wide (the same node and error, repo name aside, in 3+ repos' ship runs within
24h, with no ship run passing that node since) are not counted;
`pipeline-health-cron.sh` files one manual-review issue per such signature (#342). A
verdict that defers to PRs (`No delivery needed`, `Not done: blocked on`) whose every
named PR answers 404, is closed (or merged, when blocked on it), or is by an untrusted
author is released to run again instead, once per PR (#211). Four scope and ownership
calls are the factory's own, pickup on or off (#270): a triage split verdict (`Not done:
blocked on a split: this issue keeps "…"; "…" waits on #N`, the grammar in
`.archon/sdlc/policy/triage.md`) whose blocker is an open same-repo issue files the
waiting part as a new issue blocked on it (a Lachesis dependency with pickup on,
GitHub's native `blocked_by` link with pickup off), comments the split and runs the
issue again for the part it keeps; a plan-level stop (outcome.ts's catch-all, naming a
part that waits on another open same-repo issue and should be split off, in plan's free
prose rather than triage's fixed grammar) is released to run again so triage reconsiders
and splits the part off itself; a `Not done:` stop on where to land the change (here or
in a shared repository) is answered "land it here" in a comment and run again. Each asks
nothing, is taken once per issue (an
`archon-settle-split`/`archon-settle-plan-split`/`archon-settle-land-here` comment
marker) and never on tier 3 or a pipeline-health issue. Under the same tier-3/
pipeline-health gates, but taken once per run rather than once per issue (its own
marker, below, is checked only against this run's comments, so a released PRD or
epic can split again on a later phase), an
`archon-ship` run that triage routed `split` (#421) has its current pieces sliced by a
no-tools `claude -p` (the instructions in `prompts/route-split.md`; `ROUTE_SPLIT_MODEL`,
default opus, on the account in `ROUTE_SPLIT_CLAUDE_DIR`, default `~/.claude`, within
`ROUTE_SPLIT_TIMEOUT`, default 900 s, under a per-issue lock in `ROUTE_SPLIT_LOCK_DIR`),
each filed once (an `archon-split: <issue> <key>` body marker) as a sub-issue of the
issue, with the plan and the pieces commented (an `archon-settle-route-split` marker); a
bundle then closes, and a PRD or epic is released, held by its open sub-issues until its
triage splits off the next phase or finds nothing left. A failed call or create, or no
open piece holding the issue, asks the owner as before. A fifth follows them, pickup
on or off and on tier 3 too (#370): a `Not done: blocked on` or plan-level stop whose
prose says the fix lives in a different/separate repository (or "belongs in
`owner/repo`") and names exactly one other repository of the same owner, which
Lachesis `list_repos` lists, is tracked there — linked to the one open issue there the
verdict names, else to the lowest open issue there carrying this issue's
`archon-tracked-from` marker (one an earlier settle filed) or naming it as a
fully-qualified `owner/repo#N` ref with no `archon-tracked-from` marker of its own
(a human- or third-party-filed tracking issue), else filed there with this issue's
title, its body as the problem statement, the verdict as the fix, a back-link
(`archon-tracked-from`) and this issue's `security` label (created there if
missing) — and this issue is closed as not planned, `tracked in owner/repo#M`,
with an `archon-settle-tracked-elsewhere` marker,
asking nothing. It is not taken on a stop whose own work waits on a change there
(`depends on` or `waits on` `owner/repo#N`, `blocked on` one in its own reason rather
than the verdict's fixed prefix, a change that must land first, this issue's own
part waiting until or before a change there ships (the same words describing the
fix itself are no cue), or work pending its release: a dependency, which still owes
work here, and which no precedent, spec or feedback close closes either), an
owner-only blocker, an owner-held secret, a same-repo issue or PR the verdict names
that is still open, a pipeline-health issue, or once the marker is on the issue; a
target Lachesis does not list (or a Lachesis or GitHub call that fails) asks the
owner as before. With Lachesis pickup on, a question on a security finding (label
`security` or a `[Security]` title; an issue with
neither is not gated) is asked only when the verdict, or else the `## Handoff` / `##
Open questions` section of the run's report (never the rest of it, which quotes the
issue), carries `Impact:` (saying whether data is exposed), `Likelihood:` and
`Options:` with one `(recommended)`, and it opens with them, the verdict below as detail
(#357). A stop that is no choice for the owner — an owner- or operator-only step
(`owner_only_blocker`, #320), an owner-held secret (#305), a fix or dependency in
another repository (#370) — has nothing to frame and gets its ordinary question (#426).
Otherwise it is not asked: the issue runs again once with that direction (an
`archon-settle-risk-reframe` comment marker), and after that the owner is asked with
the run's verdict and whatever labelled parts its report has, or the report's own
text when it has content but none of it carries a label (options written as plain
prose, say), with no default; an issue that
cannot be read carries no label or title to check, so it is not gated here and keeps the
ordinary any-`gh`-failure park. Under the same gates, a `Not done: blocked on` verdict on a
`security`-labelled issue whose body states `**Severity:** MEDIUM` or `LOW` (as
`archon-security-audit` files them), with `blocked_reason` in the fixed grammar `an
accepted risk: …; bound: …; requirement change: none` (the grammar in
`.archon/sdlc/policy/triage.md`, #377, matched literally rather than parsed from free
prose after four review rounds of regex heuristics still missed cases in both
directions), is answered "accept and document": run again with direction to record the
finding as an accepted risk in the project's security notes, citing the requirement or
spec the verdict names (a spec path that exists, or `requirement NNN` found as
`requirements/NNN-*.md`), and close it; the next morning pass lists it so the owner can
reverse it, and a Lachesis note records it; it is not closed on the spec it cites, is
taken once per issue (`archon-settle-accept-risk`), and CRITICAL/HIGH findings, or any
verdict not in that exact grammar (including one whose fix would change the
requirement), still ask the owner. A LOW finding whose main fix already merged is
answered the same way with no requirement to cite (#427): its body's first
`**Severity:**` line says `LOW` and its `blocked_reason` is in the second fixed grammar
`a residual risk: …; main fix: #N merged; bound: …; data exposed: none` (`owner/repo#N`
when the fix merged elsewhere), and GitHub shows `#N` as a merged pull request. It shares
the decision and the once-per-issue marker with #377; MEDIUM and above, an unmerged or
unknown fix, or any verdict not in that grammar still ask the owner. Issues
`pipeline-health-cron.sh` filed (their body carries the "Auto-filed by
`pipeline-health-cron.sh`" line) are never
closed on the refs their verdict names, since the PR such a verdict names is usually
what broke CI or the deploy; they close only when the alert resolved itself (main's push
CI green at HEAD, or prod deployed the alert's SHA or HEAD), duplicate the open alert
with the same title, or the owner decided, and are parked otherwise. Every tick also
re-checks open `archon:skipped` issues whose last comment is that parked `No delivery
needed` verdict (`--recheck`), closing them as `archon:done` once GitHub confirms it; a
human comment after the verdict opts the issue out. Every tick also tests the
owner-step conditions a parked blocked verdict recorded (`recheck_owner_conditions`,
#356, see "Lachesis pickup"): once all of them hold it answers the issue's settle
question with the evidence, or with pickup off, unless the issue carries a human-intent
label (then it stays parked and nothing is posted), re-queues it as `archon:queued` and
comments the evidence; a human comment after the park opts the issue out. Every tick
also ntfys once (`lib/heartbeat.sh`) when `pipeline-health` has missed two expected
ticks. Every ship run is launched on a branch this script picks and records first
(`trust_record_launch`), which is how its PR is later tied to the issue; an issue whose
launch cannot be recorded is not claimed that tick (#462, see "Trust model").

### `onboard-projects.sh`

starts a project in the factory once it is registered in Lachesis, with no step on the
host (#572); only under `ARCHON_RUN_AS=archon`. Each tick compares Lachesis `list_repos`
with the project list, `~/.config/archon-cron/projects` (one
`<repo> [active|paused|cancelled]` per line, `Alex-Siri-ltd/<repo>` for a repository registered
under that owner; no state means active; `$ARCHON_PROJECTS_FILE` moves it), and takes a
registered project that is not in it through these steps, stopping at the first that
fails: `owner` (`alexsiri7` or `Alex-Siri-ltd`, a plain name), `repository` (it exists,
is no fork, and its name is not taken by another), `write access`
(`archon-as-archon repo-probe`), `clone` (to `/mnt/ext-fast/<repo>`), `wrapper list`
(`sudo -n archon-project-add`), `factory clone` (`archon-as-archon ensure-clones <owner>/<repo>`),
`list`.
The list comes last, so no cron sees a project that is partly set up. A project that is
listed but lacks its clone or its place in `/etc/archon-user/projects` goes through the
same steps, and until they are done issue-pickup neither triages nor claims its issues
(`project_setup_gap`).

A tick that cannot do its job at all (`list_repos` unreadable or empty, the list
unreadable or unwritable) sends one ntfy after three in a row; the count starts again
after a good tick. The list is created from the seed only once, with an ntfy. A list that
existed and is gone is not rebuilt: the job changes nothing and says so at once, and the
other crons stop with `file not found`. Restore it, or remove `list-seen` from the state
directory (`~/.local/state/archon-cron/onboard`) to have it created from the seed again.
The same applies when `ARCHON_PROJECTS_FILE` names a missing file while the default one
exists.

A failed step is retried every tick and sent once by ntfy, with the step's name. When
GitHub did not answer a check (`repository`, `write access`, or whose clone is already
there), the ntfy says nothing is known to be wrong with the repository, and a refusal at
that step later is still sent. A failed clone is reported with git's own error or as cut
off. While a repository is being moved and both its names are registered, the second is
not reported. A started project gets one ntfy. When a step after `wrapper list` fails, a
second ntfy says the project was added to `/etc/archon-user/projects`. A `paused` or
`cancelled` line is the owner's and is never changed. A project Lachesis no longer lists
becomes `paused unregistered`, with one ntfy; nothing is deleted, and registering it
again starts it again. Another owner's repository of the same name does not keep it
running; one GitHub says it was transferred to does, and the active line is rewritten to
the registered owner. A `list_repos` that fails or is empty changes nothing. A host that
never had a list starts from `archon-projects.seed`; a seed project its list leaves out is added
as paused (or cancelled), never started. `--dry-run` prints what a tick would change. To
pause or stop a project, set its state; to resume it, remove the state. Do not delete
the line: a registered project without one counts as new and starts, except one in
`archon-projects.seed`, which comes back paused (or cancelled).

### `pr-maintenance-cron.sh`

PR janitor: promotes green drafts (except one whose latest review says not ready),
squash-merges CLEAN (except a PR that states
a merge precondition, which it labels `hold` for the owner: see "Parking a PR"), asks
dependabot to rebase its aged same-major PRs that went BEHIND/DIRTY with green checks
(`@dependabot rebase`, once per head SHA), files one upgrade issue for each such PR
whose checks have failed on one head for 24h and holds the PR, fires
`archon-pr-maintenance` on one dirty/behind PR per project. In a repo with
`.github/unsafe-change.yml`, it requires an `unsafe-change` verdict on every factory PR's
head (reporting a `startup_failure` once per outage and parking its PRs as
`check-not-started`, marking other heads with no check `no-verdict`), merges a PR from an
issue only screening vetted once that check passed
freshly, holds a factory PR whose source issue is unknown, and keeps the
`archon:source-vetted` label on the factory PRs that need no such check (#462, #625, see
"Trust model"). Each tick it also detaches
the worktree of every completed ship run whose PR is open (`runas_release_branch`; in
`archon` mode `archon-as-archon branch-release`): the engine keeps the worktree of a run
launched with `--branch`, and git lets no other worktree check that branch out. A
running, paused or failed run keeps its branch, as does a trial whose fix launch is still
pending; a trial's fix run puts its worktree back first (`branch-restore`). A CLEAN PR it
does not merge (an `ops/` PR held for the owner) whose latest trusted review report (`<!--
archon-review-report -->`) on its current head says `ready: false`, `action: correct`
gets an `archon-assist` correction run instead, at most once per head SHA
(`~/.archon/state/pr-maintenance/<project>-<PR>.corrected`); the run pushes without
merging, `pr-review-cron.sh` reviews the new head, and a report on an earlier head
starts nothing. A correction whose run, started since that marker's mtime, ended
`cancelled` or `failed` while the head did not move is launched again, up to
`CORRECTION_RETRY_MAX` (2) times per head (`<project>-<PR>.correction-retries`); one
that completed without pushing is not relaunched (`ops-pr-review.sh` then reviews a
block of its own once more). Every squash merge carries an explicit
subject and body built from the PR's own title and body with CI-skip tokens removed
(`lib/ci-skip.sh`), so a snapshot commit on the branch cannot skip CI on `main`; a PR
whose title/body cannot be read is left for the next tick rather than merged bare. A PR on
an `archon/task-*` branch that a
failed archon run left behind (its worktree is that branch, and no run has adopted it:
`archon workflow runs --open`) is never promoted or merged, however green — it skipped
the run's own review and validation; adopt the run or merge it by hand. Phase 2 never
hands such a PR to `archon-pr-maintenance` either: a rebase moves the branch under the
run, and its resume can no longer push. A failure in the review stage alone is retried:
an `archon-ship-block` run whose only failed top-level node is `deliver__rounds`, with
every failed node inside it a `review__*` node (the review model answered in prose
instead of its JSON verdict, or a review node touched the checkout;
`lib/archon-active-runs.sh` classifies `metadata.error` and fails closed). Once every
check on its PR is green, the run is resumed (`archon workflow resume <id> --detach`,
never `--adopt`) so it re-runs its own review and either flips the PR ready or fails
again. That happens at most once per project per tick and `REVIEW_RETRY_MAX` (2) times
per PR, counted in `~/.archon/state/pr-maintenance/<project>-<PR>.review-retries` before
the launch. A failure of review script nodes only (`review-infra`: every failed node's
error opens `Script node '<id>'`, e.g. a broken publish) spends `REVIEW_INFRA_RETRY_MAX`
(2) instead, counted in `<project>-<PR>.review-infra-retries`, so a recurring
infrastructure bug never spends the review retries (#331). A failed run's PR whose
newest trusted review report says `Verdict: ready` at its current head, with every check
green, is released (`<project>-<PR>.failed-run-released` holds the run id, so a later
rebase does not park it again) and every phase treats it like any other PR. One parked
for good (not review-stage, out of retries, worktree gone, or its checks not all green,
which nothing else will fix: Phase 2 skips it) with no live run on its branch, and not
reviewed ready at a head unchanged for `FAILED_RUN_CLOSE_SECONDS` (6h, dated in
`<project>-<PR>.failed-run-seen`), is closed with a comment linking its last review, or
saying the run left none, its branch kept. The issue its body closes loses
`archon:in-progress` (and is re-queued as `archon:queued` when Lachesis pickup is off,
as `lib/settle-ship-outcome.sh` releases one) and gets one comment, so a fresh run picks
it up; unreadable comments close nothing that tick, and unreadable checks neither park
it nor close it. A legacy report with no `Verdict:` line is read by its `ready:
true|false`, the same way for the release, the close and the review-not-ready mark. It
is held while the Claude rate limit is in effect, while the run's worktree is gone or a
live run holds it, and on untrusted or unreadable comments. The guard still keeps the PR
from merging until the resumed run has passed. When that listing cannot be read, every
`archon/task-*` PR waits for the next tick. A run paused at the CI attention step keeps
its PR off every phase, as any live run does, until every check on the PR is green; then
it is resumed (`archon workflow resume`) so it flips its own draft ready and exits, and
a later tick merges it; a resume that fails is recorded for `pipeline-health-cron.sh`'s
parked-run alert. After a merge it abandons any running or paused
`archon-review`/`archon-smart-pr-review` run on that PR, so a review fired just before
the merge does not spend its budget on a merged PR

It also closes a factory PR whose review found that `main` already carries its fix (#575),
before any phase spends an attempt on it. The newest trusted report must say not ready at
the PR's current head; `lib/superseded.sh` then reads it, once per version of the report,
into `superseded` or `other` and the commit or PR on `main` that carries the fix. The cron
checks the rest itself, before and after that read: the factory opened the PR from a
branch of the same repository and it carries no `hold` or `needs-owner-review` label;
every issue it closes, and those its run may have been launched for, is closed as completed (none
known is a no; so is a launch record that names the PR's branch but does not settle its
issue, while a branch with no launch on record is judged by the issues the PR closes);
`main`'s required checks pass at its head (all its checks, where the repo requires none);
the head is still the reviewed one; the named commit is on `main`. If any
of these fails or cannot be read, or a live run or review holds the PR, every other phase
treats it as before. The closing comment gives the reason and the branch is kept. Reopen
the PR to override it: `<project>-<PR>.superseded` remembers the close, so this check does
not close it again at that head. Label it `hold` as well to keep the other phases off it:
one a failed run left parked can still be closed for that. `pipeline-health-cron.sh` closes
an open escalation about the PR on its next tick

A PR whose checks GitHub refused to start over billing (`lib/ci-refused.sh`, #590) is not
red: its CI alone gets it no maintenance run, no upgrade issue, no close after a failed run
and no `needs-owner-review` label, and those clocks start again once its CI has run. A
`BEHIND` or `DIRTY` one is still rebased, and a due review correction still runs

### `pr-review-cron.sh`

fire `archon-review` on open non-draft PRs, once per (repo, pr, sha), with `--base <PR
head branch>`: archon fetches that branch and cuts the review's fresh worktree from it,
so the review sees the PR's head rather than `main`. A CLEAN PR on an
`archon/task-archon-ship-*` head is skipped: its ship run reviewed it and
`pr-maintenance` merges it on its next tick. Once `pr-maintenance` has launched a review
correction for the PR at an earlier head (`<project>-<PR>.corrected`), the head is
reviewed like any other, and so is a PR `runas_merge_blocked` makes `pr-maintenance`
leave for a human: under `ARCHON_RUN_AS=archon`, on a protected repo
(`ARCHON_RUNAS_PROTECTED_REPOS`, by default `interstellarai.net` only), one that touches
`ops/**` or `.github/**`, or whose files cannot be listed. On any other repo such a PR is
merged, so it is skipped. A PR that already has a review report is not reviewed from
scratch (`lib/prior-review.sh`). Each tick it also abandons (`archon workflow abandon`) every
running or paused `archon-review`/`archon-smart-pr-review` run whose PR GitHub reads as
merged, whatever merged it (`lib/merged-reviews.sh`)

### `lib/prior-review.sh`

`newest_review_report <project> <pr>`: the comment both `pr-review-cron.sh` and
`pr-maintenance-cron.sh` take as the PR's latest review report.

`prior_review_plan <project> <pr> <head> <base branch> <head branch>`: what the PR's
newest trusted review report saves `pr-review-cron.sh`, as one of three answers.

`skip` when the report is on this head, whatever its verdict, or says ready and the PR's
diff is the same as at the reviewed commit (only the base moved); the head is recorded as
reviewed. A PR a failed run left is not skipped for an unchanged diff: `pr-maintenance`
merges it only on a report at its current head.

`continue` when the head builds on the reviewed commit and archon still has the published
report (`artifacts/runs/<run>/review/published/`): `archon-review` gets it as
`prior_report`, checks its findings and reviews only what changed since.

`full` for anything else: a rebased head, a report by `ops-pr-review.sh` or
`held-pr-review.sh`, a retired report, or a failed lookup.

### `pipeline-health-cron.sh`

CI GitHub refused to start over billing is no failure to any check here
(`lib/ci-refused.sh`, #590): one alert for the account, and the runs are re-run once
jobs start again. Then: main-CI-red detection (only `push`-triggered workflows count as
CI, judged on the newest run of each workflow at the current main HEAD, so a red
scheduled workflow no longer reads as CI red, and a red `CI` is not masked by a
`Release` that finished after it — a push-triggered deploy workflow, like
`un-reminder`'s `Deploy CF Worker`, still counts as
CI). Also detects a `main` HEAD older than 10 minutes that produced zero `push` workflow
runs: ntfy only when the cause is ambiguous, and when the HEAD commit message carries a
CI-skip token, auto-opens an empty-commit `ci/retrigger-<sha8>` PR (one marker per SHA
once it has actually been acted on, so a GitHub write that fails is retried on the next
tick instead of being treated as handled, plus a 2h per-project cooldown on opening a
PR), prod-deploy health (status API + HTTP probe; a deploy whose Actions run fails at
the same workflow / job / step as an open "Prod deploy failed" issue it filed, whatever
that issue's labels, is one comment on that issue, not a new issue and run (#325); a
deployments-API failure links no run, names no step and is filed as before; a filed
failure names a local file with Railway's log and settings for the run to read, when
`lib/railway-evidence.sh` could store one (#568); the archon-ship runs
it fires on "Main CI red" and "Prod deploy failed" issues are settled
by `lib/settle-ship-outcome.sh` when they exit, so one that ends without a PR parks its
issue `archon:skipped` instead of leaving it `archon:in-progress`), zombie-run reaping,
disk pressure, stall detection, PR-CI retry (fires `archon-assist` on open archon PRs
with failed CI), stuck-PR unblocking (fires `archon-pr-maintenance` on open non-draft
archon PRs that are neither CLEAN nor BLOCKED and have not been updated for 2h, trusted
authors and comments only, per-SHA attempt budget as below; a failed PR listing is
logged rather than read as "nothing stuck"). Both main-CI and PR-CI remediation are
scoped to the current head SHA with an attempt counter: a new SHA resets the budget,
same SHA retries up to 3 times, then ntfys "factory stuck" and backs off. Main-CI issue
filing additionally carries a 2h per-project cooldown (cleared whenever main goes green,
so a fresh red still fires at once) and is suppressed while an open "Main CI red" issue
it filed itself (its body keeps the "Auto-filed by `pipeline-health-cron.sh`" line)
carries an `archon:*` state or a human-intent label — a human relabelling one
`human-needed` used to make the cron refile it every tick. If that open issue is in a
terminal `archon:*` state with nobody on it, the operator gets one ntfy instead of a
duplicate issue. Build drift (`check_build_drift`, `lib/build-drift.sh`): once a day it
re-runs (or dispatches on main) each CI/validation workflow whose newest main push run
is over 20h old, so a tool release that breaks the build is caught without a push. A red
re-run at HEAD is a normal "Main CI red" marked as drift. A red drift run off HEAD files
`Main CI drift: <workflow>` and fires archon, and that issue is closed once the workflow
passes again. Release, deploy and other side-effect workflows are never touched; a
workflow whose file returns 404 at `main` is skipped instead of holding up the pass, while
other read failures still wait and retry. Red `schedule`-triggered workflows on main get
an operator ntfy only — no issue, no archon, since a missing secret is not something a
commit can fix (dedup per project+workflow in `scheduled-health/`, cleared on recovery or
when the workflow file is gone from the default branch). On disk pressure (>=85%) runs an
autoclean
before ntfying and only ntfys if still over — on `/mnt/ext-fast`, where the worktrees
and Cargo build dirs live, only the stale-worktree step (see "Weekly light trim"), the
build output of inactive worktrees and Cargo build dirs idle for 2 days (both below); on
`/` the full set: go/bun/npm/uv/pip caches (bun is run from a throwaway dir holding an
empty `package.json`, since `bun pm cache rm` refuses to run without one and cron's cwd
is `$HOME`), user-journal vacuum, `~/.cache/puccinialin` and
`~/.gradle/caches/<version>` dirs with no file written in 30 days (`modules-2`,
`jars-*`, `journal-1` and anything inside a live version are never touched), `~/apks`
builds older than 30 days that no `*-latest.*` symlink points at, stale archon
worktrees, the build output of inactive archon worktrees (`target/` beside a
`Cargo.toml`, `node_modules/` beside a `package.json`, `.next/cache`, in worktrees with
no running or paused run whose `working_path` it is, no live process with its cwd
inside, and nothing in that dir written for 1h; the worktree itself stays. The step
removes nothing when the run listing failed or was truncated, or when a running or
paused run has no `working_path`), Cargo build dirs under
`/mnt/ext-fast/.archon/cargo-build` with nothing written for 2 days, and `/tmp`: the
known artifact patterns after 1 day plus any top-level user-owned *directory* idle for 3
days except `claude-*`/`tmux-*`/`ssh-*`/`pulse-*`/`dbus-*`/`systemd-*`/`snap-*` and
dotdirs — regular files there (cron logs, `.archon-active-runs.*`)
are never removed. When `/` is at 80–84%, the light subset (see "Weekly light trim")
also runs once a day from the tick (`check_daily_trim`, marker
`~/.archon/pipeline-health-state/daily-trim`); a tick on which the build-output step
could not run leaves the day's trim to a later tick. Each tick also keeps
`~/.archon/workspaces/{alexsiri7,Alex-Siri-ltd,ext-fast}/<project>/.cargo/config.toml` for every
project whose `/mnt/ext-fast/<project>` has a `Cargo.toml`
(`ensure_cargo_build_dir_config`; the file is managed by the script, so edit the script,
not the file): it sets `build.build-dir =
"/mnt/ext-fast/.archon/cargo-build/<project>/{workspace-path-hash}"`, so each archon
worktree's intermediate Rust build output (>95% of a musenmingle `target/`) lands on
`/mnt/ext-fast` in a dir of its own, whoever starts the build, while the final binaries
stay in `./target`. It is `build-dir` and not one shared `target-dir` because cargo
judges freshness by mtime, and a shared `target-dir` handed a worktree another branch's
binary. Rolling it back means deleting those files too (`grep -l
ensure_cargo_build_dir_config ~/.archon/workspaces/*/*/.cargo/config.toml`). A workspace
dir that resolves to one already configured that tick (a project symlinked to another)
is skipped. The tick also keeps `~/.cargo/tmp-build` a symlink to
`/mnt/ext-fast/.archon/cargo-build/tmp` (`ensure_cargo_tmp_build_link`): builds under
`/tmp` land there via `ops/host`'s `/tmp/.cargo/config.toml`, and the 2-day Cargo
build-dir reaping covers them. The ntfy lists the five biggest `/tmp` entries with their
owners when `/tmp` is on the mount it is about (`tmp_top_consumers`; `/` until
`ops/host/install.sh` step 11 moves `/tmp` to the NVMe, #133). Every tick, once cut over
to `archon`, `check_archon_tmp_trim` runs `archon-as-archon worktree-trim --tmp-only`:
archon's own top-level `/tmp` and `~archon/tmp` entries that nothing wrote to for 12
hours go (asiri cannot delete them). Each tick also runs `archon-as-archon worktree-trim
--cargo-orphans` (`check_archon_cargo_orphans`), which removes archon's Cargo build dirs
whose run worktree or scratch dir is gone, without waiting for the disk to reach 85%
(#452). Every step logs its result and MB freed, and a failing step logs its exit code
instead of being swallowed. `PIPELINE_HEALTH_TMP_ROOT`,
`PIPELINE_HEALTH_GRADLE_CACHES` and `PIPELINE_HEALTH_APK_DIR` override the targets for
tests. Files a `manual-review`-labeled GH issue on 3-strike escalation (main CI, PR CI
or stuck PR; not re-ingested by `issue-pickup-cron.sh`): main CI one per SHA, a PR one
per PR whatever its SHA or kind — a later stuck SHA is one comment on the PR's open
escalation, once per SHA (#260; found by a hidden `<!-- pipeline-health-escalation:
repo#pr -->` marker, or for older issues by their Kind/Evidence lines or title) — and
closes the escalations it filed, with a comment, once their condition clears: a PR-CI or
stuck-PR one when its PR has merged or closed (an open PR keeps it, even at a newer
SHA), the "Main CI red" issue and the main-CI `manual-review` one when every push
workflow at main HEAD is green, the "Prod deploy failed"/"Prod deploy lagging" issues
when prod deploys HEAD successfully (the comment cites the deploy's SHA, URL and time)
or when the latest production deployment succeeded and nothing since touches a path that
triggers a deploy (#604: Railway `watchPatterns`, or the `push` `paths:` filter of the
one Actions workflow behind the listed production deployments, read with PyYAML; with no
readable filter, or one using `!`, `?`, `+`, `[]` or `\`, main HEAD is judged as usual),
and the "Deploy down" issue when the URL answers again (its marker is cleared only once
that close succeeds, so a failed close is retried next tick and never refiled). These
three closes carry the `factory-closed` label (`lib/factory-close.sh`). This re-checks
live GitHub state every tick, unlike the verdict-based close
`lib/settle-ship-outcome.sh` refuses for these issues. Also sweeps stale
`archon:in-progress` labels off closed issues (→ `archon:done`), collects merged PRs into
`~/.archon/pipeline-health-state/shipped-digest` and sends them as one "Shipped" ntfy a
day, on the first tick from 18:00 local time (`SHIPPED_DIGEST_HOUR`; an undelivered
digest is retried every tick until midnight and again from 18:00), resends the urgent
alerts earlier sends could not deliver (`lib/ntfy.sh`), ntfys once per episode when a PR
a factory ship run published (read from the `delivered:true` lines of the last
`PUBLISHED_PR_WINDOW_DAYS` (14) of `.archon-logs` ship logs, at most `PUBLISHED_PR_MAX`
(40) per project per tick) answers 404 (`check_published_prs`, #211), and ntfys when
`backup-dbs.sh` has not recorded a verified backup in 7h. Watches paused archon runs
(`check_parked_runs`): one `workflow resume` when a run drifts `PARKED_WAIT_MAX_SECONDS`
(1800) past the resume deadline it recorded for itself, or sits at one wait for 4x that,
or carries an already-resolved approval gate the engine never resumed — then one ntfy if
that does not take. A run parked on an unresolved approval gate, or on a pause nothing
describes, gets the ntfy straight away and never an answer; a CI attention pause is the
exception — it is left to `pr-maintenance-cron.sh`, and alerted here only after
`ARCHON_CI_ATTENTION_MAX_SECONDS` (a day) with nothing resolving it, naming the failed
resume when its PR went green but `archon workflow resume` did not take. Watches running
archon runs too (`check_stalled_tool_calls`): one ntfy per stall episode when a run's
tool call (`metadata.tool_call_attention`) has had no progress for
`TOOL_CALL_STALL_MAX_SECONDS` (7200, 2h), since a slow build and a wedged wait loop look
the same from there; once it has been silent for `TOOL_CALL_ABANDON_SECONDS` (14400, 4h)
the run is abandoned, with an ntfy and a comment on the issue or PR its message names
(#293). Files one `manual-review` issue on interstellarai.net plus one ntfy per
host-wide ship failure signature (`check_host_wide_failures`: the failures the ship
breaker does not count, #342), again only after the signature has gone 24h without one.
A parked `archon-review`/`archon-smart-pr-review` run whose PR has merged is abandoned
instead of resumed or alerted; only when that abandon fails is it resumed or alerted
like any other. Once a day (first tick after midnight, `check_claude_auth`) probes every
Claude config dir in `CLAUDE_ACCOUNTS` with a real request (see `lib/claude-auth.sh`),
so an expired OAuth token surfaces within a day rather than on its next sweep slot.
Ntfys once (`check_cron_heartbeats`, `lib/heartbeat.sh`) when `issue-pickup`,
`pr-maintenance` or any other cron without a status file of its own has missed two
expected ticks (see "Throttle and manual nudges"). Ntfys once (`check_doppler_token`)
when the Doppler token `lib/secrets.sh` uses is missing, readable by others or rejected
(see "Secrets"). Ntfys once per episode per repo (`check_lachesis_pickup_stalls`) when
Lachesis pickup on that repo has ended every tick on a refused claim or an issue waiting
for screening for `LACHESIS_PICKUP_STALL_H` (24) hours and still does (#428, #592).

### `story-sync.sh`

brings story changes from Annie into the game repos listed in `story-sync.txt`
(`<annie-project-id> <owner/repo>`). It exports the project's story bible from
`ANNIE_DB_URL` in a **read-only** session (`default_transaction_read_only`) as Markdown
(`lib/annie_export.py`), with each location's map (`<slug>.map.json`), images
(`<slug>/<NN>-<kind>.webp`, downloaded from Annie's storage only when their sha256 is
not in `~/.archon/story-sync-state/images/<repo-basename>/`, the last segment of
`<owner/repo>`) and open and sent snapshot annotations (`<slug>.review.md`), and when
the export differs from the last one handed over (a hash in
`~/.archon/story-sync-state/`) runs `archon-story-sync` in the repo's clone. The export
is readable by the owner only, plus the `archon` group when archon runs it
(`ARCHON_RUN_AS=archon`). That
workflow mirrors it into `story/annie/`, has an LLM promote only the **settled** parts
into `story/CANON.md` (hedged, superseded, placeholder or `open`-tagged material goes
to `story/PENDING.md` with the reason), opens a docs-only PR and, when the canon change
alters what the game must do, files one implementation issue (specs first, then content
and code). The hash is stored only after a successful run, so a failure is retried the
next day. Once an export has been handed over (that day, or earlier when it is
unchanged), its `open` annotations that Annie still has open are marked `sent` through
Annie's API with `ANNIE_MARK_SENT_TOKEN`, never the database, so a failed call is
retried the next day. **Bundle mode** (a third field `bundle` on the line) is for a game
authored in Annie's game editors: no LLM runs. It fetches the game's bundle from Annie's
export route with `ANNIE_GAME_EXPORT_TOKEN`, writes each file where the repo's
`.annie-bundle` maps it (`lib/annie_bundle.py`, which refuses paths outside the repo),
mirrors the story bible into `story/annie/`, and pushes one branch,
`story/annie-sync`, opening a PR if none is open (an open sync PR is built on, so fix-up
commits on it survive; otherwise the branch starts afresh from main). A refused export
(lint errors) is reported by ntfy once per distinct refusal, and nothing is pushed.
The bundle names its models' files (`model3d.file` in `assets/models.json`) but does not
carry them; with a fourth field on the line, the repo directory those paths are relative
to (Punland's `frontend/public`), each one not there (neither on main nor on an open sync
PR's branch) is listed in the sync PR's body, or in a comment on a PR already open, and the
PR is opened all the same, so the art can be filed. A comment that cannot be posted fails
the sync with an ntfy carrying the list. Instead of being handed to an LLM, each open
annotation becomes one GitHub issue in the repo before it is marked `sent`: titled
`Room <room>: <the note's first 60 characters>`,
its body names the room (the slug of the Annie location's name, the same id the game and
Annie's room editor use), the thing the note is on
(key, name, kind), the region, the snapshot build and sha256 and a link to the room in Annie, quotes
the note verbatim, and says a game-data change belongs in Annie's room editor and a look
or clickability change in `art/blender/<room>.py`. Its first line is the hidden marker
`<!-- annie-annotation:<id> -->`, which is searched for before filing, so an annotation
never gets two issues. An annotation whose issue could not be filed (or whose search
failed) stays open in Annie and is retried next run, with one ntfy. These are bridge
issues (`annie-annotation`, see the trust model): screened before the factory works them

### `google-setup.sh`

runs `lib/google_setup.py` over every active project in the project list, with the owner's
`gcloud` login, under a `flock`. `--dry-run` reads everything, prints what it would do and
changes nothing. `--connect-doppler <repo>` is run by the owner, once per project, from a
session where the Doppler CLI is logged in: it creates the Doppler project when there is
none and stores a write token for its `prd` config without printing it; a token that still
works is kept. See "Google Cloud setup"

### `sweep-audits.sh`

the codebase audits Lachesis plans (#161): up to `SWEEP_MAX_AUDITS` (default 3) per
night, one after another, re-checking the quota gate between them and starting none
after `SWEEP_DEADLINE_HOURS` (default 5); the first failure ends the night. In between,
`--spare` runs at most one audit per tick, and only while Lachesis `read_fuel` shows the
Claude account the audit would run on (the one `route_run` names) at least
`SWEEP_SPARE_PERCENT` (default 15) of its allowance below its pace for today; it starts nothing
unless `ARCHON_RUN_AS=archon`, since only then does the audit run on that account, nor for
`SWEEP_SPARE_RETRY_HOURS` (default 12) after a sweep that
failed or left its audit due (`~/.archon/sweep-state/spare-held`). A `flock` on
`~/.archon/sweep-state/sweep.flock` keeps sweeps from overlapping: a spare one gives way at
once, the nightly one waits up to an hour and then skips that night, which only its log
says. It asks
Lachesis `next_issue` for its `audit` offer (repo, kind, capability, model, already
within Lachesis's pace and budget) and runs nothing when none is offered. The kinds
`architecture` / `security` / `tests` / `requirements` / `clean-code` run
`archon-architect-sweep` / `archon-security-audit` / `archon-test-audit` /
`archon-requirements-audit` / `archon-clean-code-audit` in the repo's clone, an offered
capability added to the prompt (`archon-clean-code-audit` changes no code: it files up
to five `clean-code` refactor issues for the normal pipeline; `archon-architect-sweep`
is `archon-architect` with its `validate` output bounded to each check's verdict and
last lines, the full logs under the run's `$ARTIFACTS_DIR/validate/`, so `fix-failures`
and `create-pr` fit their context (#352); it is installed from
`ops/host/archon-user/workflows/`, and so is `archon-requirements-audit`, which audits
against `openspec/specs/` where a `spec.md` is there, else `requirements/requirements.yaml`,
first rechecks the open `requirements-gap` issues and closes the ones the code or the
specification settles (its closing comment names the evidence and ends with
`<!-- requirements-audit:settled -->`, the line the morning pass looks for), files each
app/specification disagreement as a `requirements-gap` issue, and adds behaviour no
requirement describes to the project's one open `enhancement` issue titled `Write down
the existing behaviour no requirement describes (<n> items from the requirements
audit)`; it regenerates `coverage.yaml` in a
draft PR only with the yaml source (#430)), and so is `archon-security-audit`, which on a
repo that is not private files each unfixed finding with only its severity and weakness
class, the detail staying in the run's `security-report.md` on the factory host (#487),
and files them even when its `validate` or PR step failed; a CRITICAL or HIGH finding
counts as fixed only when the diff of a PR that was made ready and set to merge fixes it
(#591); when an open fix PR exists, `file-issues` appends a `Refs #N` line to it for
every filed or existing issue its diff touches so pickup holds those issues while the PR
is open (#627); so too is `archon-test-audit`, which
files each production bug it finds as a `bug` + `test-audit` issue, also when a later step
fails (one with security weight as `security` + `test-audit`, its detail withheld the same
way, in the run's `bugs/`), and whose `validate`, like the security audit's, may take 30
minutes, since punland's suite nearly filled the bundled 5 on an idle host and a failing
suite runs twice (#591); an offered kind with no workflow (`north-star`)
falls back to the oldest due workflow-backed audit in `read_audit_history`, in a repo
with no open audit issue. An audit Lachesis names a non-Claude model for is not run
(the workflows are pinned to Claude). Every run is reported with `report_audit_run`:
outcome `clean`, `findings` (the run opened a PR on its own
`archon/task-<workflow>-<launch ms>` branch, or the factory login opened an issue under
the label its workflow files findings with: `security`, `requirements-gap`,
`clean-code`, `test-audit`, or — for the requirements kind's grouped undocumented-behaviour
issue — `enhancement` (matched by title, not label)) or `failed` (the workflow failed, or
GitHub would not show what it filed, with an ntfy), the issues it filed, its tokens and the
model that used the most of them from archon.db (`lib/archon_run_tokens.py`; the model
Lachesis named when none is recorded), and the capability Lachesis named; a failed run is
reported too, with the issues it filed, so Lachesis keeps it due, and a report Lachesis
refuses gets an ntfy. An audit whose workflow fails at the same node (the first
`[<node>] Failed:` in its log; a
failure that names no node ends the streak) in two consecutive runs is held: one high
ntfy (another one when the hold file or the streak file cannot be written, and it is
not held), then the sweep passes over it like a kind with no workflow until
`~/.archon/sweep-state/held/<owner>_<repo>-<kind>[-<capability>]` is removed once the
cause is fixed. Before the workflow it probes a Claude account (`CLAUDE_ACCOUNTS`,
alternating by day; default `~/.claude:~/.claude-secondary`; under
`ARCHON_RUN_AS=archon` only the factory's own credential, and the archon shim then
launches on the account `route_run` names) with a real request and falls back through
the others; only when every account fails is the sweep skipped. Each
sweep with an audit to run (or whose `next_issue` read fails) records `outcome=ok|failed`,
`reason=auth|workflow|no-clone|lachesis` (`lachesis`: unreachable, or an answer that
does not parse or names a repo that is not one `owner/name` or a capability that is not
one `specs/` directory name) and the account used in `~/.archon/sweep-state/last-sweep`, which
`ops/bin/pipeline-status` prints as `last sweep: OK / FAILED (auth)`

### `system-maintenance.sh`

host upkeep as `asiri` through `sudo -n` and the fixed sudoers shapes in
`ops/host/sudoers-archon-cron`: apt update/full-upgrade/autoremove (upgradable count
logged before and after; packages still kept back are named in the log and in
`last_run_kept_back=` of the status file), disabled snap revisions removed
(`/usr/local/sbin/snap-prune-disabled`), `journalctl
--vacuum-size=500M`, `smartctl -H` on every disk (ntfy on anything not PASSED; a disk
behind a USB bridge plain `-H` does not recognise is retried with the USB `-d` types, or
only the one `SYSTEM_MAINT_SMART_DEVTYPE` pins, and if none can query it is logged as
health unknown without failing the run), one ntfy per running kernel while
`/var/run/reboot-required` exists. Writes `system-maintenance-status`;
`pipeline-health-cron.sh` (`check_system_maintenance`) ntfys once per new failed step
when it reads `failed`, or once when no successful run in 8 days, and escalates the
episode as a `manual-review` issue plus a Lachesis question (morning briefing), closed
when a run succeeds. One-time host setup (sudoers, journald cap, unattended-upgrades,
smartd, Node 24): see [`../host/README.md`](../host/README.md)

### `archon-update.sh`

merges the newest upstream release tag into the fork's `upstream-sync-*` branch in a
worktree, proves it (`bun install`, `type-check`, the serial test suite (judged, on
failure, against a pristine-tag baseline same as `validate workflows`),
`generate:bundled`, `validate workflows` against the live CLI as baseline), pushes it to
the fork, swaps `/mnt/ext-fast/archon` onto it and restarts `archon-serve.service`;
rolls back on a failed health check or forge check (required plugins at the tag +
`archon-forge-check`); ntfy + one GitHub issue per tag on any failure, ntfy on success;
no-op when current. Deferred while any archon run is running. Writes
`archon-update-status`; `pipeline-health-cron.sh` (`check_archon_update`) ntfys once
when it reads `failed` or no ok run in 8 days. Issue text is redacted
(`ship_breaker_redact_public`); the full step output is in the logs. See "Archon
auto-update"

### `backup-dbs.sh`

Supabase → local + rclone to Google Drive. Verified dumps only: pinned pg17 client,
schema check, min size, sanity-table row count; fails loud (exit 1 + ntfy) and deletes
empty artifacts; time limit on every `pg_dump` and check, and a warning about an earlier
run that is stuck (see "A backup that hangs"); writes a `<archive>.meta` sidecar with
the verified row count; encrypts each verified archive with age to `<archive>.age` and
uploads only `.age` and `.meta` (see "Encrypted backups (age)"). Files are readable by
the owner only

### `restore-test.sh`

decrypts (`BACKUP_AGE_IDENTITY`) and restores the newest `.age` archive of every project
into a throwaway socket-only PostgreSQL 17 cluster (`psql -v ON_ERROR_STOP=1`) and
checks schema, sanity table and row count against the backup's `.meta`; fails loud
(exit 1 + ntfy), status in `restore-test-status` for `pipeline-health-cron.sh`

### `daily-release-cron.sh`

per active project, releases it the way its own `release*.yml` wants
(`lib/releases.sh`, `release_classify`): a `push: tags`-pattern workflow gets a matching
tag; a `workflow_dispatch`-only workflow gets dispatched with its defaults; one with
neither — including no `release*.yml` at all, or one whose only trigger is a bare push
to main (that alone produces no `release-*` tag or GitHub release) — gets the original
`release-YYYY-MM-DD` GitHub release with generated notes and a Gemini highlights summary
— each only when main moved since that mode's own last-release evidence. Skips a project
listed in `DAILY_RELEASE_OPT_OUT` (space-separated slugs, empty by default) — set in the
environment, or in `~/.config/archon-cron/daily-release.env`
(`DAILY_RELEASE_OPT_OUT_FILE`), sourced when present so the opt-out reaches the
scheduled cron's own bare environment, not just an interactive shell that happened to
export it. A project whose workflows cannot be read is skipped that day

### `musenmingle-digest.sh`

one ntfy to the owner about what is new in Muse & Mingle, only when there is something:
venue contact requests (kind · domain → issue #N / pending), site suggestions (domain →
new-scraper issue #N / already covered by `<source>` / already suggested / refused
(reason) / pending), sources whose first successful run fell in the window (events
found) or whose first run failed (error summary, truncated), newly refused sites
(reason_code), and new `scraper-broken` issues (`events.health_issues`). Title `Muse &
Mingle: N new`, Click → `/sources` on musenmingle.interstellarai.net (HEAD-probed;
thaleia.interstellarai.net otherwise), body capped at 3800 bytes with `+K more`. Never
selects the reply email, the request details, the suggestion note or IP hashes. One
`BEGIN READ ONLY` transaction with a statement timeout, no GitHub calls. Window = since
the last delivered digest
(`~/.archon/pipeline-health-state/musenmingle-digest/last-window-end`), 24 h the first
time, at most 7 days; a failure leaves it alone so the next run repeats the window, and
ntfys `digest failed` at most once a day. `--dry-run` prints the would-be message and
touches no state

### `pipeline-health-cron.sh --trim`

the light autoclean only (see "Weekly light trim"): uv/pip prune, idle Gradle caches,
old APKs, stale worktrees, idle Cargo build dirs, stale `/tmp` entries; never the
hot-cache steps

### `tool-freshness.sh --apply`

installed vs latest for claude (owner's and factory's), bun, gh, shellcheck, uv, node
(newest LTS + EOL), Archon checkout, pg_dump; upgrades claude (both users), bun (not while
an archon run is live; restarts archon-serve), gh, shellcheck and the postgresql-17 tree
(checksums verified, self-tested, rolled back on failure; `lib/tool-update.sh`); one ntfy
only when something was upgraded, failed, skipped or is still behind; result in
`~/.archon/pipeline-health-state/tool-freshness`

### `fetch-apks.sh` / `install-apks.sh`

download signed APKs from CI into `~/apks` / sideload them over adb. Not scheduled:
Android distribution goes through Google Play now, and the `auto-apk-sync.sh` cron +
`apk-autosync-daemon.sh` that used to drive them were removed. `pipeline-health-cron.sh`
still prunes `~/apks` builds older than 30d

### `lib/releases.sh`

which projects the daily release covers and how (`release_opted_out`;
`release_classify`: a `release*.yml` on main that wants a `push: tags`-matching tag,
else runs on push to main, else wants a `workflow_dispatch` run, else neither) and the
48h unreleased flag (`release_lag_check`, `release_lag_note`; see "Unreleased main")

### `lib/claude-auth.sh`

`claude_auth_check <dir>`: a real `claude -p --model haiku` request against a config dir
(`claude auth status` says `loggedIn: true` for a token the API rejects with 401). A
failing account gets one ntfy per day and one open `human-needed` issue on
interstellarai.net (`Claude account auth failing: <dir>`, with the `claude auth login`
command), commented on once a day while it keeps failing and closed by the first passing
probe. A probe refused for a usage limit (`lib/usage-limit.sh`) is logged and counts as
unusable, with no ntfy and no issue: logging in again cannot lift it. The issue quotes
the probe's error redacted (`ship_breaker_redact_public`); the log has it in full. State in
`~/.archon/pipeline-health-state/claude-auth/` (`CLAUDE_AUTH_STATE_DIR`)

### `lib/usage-limit.sh`

`USAGE_LIMIT_LIKE`, the wording of a Claude usage limit (`hit your … limit`) as a SQL
LIKE pattern, and `usage_limited <text>`; the one declaration the run-DB queries in
`lib/ship-breaker.sh` and `lib/quota-pause.sh`, the claude-auth probe above and
pipeline-health's `token_limit_error` all match, so a wording change reaches every
reader at once

### `lib/archon_run_tokens.py`

`<workflow> <repo> <since>`: the input/output tokens of the last finished run of that
workflow in that repo started since `<since>`, and the resolved model that used the most
of them, taken from archon.db (`ARCHON_DB`) as `lib/lachesis_report.py` summarises every
run; the model is null when no node recorded one; zeros, a null model and exit 1 when
there is no such run

### `lib/gh-factory.sh`

`gh_factory_probe`: can the factory's GitHub identity open PRs? `gh api rate_limit` (as
the `archon` user with `HOME=/mnt/ext-fast/archon-home` when `ARCHON_RUN_AS` is `archon`
or `drain`, the owner's `gh` otherwise) plus the account's public profile. Blocked on
positive evidence only: `graphql.limit` 0, `graphql.remaining` under
`GH_FACTORY_GRAPHQL_MIN` (200), `core.limit` under `GH_FACTORY_CORE_MIN_LIMIT` (1000; a
flagged or unauthenticated token gets 60), or `github.com/<login>` answering 404 (a
flagged account). A probe that fails is `unknown` and holds nothing. In App mode
(`ops/host/factory-gh-app`), the probe mints an installation token instead of using
gh's stored account; any way the mint itself fails (not installed, a bad key, an owner
off the allow-list, a network blip during the mint) is `blocked`, not `unknown` —
deliberately, as durable as the owner-account-404 case, since a run that cannot mint a
token cannot open a PR either way — and `gh_factory_try_switch` is skipped (no stored
gh account to switch to).
`gh_factory_try_switch` (#272): in `archon`/`drain` mode a blocked active account other
than `GH_FACTORY_OWNER_LOGIN` (`alexsiri7`) is switched to it (`gh auth switch -u`) when
the factory gh's `hosts.yml` holds a working token for it (one that passes the probe's
own GraphQL and core-limit bars, probed with that token before switching, the token
never on an argv), with one `high` ntfy naming both accounts; never to any other
account, never in `asiri` mode. It holds `GH_FACTORY_SWITCH_LOCK`
(`~/.archon/state/gh-factory-switch.lock`, which the morning pass's own switch also
takes) and re-probes under it, so concurrent callers switch and announce once; a
re-probe after the switch that cannot tell is `unknown`, not blocked. `issue-pickup` and
the deadline salvage try it before holding, `check_gh_factory` before alerting.
`gh_factory_may_launch` logs the active account and the `hosts.yml` mtime on every call.
Callers: `check_gh_factory` (pipeline-health, every tick) ntfys `urgent` once per
episode when no switch fixes it and logs the recovery (marker
`~/.archon/pipeline-health-state/gh-factory-alerted`); `issue-pickup-cron.sh` launches
nothing (`action=skip-gh-identity`, triage included) while it is blocked;
`pipeline-status` prints `factory GitHub: OK / BLOCKED / unknown`. Why: 2026-10-13..16,
GitHub flagged `alexsiri7-factory` and ~90% of runs failed on `GraphQL: API rate limit
already exceeded` with every dashboard green; 2026-11-07, an untraced `gh auth switch`
made it active again and pickup held for 25h. While the flag is `drain` the crons do not
tick, so only `pipeline-status` shows when the account is back

### `lib/heartbeat.sh`

`heartbeat_watch <name> <cron minutes>`: one ntfy per stale episode when `<name>`'s
throttle stamp is older than `2E+P` minutes (see "Throttle and manual nudges"),
`recovered` logged when it ticks again. `heartbeat_watch_mtime <name> <cron minutes>
<file>` does the same off a file's mtime, with `E = P`. `heartbeat_limit_minutes <cron
minutes>` prints `heartbeat_watch`'s limit; the morning pass's snapshot gives it beside
each work-loop cron's last tick, so its "factory healthy" line agrees with the alert.
Markers in `~/.archon/pipeline-health-state/heartbeat/` (`HEARTBEAT_STATE_DIR`)

### `lib/ntfy.sh`

ntfy.sh allows an anonymous sender 250 messages a day per IP address and refuses the rest
with HTTP 429; `https://ntfy.sh/v1/account`, read from the host, shows what is left. A
free ntfy.sh account shares that allowance; only a paid tier raises it (#599).
`ntfy_send` logs every failure with its status and title, for callers that retry by
themselves. `ntfy_alert`, behind the scripts' `notify`, also queues a failed `high` or
`urgent` alert, and with `-u` one of any priority (the morning pass, and notices sent only
once), in `~/.local/state/archon-cron/ntfy-queue` (`NTFY_QUEUE_DIR`), one file per title
and message: an exact repeat is kept once, two events that share a title are both kept.
`pipeline-health-cron.sh` resends the queue every tick (`ntfy_queue_flush`), during a
run-as drain as well, oldest first until one fails; a late alert starts with "(delayed,
first sent …)", and one older than 3 days is dropped with a log line. Under bats it
never runs the system `curl` and has no default queue, so a test that forgets its stub
cannot spend the allowance. The root scripts in `ops/host/` keep their own queue
(`ops/host/README.md`)

### `lib/human-labels.sh`

`HUMAN_LABELS`, the human-intent labels issue-pickup never triages or ingests, and
`HUMAN_NEEDED_LABEL`, the one of them the cron scripts file their own human-only issues
under

### `lib/issue-pickup-log.sh`

`issue_pickup_log_name <issue>` (the writer's filename, `.archon-logs/cron-issue-<issue>-
<YYYYmmdd-HHMMSS>.log`), `issue_pickup_log_glob <issue>` (a reader's glob for one issue's
logs), `issue_pickup_log_glob_all` (a reader's glob for every issue's logs) and
`issue_pickup_log_parse <filename>` (a sortable `<timestamp> <issue>` off that filename, or
exit 1): the one place that knows the shape, so a future change to it moves every reader at
once instead of drifting silently

### `lib/factory-close.sh`

the closes with a reason the factory takes without the owner (#259): the verdict cues,
the GitHub checks behind them (alert condition, owner comment, spec file, feedback text)
and the `factory-closed` label

### `lib/screen.sh`

screening of bridge-filed issues: heuristics + classifier → closed (no-action,
injection; weekly digest) or restated (`archon:auto-approved` + `archon:restated`, the
run's target) (see "Trust model")

### `lib/trust.sh`

the trust gate: trusted authors, fork PRs, bridge-filed issues, untrusted comments, the
dependabot merge policy, one ntfy per untrusted item, and the record of which issue each
ship run was launched for, `~/.archon/state/launches/<project>` (see "Trust model")

### `lib/build-drift.sh`

`check_build_drift <project>`: the daily build-drift re-run, its allow/deny and
side-effect rules, and the judge that files and closes `Main CI drift: <workflow>` (see
the file header). State in `~/.archon/pipeline-health-state/build-drift/`

### `lib/merged-reviews.sh`

closes reviews of merged PRs: `abandon_reviews` after a merge, `abandon_review` for one
parked run, `review_pr_merged` (only a readable `MERGED` state counts) over
`gh_pr_state`, which `close_resolved_pr_escalations` also reads, and the per-tick
`close_merged_reviews` sweep

### `lib/check-runs.sh`

`checks_green` / `failed_check_names` over `gh pr view --json statusCheckRollup`:
groups runs by workflow and check name and judges each by its newest run only, so
a queued rerun, or a run a newer push cancelled, never lets an earlier run speak
for the check (#414). `checks_but_scope` is how the checks other than `unsafe-change`
stand: `held-pr-review.sh` reviews a PR, and `pr-maintenance-cron.sh` holds one that is
not CLEAN, only when they are green. `main_checks_green` reads whether the checks a
repo's `main` requires are all present and green at its head (every check, where it
requires none), and prints that head

### `lib/ci-refused.sh`

`ci_run_refused`, `ci_view_refused` and `ci_pr_refused` tell a build that failed from one
that never ran (#590). When a payment fails or the spending limit is reached, GitHub
concludes every Actions job of a private repository `failure` without starting it. A run
is refused when every failed job has no runner and no steps, and carries the check-run
annotation "The job was not started because recent account payments have failed or your
spending limit needs to be increased". A PR is refused when every failing check belongs
to such a run; one real failure beside it and the PR is red as usual. A re-run still in
flight is judged by the attempt before it until one of its own jobs has failed or been
refused. A job that really failed keeps its run red when a later re-run is refused, until
that same job has passed. A run whose jobs or annotations cannot be read is neither: the
crons wait for the next tick.

A refused run starts no archon run, spends no attempt and files no issue; attempts and
escalation markers it already cost a PR are cleared. `check_ci_refused` in
`pipeline-health-cron.sh` handles the account: one ntfy per episode naming the affected
repositories, then every `CI_REFUSED_PROBE_SECONDS` (4h) one refused run is re-run as a
probe. When a job of it gets a runner, every other refused run at `main`'s head, at an open
PR's head or newest of its schedule is re-run. Runs GitHub then will not re-run (30 days,
50 attempts) are named in one ntfy: they need a new commit. State is in
`~/.archon/pipeline-health-state/ci-refused/`; delete `probe` there to probe at the next
tick, for instance right after fixing the billing

A long outage can leave no refused run to probe: each has 45 attempts, is 29 days old, or
was already turned down for a re-run. Recovery is then not detected. Only the log says so,
no ntfy names the runs, and each needs a new commit or, while GitHub allows it, a re-run by
hand

### `lib/superseded.sh`

`superseded_read` turns a review report into `superseded <#N or SHA>` or `other -` with
one `claude -p` call that has no tools and gets the report fenced as untrusted data
(`SUPERSEDED_CLAUDE_DIR`, default `~/.claude`; `SUPERSEDED_MODEL`; `SUPERSEDED_TIMEOUT`).
The review workflow comes from the shared pack, whose verdict has no such outcome.
`superseded_on_main` checks that the named PR or commit really is on `main`

### `lib/secrets.sh`

`secrets_load NAME...` / `secret_get NAME`: named keys from Doppler `factory/prd`
through the read-only service token, `secrets.env` as the fallback, nothing exported
(see "Secrets")

### `lib/google_setup.py`

`parse_declaration` checks a repository's `.archon/google.json`, which is untrusted, and
refuses it whole on any violation. The rest reads what the Google project has, creates
what is missing, stores the generated keys in Doppler, and keeps the repository's
"Google setup: steps for the owner" issue current. Exits 1 when any repository failed or
was refused; the others still run. In `~/.local/state/archon-cron/google-setup/`,
`<repo>.json` is the state of the issue and `<repo>.faults` the failures already ntfyed.
See "Google Cloud setup"

### `lib/railway-evidence.sh`

`railway_evidence PROJECT SHA [RUN_CREATED RUN_UPDATED]` prints the path of a Markdown
file about the failed Railway deployments of that commit, at most three services (#568):
the failed stage and its reason, the start, pre-deploy and healthcheck settings (those
the deployment used beside those set now), the variable names, and the last 100 lines of
the deploy log, or of the build log when the build failed. Runs hold no Railway token;
this reads as the owner with `RAILWAY_TOKEN_<REPO>` (see "Secrets"). A deployment that
records no commit (deployed by image or `railway up`) counts only when it was created
while the failed Actions run ran. The service's variable values are used in memory to
redact the text, then secret shapes, emails and IPv4 addresses go too; when the values
cannot be read, the log and reason are withheld. Redaction can still miss a sealed
variable's value, a value, a line of one or a URL password under 8 characters, a name or
a phone number, so the text never goes into the issue. The file (0600; files older than
14 days are removed when the next one is stored) is stored by
`runas_store_deploy_evidence` in `lib/run-as.sh`: through `archon-as-archon
deploy-evidence` in archon mode, under `~/.local/state/archon-cron/deploy-evidence/`
otherwise. No token, a failed project lookup or deployments listing, no matching
deployment or a failed store is one log line and no file. A later read that fails
(settings and variables, events, log) logs nothing: the file is stored with that part
marked `not read` or `withheld`

### `lib/pg-backup.sh`

the project list (`PG_BACKUP_PROJECTS`) and its URL variables (`pg_backup_url_vars`),
URL → `PG*` env, pg client/server version selection, archive validation, the per-project
backup interval (`PG_BACKUP_EVERY_HOURS`, looked up by `pg_backup_every_hours NAME`)
that `backup-dbs.sh` throttles by and `restore-test.sh` widens its archive-age limit by

### `ops-self-update.sh`

keeps this checkout on origin/main (`git pull --ff-only`); under `ARCHON_RUN_AS=archon`
an update touching `ops/**` waits for the owner's `ops-approve.sh`, which calls
`--approve` here (one ntfy per held commit), or for `--approve-reviewed <sha>` from the
script that just merged it (`ops-pr-review.sh`, `ops-approve.sh`), which approves only
when `<sha>` is the one `ops/**` commit pending;
after a fast-forward that changes `ops/host/**` it runs `sudo -n archon-ops-promote`
then `archon-user-install` itself, then `archon-host-install` when a file only
`ops/host/install.sh` installs changed (one ntfy on failure)

### `ops-approve.sh`

the owner's one approval step: shows the next thing only the owner may approve, and on a yes
merges it and makes it live. Merges under the lock `ops-pr-review.sh` takes
(`owner_merge_lock`), so neither lands a commit between the other's merge and its
release. See "Held PRs"

### `ops-pr-review.sh`

under `ARCHON_RUN_AS=archon`, works the current `ops-merge` marks oldest first (none: no
gh or Claude call). A PR still at its marked head, open, trusted, unlabelled, CLEAN and
green is reviewed by a tool-less `claude -p`
over its text, its linked issues and its diff; an `escalate` that rests on live-host
facts names them, the script checks each read-only as asiri (`sudo -n -l`,
`command -v`, `id`, `systemctl --user cat`, `stat`, at most 8) and a second review over
what it observed is final, with a fact it could not check, or one only the second
review named, called "not verified on the host" in the hold reason (or in the decision
note, when the second review merges it); check output other than `sudo -n -l` is
redacted (`ship_breaker_redact`) before the review sees it, and a check whose output
lost values to that is "not verified on the host" too. What the checks printed, and the
live host's home path, is withheld from the second review's summary and findings before
they reach a PR comment or the owner's queue (`(host detail withheld)`); the review is
told never to quote it, and a `~/` path is named unexpanded. `merge`: squash-merged pinned to
the reviewed head, then made live with `ops-self-update.sh --approve-reviewed`. While a
refused release or other `ops/**` commits wait on main it merges nothing but keeps
reviewing, and what passed merges once they clear (#546); `block`: a review-report
comment Phase 2 corrects. When the head's correction (at most one completes per head,
whichever report started it) completed without a new commit, the head is reviewed once
more, with the report and the trusted comments since it in the prompt; a second block
goes to the owner's queue (#567). An `escalate`, and a passed PR that touches the
sensitive set or a new network host, takes the access review (`lib/access-review.sh`):
merged when it loosens nothing, else one comment and the owner's queue.
Every decision is logged and written as a Lachesis note; `pipeline-status` shows "ops
PRs awaiting review"

### `morning-pass.sh`

the owner's morning pass (replaces the claude.ai scheduled chat): fetches Lachesis
`get_morning_briefing` and a host snapshot, then runs a Claude Code session on
`prompts/morning-pass.md` that follows the briefing, checks host health and makes only
four host fixes (archon gh account back to `alexsiri7`, one rerun of a clearly transient
CI failure, release of a stale `archon:in-progress` issue, add a missing reference
crontab line after a backup) and, on the owner's answer, the vetting of
`requirements-gap` issues. Started as a Remote Control session in a detached tmux,
`claude -p` as the fallback. One ntfy every morning with a short message (whether the
factory is running and when it last ran, did it work, what waits for the owner,
anomalies, how many `requirements-gap` issues wait for the owner's vetting and how many
the requirements audit closed) and the session link. `--collect-alerts` (01:30, 13:30,
19:30) only keeps a local copy of the factory's ntfy alerts, so the pass sees 24h of
them. See "Morning pass"

### `held-pr-review.sh`

reviews the PRs labelled `hold` or `needs-owner-review` in every registered repo (none:
no Claude call) and hands them back approved or blocked, or keeps them for the owner;
ends every run by telling the owner what is next for `ops-approve.sh` (see "Held PRs")

### `lib/held-review.sh`, `lib/owner-digest.sh`, `lib/owner-paths.sh`, `lib/access-review.sh`

`lib/held-review.sh` (sourced by `held-pr-review.sh`, `pr-maintenance-cron.sh`,
`pr-review-cron.sh`): the held-PR review record pinned to a head. `lib/owner-digest.sh`
(sourced by `held-pr-review.sh`, `ops-pr-review.sh`, `ops-approve.sh`): the owner's queue.
`lib/owner-paths.sh` (sourced by `held-pr-review.sh`, `ops-pr-review.sh`): the paths a
change to which takes the access review. `lib/access-review.sh` (sourced by the same two):
that review.

## Google Cloud setup

A project that needs Google Cloud says so in `.archon/google.json` on its default branch. `google-setup.sh` reads it every hour, does what it can with the owner's `gcloud` login, and files one issue in that repository, `Google setup: steps for the owner` (`human-needed`), with the rest. The issue is edited as steps are finished and closes when none remain, or when the declaration is removed. A project's request goes out on the first tick after it is active in the project list and its declaration is on the default branch.

Only a project whose name has lower-case letters, digits, `.` and `-`, starts with a letter or digit and is at most 63 characters is set up. The project list takes more names (capitals, `_`, up to 100 characters). Such a project runs in the factory, but gets no Google setup even with a declaration: each run counts it as failed, and one ntfy names it.

```json
{
  "version": 1,
  "audience": "personal",
  "apis": ["health.googleapis.com", "calendar-json.googleapis.com"],
  "service_accounts": [{"name": "sync", "roles": [], "key": "GOOGLE_SYNC_KEY"}],
  "api_keys": [{"name": "web", "apis": ["calendar-json.googleapis.com"], "secret": "GOOGLE_WEB_API_KEY"}],
  "oauth": {
    "origins": ["https://gut.example.net"],
    "redirect_uris": ["https://gut.example.net/auth/google/callback"],
    "scopes": ["https://www.googleapis.com/auth/googlehealth.sleep.readonly"]
  }
}
```

- `version` (1) and `audience` are required. `personal` apps share one Google project and one consent screen; a `public` app gets its own.
- `apis` and `roles` take only what `ALLOWED_APIS` and `ALLOWED_ROLES` in `lib/google_setup.py` list. To add one, open a PR here; the owner approves it. A role in the shared project reaches every personal app, so only roles that open no data belong there.
- `name` is a lower-case letter followed by up to 10 lower-case letters and digits, unique in its list.
- `key` and `secret` are Doppler names: `GOOGLE_` and then 1 to 50 capitals, digits and underscores. Each is used once in the file, and `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` are reserved for the OAuth client. The value lands in the Doppler project named after the repository, config `prd`. A service account without `key` gets none.
- An API key's `apis` names at least one API, each also in the file's own `apis`.
- `origins` are `https://` and a lower-case host name, or `http://localhost`, with an optional port and no path. `redirect_uris` may add a path of letters, digits and `. _ ~ % / -`, but no query or fragment. `scopes` are `openid`, `email`, `profile` or `https://www.googleapis.com/auth/…`.
- `oauth` creates nothing: Google has no API for a web OAuth client or an external consent screen, so its values go into the owner's steps, which count as done once `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` are in Doppler. A later change to `oauth` is therefore not noticed: ask the owner for it.
- **A key is fixed once it is made.** The job looks only at whether an API key exists at Google and whether a `key` or `secret` name is in Doppler, not at what either was made from. So a later change to that entry's `name`, to an API key's `apis`, or to `audience` does not replace a value already in Doppler, and nothing says so: the app keeps the credentials it has. The rest of the change is applied: a service account with a new `name` is created beside the old one, and a new `audience` sets up the other Google project. To change a credential, declare an entry with a new `name` and a new Doppler name, and move the app to it. After a change of `audience`, also ask the owner for a new OAuth client.
- The file is at most 16 KiB of JSON, a list has at most 10 entries, and an unknown or repeated key is a violation. Any violation refuses the whole file: nothing is done, and one ntfy per version of the file names the field and the rule.

**Which Google project.** The job finds projects by label only: `factory-shared=yes` for the shared one, `factory-repo=<repo>` (with `.` as `_`) for an app's own. Anyone can label a project of their own, so it uses only one on which the owner's login itself holds the Owner role, and logs any other it ignores. It creates one when there is no match and stops when there are two. To use an existing project, the owner adds the label: `gcloud alpha projects update <id> --update-labels=factory-repo=<repo>`.

**What it never does.** It deletes nothing, overwrites no Doppler name, and touches no billing. In a project with a billing account it changes nothing at all and lists the work for the owner, so nothing here can cost money without the owner. Removing something from the declaration removes nothing at Google or in Doppler, and nothing reports what is left. Secret values pass only through pipes, never a log, an issue or a command line. Archon runs get neither the login nor the write tokens.

**When something is stuck.** A failure is retried every hour and ntfyed once until the repository succeeds again. A service account key can be read only when it is created, so when an account has a key but Doppler lacks the declared name (the write failed, or `key` was renamed), an owner step asks for the value to be stored under that name. If a write token was revoked, run `--connect-doppler` again.

## Morning pass

`morning-pass.sh` runs at 07:30 (host clock, Europe/London) on the owner's own Claude account (`~/.claude`, the one his claude.ai connectors live on). It replaces the claude.ai scheduled morning chat, which could read through connectors but could not fix anything on this host.

**What it does.** Under a `flock` on `~/.local/state/archon-cron/morning-pass/lock`, it probes `~/.claude` with one real request (`claude_auth_probe`; a failure is one high ntfy and exit 1), fetches the briefing with `lachesis_call get_morning_briefing` (the factory token, the route every ops script uses, so the pass does not depend on the session's MCP OAuth; the session still makes the briefing's own calls and writes through the claude.ai Lachesis connector), and collects a host snapshot: `pipeline-status` (`ops/bin/pipeline-status` beside the script; `PIPELINE_STATUS` overrides), a heartbeat line for `issue-pickup`, `pr-maintenance` and `pipeline-health` (minutes since its last tick and the age its silence alert fires at, from `lib/heartbeat.sh`), the last lines and age of `issue-pickup`, `pr-maintenance`, `pipeline-health`, `ops-pr-review` and `ops-self-update` logs, `sudo -n -u archon env HOME=/mnt/ext-fast/archon-home gh auth status` (tokens redacted), the archon run logs (`/mnt/ext-fast/<repo>/.archon-logs/cron-issue-*.log`) of the last 24h that ended in a failure, main push CI at HEAD for every active project, Lachesis `read_fuel` (both accounts), the factory's ntfy alerts of the last 24h (grouped by title with digits masked, under a line saying which hours the reads covered), the reference crontab lines `crontab -l` lacks, the `LACHESIS_PICKUP` switch, the open `requirements-gap` issues waiting for the owner's vetting (a count per project and the oldest ten), each project's last issue pickup (from its newest `cron-issue-<n>-<timestamp>.log`; older than 30 days they are removed, and it says so), the security findings settle accepted without asking in the last 24h (its `— accepted as a documented risk` lines in `issue-pickup.log` and `.log.1`, each with its issue link; the session lists them in the message's `Accepted without asking:` line so the owner can reverse them), and the `requirements-gap` issues closed in the last 24h whose closing comment carries the requirements audit's `<!-- requirements-audit:settled -->` line (one GitHub search, then each issue's comments; the owner's own closes have no such line), which the session lists after its message so the owner can reopen any. The prompt is the fixed instructions in `prompts/morning-pass.md`, then the briefing, then the snapshot fenced as untrusted data (`BEGIN UNTRUSTED <nonce>`, as in `ops-pr-review.sh`), written to a fresh `runs/<timestamp>/prompt.md` (kept 14 days).

**The alerts' 24 hours.** ntfy.sh keeps anonymous messages 12h, so one morning read (`ntfy.sh/$NTFY_TOPIC/json?poll=1&since=12h`, or `NTFY_READ_CMD` when set) misses the day before. `morning-pass.sh --collect-alerts` (crontab, 01:30, 13:30 and 19:30, logging to `morning-pass-alerts.log`) makes that read and merges its messages into `morning-pass/ntfy/alerts.jsonl` (one line per ntfy id), recording the read's time in `morning-pass/ntfy/reads`; both keep 48h, under their own `flock` (`morning-pass/ntfy/lock`), never the pass's. With the pass's own read at 07:30, which it keeps too, the topic is read every 6h, so each alert is seen twice and one failed read loses nothing. The snapshot shows the copy's last 24h with the live read, and its first line says which hours the reads covered (each covers the 12h before it), naming any span none did.

**What the session may do.** The briefing's own fixes, and on the host only: switch the archon user's gh account back to `alexsiri7`; rerun a failed main-CI or PR-CI run whose failure is clearly transient, at most once per run id (`morning-pass/reruns`); release a stale `archon:in-progress` issue with no live or paused run and no PR, as `issue-pickup`'s `unstick_stale` does (label removed with Lachesis pickup on, else re-queued or parked); add a line the reference `ops/cron/crontab` has and `crontab -l` lacks, after backing the crontab up to `~/.local/state/archon-cron/crontab-backups/`, never removing or editing one. A job the live crontab has in another form (its command commented out, rescheduled or redirected elsewhere) is shown to the session as `variant present` and never added. On the owner's own answer in the session, it also vets the `requirements-gap` issues (which issue pickup never claims): it removes the label so the factory builds the issue, rewrites the issue as the smaller task of writing the requirement down, or closes it with the reason; what he has not vetted keeps its label, and the next morning carries on. Each fix is a line in the run's `actions.log`, copied into `morning-pass.log`. Everything else is filed as an issue, flagged on one or put in the message. When a security finding waits only on a non-secret setting's value in production that the app's own startup log states, it records the reading on the issue in a fixed form, posted with the owner's own `gh`, which settle accepts as the owner's answer (#455). It never merges, deletes, changes code or writes to a production database.

**Remote Control.** `claude remote-control` takes no initial prompt and `-p` sessions have no Remote Control, but an interactive `claude --remote-control <name> <prompt>` does both, and it only needs a terminal. So the script starts it in a detached tmux on its own socket (`tmux -L morning-pass`, session `morning-pass`), with `CLAUDECODE=0`, `--permission-mode bypassPermissions`, in `MORNING_PASS_CWD` (default the live checkout, because the session needs a directory Claude Code already trusts; the prompt forbids editing it), and reads the `https://claude.ai/code/session_…` URL off the screen. The session writes `message.md`, `status` (`needs_owner=yes|no`) and, last, `done` in its run directory; the script waits up to `MORNING_PASS_TIMEOUT` (2700s). A quiet session is then closed; one that needs the owner, or did not finish, stays open until its `timeout` (`MORNING_PASS_KEEP_SECONDS`, 23.5h from its start, so until just before the next pass) so he can open it from the Claude app or `tmux -L morning-pass attach`. No URL within `MORNING_PASS_URL_WAIT` (90s; a trust or permission dialog, say), no tmux, or `--print`: the pass runs as `claude -p` instead, with the same prompt and timeout and no Remote Control.

**The message.** Every morning exactly one ntfy (`lib/ntfy.sh`; one that fails is queued and resent): title `Morning pass` (`Morning pass: needs you`, high, when `needs_owner=yes`), body the session's `message.md` capped at 3800 bytes, Click the session URL; `Morning pass did not finish` (high) when it wrote no `done` or no message, and the script exits 1. In remote mode a session past its 45 minutes keeps running and stays joinable through the link in that ntfy, but a message it writes later is not sent. The briefing's "one message through whatever messaging tool you have" is this ntfy; the session is told not to email or message anyone itself.

**Trying it.** `ops/cron/morning-pass.sh --dry-run` prints the full prompt (briefing and snapshot) and the launch command: it only reads (Lachesis, gh, logs), with no Claude call, no ntfy and no state. `--report-only` runs a real session told to fix, file and post nothing, and logs its message instead of sending it.

## Tests

Bats tests live in `tests/`. Run them all with:

```
bunx bats ops/cron/tests/
```

## Antigravity (Google's agy CLI) as a second capacity source (#358)

`lib/antigravity.sh` is off unless the owner writes `ANTIGRAVITY=on` to `~/.config/archon-cron/antigravity`. When it is on:

- **Daily, from `pipeline-health-cron.sh` (`antigravity_daily`):**
  - It installs the provider plugin (`alexsiri7/Archon/plugins/provider-antigravity@provider-antigravity-v0.2.0`, source in alexsiri7/Archon#9) for the factory's engine when it is missing, and updates it when another version is there (on every run until it succeeds, not only daily). An engine older than 0.15.0 refuses the install; the refusal is logged and retried, and an install still failing on a later day sends one ntfy a day until it succeeds.
  - It probes the factory user's `agy` login with a real request (`agy models`). A failure sends one ntfy a day and opens one `human-needed` issue that names the sign-in command and quotes the error redacted (the log has it in full); the issue closes on recovery. Under `ARCHON_RUN_AS=archon` both steps run as archon, through `sudo -n -u archon setpriv --no-new-privs -- env -i …`, the same path `archon-update.sh` uses for plugins.
- **Routing (`lib/quota-pause.sh`, under `ARCHON_RUN_AS=archon` only):** when Lachesis `route_run` answers `via: antigravity` with a model, the launch runs on the factory account (coding work on the Claude account `route_run` names with it), held like any launch while that account's last run hit the rate limit. For coding work the archon shim adds only `--model @implementer=antigravity/<model>`, and only once the pinned plugin is installed: the implement step alone runs on the model, and Claude plans and reviews. For other work it adds `--model small|medium|large=antigravity/<model>` (`QUOTA_MODEL_ARGS`) right after the workflow name, so every launcher's run gets the routed model, not only the ship run. Nodes that pin a Claude model keep it. A model id that isn't plain `[a-z0-9.-]` never reaches the command line. With the switch off, or the factory not running as archon, such a route launches nothing, except that an ask with a size or an issue is then, and while the account is held, asked again without it.
- **Engine config:** the archon user's `~/.archon/config.yaml` needs no `antigravity` entry. The plugin's only setting, `assistants.antigravity.binaryPath`, is for an `agy` off `PATH`, and both engine paths (`archon-as-archon` and `archon-serve.service`) put `~/.local/bin`, where `agy` installs, on it. `defaultAssistant` stays `claude`, so a run uses Antigravity only when its launch carries the flags above.
- **Fuel:** `antigravity_quota_report`, from the same pipeline-health run, reports each model group's weekly and five-hour quota to Lachesis (`report_antigravity_fuel`), which stops routing a group near its floor. Antigravity runs' usage is reported (`report_usage`, model `antigravity/<model>`) on the factory account.

### Coding trials (`lib/trials.sh`)

A model on trial never has its code reviewed by a model on trial, and a failed trial loses nothing (owner, 2026-12-28):

- **Size.** Before a ship run, `issue_size_ensure` (`lib/issue-size.sh`) sizes an issue Lachesis has no size for, with one tool-less Haiku read that takes the issue as untrusted data. The shim then names the issue to `route_run`, which uses that size.
- **Record.** The shim records each coding run given to an Antigravity model in `~/.local/state/archon-cron/trials/<project>--<issue>`, and in `run-models.tsv`, from which `lachesis_report.py` credits the run to that model although most of its tokens are Claude's. A run that cannot be recorded is run by Claude alone.
- **Fixes.** The model that wrote the code also fixes it, and Claude reviews each fix. Inside a run that is up to four rounds. When the pull request needs its code changed later (a review asking for a correction, checks failing for an hour on one head, a day unmerged), `pr-maintenance-cron.sh` or the deadline salvage puts the run's worktree back on its branch at the pull request's head (`branch-restore`) and launches an `archon-deliver` run that adopts the trial's run, and with it its recorded model binding, twice at most (`TRIAL_FIX_MAX`). When the worktree cannot be put back, the reason is logged and nothing is counted; a fix run that never started uses up neither a fix run nor the 24h salvage. Resolving a conflict with main is not a fix and stays `archon-pr-maintenance`'s.
- **Discard.** The trial has failed when a run fails, gives up or uses up its rounds, or when the pull request still needs work after the last fix run. No other model repairs it. `issue-pickup-cron.sh` reports the failure against the model, closes the pull request (the branch is kept) and releases the issue, in that order, each retried every tick. The issue is listed in `trials/failed` and never offered to a trial again. A review that ends on a question or asks for a new plan is not the model's failure: the pull request waits, as any does. Nor are rounds used up after the review passed the code, on a conflict with main, a smaller shape or an open thread. Nor is a failed run whose standing failed nodes at the end of its last attempt failed only because its remote branch moved under it (a non-fast-forward / fetch-first push refusal where the remote is not still at the last head a review round on the trial branch recorded, or a stale review head, #627): its own-branch pull request (if any) is closed and the issue is released to run again without adding it to `trials/failed` or reporting a failure. Checks the change turned red are a failure even when main conflicts as well. A pull request kept this way may still be a draft: if its checks turn red, `pr-maintenance-cron.sh` has the model on trial fix it like any other. A failed `unsafe-change` check, or a run GitHub refused to start over billing, is not held against a trial; with only that gate red, a kept draft is marked ready so that it reaches the owner's review.
- **Scoring.** A fix round is no failure for any model when the run then delivers. `lachesis_report.py` reports a run by any other model that gave up, or whose review still had findings when its rounds were used up, as `rework`, as a trial's is; a coding trial's failure is reported only by `lib/trials.sh`, never as a follow-up `retry` by `lachesis_report.py`.
- A run that ended before its implement step started was no trial, and settles like any other.

Owner steps before it routes anything:

1. Install `agy` for the archon user and sign in as that user.
2. Lachesis must be able to name an Antigravity model (alexsiri7/lachesis#468).

Google says that driving `agy` from an orchestrator on a consumer login is not supported and may lead to enforcement; the owner accepted that risk on 2026-11-28.
