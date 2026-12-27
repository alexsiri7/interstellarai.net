# ops/host

One-time setup for the archon build host (Ubuntu 24.04, user `asiri`), and the
sudo grant that lets the weekly `ops/cron/system-maintenance.sh` do host upkeep
without a password. Everything here is applied by one command, run once:

```
sudo -n /usr/local/sbin/archon-host-install     # no password: the root-owned ops snapshot
sudo ops/host/install.sh                        # from the checkout, with the password
```

The first form runs `ops/host/install.sh` from the root-owned snapshot in
`/usr/local/lib/archon-ops`. It is set up once by
`sudo ops/host/archon-user/install.sh --install-sudo-ops`. ops-self-update
refreshes the snapshot itself (`archon-ops-promote`) after an update that
changes `ops/host/**`; run the promote by hand only if it reports a failure.
See [archon-user/README.md](archon-user/README.md#passwordless-sudo). The
`sudo ops/host/install.sh` lines below work either way.

Preview first, as any user (prints every command and every file it would write,
changes nothing):

```
ops/host/install.sh --dry-run
```

The script is idempotent: every step prints what it did or `already done`, so
re-running after a partial failure is safe. It needs the repo checkout to read
`sudoers-archon-cron` and `smartd-ntfy` from, nothing else. Afterwards make sure
the cron line is installed (`crontab ops/cron/crontab`, see `../cron/README.md`)
and, since NodeSource moved to Node 24, restart the archon user services once as
`asiri`: `systemctl --user restart archon-serve.service`.

Running the factory's agent sessions as the unprivileged `archon` user (its own
Claude and GitHub credentials, no access to the owner's secrets) is a separate,
later step with its own script and cutover: [`archon-user/README.md`](archon-user/README.md).

## What install.sh does

| Step | Files | Effect |
|---|---|---|
| 1. sudoers | `/etc/sudoers.d/archon-cron` (0440) from [`sudoers-archon-cron`](sudoers-archon-cron) | `asiri` may run, NOPASSWD, only the command shapes listed [below](#the-weekly-job). Validated with `visudo -c -f` before it is copied, with `visudo -c` on the whole existing sudoers set before it is installed (a pre-existing problem fails the step without installing, see Troubleshooting), and with `visudo -c` again after; rolled back if that last one fails. No `ALL`. |
| 2. journald | `/etc/systemd/journald.conf.d/50-cap.conf` | `SystemMaxUse=500M` (was uncapped, 2.5G), then `systemctl restart systemd-journald`. |
| 3. unattended-upgrades | `/etc/apt/apt.conf.d/52-archon-updates` | Adds `${distro_id}:${distro_codename}-updates` to `Allowed-Origins` (the stock `50unattended-upgrades` only takes `-security`, which is why 95 packages were sitting upgradable), `Remove-Unused-Dependencies "true"`, and `Automatic-Reboot "false"`: until 2026-09-27 this was `"true"` at 05:45, which rebooted on whatever day a reboot became pending, through live Claude sessions and jobs (2026-09-26). The safe-reboot gate (step 8) reboots instead. apt.conf lists merge across files, so `50unattended-upgrades` is left alone. Asserts with `apt-config dump` that `-updates` is allowed and `Automatic-Reboot` is off, and that `APT::Periodic::Unattended-Upgrade` is `1`. |
| 4. snap | `/usr/local/sbin/snap-prune-disabled` (0755) from [`snap-prune-disabled`](snap-prune-disabled) | `snap set system refresh.retain=2`, then installs and runs the helper: `snap remove --revision=N name` for every revision `snap list --all` marks `disabled` (20 on 2026-09-19). |
| 5. smartmontools | `/etc/smartd.conf`, `/usr/local/bin/smartd-ntfy` (0755) from [`smartd-ntfy`](smartd-ntfy) | Installs the package, one `DEVICESCAN` line: all checks, offline testing and attribute autosave on, spun-down disks left alone (`-n standby,q`), short self-test daily 02:00 and long self-test Saturdays 03:00, every alert delivered through `smartd-ntfy` (`-m root -M exec`). `systemctl enable --now smartd`. |
| 6. NodeSource | `/etc/apt/sources.list.d/nodesource.sources` (backup kept alongside) | Rewrites `node_20.x` (or any other line) to `node_24.x` in the Suites/URIs (Node 20 is EOL, 24 is the current LTS line), `apt-get update`, `apt-get install -y nodejs`. |
| 7. reboot | — | Prints whether `/var/run/reboot-required` exists (and which packages set it), and the gate's current decision. |
| 8. safe-reboot | `/usr/local/sbin/safe-reboot` (0755) from [`safe-reboot/safe-reboot`](safe-reboot/safe-reboot); `/etc/systemd/system/safe-reboot.{service,timer}`, `safe-reboot-restore.service`; `/var/lib/safe-reboot/` | The reboot gate (every 15 min) and the restore after boot, see [Safe reboot](#safe-reboot) below. Both units read the optional `/etc/default/safe-reboot` (not installed; e.g. `SAFE_REBOOT_MODE=cold` after an attended test). `systemctl enable --now safe-reboot.timer`, `systemctl enable safe-reboot-restore.service` (runs at the next boot). |
| 9. systemd-oomd | `/etc/systemd/system/user@.service.d/20-oomd-pressure-limit.conf` from [`20-oomd-pressure-limit.conf`](20-oomd-pressure-limit.conf) | `ManagedOOMMemoryPressure=auto` for every `user@<uid>.service`, i.e. systemd-oomd no longer kills anything in a user manager on memory pressure. Ubuntu's `/usr/lib/systemd/system/user@.service.d/10-oomd-user-service-defaults.conf` sets `kill` at 50%; this drop-in sorts after it and overrides it. Why off rather than a higher limit: on this host the pressure is reclaim waiting on writeback to the root SSD while builds fill the page cache, with 57 GB available: #132's 80% limit was passed at 96% on 2026-09-27 and oomd killed the tmux scope running claude (42 processes). A real out-of-memory is still the kernel OOM killer's. The users with a user manager here are asiri (1000) and gdm (120); the archon factory runs in system units (no linger), so it is unaffected either way. Swap-based kills stay as Ubuntu ships them (`ManagedOOMSwap=auto` on `-.slice`, i.e. off). `daemon-reload` and `systemctl restart systemd-oomd` (kills nothing); never a restart of `user@1000`. Asserts `systemctl show user@1000.service -p ManagedOOMMemoryPressure` is `auto` and that `oomctl` no longer lists `user@1000.service` under Memory Pressure Monitored CGroups. `vm.min_free_kbytes` is left at the kernel default: free memory was ~4 GB when the stall hit, far above the watermarks, so a larger reserve would not have moved it. |
| 10. sysctl | `/etc/sysctl.d/60-dirty-bytes.conf` from [`60-dirty-bytes.conf`](60-dirty-bytes.conf) | `vm.dirty_background_bytes=268435456` (256 MiB), `vm.dirty_bytes=1073741824` (1 GiB) instead of 10% / 20% of 62 GB RAM, then `sysctl -p` and an assert. |
| 11. /tmp on the NVMe | `/mnt/ext-fast/.tmp-root` (root:root 1777, no ACL); `/etc/systemd/system/tmp.mount` from [`tmp-on-nvme/tmp.mount`](tmp-on-nvme/tmp.mount); `/run/tmp-on-nvme.defer`; `/var/run/reboot-required{,.pkgs}` | `/tmp` becomes a bind mount of the NVMe dir **from the next boot** (no live remount), and a reboot is marked pending (`tmp-on-nvme` in `.pkgs`) so the safe-reboot gate takes it in its next idle window. Once the bind is active (a re-run after that boot), empties the old `/tmp` on `/` that the bind hides. See [/tmp on the NVMe](#tmp-on-the-nvme) below. |
| 12. tmpfiles | `/etc/tmpfiles.d/tmp.conf` from [`tmp-on-nvme/tmpfiles-tmp.conf`](tmp-on-nvme/tmpfiles-tmp.conf) | `D /tmp 1777 root root 2d` (Ubuntu ships 30d; same file name, so it replaces `/usr/lib/tmpfiles.d/tmp.conf`), with `x` exclusions for `/tmp/tmux-*`, `/tmp/ssh-*`, `/tmp/claude-*`. Applied by the daily `systemd-tmpfiles-clean.timer`; nothing is cleaned at install. |
| 13. cargo /tmp build-dir | `/etc/tmpfiles.d/cargo-tmp-build-dir.conf` from [`cargo-tmp-build-dir.conf`](cargo-tmp-build-dir.conf) | A root-owned `/tmp/.cargo/config.toml`, recreated at every boot and kept out of `/tmp`'s 30-day aging, that sets `build.build-dir = "{cargo-cache-home}/tmp-build/{workspace-path-hash}"` for every Cargo build under `/tmp` (#133: review checkouts there wrote 9–16 GB each to `/`). `{cargo-cache-home}` is each user's `$CARGO_HOME`: archon's is already on `/mnt/ext-fast`, and the pipeline-health tick keeps asiri's `~/.cargo/tmp-build` a symlink to `/mnt/ext-fast/.archon/cargo-build/tmp`. archon's dirs are reaped by `archon-as-archon worktree-trim`, asiri's by the 2-day Cargo build-dir reaping. A `/tmp/.cargo` not owned by root is removed first; then `systemd-tmpfiles --create` and an assert. |
| 14. hardware watchdog | `/etc/systemd/system/itco-wdt.service` from [`watchdog/itco-wdt.service`](watchdog/itco-wdt.service); `/etc/systemd/system.conf.d/60-watchdog.conf` from [`watchdog/60-watchdog.conf`](watchdog/60-watchdog.conf) | Loads `iTCO_wdt` every boot (before `sysinit.target`) and has PID 1 arm it: `RuntimeWatchdogSec=2min`, `RebootWatchdogSec=3min`. Unit first, then `enable` + `start` (loads the module now), then the drop-in and `daemon-reload` (`daemon-reexec` if the reload did not take). Asserts `RuntimeWatchdogUSec=2min`, `RebootWatchdogUSec=3min` and `/sys/class/watchdog/watchdog0/state` `active`. See [Hardware watchdog](#hardware-watchdog). |
| 15. kernel cmdline | `/etc/default/grub.d/90-interstellar.cfg` from [`watchdog/90-interstellar.cfg`](watchdog/90-interstellar.cfg) | `GRUB_CMDLINE_LINUX_DEFAULT="quiet reboot=efi"` (no `splash`, `reboot=efi` instead of `reboot=pci`). `update-grub` when the file changed **or** the default entry in `/boot/grub/grub.cfg` does not carry it yet (so a failed `update-grub` is retried), then asserts that it does. Not live: it applies from the next boot, and no reboot is marked pending for it. |
| 16. sshd: no RSA | `/etc/ssh/sshd_config.d/10-no-rsa.conf` from [`ssh/10-no-rsa.conf`](ssh/10-no-rsa.conf) | The SSH server offers only its Ed25519 and ECDSA host keys and refuses RSA login keys (`PubkeyAcceptedAlgorithms -ssh-rsa*,rsa-sha2-*`), after the November 2026 rumour of a practical factoring attack on RSA. `authorized_keys` held only Ed25519 keys, so no login changes. The RSA host key file stays on disk. Fails without touching anything if either elliptic-curve host key is missing. `sshd -t` after install (the drop-in is removed again if it fails), then `systemctl reload ssh.service` (open sessions are kept), then asserts with `sshd -T`. Undo: delete the drop-in and reload ssh. A client that had pinned only the RSA host key is asked once to accept the Ed25519 one. |

### smartd-ntfy

smartd runs as root and calls the script with the event in `SMARTD_*` variables.
The script reads `NTFY_TOPIC` out of `/home/asiri/.config/archon-cron/secrets.env`
(root can read the 0600 file) and posts an `urgent` ntfy. The file is grepped,
not sourced: root must never execute something `asiri` can edit. A missing
topic or a failed post is logged with `logger -t smartd-ntfy` (see
`journalctl -t smartd-ntfy`) and left in `/var/lib/safe-reboot/ntfy-queue`,
which the safe-reboot gate resends (see "Safe reboot"). To test the hook without
waiting for a disk to
fail, temporarily add `-M test` to the `DEVICESCAN` line and restart smartd:
it sends one test alert per device on startup.

## The weekly job

`ops/cron/system-maintenance.sh` runs Sundays 04:00 as `asiri` (crontab line
`0 4 * * 0`). Every privileged command is `sudo -n <full path> <fixed args>`, so
when the sudoers file is missing or a command shape drifts, sudo answers
`a password is required` immediately instead of hanging on a prompt; the step is
logged as failed, the run ntfys and exits 1. The exact grants:

```
/usr/bin/apt-get update
/usr/bin/apt-get -y -o Dpkg::Options::=--force-confold full-upgrade
/usr/bin/apt-get -y autoremove
/usr/bin/journalctl ^--vacuum-size=[0-9]+(\.[0-9]+)?[BKMGTPE]?$
/usr/local/sbin/snap-prune-disabled ""
/usr/bin/snap set system refresh.retain=2
/usr/sbin/smartctl ^(-d (sat|sntasmedia|sntjmicron|sntrealtek) )?-H /dev/[a-z][a-z0-9]*$
/usr/sbin/smartctl ^-A /dev/[a-z][a-z0-9]*$
```

Arguments between `^` and `$` are a regular expression (sudo 1.9.10 or later)
that must match the whole argument string, and `""` means no arguments. A `*`
wildcard would match spaces and slashes too and so admit extra options
(`smartctl -H /dev/sda -s off`); do not add one. The job runs neither
`snap set` (step 4 above does, as root) nor `smartctl -A`, which is there for
by-hand attribute dumps: use the short device name, `/dev/disk/by-id/...` does
not match. What stays open to `asiri`: vacuuming the journal to any single size,
and `-H` / `-A` on any `/dev/<name>`.

Disabled snap revisions are removed by the root-owned
[`snap-prune-disabled`](snap-prune-disabled), which finds them itself.
`snap remove` is not granted: with `--revision=<n>` it removes the whole snap
when that is its only revision, so no argument pattern would protect the
installed snaps.

**The wildcards were replaced 2026-12 (#504):** until
`sudo -n /usr/local/sbin/archon-host-install` has run once since, the old
wildcard grant stays in force and every weekly run fails its snap step
(`sudo -n refused`, step `snap` failed, ntfy). Later changes here are installed
by ops-self-update itself.

**The smartctl `-d` shapes were added 2026-10 (#176):** the external USB NAS
disk sits behind a bridge smartctl does not recognise ("Unknown USB bridge",
"Please specify device type with the -d option"), so plain `-H` cannot query
it. Until the new shapes are installed the job's `-d sat` retry is refused
(`sudo -n refused`, step `smart:/dev/<disk>` failed, ntfy). ops-self-update
installs them through the promote path once the change is on main; by hand:
`sudo ops/host/install.sh`.

**Why `full-upgrade`, not `upgrade`:** `apt-get upgrade` never installs a new
package or removes an old one, so any update whose dependencies changed is
"kept back" and stays that way every week. The first real run (2026-09-19)
took the host from 95 upgradable to 28, of which 23 were stuck exactly like
that: nvidia-driver-595 595.84 -> 595.91 pulls in `nvidia-firmware-595-*`,
`linux-firmware` split into `linux-firmware-*` sub-packages, fwupd 1.9 -> 2.0
needs `libfwupd3`, and one old `linux-modules-nvidia-595-open-<kernel>` has to
go. `full-upgrade` resolves all of those; the remaining 5 were phased updates,
which both commands leave alone (no `Always-Include-Phased-Updates` override is
set, and none should be).

**The sudoers grant changed with it (2026-09-19):** a host set up before then
has the old `... upgrade` shape in `/etc/sudoers.d/archon-cron`, so the weekly
job's `full-upgrade` call is refused (`sudo -n refused`, step `apt` failed,
ntfy). Re-run once:

```
sudo ops/host/install.sh
```

Step 1 compares the installed file with `sudoers-archon-cron` and replaces it
when they differ (same `visudo -c` checks and rollback as a first install);
every other step reports `already done`.

Per run: apt update/full-upgrade/autoremove with the `apt list --upgradable`
count logged before and after; when anything is still upgradable afterwards,
`apt-get -s full-upgrade` (read-only, not through sudo) is parsed and the run
logs which packages are *kept back* (a hold or unsatisfiable deps: stuck until
someone looks) and which are merely *deferred by phasing* (Ubuntu's staged
rollout, left alone by apt's default and by design). The kept-back set also
lands in the status file as `last_run_kept_back=a,b` (empty when none) — it
does not fail the run. Every disabled snap revision removed; journal vacuumed
to 500M; `smartctl -H` on each `disk` from `lsblk` (loop devices excluded;
`SYSTEM_MAINT_SMART_SKIP="sda ..."` leaves a disk out) with an urgent ntfy for
anything not `PASSED`. A `PASSED` whose only exit bit is 2 (the bridge
rejected the status command and smartctl fell back to "This result is based on
an Attribute check") is logged `PASSED (attribute check)`; any other exit bit
still fails. A disk whose plain `-H` names a USB bridge smartctl
does not recognise ("Unknown USB bridge", "Please specify device type with the
-d option") is retried with `-d sat`, `-d sntasmedia`, `-d sntjmicron`,
`-d sntrealtek` until one reaches a verdict, which is then judged the same way.
`SYSTEM_MAINT_SMART_DEVTYPE="sdd=sntrealtek ..."` (in `secrets.env` or the
environment, like `SYSTEM_MAINT_SMART_SKIP`) pins a disk to one of those types
and skips the plain probe; a pinned type that cannot read the disk fails the
step. A bridged disk no type can query is logged as `health unknown
(unsupported USB bridge ...)` and named in the run summary, without failing
the run or sending an ntfy: the probe failed, not the disk. Any other disk
that yields no verdict (one smartctl cannot open) still fails. While
`/var/run/reboot-required` exists, one ntfy
per running kernel ("reboot pending; safe-reboot reboots in the next idle 02:30-06:30 window"), remembered in
`~/.archon/pipeline-health-state/system-maintenance-reboot-notified` and
cleared once the file goes away. The run summary lands in
`~/.archon/pipeline-health-state/system-maintenance-status` (same shape as
`db-backup-status`), and `pipeline-health-cron.sh` (`check_system_maintenance`)
ntfys when that reads `failed` or no successful run landed in 8 days: once per
new failed step (an unchanged set stays quiet, a step that newly fails alerts
again). The same episode gets one `manual-review` issue "host maintenance
failing on <host>" in this repo and, with `LACHESIS_FACTORY_TOKEN` set, a
Lachesis question on it per distinct set of failed steps, which is what puts it
in the morning briefing. A successful run closes the issue.

Log: `/tmp/system-maintenance.log`. Run by hand: `ops/cron/system-maintenance.sh`.

Reboots: unattended-upgrades installs updates daily (`apt-daily-upgrade.timer`,
06:00 ± 1h) but no longer reboots; when an update needs one it creates
`/var/run/reboot-required` and the safe-reboot gate takes it from there.

## Safe reboot

Why: on 2026-09-26 unattended-upgrades' `Automatic-Reboot` rebooted at 05:45 on the
day a reboot became pending and killed interactive Claude sessions and a long job;
the shutdown then sat 5 minutes in `(sd-sync) waiting for writeback`. Reboots stay
automatic, but only when nothing is going on, and what was running comes back.

**The gate** (`safe-reboot.timer` → `safe-reboot gate`, every 15 minutes, as root)
does nothing unless `/var/run/reboot-required` exists **and** the local time is in the
window **02:30–06:30**. Then it reboots unless something is busy:

| Blocker | Kind | How it is detected |
|---|---|---|
| **hold file** `~asiri/.config/safe-reboot/hold` | hard | exists (any content; its first line is quoted in the ntfy). Create it to veto reboots (`mkdir -p ~/.config/safe-reboot && touch ~/.config/safe-reboot/hold`), `rm` it to allow them again. It lives in the owner's 0700 config dir, so the `archon` user cannot set or clear it. |
| a cron job that must not be cut off | hard | `pgrep -f` on `ops/cron/{backup-dbs,restore-test,system-maintenance,archon-update}.sh` and `pipeline-health-cron.sh --trim` (matched by process, not by lock). |
| apt / dpkg | hard | `dpkg`, `apt`, `apt-get`, `aptitude`, `/usr/bin/unattended-upgrade`, `apt.systemd.daily` running (not the `unattended-upgrade-shutdown` daemon). |
| archon runs | soft | `running` runs in the run DB of the user `~asiri/.config/archon-cron/run-as` names: `asiri`/`drain` → asiri's CLI (`bun …/cli.ts workflow runs --all --status …`, as asiri, clean env, `CLAUDECODE=0`, the shape `archon-user/install.sh --cutover` uses); `archon` → `archon-as-archon workflow runs` as archon (the `--rollback` shape). A query that fails counts as busy. Plus any `archon workflow run` process. **Paused** runs do not block (since 2026-11): they are durable in the DB, resume after boot, and never finish by themselves; `safe-reboot status` lists them as `info:`. |
| a Claude session working | soft | any `*.jsonl` under any user's `~/.claude/projects/` modified in the last 30 minutes. A `claude` process by itself is not busy: sessions sit idle in tmux for hours. |

Resumable long jobs (the NAS mirror, rclone) never block: they are restarted afterwards.

**Lameduck (pre-drain).** While a reboot is pending, from `SAFE_REBOOT_PREDRAIN_MIN`
(60) minutes before the window opens (01:30) until it closes (06:30), the gate sets
the run-as flag to `drain` (past the 72h deadline too, but no earlier: the forced
reboot only happens inside the window, so draining all day would only idle the factory).
It is the same write as below, with `safe-reboot lameduck` in the comment line; the
previous value is kept in `/var/lib/safe-reboot/lameduck`. The cron scripts then launch nothing new
and running work finishes before the window. Why: a kernel update set
`reboot-required` on Wed 28 Oct 06:39, and on the nights of Oct 28–31 every tick
found the factory busy (a paused run on nearly every tick, running runs and
`archon workflow run` processes the crons kept launching through the night, recent
Claude transcripts); the host only rebooted at the deadline, Nov 1 02:45. Until then
the flag was drained only at the moment of rebooting.
- It puts the flag back when the window closes without a reboot, when the reboot is
  no longer pending, when the hold file appears, and in the restore after the reboot
  (also after a boot the gate did not cause) — each time only if the flag is still
  its own `drain`. It drains again the next night.
- A `drain` someone else set is never taken over. A flag changed by hand during the
  lameduck is left alone, and not drained again until the next night.
- One low-priority ntfy per pending reboot ("Draining the factory…").
- `safe-reboot status` prints a `lameduck:` line (when it starts, active since when
  and the saved value, or why not). `SAFE_REBOOT_LAMEDUCK=0` turns it off (drain only
  at the moment of rebooting, the pre-2026-11 behaviour).
- Caveat after the cutover (flag `archon`): `drain` is the cutover's mode, so while it
  holds, the cron side treats the factory as asiri's for everything but launching
  (`lib/archon-shim/archon` runs non-launch calls through asiri's CLI; `runas_archon`
  is false, so the archon-side `worktree-trim` ticks are skipped and a Sunday 03:00
  `archon-update.sh` would restart asiri's user `archon-serve` rather than the system
  unit). The factory's own running runs (system `archon-serve`, User=archon) are not
  affected, and the gate itself asks archon's DB (the saved flag). Before 2026-11 the
  drain lasted seconds; now it lasts at most the pre-drain plus the window (~5h a night).

When nothing blocks it:
1. writes `/var/lib/safe-reboot/restore/meta` (boot id, previous flag), then sets the
   run-as flag to `drain` the way `archon-user/install.sh --drain` does (same file
   format, 0600, written as asiri via mktemp + mv), with `safe-reboot` in the comment
   line. Under the lameduck the flag is already drained: the meta takes the value the
   lameduck saved, and an aborted reboot leaves the lameduck drain in place. A `drain`
   already in place (the owner's, or a cutover in progress) is left untouched and
   restored as `drain`.
2. re-checks archon (a cron tick may have launched a run in between); if busy, puts the
   flag back and waits for the next tick.
3. records the owner's running user services that would not come back by themselves
   (unit file in `~/.config/systemd/user` or transient, not enabled, not
   `archon-serve`): a transient unit (e.g. `cloud-mirror-firstrun` from `systemd-run`)
   is mapped to the persistent unit with the same `ExecStart` (`cloud-mirror.service`),
   else its unit file is saved and re-created as a runtime unit;
4. records every live interactive Claude CLI session from `~/.claude/sessions/<pid>.json`
   (pid and start time checked; the factory's `sdk-ts` sessions are skipped): session
   id, cwd, tmux session/window name (from the pane id), and `--permission-mode` /
   `--model` / `--effort` / `--dangerously-skip-permissions` from its command line;
5. ntfys "Rebooting", runs `sync` (up to 15 min, so the shutdown does not stall on
   writeback) and `systemctl reboot` (or, in cold mode, powers off with an RTC wake
   alarm, see below). If the reboot command fails, the flag is put back
   and it ntfys; a recorded reboot that still has not happened 20 minutes later is
   undone on the next tick.

**Deadline.** A reboot pending for more than **72 hours** (counted from the first tick
that saw it, kept in `/var/lib/safe-reboot/pending-since`) ignores the *soft*
blockers: the first tick in the window sends an urgent ntfy "Forcing reboot … in
~15 min", the next tick at least 10 minutes later reboots. The hold file, the cron jobs
and apt/dpkg are never overridden. From 07:00, one ntfy a day while a reboot is pending:
"reboot pending since X; blocked by Y" (Y from the last in-window tick).

**Restore** (`safe-reboot-restore.service`, once per boot after `network-online.target`
and `user@1000.service`; a no-op after a boot the gate did not cause):
1. waits for asiri's (lingering) user manager;
2. starts the archon server where the recorded flag says it runs: the system
   `archon-serve.service` (User=archon) under `archon`, asiri's user unit otherwise,
   and waits for `127.0.0.1:3090` to answer 200;
3. puts the flag back to its recorded value, only if it still is the `drain` the gate
   wrote (a flag changed by hand in between is left alone);
4. starts the recorded user services with `--no-block`;
5. recreates each Claude session as a tmux window (same session and window name, the
   recorded cwd) and types `unset CLAUDECODE …; claude --resume <id> <flags>` into its
   login shell: the session is back at its prompt, idle, and the pane survives claude
   exiting. The first tmux server is started through `systemd-run --user -M asiri@` so
   it lives in asiri's user manager, not in the oneshot's cgroup;
6. ntfys "back up after reboot; restored X; health Y" (archon-serve HTTP code, flag,
   failed system/user units, free space on `/`, and under `archon` the PASS/FAIL count
   of `archon-user/verify.sh`); priority high when something is off. The recorded state
   moves to `/var/lib/safe-reboot/restored.last`.

Commands:

```
safe-reboot status                  # any user: what the gate would do now and why (changes nothing, sends nothing)
safe-reboot restore --dry-run       # what the restore would do from the recorded state
mkdir -p ~/.config/safe-reboot && touch ~/.config/safe-reboot/hold   # veto (as asiri); rm it to allow again
journalctl -u safe-reboot.service -u safe-reboot-restore.service
systemctl list-timers safe-reboot.timer
```

As asiri, `status` asks archon's run DB through the same `sudo -n -u archon
archon-as-archon` door the cron scripts use, but cannot read the archon user's
`~/.claude`; `sudo safe-reboot status` sees everything. If `safe-reboot-restore`
did not run after a reboot, the next gate tick puts the flag back (only the flag)
and ntfys.

A `high` or `urgent` ntfy that cannot be sent (ntfy.sh refuses this address after 250
messages a day, #599) is kept in `/var/lib/safe-reboot/ntfy-queue` (root, 0700; the
format of `ops/cron/lib/ntfy.sh`, which root must not source). The path is fixed, whatever
`SAFE_REBOOT_STATE_DIR` says, because `smartd-ntfy` writes there too. Every gate tick, 15
minutes apart, resends the queue, reboot pending or not, until one fails; an entry is
dropped after 3 days. `status` neither sends nor queues.

Window, deadline and paths are
`SAFE_REBOOT_*` variables at the top of the script (e.g. a
`systemctl edit safe-reboot.service` drop-in with `Environment=SAFE_REBOOT_WINDOW=01:00-05:00`,
or a line in `/etc/default/safe-reboot`, below).

**Cold reboot (`SAFE_REBOOT_MODE=cold`, default `warm`).** This board (MSI Z370-A PRO,
BIOS 2.D0) hangs on unattended *warm* reboots after long uptimes: Sep 25, Oct 5,
Oct 15 and Nov 1, each after 5+ days up — black screen, no POST, until someone
power-cycles it by hand. Reboots after short uptimes worked. On Nov 1 the iTCO
watchdog (`RebootWatchdogSec=3min`, see [Hardware watchdog](#hardware-watchdog)) was
armed and did not recover it, so the hang is past the kernel, in firmware/POST, and
only a cold power cycle clears it. In cold mode the gate, after the sync, writes
`0` and then `now + SAFE_REBOOT_WAKE_S` (120 s) to `/sys/class/rtc/rtc0/wakealarm`,
reads it back, and runs `systemctl poweroff` instead of `systemctl reboot`; the RTC
powers the host back on. If the alarm cannot be written or does not read back, it
logs that and reboots warm (meta records `mode=cold|warm`; a failed power-off clears
the alarm). The sysfs alarm takes epoch seconds, which is right because the RTC keeps
UTC here (`timedatectl`: "RTC in local TZ: no", checked 2026-11-01); with an RTC in
local time it would be off by the UTC offset. Overridable for tests: `SAFE_REBOOT_RTC_WAKEALARM`, `SAFE_REBOOT_POWEROFF_CMD`.

The setting lives in **`/etc/default/safe-reboot`** (root-owned, not created by
install.sh; both units read it as an optional `EnvironmentFile=-`, and `safe-reboot
status` greps `SAFE_REBOOT_MODE` / `SAFE_REBOOT_WAKE_S` out of it, never sources it):

```
echo SAFE_REBOOT_MODE=cold | sudo tee /etc/default/safe-reboot
```

**Do this only after an attended test** showed the host powers itself back on: the
firmware has to honour the RTC alarm from S5 (BIOS: *Resume By RTC Alarm* / ErP
disabled may matter). Attended test, as root, at the desk:
`echo 0 > /sys/class/rtc/rtc0/wakealarm; echo $(( $(date +%s) + 120 )) > /sys/class/rtc/rtc0/wakealarm; cat /sys/class/rtc/rtc0/wakealarm; systemctl poweroff`
(or `rtcwake -m no -s 120 && systemctl poweroff`) — it should POST and boot about two
minutes later. Until then the mode stays `warm`.

## Hardware watchdog

**Why.** Two unattended night reboots by the [safe-reboot gate](#safe-reboot)
never came back, on an MSI Z370-A PRO (BIOS 2.D0, RTX 2070, Ubuntu 24.04,
kernel 7.0.0-38):

| Reboot | Found | Notes |
|---|---|---|
| 2026-10-05 03:00 | power-cycled 2026-10-06 08:34 | shutdown journal ends cleanly (`Shutting down`); monitor black, no POST |
| — | 2026-10-06 | `reboot=pci` added by hand to `/etc/default/grub` |
| 2026-10-15 02:45 | power-cycled 2026-10-16 08:15 | same: clean journal, black screen, no POST. `reboot=pci` did not help |
| — | 2026-10-16 | the boot after it sat in `starting` all day: `plymouth-quit-wait` hung (`splash`) |

So the hang is after the last journal line: in `systemd-shutdown`, the
kernel's reset path or the firmware. Systemd's `RebootWatchdogSec` (10 min by
default) is exactly the net for that, but it needs a hardware watchdog device,
and there was none: the board's Intel PCH TCO watchdog (`iTCO_wdt`, "Found a
Intel PCH TCO device (Version=4)… heartbeat=30 sec" when loaded by hand) is
blacklisted by Ubuntu's `/lib/modprobe.d/blacklist_linux-hwe-<ver>.conf`.

**What steps 14–15 change.**
- `itco-wdt.service` runs `modprobe iTCO_wdt` early in every boot.
  `/etc/modules-load.d/` does **not** work here (checked 2026-10-16):
  systemd 255's `systemd-modules-load` probes with `KMOD_PROBE_APPLY_BLACKLIST`
  (`src/shared/module-util.c`), which refuses a module blacklisted by its own
  name, not only by an alias. It would just log `Module 'iTCO_wdt' is
  deny-listed (by kmod)`. The `modprobe` tool applies a blacklist to alias
  lookups only, so `modprobe iTCO_wdt` loads it. A libkmod dry run on this host
  confirms both: `APPLY_BLACKLIST` → refused, `APPLY_BLACKLIST_ALIAS_ONLY` → 0.
  `modprobe@iTCO_wdt.service` would not work either: it runs `modprobe -abq`,
  and `-b` applies the blacklist. Shadowing the blacklist file in
  `/etc/modprobe.d` would have to follow its per-kernel name.
- `60-watchdog.conf`: `RuntimeWatchdogSec=2min`: PID 1 pings the device every
  60 s, so a kernel or PID 1 hang of more than 2 min resets the board (30 s
  was judged too tight given past writeback stalls on the slow root SSD). PID 1
  retries opening `/dev/watchdog0` on every ping while it is missing, so the
  module loading after PID 1 started is fine. `RebootWatchdogSec=3min`:
  `systemd-shutdown` re-arms the watchdog for 3 minutes at the start of the
  final shutdown phase and deliberately leaves it running into the `reboot()`
  call, so a reboot that hangs there gets a hardware reset. `KExecWatchdogSec` is left off:
  `kexec-tools` is not installed, nothing kexecs.
- `90-interstellar.cfg`: drops `splash` (the `plymouth-quit-wait` hang; Ubuntu's
  `10_linux` adds `vt.handoff=7` only with `splash`, so that goes too) and tries
  `reboot=efi` (the EFI `ResetSystem` runtime service) instead of `reboot=pci`.
  `/etc/default/grub` still says `quiet splash reboot=pci`; leave it.
  `grub-mkconfig` sources `/etc/default/grub` first and then every
  `/etc/default/grub.d/*.cfg` (`/usr/sbin/grub-mkconfig`, lines 160–166 in
  grub 2.12 on this host), so the drop-in's value wins. `host-watchdog.bats`
  asserts that order against the installed `grub-mkconfig`.

**Limits.**
- The TCO watchdog is reset with the platform. If the board did reset and the
  hang is in POST (the black screen is also consistent with that, e.g. the GPU
  option ROM), no OS-armed watchdog can help; that would be a BIOS update or
  setting matter (fast boot, CSM).
- `systemd-shutdown` does not ping the watchdog while it runs its final `sync`.
  With more than 3 minutes of writeback still pending at that point, the
  hardware reset would cut it off. The gate's own `sync` (up to 15 minutes, step
  5 of [Safe reboot](#safe-reboot)) runs first, so little should be left.
- A 30-second runtime timeout means PID 1 itself must not stall for 30 s. The
  writeback stalls seen on this host (2026-09-26/27, step 9) blocked user processes, not PID 1.
  If a watchdog reset ever shows up (`journalctl --list-boots` with a boot
  ending mid-stream, `bootstatus` in `/sys/class/watchdog/watchdog0`), raise it.

**Check.**

```
cat /sys/class/watchdog/watchdog0/{identity,state,timeout}   # iTCO_wdt, active, 30
systemctl show -p RuntimeWatchdogUSec -p RebootWatchdogUSec   # 2min, 3min
systemctl status itco-wdt.service
cat /proc/cmdline                                             # after the next boot: quiet reboot=efi, no splash
```

`archon-user/verify.sh` (section 1, from [`watchdog/verify-host.sh`](watchdog/verify-host.sh))
checks `/dev/watchdog0`, a non-zero `RuntimeWatchdogUSec`, the `active` state and
no `splash` on `/proc/cmdline`. Each is a WARN until the drop-ins are installed, a FAIL after.
`splash` stays a WARN while the grub drop-in is newer than the current boot.

## /tmp on the NVMe

Why (#133): `/` is `sdb2`, a 218 GB SATA SSD, and `/tmp` lived on it. Agent
builds in `/tmp` under arbitrary names — `/tmp/cargotest-builddir` alone was
47 GB of cargo output, plus `vam_check`, `review_*`, `pr159-check` — took `/`
to 89% on 2026-09-27, despite `TMPDIR` and archon's cargo `build-dir` both
pointing at `/mnt/ext-fast`: an agent that names `/tmp/...` explicitly, or sets
`CARGO_TARGET_DIR`/`CARGO_BUILD_BUILD_DIR` itself, still lands on `/`. Moving
`/tmp` itself covers every user and every path.

**How.** `tmp.mount` binds `/mnt/ext-fast/.tmp-root` (root:root, 1777: the same
sticky, world-writable semantics as `/tmp`, so no user can list-and-delete
another's files) onto `/tmp`. It is a native unit, not an fstab line:

- Every `PrivateTmp=` service `Wants=tmp.mount`. An fstab line would therefore
  bind over the *live* `/tmp` on the next such service start after any
  `daemon-reload` — hiding tmux and X11 sockets and running builds. Step 11
  first creates `/run/tmp-on-nvme.defer`; the unit has
  `ConditionPathExists=!/run/tmp-on-nvme.defer`, so until the reboot every
  activation is *skipped*, not failed. `/run` is tmpfs, so the file is gone at
  the next boot and the mount happens then.
- `RequiresMountsFor=/mnt/ext-fast`, `Before=local-fs.target`,
  `WantedBy=local-fs.target` (not `RequiredBy`): the bind is up before
  `systemd-tmpfiles-setup` (which creates `/tmp/.X11-unix` etc.) and before any
  ordinary service. If the NVMe fails to mount (its fstab line is `nofail`),
  the unit fails its dependency and `/tmp` simply stays on `/` as before;
  the boot does not drop to emergency mode.

**When.** Not live: step 11 writes `/var/run/reboot-required` (if absent) and
appends `tmp-on-nvme` to `/var/run/reboot-required.pkgs`, so the
[safe-reboot gate](#safe-reboot) reboots in its next idle 02:30–06:30 window and
the restore brings the flag, services and Claude sessions back as usual. Both
files are on tmpfs, and step 11 marks them only while the bind is not active,
so a re-run after that boot does not ask for another reboot. The restore does
not depend on `/tmp`: Ubuntu already empties `/tmp` at every boot (`D /tmp` +
`systemd-tmpfiles --remove`), the gate's state is in `/var/lib/safe-reboot`,
and tmux servers are started fresh (new sockets in the new `/tmp/tmux-1000`).
Mounting now instead would mean: new clients could no longer find the running
tmux/X11/ssh-agent sockets, and builds writing to `/tmp` would keep writing to
the hidden old dir — not worth it for something the gate does unattended.

**After that boot, re-run `sudo ops/host/install.sh` once.** `systemd-tmpfiles`
empties `/tmp` at boot only after the bind is up, so whatever sat in the old
`/tmp` at the switch stays on `/`, hidden under the bind and invisible to
`du /tmp`. Step 11, when the bind is active, binds `/` (non-recursively, so the
root filesystem only) at a temp dir under `/run`, checks that its `tmp/` is on
the root filesystem, empties it, and unmounts it again.

Check: `findmnt /tmp` (SOURCE `/dev/nvme0n1p3[/.tmp-root]`), `df -h /tmp`,
`systemctl status tmp.mount`.

**Ageing.** Step 12 lowers Ubuntu's tmpfiles age for `/tmp` from 30 days to 2
(anything nothing accessed, modified or changed for 2 days goes, daily), with
tmux/ssh-agent sockets and Claude session dirs excluded. On top of that,
`archon-as-archon worktree-trim --tmp-only` (every `pipeline-health` tick)
removes archon's own top-level entries in `/tmp` and `~archon/tmp` that nothing
wrote to for 12 hours, and `pipeline-health`'s `/tmp` autoclean still removes
asiri's idle dirs. The disk-pressure ntfy (`pipeline-health`, >=85%) lists the
five biggest `/tmp` entries and their owners for whichever mount `/tmp` is on.

**Sandbox.** `/mnt/ext-fast/.tmp-root` is readable to archon exactly as `/tmp`
is. `archon-user/install.sh` leaves it out of its ACL deny loop (a deny there
would lock archon out of `/tmp` itself; step 11 also strips any ACL entries),
and `verify.sh`'s selftest allows exactly that path (not its contents, which
the existing `/tmp` leftovers WARN covers) and instead FAILs unless it is a
directory, mode 1777, owned root:root.

## Troubleshooting

**Step 1 fails with `pre-existing sudoers problem`** — `visudo -c` rejects the
sudoers set as it already is, before `archon-cron` is added, so installing on
top would only make the post-install check fail for the wrong reason. The step
prints visudo's own output and then every file in `/etc/sudoers.d` that is not
mode 0440 owned by root; visudo refuses the *whole* set for any one such file
(the 2026-09-19 install hit an unrelated `/etc/sudoers.d/gc-resize` at 0644,
and the old message blamed `archon-cron`). Fix the named file and re-run:

```
sudo chmod 0440 /etc/sudoers.d/<file>     # or: sudo rm /etc/sudoers.d/<file>
sudo visudo -c                            # must print only "parsed OK" lines
sudo ops/host/install.sh
```

`--dry-run` as a normal user cannot read `/etc/sudoers`, so it skips this
baseline and says so; `sudo ops/host/install.sh --dry-run` runs it.

**Step 1 fails with `combined sudoers failed visudo -c after install`** — the
baseline passed, so the fault is in `archon-cron` itself (or in how it combines
with the rest); the file has already been removed and visudo's output is
printed above the error. `sudo` keeps working. Check
`visudo -c -f ops/host/sudoers-archon-cron` and the printed output.

## Revoke

```
sudo rm /etc/sudoers.d/archon-cron
```

That is the whole grant; the next weekly run then fails loud (`sudo -n refused`)
and ntfys. The other pieces are plain config: delete
`/etc/systemd/journald.conf.d/50-cap.conf`, `/etc/apt/apt.conf.d/52-archon-updates`,
`/usr/local/bin/smartd-ntfy`, `/usr/local/sbin/snap-prune-disabled`, or `apt-get purge smartmontools`, as needed.
The safe reboot: `systemctl disable --now safe-reboot.timer && systemctl disable safe-reboot-restore.service`
(then nothing reboots by itself: set `Automatic-Reboot "true"` in `52-archon-updates` if you
want the old behaviour back). oomd / sysctl: delete
`/etc/systemd/system/user@.service.d/20-oomd-pressure-limit.conf` (then `daemon-reload`,
`restart systemd-oomd`; Ubuntu's pressure kill at 50% is back) or `/etc/sysctl.d/60-dirty-bytes.conf` (then `sysctl vm.dirty_ratio=20
vm.dirty_background_ratio=10`).
/tmp on the NVMe: `systemctl disable tmp.mount && rm /etc/systemd/system/tmp.mount && systemctl daemon-reload`,
then reboot (`/tmp` is back on `/`; `/mnt/ext-fast/.tmp-root` can go afterwards); the
age rule: `rm /etc/tmpfiles.d/tmp.conf` (Ubuntu's 30 days is back). The /tmp Cargo config: `rm /etc/tmpfiles.d/cargo-tmp-build-dir.conf && rm -rf /tmp/.cargo`.
Watchdog: `rm /etc/systemd/system.conf.d/60-watchdog.conf && systemctl daemon-reload` (PID 1 stops pinging and
disarms it), then `systemctl disable itco-wdt.service && rm /etc/systemd/system/itco-wdt.service` (the module
stays loaded until the next boot). Cmdline: `rm /etc/default/grub.d/90-interstellar.cfg && update-grub`
(`/etc/default/grub`'s value is back from the next boot).
The NodeSource change is a one-way version bump; the pre-change file is kept as
`nodesource.sources.bak-<date>`.

## Tests

```
bunx bats ops/cron/tests/host-install.bats ops/cron/tests/system-maintenance.bats ops/cron/tests/pipeline-health-system-maintenance.bats ops/cron/tests/safe-reboot.bats ops/cron/tests/host-watchdog.bats
systemd-analyze verify ops/host/tmp-on-nvme/tmp.mount ops/host/watchdog/itco-wdt.service
shellcheck ops/host/install.sh ops/host/smartd-ntfy ops/host/snap-prune-disabled ops/host/safe-reboot/safe-reboot ops/host/watchdog/verify-host.sh ops/cron/system-maintenance.sh
visudo -c -f ops/host/sudoers-archon-cron
```

`host-install.bats` runs step 1 of `install.sh` as a normal user through the
`HOST_INSTALL_SUDOERS_D=<dir>` test hook (sandboxed `sudoers.d`, root check
skipped, stops after step 1) with `visudo` and `install` stubbed on `PATH`.
The other steps can only be exercised with `--dry-run` without root.
`host-watchdog.bats` runs `watchdog/verify-host.sh` against a sandbox (stubbed
`systemctl`, fake sysfs and `/proc/cmdline`), install.sh's `grub_cfg_current`
against fake `grub.cfg` files, and checks the grub.d sourcing order.
`safe-reboot.bats` runs the gate and the restore as a normal user
(`SAFE_REBOOT_TEST=1`, every path a `SAFE_REBOOT_*` override) against stubbed
`bun`, `pgrep`, `systemctl`, `systemd-run`, `tmux`, `curl`, reboot and power-off
commands, and a plain file as the RTC wake alarm.
