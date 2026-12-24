"""Tests for lib/google_setup.py: python3 -m pytest ops/cron/tests/test_google_setup.py

gcloud, doppler and gh are stubs on PATH backed by one JSON file (`World`), which
also records every call. No real account is reached.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import google_setup as gs

GUT = {
    "version": 1,
    "audience": "personal",
    "apis": ["health.googleapis.com", "calendar-json.googleapis.com"],
    "service_accounts": [
        {
            "name": "sync",
            "roles": ["roles/serviceusage.serviceUsageConsumer"],
            "key": "GOOGLE_SYNC_KEY",
        }
    ],
    "api_keys": [
        {"name": "web", "apis": ["calendar-json.googleapis.com"], "secret": "GOOGLE_WEB_API_KEY"}
    ],
    "oauth": {
        "origins": ["https://gut.example.net"],
        "redirect_uris": ["https://gut.example.net/auth/google/callback"],
        "scopes": ["https://www.googleapis.com/auth/googlehealth.sleep.readonly"],
    },
}
OAUTH_IN_DOPPLER = {"GOOGLE_CLIENT_ID": "id", "GOOGLE_CLIENT_SECRET": "secret"}
API_KEY = "SENTINEL-api-key"
ACCOUNT_KEY = '{"private_key": "SENTINEL-account-key"}'

STUB = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
path = Path(os.environ["WORLD"])
w = json.loads(path.read_text())
tool, args = Path(sys.argv[0]).name, sys.argv[1:]
words = [a for a in args if not a.startswith("--")]
flags = dict(a[2:].partition("=")[::2] for a in args if a.startswith("--"))
reads_stdin = (tool == "doppler" and "set" in args) or "--body-file" in args
stdin = sys.stdin.read() if reads_stdin else ""
w["calls"].append({"tool": tool, "args": args, "stdin": stdin, "file_log_off": os.environ.get("CLOUDSDK_CORE_DISABLE_FILE_LOGGING"), "token": os.environ.get("DOPPLER_TOKEN"), "topic": os.environ.get("NTFY_TOPIC")})
def end(out="", code=0, err=""):
    path.write_text(json.dumps(w)); sys.stdout.write(out); sys.stderr.write(err); sys.exit(code)
line = tool + " " + " ".join(args)
for text in w["fail"]:
    if text in line: end("SENTINEL-out", 7, "SENTINEL-err")
if tool == "gh":
    if args[0] == "api":
        if w["declaration"] is None: end("{}", 1, "gh: Not Found (HTTP 404)")
        end(w["declaration"])
    if args[:2] == ["issue", "create"]: end("https://github.com/o/r/issues/7\n")
    end()
if tool == "doppler":
    if "set" in args: w["doppler"][args[args.index("set") + 1]] = stdin; end("SENTINEL-echo")
    end(json.dumps({name: {} for name in w["doppler"]}))
p = w["projects"].get(flags.get("project", ""))
def named(*prefix): return words[:len(prefix)] == list(prefix)
if named("projects", "list"):
    end(json.dumps([{"projectId": k, "labels": v["labels"]} for k, v in w["projects"].items()]))
if named("auth", "list"): end(json.dumps([{"account": "owner@example.net", "status": "ACTIVE"}]))
if named("projects", "create"):
    k, _, v = flags["labels"].partition("=")
    w["projects"][words[2]] = {"labels": {k: v}, "billing": {"name": "x/billingInfo", "billingEnabled": False}, "apis": [], "accounts": {}, "bindings": [{"role": "roles/owner", "members": ["user:owner@example.net"]}], "keys": []}
    end()
if named("billing"):
    end(json.dumps(w["projects"][words[3]]["billing"]))
if named("projects", "get-iam-policy"):
    policy = w["projects"][words[2]]["bindings"]
    if policy is None: end("", 1, "ERROR: [owner@example.net] does not have permission to access projects instance [x:getIamPolicy] (or it may not exist)")
    end(json.dumps({"bindings": policy}))
if named("projects", "add-iam-policy-binding"):
    w["projects"][words[2]]["bindings"].append({"role": flags["role"], "members": [flags["member"]]}); end()
if named("services", "list"): end(json.dumps([{"config": {"name": a}} for a in p["apis"]]))
if named("services", "enable"): p["apis"] += words[2:]; end()
if named("services", "api-keys", "list"): end(json.dumps([{"name": "projects/1/locations/global/keys/" + k} for k in p["keys"]]))
if named("services", "api-keys", "create"): p["keys"].append(flags["key-id"]); end("SENTINEL-api-key", 0, "SENTINEL-api-key")
if named("services", "api-keys", "get-key-string"): end("SENTINEL-api-key\n", 0, "SENTINEL-api-key")
if named("iam", "service-accounts", "list"): end(json.dumps([{"email": e} for e in p["accounts"]]))
if named("iam", "service-accounts", "create"):
    p["accounts"][words[3] + "@" + flags["project"] + ".iam.gserviceaccount.com"] = 0; end()
if named("iam", "service-accounts", "keys", "list"): end(json.dumps([{"name": "k"}] * p["accounts"][flags["iam-account"]]))
if named("iam", "service-accounts", "keys", "create"):
    p["accounts"][flags["iam-account"]] += 1; end('{"private_key": "SENTINEL-account-key"}', 0, "SENTINEL-account-key")
end("", 99, "stub: unknown " + line)
'''

READS = (
    "auth list",
    "projects list",
    "projects get-iam-policy",
    "billing projects describe",
    "services list",
    "services api-keys list",
    "iam service-accounts list",
    "iam service-accounts keys list",
)


class World:
    """The outside of the job: what the stubs hold, and what the job did to it."""

    def __init__(self, home: Path) -> None:
        self.home = home
        self.path = home / "world.json"
        self.alerts: list[tuple[str, str, str]] = []
        self.ntfy_works = True
        self.save(calls=[], fail=[], projects={}, doppler={}, declaration=json.dumps(GUT))

    @property
    def data(self) -> dict[str, Any]:
        return json.loads(self.path.read_text())

    def save(self, **values: Any) -> None:
        old = self.data if self.path.exists() else {}
        self.path.write_text(json.dumps({**old, **values}))

    def declare(self, **changes: Any) -> None:
        self.save(declaration=json.dumps({**GUT, **changes}))

    def connect(self) -> None:
        token = self.home / ".config/archon-cron/google-setup/gut-tracker.token"
        token.parent.mkdir(parents=True, exist_ok=True)
        token.write_text("dp.st.prd.gut\n")

    def tick(self, *flags: str) -> int:
        self.save(calls=[])
        self.alerts.clear()
        return gs.main([*flags, "gut-tracker=alexsiri7/gut-tracker"])

    def edit_project(self, **values: Any) -> None:
        projects = self.data["projects"]
        next(iter(projects.values())).update(values)
        self.save(projects=projects)

    def changes(self) -> list[str]:
        """Every call of the last tick that was not a read, without its flags."""
        lines = []
        for call in self.data["calls"]:
            line = " ".join(a for a in call["args"] if not a.startswith("-"))
            if call["tool"] == "gcloud" and line.startswith(READS):
                continue
            if call["tool"] == "doppler" and "--only-names" in call["args"]:
                continue
            if call["tool"] == "gh" and call["args"][0] in ("api", "label"):
                continue
            lines.append(f"{call['tool']} {line}")
        return lines

    def state_file(self, suffix: str = "json") -> Path:
        return self.home / f".local/state/archon-cron/google-setup/gut-tracker.{suffix}"

    def body(self) -> str:
        """The owner's issue as the last tick wrote it."""
        return next(c["stdin"] for c in self.data["calls"] if "--body-file" in c["args"])


