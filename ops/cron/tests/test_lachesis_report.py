"""Unit tests for lib/lachesis_report.py: python3 -m unittest ops/cron/tests/test_lachesis_report.py"""

from __future__ import annotations

import contextlib
import io
import json
import os
import re
import sqlite3
import sys
import tempfile
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import lachesis_report as lr  # noqa: E402

NOW = datetime(2026, 10, 6, 12, tzinfo=UTC)


def _record(dir: Path, name: str, recorded: str, weekly: float, resets: datetime) -> str:
    path = dir / name
    path.write_text(
        json.dumps(
            {
                "recordedAt": recorded,
                "rateLimits": [
                    {"kind": "five_hour", "percentUsed": 30, "resetsAt": resets.isoformat()},
                    {"kind": "seven_day", "percentUsed": weekly, "resetsAt": resets.isoformat()},
                ],
            }
        )
    )
    return str(path)


class FuelTest(unittest.TestCase):
    def test_the_newest_current_record_wins(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            later = NOW + timedelta(days=2)
            old = _record(Path(d), "a.json", "2026-10-06T09:00:00Z", 40, later)
            new = _record(Path(d), "b.json", "2026-10-06T11:00:00Z", 42, later)
            fuel = lr.latest_fuel([old, new, f"{d}/missing.json"], NOW)
        self.assertEqual(fuel["weekly_used_percent"], 42)
        self.assertEqual(fuel["five_hour_used_percent"], 30)

    def test_a_week_that_has_reset_is_not_reported(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            stale = _record(Path(d), "a.json", "2026-09-29T09:00:00Z", 90, NOW - timedelta(hours=1))
            self.assertIsNone(lr.latest_fuel([stale], NOW))

    def test_a_record_older_than_the_max_age_is_not_reported(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            later = NOW + timedelta(days=2)
            old = _record(Path(d), "a.json", "2026-10-04T20:04:27.860Z", 27, later)
            self.assertIsNone(lr.latest_fuel([old], NOW))
            self.assertEqual(lr.latest_fuel([old], NOW, timedelta(days=3))["weekly_used_percent"], 27)

    def test_a_fresh_record_beats_a_newer_week_figure_that_is_stale(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            later = NOW + timedelta(days=2)
            fresh = _record(Path(d), "a.json", "2026-10-06T11:30:00Z", 38, later)
            stale = _record(Path(d), "b.json", "2026-10-06T07:00:00Z", 27, later)
            self.assertEqual(lr.latest_fuel([stale, fresh], NOW)["weekly_used_percent"], 38)

    def test_sources_parse(self) -> None:
        self.assertEqual(
            lr.parse_sources("factory=/a:/b; main=/c"), {"factory": ["/a", "/b"], "main": ["/c"]}
        )


class FuelActionsTest(unittest.TestCase):
    def test_a_stale_episode_is_escalated_once_and_rearmed_by_a_current_reading(self) -> None:
        first = lr.fuel_actions("main", None, escalated=False, hours=2, why="x")
        self.assertIsNone(first.report)
        self.assertIn("main", first.escalate)
        self.assertIn("Probe: x", first.escalate)
        # Only a delivered alert marks the episode, so an undelivered one is retried.
        self.assertFalse(first.escalated)

        self.assertEqual(
            lr.fuel_actions("main", None, escalated=True, hours=2, why="x"), lr.FuelAction(escalated=True)
        )

        self.assertEqual(
            lr.fuel_actions("main", {"weekly_used_percent": 40}, escalated=True, hours=2, why="x"),
            lr.FuelAction(report={"account": "main", "weekly_used_percent": 40}),
        )


class FuelRefreshTest(unittest.TestCase):
    """report_fuel_sources: probe a reading older than the refresh threshold, escalate
    an account still stale after that once per episode."""

    WEEK_END = NOW + timedelta(days=3)

    def setUp(self) -> None:
        self.dir = Path(tempfile.mkdtemp())
        self.path = str(self.dir / "plan-usage.json")
        self.probed: list[str] = []
        self.alerts: list[tuple[str, str]] = []
        self.reported: list[dict] = []
        self.probe_writes = False
        self.alert_delivers = True

    def _write(self, age: timedelta) -> None:
        _record(self.dir, "plan-usage.json", (NOW - age).isoformat(), 40, self.WEEK_END)

    def probe(self, account: str) -> str:
        self.probed.append(account)
        if self.probe_writes:
            self._write(timedelta(0))
            return ""
        return "x"

    def alert(self, account: str, message: str) -> bool:
        self.alerts.append((account, message))
        return self.alert_delivers

    def call(self, tool: str, arguments: dict) -> bool:
        self.reported.append(arguments)
        return True

    def run_once(
        self,
        escalated: list[str],
        account: str = "factory",
        may_probe: frozenset[str] = frozenset({"factory", "main"}),
        effects: lr.FuelEffects | None = None,
    ) -> list[str]:
        return lr.report_fuel_sources(
            {account: [self.path]},
            NOW,
            lr.FuelPolicy(
                max_age=timedelta(hours=2), refresh=timedelta(minutes=25), may_probe=set(may_probe)
            ),
            escalated,
            effects or self,
        )

    def test_a_reading_past_the_refresh_threshold_is_probed_and_still_reported(self) -> None:
        self._write(timedelta(minutes=40))
        self.assertEqual(self.run_once([]), [])
        self.assertEqual(self.probed, ["factory"])
        self.assertEqual([r["account"] for r in self.reported], ["factory"])
        self.assertEqual(self.alerts, [])

    def test_a_fresh_reading_is_not_probed(self) -> None:
        self._write(timedelta(minutes=10))
        self.run_once([])
        self.assertEqual(self.probed, [])
        self.assertEqual(len(self.reported), 1)

    def test_an_account_the_door_cannot_probe_is_never_probed(self) -> None:
        self.run_once([], account="other")
        self.assertEqual(self.probed, [])

    def test_the_probes_fresh_reading_is_reported_and_nothing_escalated(self) -> None:
        self.probe_writes = True
        self.assertEqual(self.run_once([], account="main"), [])
        self.assertEqual(self.probed, ["main"])
        self.assertEqual(self.reported[0]["weekly_used_percent"], 40)
        self.assertEqual(self.alerts, [])

    def test_a_stale_episode_is_escalated_once_and_rearmed_by_a_current_reading(self) -> None:
        escalated = self.run_once([])
        self.assertEqual(escalated, ["factory"])
        self.assertEqual(len(self.alerts), 1)
        self.assertIn("factory", self.alerts[0][0])
        self.assertIn("Probe: x", self.alerts[0][1])

        escalated = self.run_once(escalated)
        self.assertEqual(escalated, ["factory"])
        self.assertEqual(len(self.alerts), 1)

        self._write(timedelta(minutes=5))
        escalated = self.run_once(escalated)
        self.assertEqual(escalated, [])

        Path(self.path).unlink()
        self.assertEqual(self.run_once(escalated), ["factory"])
        self.assertEqual(len(self.alerts), 2)

    def test_an_undelivered_escalation_is_retried_next_tick(self) -> None:
        self.alert_delivers = False
        self.assertEqual(self.run_once([]), [])
        self.assertEqual(self.run_once([]), [])
        self.assertEqual(len(self.alerts), 2)

    def test_an_account_no_longer_in_the_sources_is_dropped(self) -> None:
        self._write(timedelta(minutes=5))
        self.assertEqual(self.run_once(["gone"]), [])

    def test_main_is_not_probed_while_the_owner_has_it_off_and_its_staleness_says_so(self) -> None:
        self.assertEqual(self.run_once([], account="main", may_probe=frozenset({"factory"})), ["main"])
        self.assertEqual(self.probed, [])
        self.assertIn("ARCHON_MAIN_ACCOUNT is off", self.alerts[0][1])

    def test_main_may_be_probed_only_when_the_owner_turned_it_on(self) -> None:
        self.assertEqual(lr.probeable_accounts({}), {"factory"})
        self.assertEqual(lr.probeable_accounts({"ARCHON_MAIN_ACCOUNT": "off"}), {"factory"})
        self.assertEqual(lr.probeable_accounts({"ARCHON_MAIN_ACCOUNT": "on"}), {"factory", "main"})

    def test_dry_run_says_what_it_would_do_and_does_not_mark_the_episode(self) -> None:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(self.run_once([], effects=lr.DryRunEffects()), [])
            self._write(timedelta(minutes=5))
            self.run_once([], effects=lr.DryRunEffects())
        self.assertIn("would probe factory\n", out.getvalue())
        self.assertIn("would escalate factory: ", out.getvalue())
        self.assertIn("would call report_fuel {", out.getvalue())


class LiveEffectsTest(unittest.TestCase):
    """What the live adapter passes on from the probe, ntfy and Lachesis."""

    def test_a_failed_probes_reason_reaches_the_caller(self) -> None:
        with mock.patch.object(lr, "probe_fuel", return_value=(False, "run the installer")):
            self.assertEqual(lr.LiveEffects(mock.Mock()).probe("main"), "run the installer")

    def test_an_alert_names_the_account_and_says_whether_it_was_delivered(self) -> None:
        for delivered in (True, False):
            with mock.patch.object(lr, "notify", return_value=delivered) as notify:
                self.assertIs(lr.LiveEffects(mock.Mock()).alert("main", "stale"), delivered)
            title, message = notify.call_args.args
            self.assertIn("main", title)
            self.assertEqual(message, "stale")

    def test_a_call_says_whether_lachesis_accepted_it(self) -> None:
        for accepted in (True, False):
            lachesis = mock.Mock()
            lachesis.call.return_value = (accepted, "text")
            self.assertIs(lr.LiveEffects(lachesis).call("report_usage", {}), accepted)


class ProbeFuelTest(unittest.TestCase):
    """probe_fuel against a stand-in sudo: the argv it runs, and what each exit means."""

    def setUp(self) -> None:
        self.dir = Path(tempfile.mkdtemp())
        sudo = self.dir / "sudo"
        sudo.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$(dirname "$0")/argv"\n'
            'echo first >&2; echo "$PROBE_ERR" >&2; exit "$PROBE_RC"\n'
        )
        sudo.chmod(0o755)
        self.env = mock.patch.dict(
            os.environ,
            {
                "PATH": f"{self.dir}:{os.environ['PATH']}",
                "ARCHON_AS_WRAPPER": "/w/archon-as-archon",
                "PROBE_RC": "0",
                "PROBE_ERR": "",
            },
        )
        self.env.start()
        self.addCleanup(self.env.stop)

    def _argv(self) -> list[str]:
        return (self.dir / "argv").read_text().splitlines()

    def test_the_factory_and_main_are_probed_through_the_wrapper_as_archon(self) -> None:
        self.assertEqual(lr.probe_fuel("factory"), (True, ""))
        self.assertEqual(self._argv(), ["-n", "-u", "archon", "/w/archon-as-archon", "fuel-probe"])
        self.assertEqual(lr.probe_fuel("main"), (True, ""))
        self.assertEqual(
            self._argv(), ["-n", "-u", "archon", "/w/archon-as-archon", "--account", "main", "fuel-probe"]
        )

    def test_each_failure_names_its_remedy(self) -> None:
        os.environ["PROBE_RC"] = "64"
        ok, why = lr.probe_fuel("factory")
        self.assertFalse(ok)
        self.assertIn("archon-ops-promote", why)
        os.environ["PROBE_RC"] = "69"
        ok, why = lr.probe_fuel("main")
        self.assertFalse(ok)
        self.assertIn("--set-claude-token --account main", why)
        os.environ.update(PROBE_RC="1", PROBE_ERR="fuel-probe: no rate-limit headers")
        self.assertEqual(lr.probe_fuel("factory"), (False, "exit 1: fuel-probe: no rate-limit headers"))


class UsageTest(unittest.TestCase):
    def _db(self, d: str) -> str:
        path = f"{d}/archon.db"
        conn = sqlite3.connect(path)
        conn.executescript(
            """
            CREATE TABLE remote_agent_codebases (id TEXT, name TEXT);
            CREATE TABLE remote_agent_workflow_runs (id TEXT, codebase_id TEXT, workflow_name TEXT,
                user_message TEXT, status TEXT, completed_at TEXT, started_at TEXT);
            CREATE TABLE remote_agent_workflow_events (workflow_run_id TEXT, event_type TEXT,
                data TEXT, step_name TEXT);
            INSERT INTO remote_agent_codebases VALUES ('c1', 'alexsiri7/kith');
            INSERT INTO remote_agent_workflow_runs VALUES
                ('r1', 'c1', 'archon-ship', 'fix #6', 'completed', '2026-10-06 10:00:00',
                 '2026-10-06 09:00:00'),
                ('r0', 'c1', 'archon-ship', 'fix #5', 'completed', '2026-10-01 10:00:00',
                 '2026-10-01 09:00:00');
            """
        )
        events = [
            {"tokens": {"input": 100, "output": 10}, "model_usage": {"resolved": "claude-sonnet-5"}},
            {"tokens": {"input": 5, "output": 1}, "model_usage": {"resolved": "claude-haiku-4-5"}},
        ]
        conn.executemany(
            "INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_completed', ?, 'plan')",
            [(json.dumps(e),) for e in events],
        )
        conn.commit()
        conn.close()
        return path

    def test_a_finished_run_is_summed_and_named(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            [run] = lr.finished_runs(self._db(d), "2026-10-05 00:00:00")
        report = lr.usage_report(run, "factory")
        self.assertEqual(
            report,
            {
                "repo": "alexsiri7/kith",
                "issue": 6,
                "model": "claude-sonnet-5",
                "kind": "implementation",
                "tokens_in": 105,
                "tokens_out": 11,
                "account": "factory",
            },
        )

    def test_an_antigravity_run_is_named_with_its_provider(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            path = self._db(d)
            conn = sqlite3.connect(path)
            conn.execute(
                "INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_completed', ?, 'plan')",
                (
                    json.dumps(
                        {
                            "tokens": {"input": 1000, "output": 100},
                            "model_usage": {"resolved": "gemini-3.8-flash-low"},
                            "provider": "antigravity",
                        }
                    ),
                ),
            )
            conn.commit()
            conn.close()
            [run] = lr.finished_runs(path, "2026-10-05 00:00:00")
        self.assertEqual(run["model"], "antigravity/gemini-3.8-flash-low")
        self.assertEqual(run["tokens_in"], 1105)

    def test_a_run_an_antigravity_model_coded_is_that_models(self) -> None:
        start = int(datetime(2026, 10, 6, 9, tzinfo=UTC).timestamp())
        given = [(start - 5, "antigravity/gemini-4-neon-high", "archon-ship", "fix #6")]
        with tempfile.TemporaryDirectory() as d:
            path = self._db(d)
            [planned] = lr.finished_runs(path, "2026-10-05 00:00:00")
            conn = sqlite3.connect(path)
            conn.execute(
                "INSERT INTO remote_agent_workflow_events VALUES ('r1', 'node_failed', '{}', "
                "'build__deliver__rounds.implement__implement')"
            )
            conn.commit()
            conn.close()
            [coded] = lr.finished_runs(path, "2026-10-05 00:00:00")
        self.assertEqual(lr.coding_model(planned, given)["model"], "claude-sonnet-5")
        self.assertEqual(lr.coding_model(coded, given)["model"], "antigravity/gemini-4-neon-high")
        self.assertEqual(lr.coding_model(coded, [])["model"], "claude-sonnet-5")

    def test_a_run_that_gave_up_is_rework_for_any_model_but_a_question_is_not(self) -> None:
        run = {"repo": "a/b", "user_message": "fix #6", "workflow_name": "archon-ship",
               "status": "completed", "completed_at": "2026-10-06 09:00:00", "started_at": None,
               "model": "claude-sonnet-5", "tokens_in": 1, "tokens_out": 1}
        for reason, last, outcomes in (
            ("round_cap", "review_open", ["rework"]), ("round_cap", "ci_pr_caused", []),
            ("implement_blocked", "implement_blocked", ["rework"]),
            ("ask", "ask", []), ("delivered", "delivered", []),
        ):
            with self.subTest(reason=reason, last=last):
                ended = {**run, "result": json.dumps({"reason": reason}),
                         "last_round": json.dumps({"reason": last})}
                calls, _, _ = lr.plan_usage([ended], [], "factory", {}, "")
                self.assertEqual([a["outcome"] for t, a in calls if t == "report_run_outcome"], outcomes)
        trial = {**run, "result": json.dumps({"reason": "round_cap"}), "trial": True}
        self.assertEqual([t for t, _ in lr.plan_usage([trial], [], "factory", {}, "")[0]], ["report_usage"])

    def test_the_last_round_is_the_newest_one_in_the_run_db(self) -> None:
        for rounds, last in ((("review_open", "ci_pr_caused"), "ci_pr_caused"),
                             (("ci_pr_caused", "review_open"), "review_open")):
            with self.subTest(last=last), tempfile.TemporaryDirectory() as d:
                path = self._db(d)
                conn = sqlite3.connect(path)
                conn.executemany(
                    "INSERT INTO remote_agent_workflow_events VALUES "
                    "('r1', 'node_completed', ?, 'build__deliver__rounds.round')",
                    [(json.dumps({"node_output": json.dumps({"reason": r})}),) for r in rounds],
                )
                conn.commit()
                conn.close()
                [run] = lr.finished_runs(path, "2026-10-05 00:00:00")
                self.assertEqual(json.loads(run["last_round"]), {"reason": last})

    def test_the_antigravity_provider_id_matches_the_routing_side(self) -> None:
        shell = (Path(__file__).parent.parent / "lib/antigravity.sh").read_text()
        [declared] = re.findall(r"^ANTIGRAVITY_PROVIDER_ID=(\S+)$", shell, re.M)
        self.assertEqual(declared, lr.ANTIGRAVITY_PROVIDER)

    def test_a_run_naming_no_number_is_skipped(self) -> None:
        run = {"workflow_name": "archon-security-audit", "user_message": "audit everything",
               "repo": "alexsiri7/kith", "model": "m", "tokens_in": 1, "tokens_out": 1}
        self.assertIsNone(lr.usage_report(run, "factory"))


class SummariseRunTest(unittest.TestCase):
    def test_the_model_with_the_most_tokens_over_all_its_nodes_is_named(self) -> None:
        def event(model: str, used_in: int, used_out: int, **extra: str) -> dict[str, object]:
            return {"tokens": {"input": used_in, "output": used_out},
                    "model_usage": {"resolved": model}, **extra}

        run = lr.summarise_run(
            {"id": "r1"},
            [
                event("claude-sonnet-5", 100, 10),
                event("gemini-3.8-flash-low", 60, 5, provider="antigravity"),
                event("gemini-3.8-flash-low", 50, 5, provider="antigravity"),
            ],
        )
        self.assertEqual(
            run,
            {"id": "r1", "tokens_in": 210, "tokens_out": 20, "model": "antigravity/gemini-3.8-flash-low"},
        )

    def test_nodes_without_tokens_or_a_model_are_tolerated(self) -> None:
        run = lr.summarise_run({}, [{}, {"tokens": {"input": 7, "output": None}, "model_usage": None}])
        self.assertEqual(run, {"tokens_in": 7, "tokens_out": 0, "model": None})


class PlanUsageTest(unittest.TestCase):
    KEY = "alexsiri7/kith#6:archon-ship"

    def _run(self, completed_at: str, **changes: object) -> dict[str, object]:
        return {"workflow_name": "archon-ship", "user_message": "fix #6", "repo": "alexsiri7/kith",
                "status": "completed", "started_at": "2026-10-06 09:00:00", "completed_at": completed_at,
                "model": "claude-sonnet-5", "tokens_in": 100, "tokens_out": 10, **changes}

    def test_a_run_after_a_failed_one_is_a_retry(self) -> None:
        runs = [self._run("2026-10-06 10:00:00", status="failed"), self._run("2026-10-06 11:00:00")]
        calls, failed, since = lr.plan_usage(runs, [], "factory", {}, "2026-10-06 08:00:00")
        usage = {"repo": "alexsiri7/kith", "issue": 6, "model": "claude-sonnet-5",
                 "kind": "implementation", "tokens_in": 100, "tokens_out": 10, "account": "factory"}
        retry = {"repo": "alexsiri7/kith", "issue": 6, "kind": "implementation", "outcome": "retry"}
        self.assertEqual(
            calls, [("report_usage", usage), ("report_run_outcome", retry), ("report_usage", usage)]
        )
        self.assertEqual(failed, {self.KEY: False})
        self.assertEqual(since, "2026-10-06 11:00:00")

    def test_a_failed_trial_does_not_report_a_retry_on_the_next_run(self) -> None:
        runs = [
            self._run("2026-10-06 10:00:00", status="failed", model="antigravity/gemini-4-neon-high", trial=True),
            self._run("2026-10-06 11:00:00"),
        ]
        calls, failed, _ = lr.plan_usage(runs, [], "factory", {}, "2026-10-06 08:00:00")
        self.assertEqual([tool for tool, _ in calls], ["report_usage", "report_usage"])
        self.assertEqual(failed, {self.KEY: False})

    def test_a_failed_triage_is_marked_at_once_and_only_once(self) -> None:
        """A failed trial has to be on record before the retry is routed."""
        triage = {"workflow_name": "archon-triage-issue", "user_message": "triage #6"}
        runs = [self._run("2026-10-06 10:00:00", status="failed", **triage),
                self._run("2026-10-06 11:00:00", **triage)]
        calls, failed, _ = lr.plan_usage(runs, [], "factory", {}, "2026-10-06 08:00:00")
        self.assertEqual(
            [tool for tool, _ in calls], ["report_usage", "report_run_outcome", "report_usage"]
        )
        self.assertEqual(failed, {"alexsiri7/kith#6:archon-triage-issue": False})

    def test_a_failure_from_an_earlier_tick_counts_only_for_its_issue_and_workflow(self) -> None:
        runs = [
            self._run("2026-10-06 10:00:00", user_message="fix #7"),
            self._run("2026-10-06 10:10:00", workflow_name="archon-triage-issue"),
            self._run("2026-10-06 10:20:00"),
        ]
        calls, _, _ = lr.plan_usage(runs, [], "factory", {self.KEY: True}, "2026-10-06 08:00:00")
        self.assertEqual(
            [tool for tool, _ in calls],
            ["report_usage", "report_usage", "report_run_outcome", "report_usage"],
        )

    def test_an_unreportable_run_only_advances_since(self) -> None:
        run = self._run("2026-10-06 10:00:00", user_message="audit everything", status="failed")
        self.assertEqual(
            lr.plan_usage([run], [], "factory", {self.KEY: True}, "2026-10-06 08:00:00"),
            ([], {self.KEY: True}, "2026-10-06 10:00:00"),
        )


class ListedOwnerTest(unittest.TestCase):
    LISTED = lr.listed_repos("filmduel Alex-Siri-ltd/filmduel active\nkith alexsiri7/kith paused\n")

    def _run(self, repo: str | None, **changes: object) -> dict[str, object]:
        run = {"workflow_name": "archon-triage-issue", "user_message": "triage #6", "repo": repo,
               "status": "failed", "started_at": "2026-10-06 09:00:00",
               "completed_at": "2026-10-06 10:00:00", "model": "antigravity/gemini",
               "tokens_in": 100, "tokens_out": 10, **changes}
        return lr.under_listed_owner(run, self.LISTED)

    def test_a_moved_projects_usage_and_outcome_name_the_listed_owner(self) -> None:
        # archon's name for a repository need not be in the list's case.
        for repo in ("alexsiri7/filmduel", "AlexSiri7/FilmDuel"):
            calls, _, _ = lr.plan_usage([self._run(repo)], [], "factory", {}, "")
            self.assertEqual(
                [(tool, a["repo"]) for tool, a in calls],
                [("report_usage", "Alex-Siri-ltd/filmduel"),
                 ("report_run_outcome", "Alex-Siri-ltd/filmduel")],
            )

    def test_a_failure_recorded_before_the_move_still_counts(self) -> None:
        run = self._run("alexsiri7/filmduel", workflow_name="archon-ship", status="completed")
        calls, _, _ = lr.plan_usage(
            [run], [], "factory", {"alexsiri7/filmduel#6:archon-ship": True}, ""
        )
        self.assertEqual([tool for tool, _ in calls], ["report_run_outcome", "report_usage"])
        self.assertEqual({a["repo"] for _, a in calls}, {"Alex-Siri-ltd/filmduel"})

    def test_an_unlisted_or_foreign_repository_keeps_its_name(self) -> None:
        for repo in ("alexsiri7/other", "someone/filmduel", None):
            self.assertNotIn("listed_repo", self._run(repo))


class LedgerTest(unittest.TestCase):
    START = int(datetime(2026, 10, 6, 9, tzinfo=UTC).timestamp())
    RUN = {"workflow_name": "archon-ship", "user_message": "fix #6", "started_at": "2026-10-06 09:00:00"}

    def test_the_launch_recorded_for_the_run_names_its_account(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            path = f"{d}/ledger.tsv"
            Path(path).write_text(
                f"{self.START - 7200}\tmain\tarchon-ship\tfix #6\n"  # an earlier run's launch
                f"{self.START - 3}\tmain\tarchon-ship\tfix #6\n"
                f"{self.START - 2}\tmain\tarchon-triage-issue\ttriage #6\n"
                "garbage line\n"
            )
            ledger = lr.read_ledger(path)
        self.assertEqual(lr.run_account(self.RUN, ledger, "factory"), "main")

    def test_a_run_the_ledger_does_not_name_is_on_the_default_account(self) -> None:
        ledger = [(self.START - 7200, "main", "archon-ship", "fix #6"),
                  (self.START, "main", "archon-ship", "fix #7")]
        self.assertEqual(lr.run_account(self.RUN, ledger, "factory"), "factory")
        self.assertEqual(lr.read_ledger("/nonexistent/ledger.tsv"), [])


if __name__ == "__main__":
    unittest.main()