@pytest.fixture
def world(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> World:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for tool in ("gcloud", "doppler", "gh"):
        (bin_dir / tool).write_text(STUB)
        (bin_dir / tool).chmod(0o755)
    monkeypatch.setenv("PATH", f"{bin_dir}:/usr/bin:/bin")
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("NTFY_TOPIC", "topic")
    monkeypatch.setenv("HUMAN_NEEDED_LABEL", "human-needed")
    monkeypatch.setenv("GOOGLE_SETUP_TOKEN_DIR", str(tmp_path / ".config/archon-cron/google-setup"))
    world = World(tmp_path)
    monkeypatch.setenv("WORLD", str(world.path))

    def notify(title: str, message: str, url: str = "") -> bool:
        world.alerts.append((title, message, url))
        return world.ntfy_works

    monkeypatch.setattr(gs, "notify", notify)
    return world


# ---------------------------------------------------------------- declaration


def test_the_first_users_declaration_is_accepted() -> None:
    declaration = gs.parse_declaration(json.dumps(GUT).encode())
    assert declaration.secret_names == ("GOOGLE_SYNC_KEY", "GOOGLE_WEB_API_KEY")
    assert declaration.needed_apis[-2:] == ("iam.googleapis.com", "apikeys.googleapis.com")


def _account(**changes: Any) -> dict[str, Any]:
    return {"service_accounts": [{"name": "sync", "key": "GOOGLE_SYNC_KEY", **changes}]}


def _oauth(**changes: Any) -> dict[str, Any]:
    return {"oauth": {**GUT["oauth"], **changes}}


REFUSED = {
    "unknown key": {"project": "my-other-project"},
    "unknown nested key": _account(flags="--impersonate"),
    "version true": {"version": True},
    "audience": {"audience": "everyone"},
    "unlisted API": {"apis": ["compute.googleapis.com"]},
    "editor role": _account(roles=["roles/editor"]),
    "leading dash": _account(name="-sync"),
    "trailing newline": _account(name="sync\n"),
    "long name": _account(name="abcdefghijkl"),
    "foreign Doppler name": _account(key="DATABASE_URL"),
    "the owner's Doppler name": _account(key="GOOGLE_CLIENT_SECRET"),
    "Doppler name used twice": _account(key="GOOGLE_WEB_API_KEY"),
    "API key for an undeclared API": {"apis": ["health.googleapis.com"]},
    "backtick": _oauth(redirect_uris=["https://a.example.net/`x`"]),
    "userinfo": _oauth(redirect_uris=["https://google.com@evil.example.net/"]),
    "fragment": _oauth(redirect_uris=["https://a.example.net/#x"]),
    "plain http": _oauth(origins=["http://a.example.net"]),
    "origin with a path": _oauth(origins=["https://a.example.net/x"]),
    "foreign scope": _oauth(scopes=["https://evil.example.net/auth/x"]),
    "too many entries": _oauth(scopes=["email"] * 11),
}


@pytest.mark.parametrize("changes", REFUSED.values(), ids=REFUSED.keys())
def test_a_declaration_that_breaks_a_rule_is_refused_whole(world: World, changes: dict[str, Any]) -> None:
    world.declare(**changes)
    assert world.tick() == 1
    assert [call["tool"] for call in world.data["calls"]] == ["gh"]
    assert len(world.alerts) == 1
    world.tick()
    assert world.alerts == []


@pytest.mark.parametrize(
    "text",
    [
        b'{"version": 1, "version": 1, "audience": "public"}',
        b"[" * 10_000,
        b"\xff",
        b"[]",
        b" " * 16_385,
    ],
    ids=["duplicate key", "deep nesting", "not UTF-8", "not an object", "too large"],
)
def test_a_malformed_file_is_refused(text: bytes) -> None:
    with pytest.raises(gs.Invalid):
        gs.parse_declaration(text)


def test_a_refusal_does_not_repeat_the_rejected_text(world: World, capsys: pytest.CaptureFixture[str]) -> None:
    world.declare(SENTINEL=1, audience="SENTINEL")
    world.tick()
    assert "SENTINEL" not in capsys.readouterr().out + str(world.alerts)


# ---------------------------------------------------------------- setup


def test_no_declaration_does_nothing_but_still_writes_the_heartbeat(
    world: World, capsys: pytest.CaptureFixture[str]
) -> None:
    world.save(declaration=None)
    assert world.tick() == 0
    assert capsys.readouterr().out
    assert len(world.data["calls"]) == 1
    assert world.alerts == []


def test_a_first_run_sets_everything_up_and_a_second_changes_nothing(world: World) -> None:
    world.connect()
    assert world.tick() == 0
    ((project_id, project),) = world.data["projects"].items()
    assert project["labels"] == {"factory-shared": "yes"}
    assert sorted(project["apis"]) == [
        "apikeys.googleapis.com",
        "calendar-json.googleapis.com",
        "health.googleapis.com",
        "iam.googleapis.com",
    ]
    ((email, keys),) = project["accounts"].items()
    assert email.endswith(f"-sync@{project_id}.iam.gserviceaccount.com")
    assert keys == 1
    assert project["bindings"][1:] == [
        {"role": "roles/serviceusage.serviceUsageConsumer", "members": [f"serviceAccount:{email}"]}
    ]
    created = next(c for c in world.data["calls"] if "--api-target=service=calendar-json.googleapis.com" in c["args"])
    assert created["args"][:3] == ["services", "api-keys", "create"]
    assert world.data["doppler"] == {"GOOGLE_WEB_API_KEY": API_KEY, "GOOGLE_SYNC_KEY": ACCOUNT_KEY}
    assert len(world.alerts) == 1

    assert world.tick() == 0
    assert world.changes() == []
    assert world.alerts == []


def test_secret_values_travel_only_on_dopplers_stdin(
    world: World, capsys: pytest.CaptureFixture[str]
) -> None:
    world.connect()
    world.tick()
    calls = world.data["calls"]
    for call in calls:
        assert "SENTINEL" not in " ".join(call["args"])
        assert "SENTINEL" not in call["stdin"] or call["tool"] == "doppler"
        assert call["topic"] is None
        assert (call["token"] == "dp.st.prd.gut") == (call["tool"] == "doppler")
        assert call["file_log_off"] == ("1" if call["tool"] == "gcloud" else None)
    state = world.state_file().read_text()
    assert "SENTINEL" not in capsys.readouterr().out + str(world.alerts) + state


@pytest.mark.parametrize(
    "command",
    ["api-keys create", "get-key-string", "service-accounts keys create", "secrets set"],
)
def test_a_failing_secret_command_logs_no_output(
    world: World, capsys: pytest.CaptureFixture[str], command: str
) -> None:
    world.connect()
    world.save(fail=[command])
    assert world.tick() == 1
    state = world.state_file().read_text()
    assert "SENTINEL" not in capsys.readouterr().out + str(world.alerts) + state
    assert "steps need the owner" in world.body()


def test_a_name_already_in_doppler_is_not_overwritten(world: World) -> None:
    world.connect()
    world.save(doppler={"GOOGLE_WEB_API_KEY": "old", "GOOGLE_SYNC_KEY": "old"})
    world.tick()
    assert world.data["doppler"] == {"GOOGLE_WEB_API_KEY": "old", "GOOGLE_SYNC_KEY": "old"}
    assert not any("keys create" in line for line in world.changes())


def test_an_api_key_created_but_not_stored_is_stored_next_time(world: World) -> None:
    world.connect()
    world.save(fail=["set GOOGLE_WEB_API_KEY"])
    assert world.tick() == 1
    world.save(fail=[])
    assert world.tick() == 0
    assert world.data["doppler"]["GOOGLE_WEB_API_KEY"] == API_KEY
    assert not any("api-keys create" in line for line in world.changes())


def test_an_account_key_missing_from_doppler_becomes_an_owner_step(world: World) -> None:
    world.connect()
    world.save(fail=["set GOOGLE_SYNC_KEY"])
    world.tick()
    world.save(fail=[])
    assert world.tick() == 0
    assert not any("keys create" in line for line in world.changes())
    assert "Store a key of" in world.body()
    assert len(world.alerts) == 1


def test_renaming_a_stored_key_never_asks_to_delete_it(world: World) -> None:
    world.connect()
    world.tick()
    world.declare(**_account(key="GOOGLE_RENAMED_KEY"))
    assert world.tick() == 0
    assert not any("keys create" in line for line in world.changes())
    assert "`GOOGLE_RENAMED_KEY`" in world.body()
    assert "delete" not in world.body().lower()


def test_without_a_doppler_token_no_key_is_created(world: World) -> None:
    assert world.tick() == 0
    assert not any("keys create" in line for line in world.changes())
    assert "--connect-doppler gut-tracker" in world.body()


@pytest.mark.parametrize(
    "billing",
    [
        {"name": "x", "billingAccountName": "billingAccounts/1", "billingEnabled": True},
        {"name": "x", "billingAccountName": "billingAccounts/1", "billingEnabled": False},
    ],
    ids=["enabled", "disabled account"],
)
def test_a_project_with_billing_is_left_to_the_owner(world: World, billing: dict[str, Any]) -> None:
    world.connect()
    world.save(fail=["services enable"])
    world.tick()
    world.edit_project(billing=billing)
    world.save(fail=[])
    assert world.tick() == 0
    assert [line for line in world.changes() if not line.startswith("gh ")] == []
    body = world.body()
    assert "has a billing account" in body
    for wanted in ("`health.googleapis.com`", "`GOOGLE_WEB_API_KEY`", "`GOOGLE_SYNC_KEY`"):
        assert wanted in body


@pytest.mark.parametrize("answer", ["error", "empty"])
def test_unreadable_billing_changes_nothing(world: World, answer: str) -> None:
    world.connect()
    world.save(fail=["services enable"])
    world.tick()
    world.edit_project(billing={})
    world.save(fail=["billing projects describe"] if answer == "error" else [])
    assert world.tick() == 1
    assert world.changes() == []
    assert len(world.alerts) == 1


def test_a_public_app_gets_its_own_project(world: World) -> None:
    world.declare(audience="public")
    world.tick()
    ((_, project),) = world.data["projects"].items()
    assert project["labels"] == {"factory-repo": "gut-tracker"}


def test_a_project_the_owner_labelled_is_used(world: World) -> None:
    world.tick()
    projects = world.data["projects"]
    world.save(projects={"owners-choice": next(iter(projects.values()))})
    world.tick()
    assert list(world.data["projects"]) == ["owners-choice"]


def test_two_projects_with_the_label_do_nothing(world: World) -> None:
    world.tick()
    project = next(iter(world.data["projects"].values()))
    world.save(projects={"one": project, "two": project})
    assert world.tick() == 1
    assert world.changes() == []


@pytest.mark.parametrize(
    "policy",
    [
        [{"role": "roles/viewer", "members": ["user:owner@example.net"]}],
        [{"role": "roles/owner", "members": ["user:stranger@example.net"]}],
        None,
    ],
    ids=["viewer", "someone else's", "policy denied"],
)
def test_a_labelled_project_the_owner_does_not_own_is_ignored(world: World, policy: Any) -> None:
    world.connect()
    world.tick()
    ((ours, project),) = world.data["projects"].items()
    planted = {**project, "bindings": policy, "apis": [], "accounts": {}, "keys": []}
    world.save(projects={"planted": planted, ours: project})
    assert world.tick() == 0
    assert world.changes() == []

    world.save(projects={"planted": planted})
    world.tick()
    assert world.data["projects"]["planted"] == planted
    assert ours in world.data["projects"]


def test_an_unanswered_ownership_check_does_not_create_a_second_project(world: World) -> None:
    world.tick()
    world.save(projects={"owners-choice": next(iter(world.data["projects"].values()))})
    world.save(fail=["get-iam-policy"])
    assert world.tick() == 1
    assert world.changes() == []


def test_google_names_fit_their_limits_and_differ_between_repositories() -> None:
    repo = "a-very-long.repository-name"
    target = gs.target_project(repo, "public")
    assert len(target.project_id) <= 30
    assert target.value == "a-very-long_repository-name"
    assert len(gs.resource_prefix(repo) + "abcdefghijk") <= 30
    assert gs.resource_prefix(repo) != gs.resource_prefix(repo + "s")


def test_a_dry_run_changes_nothing(world: World, capsys: pytest.CaptureFixture[str]) -> None:
    world.connect()
    assert world.tick("--dry-run") == 0
    assert world.changes() == []
    assert world.alerts == []
    assert not (world.home / ".local/state/archon-cron/google-setup").exists()
    out = capsys.readouterr().out
    assert "would create Google project" in out
    assert "would enable health.googleapis.com" in out


def test_a_dry_run_leaves_the_request_of_a_removed_declaration_alone(world: World) -> None:
    world.tick()
    state = world.state_file().read_text()
    world.save(declaration=None)
    assert world.tick("--dry-run") == 0
    assert world.changes() == []
    assert world.alerts == []
    assert world.state_file().read_text() == state


def test_a_failing_dry_run_alerts_nobody(world: World, capsys: pytest.CaptureFixture[str]) -> None:
    world.save(fail=["projects list"])
    assert world.tick("--dry-run") == 1
    assert world.alerts == []
    assert "projects list failed" in capsys.readouterr().out
    world.tick()
    assert len(world.alerts) == 1


def test_a_dry_run_does_not_make_a_told_fault_new_again(world: World) -> None:
    world.save(fail=["projects list"])
    world.tick()
    world.save(fail=[])
    assert world.tick("--dry-run") == 0
    world.save(fail=["projects list"])
    world.tick()
    assert world.alerts == []


def test_one_repository_failing_does_not_stop_the_next(world: World) -> None:
    world.save(calls=[], fail=["repos/o/broken/"])
    assert gs.main(["broken=o/broken", "gut-tracker=alexsiri7/gut-tracker"]) == 1
    assert len(world.data["projects"]) == 1


# ---------------------------------------------------------------- telling the owner


@pytest.mark.parametrize("name", ["My_App", "my_app", "Gut", "a" * 64])
def test_a_listed_name_that_cannot_be_set_up_is_told_once_by_name(
    world: World, capsys: pytest.CaptureFixture[str], name: str
) -> None:
    pair = f"{name}=alexsiri7/{name}"
    assert gs.main([pair]) == 1
    assert gs.main([pair]) == 1
    assert [title for title, _, _ in world.alerts] == [f"Google setup failed: {name}"]
    assert f"{name}: not set up" in capsys.readouterr().out
    assert world.data["calls"] == []


def test_an_unsupported_github_name_is_told_by_project_name(world: World) -> None:
    assert gs.main(["gut-tracker=alexsiri7/gut tracker"]) == 1
    [(title, message, _)] = world.alerts
    assert title == "Google setup failed: gut-tracker"
    assert "GitHub repository name" in message


def test_a_dry_run_names_a_refused_project_and_alerts_nobody(
    world: World, capsys: pytest.CaptureFixture[str]
) -> None:
    assert gs.main(["--dry-run", "My_App=alexsiri7/My_App"]) == 1
    assert "My_App: not set up" in capsys.readouterr().out
    assert world.alerts == []
    assert not gs.faults_file("My_App").exists()


def test_a_name_unsafe_in_a_path_is_not_used_or_repeated(
    world: World, capsys: pytest.CaptureFixture[str]
) -> None:
    assert gs.main(["../escape=alexsiri7/escape"]) == 1
    out = capsys.readouterr().out
    assert "skipped a repository" in out and "escape" not in out
    assert world.alerts == []
    assert not gs.faults_file("../escape").exists()


def test_an_undelivered_alert_is_sent_again(world: World) -> None:
    world.save(fail=["projects list"])
    world.ntfy_works = False
    world.tick()
    world.ntfy_works = True
    world.tick()
    assert len(world.alerts) == 1
    world.tick()
    assert world.alerts == []


def test_an_undelivered_request_is_sent_again(world: World) -> None:
    world.ntfy_works = False
    world.tick()
    world.ntfy_works = True
    world.tick()
    assert "need you" in str(world.alerts)
    world.tick()
    assert world.alerts == []


def test_a_fault_that_returns_after_a_success_alerts_again(world: World) -> None:
    world.save(fail=["projects list"])
    world.tick()
    world.save(fail=[])
    assert world.tick() == 0
    world.save(fail=["projects list"])
    world.tick()
    assert len(world.alerts) == 1


def test_an_unexpected_error_is_told_once_even_when_the_state_is_broken(world: World) -> None:
    world.state_file().parent.mkdir(parents=True)
    world.state_file().write_text("{SENTINEL")
    assert world.tick() == 1
    ((title, message, _),) = world.alerts
    assert "gut-tracker" in title
    assert "JSONDecodeError" in message
    assert "SENTINEL" not in message
    world.tick()
    assert world.alerts == []


def test_a_setup_failure_is_told_when_the_issue_fails_too(
    world: World, capsys: pytest.CaptureFixture[str]
) -> None:
    world.connect()
    world.save(fail=["api-keys create", "issue create"])
    assert world.tick() == 1
    for told in (str(world.alerts), capsys.readouterr().out):
        assert "api-keys create failed" in told
        assert "gh issue create failed" in told
    assert "Done: created Google project" in str(world.alerts)


# ---------------------------------------------------------------- the owner's issue


def test_the_request_is_filed_once_edited_as_steps_finish_and_closed(world: World) -> None:
    world.tick()
    assert sum(line.startswith("gh issue create") for line in world.changes()) == 1
    body = world.body()
    (project_id,) = world.data["projects"]
    for wanted in (
        f"https://console.cloud.google.com/auth/clients/create?project={project_id}",
        f"https://console.cloud.google.com/auth/audience?project={project_id}",
        "https://gut.example.net/auth/google/callback",
        "https://www.googleapis.com/auth/googlehealth.sleep.readonly",
        "GOOGLE_CLIENT_SECRET",
        "<!-- lachesis:automated -->",
    ):
        assert wanted in body
    assert world.alerts[0][2] == "https://github.com/alexsiri7/gut-tracker/issues/7"

    world.connect()
    world.tick()
    assert "--connect-doppler" not in world.body()
    assert "need you" not in str(world.alerts)

    world.save(doppler={**world.data["doppler"], **OAUTH_IN_DOPPLER})
    world.tick()
    assert "Nothing is left" in world.body()
    assert world.changes()[-1].startswith("gh issue close 7")

    world.tick()
    assert world.changes() == []


def test_an_issue_the_owner_closed_stays_closed_until_the_steps_change(world: World) -> None:
    world.connect()
    world.tick()
    world.tick()
    assert world.changes() == []
    world.declare(**_oauth(origins=["https://new.example.net"]))
    world.tick()
    assert any(line.startswith("gh issue reopen 7") for line in world.changes())


def test_removing_the_declaration_withdraws_the_steps(world: World) -> None:
    world.tick()
    world.save(declaration=None)
    assert world.tick() == 0
    assert "Nothing is left" in world.body()
    assert world.changes()[-1].startswith("gh issue close 7")
    world.tick()
    assert world.changes() == []

    world.declare()
    world.tick()
    assert any(line.startswith("gh issue reopen 7") for line in world.changes())
    assert "need you" in str(world.alerts)
