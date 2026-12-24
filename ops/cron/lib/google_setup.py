#!/usr/bin/env python3
"""Set up Google Cloud for the projects that declare what they need (interstellarai.net #573).

Run by google-setup.sh every hour, as asiri, whose gcloud login reaches every
Google project and billing account the owner has. For each repository with a
.archon/google.json on its default branch this creates or finds the Google
project, enables APIs, creates service accounts and keys, stores the keys in
Doppler, and keeps one GitHub issue with the steps only the owner can do.
ops/cron/README.md, "Google Cloud setup", describes the declaration.

The declaration is untrusted: the factory can write to those repositories. So
- it is read as data and refused whole on any violation (parse_declaration);
- it never names a Google project: projects are found by label, among those the
  owner's login holds Owner on (find_project);
- nothing changes in a project with a billing account (look);
- there is no command here that deletes, or that touches billing.

Secret values live only in this process and in the pipes from gcloud and to
doppler. Never log a command's output or arguments on those paths: `run` with
secret=True reports the step's name and exit code alone.

Usage: google_setup.py [--dry-run] <repo>=<owner>/<repo>...
Env, all set by google-setup.sh:
  NTFY_TOPIC              Doppler factory/prd
  HUMAN_NEEDED_LABEL      the label of the owner's issue
  GOOGLE_SETUP_TOKEN_DIR  where --connect-doppler keeps <repo>.token
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from collections.abc import Iterable, Mapping
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

# What a declaration may ask for. The owner approves every addition.
ALLOWED_APIS = frozenset(
    {
        "calendar-json.googleapis.com",
        "gmail.googleapis.com",
        "health.googleapis.com",
        "playintegrity.googleapis.com",
    }
)
# In the shared project a role reaches every personal app, so only roles that
# give no access to data belong here. Never an owner or editor role.
ALLOWED_ROLES = frozenset({"roles/serviceusage.serviceUsageConsumer"})

IAM_API = "iam.googleapis.com"
KEYS_API = "apikeys.googleapis.com"
OAUTH_NAMES = ("GOOGLE_CLIENT_ID", "GOOGLE_CLIENT_SECRET")

MAX_BYTES = 16 * 1024
MAX_ITEMS = 10

_REPO = re.compile(r"[a-z0-9][a-z0-9.-]{0,62}")
# The names onboard-projects.sh lists: wider than _REPO, and safe in a file name.
_LISTED = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}")
_GH_REPO = re.compile(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+")
_NAME = re.compile(r"[a-z][a-z0-9]{0,10}")
_SECRET = re.compile(r"GOOGLE_[A-Z0-9_]{1,50}")
_ORIGIN = re.compile(r"(?:https://(?:[a-z0-9-]+\.)+[a-z0-9-]+|http://localhost)(?::[0-9]{1,5})?")
_REDIRECT = re.compile(_ORIGIN.pattern + r"(?:/[A-Za-z0-9._~%/-]*)?")
_SCOPE = re.compile(r"openid|email|profile|https://www\.googleapis\.com/auth/[a-z0-9._-]+")

ISSUE_TITLE = "Google setup: steps for the owner"
CONNECT_COMMAND = Path(__file__).resolve().parents[1] / "google-setup.sh"
STATE_DIR = ".local/state/archon-cron/google-setup"  # under $HOME


def log(message: str) -> None:
    print(f"[google-setup] {datetime.now(UTC):%Y-%m-%d %H:%M:%S} {message}", flush=True)


# ---------------------------------------------------------------------------
# The declaration
# ---------------------------------------------------------------------------


class Invalid(Exception):
    """A declaration breaks a rule. The message names the field and the rule, never
    the rejected text: it goes to the log and to ntfy."""


@dataclass(frozen=True)
class ServiceAccount:
    name: str
    roles: tuple[str, ...]
    key: str | None


@dataclass(frozen=True)
class ApiKey:
    name: str
    apis: tuple[str, ...]
    secret: str


@dataclass(frozen=True)
class OAuth:
    origins: tuple[str, ...]
    redirect_uris: tuple[str, ...]
    scopes: tuple[str, ...]


@dataclass(frozen=True)
class Declaration:
    audience: str
    apis: tuple[str, ...]
    service_accounts: tuple[ServiceAccount, ...]
    api_keys: tuple[ApiKey, ...]
    oauth: OAuth | None

    @property
    def needed_apis(self) -> tuple[str, ...]:
        """The declared APIs and the ones this job needs to create what is declared."""
        extra = [IAM_API] if self.service_accounts else []
        extra += [KEYS_API] if self.api_keys else []
        return (*self.apis, *extra)

    @property
    def secret_names(self) -> tuple[str, ...]:
        """The Doppler names this job fills itself."""
        accounts = [account.key for account in self.service_accounts if account.key]
        return (*accounts, *(key.secret for key in self.api_keys))


def _unique_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    if len({key for key, _ in pairs}) != len(pairs):
        raise Invalid("a key appears twice in one object")
    return dict(pairs)


def _fields(value: Any, where: str, required: set[str], optional: set[str]) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise Invalid(f"{where}: must be an object")
    if value.keys() - required - optional:
        raise Invalid(f"{where}: unknown key")
    if missing := required - value.keys():
        raise Invalid(f"{where}: missing {', '.join(sorted(missing))}")
    return value


def _items(value: Any, where: str) -> list[Any]:
    if not isinstance(value, list):
        raise Invalid(f"{where}: must be a list")
    if len(value) > MAX_ITEMS:
        raise Invalid(f"{where}: more than {MAX_ITEMS} entries")
    return value


def _match(value: Any, where: str, pattern: re.Pattern[str]) -> str:
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise Invalid(f"{where}: must match {pattern.pattern}")
    return value


def _matches(value: Any, where: str, pattern: re.Pattern[str]) -> tuple[str, ...]:
    return tuple(_match(v, f"{where}[{i}]", pattern) for i, v in enumerate(_items(value, where)))


def _listed(value: Any, where: str, allowed: Iterable[str], what: str) -> tuple[str, ...]:
    items = _items(value, where)
    for i, item in enumerate(items):
        if not isinstance(item, str) or item not in allowed:
            raise Invalid(f"{where}[{i}]: not in {what}")
    return tuple(items)


def _unique(values: Iterable[str], where: str) -> None:
    values = list(values)
    if len(set(values)) != len(values):
        raise Invalid(f"{where}: must be unique")


def parse_declaration(text: bytes) -> Declaration:
    """The declaration in *text*, or Invalid when anything in it breaks a rule."""
    if len(text) > MAX_BYTES:
        raise Invalid(f"the file is larger than {MAX_BYTES} bytes")
    try:
        data = json.loads(text.decode(), object_pairs_hook=_unique_keys)
    except (ValueError, RecursionError):
        raise Invalid("the file is not UTF-8 JSON") from None

    top = _fields(
        data, "file", {"version", "audience"}, {"apis", "service_accounts", "api_keys", "oauth"}
    )
    if type(top["version"]) is not int or top["version"] != 1:
        raise Invalid("version: must be 1")
    if top["audience"] not in ("personal", "public"):
        raise Invalid("audience: must be personal or public")
    apis = _listed(top.get("apis", []), "apis", ALLOWED_APIS, "ALLOWED_APIS")

    accounts = []
    for i, item in enumerate(_items(top.get("service_accounts", []), "service_accounts")):
        where = f"service_accounts[{i}]"
        entry = _fields(item, where, {"name"}, {"roles", "key"})
        accounts.append(
            ServiceAccount(
                name=_match(entry["name"], f"{where}.name", _NAME),
                roles=_listed(
                    entry.get("roles", []), f"{where}.roles", ALLOWED_ROLES, "ALLOWED_ROLES"
                ),
                key=_match(entry["key"], f"{where}.key", _SECRET) if "key" in entry else None,
            )
        )

    keys = []
    for i, item in enumerate(_items(top.get("api_keys", []), "api_keys")):
        where = f"api_keys[{i}]"
        entry = _fields(item, where, {"name", "apis", "secret"}, set())
        targets = _listed(entry["apis"], f"{where}.apis", apis, "the file's apis")
        if not targets:
            raise Invalid(f"{where}.apis: must not be empty")
        keys.append(
            ApiKey(
                name=_match(entry["name"], f"{where}.name", _NAME),
                apis=targets,
                secret=_match(entry["secret"], f"{where}.secret", _SECRET),
            )
        )

    oauth = None
    if "oauth" in top:
        entry = _fields(top["oauth"], "oauth", set(), {"origins", "redirect_uris", "scopes"})
        oauth = OAuth(
            origins=_matches(entry.get("origins", []), "oauth.origins", _ORIGIN),
            redirect_uris=_matches(entry.get("redirect_uris", []), "oauth.redirect_uris", _REDIRECT),
            scopes=_matches(entry.get("scopes", []), "oauth.scopes", _SCOPE),
        )

    declaration = Declaration(top["audience"], apis, tuple(accounts), tuple(keys), oauth)
    _unique((account.name for account in accounts), "service_accounts names")
    _unique((key.name for key in keys), "api_keys names")
    _unique((*declaration.secret_names, *OAUTH_NAMES), "Doppler names")
    return declaration


# ---------------------------------------------------------------------------
# Names at Google
# ---------------------------------------------------------------------------


def _digest(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def _slug(repo: str, length: int) -> str:
    return repo.replace(".", "-")[:length].strip("-")


@dataclass(frozen=True)
class Target:
    """The Google project a declaration uses: how it is found, and how it is created."""

    label: str
    value: str
    project_id: str
    title: str


def target_project(repo: str, audience: str) -> Target:
    if audience == "personal":
        project_id = f"isai-shared-{_digest('shared')[:6]}"
        return Target("factory-shared", "yes", project_id, "Factory shared apps")
    slug = _slug(repo, 17)
    project_id = f"isai-{slug}-{_digest(repo)[:6]}"
    return Target("factory-repo", repo.replace(".", "_"), project_id, f"Factory {slug}")


def resource_prefix(repo: str) -> str:
    """What every service account and API key of *repo* starts with, so two apps in the
    shared project cannot collide. With an 11-character name it makes Google's 30."""
    return f"g-{_slug(repo, 9)}-{_digest(repo)[:6]}-"


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------


class StepFailed(Exception):
    """*denied*: Google said the login may not do this, rather than failing to answer."""

    def __init__(self, step: str, why: str, *, denied: bool = False) -> None:
        super().__init__(f"{step} failed ({why})")
        self.denied = denied


def _child_env(extra: Mapping[str, str] | None = None) -> dict[str, str]:
    """This process's environment without the ntfy topic, which no command needs."""
    base = {name: value for name, value in os.environ.items() if name != "NTFY_TOPIC"}
    return {**base, **(extra or {})}


def run(
    step: str,
    argv: list[str],
    *,
    stdin: str = "",
    env: Mapping[str, str] | None = None,
    secret: bool = False,
) -> str:
    """The command's stdout, or StepFailed. With *secret*, its output can carry a value
    and is never logged."""
    try:
        done = subprocess.run(
            argv,
            input=stdin,
            env=_child_env(env),
            capture_output=True,
            text=True,
            timeout=300,
            check=False,
        )
    except subprocess.TimeoutExpired:
        raise StepFailed(step, "timed out") from None
    except OSError as exc:
        raise StepFailed(step, exc.strerror or "could not start") from None
    if done.returncode != 0:
        if not secret and (lines := done.stderr.strip().splitlines()):
            log(f"{step}: {lines[-1][:300]}")
        # gcloud exits 1 for everything; this is its wording for HTTP 403.
        denied = "does not have permission to access" in done.stderr
        raise StepFailed(step, f"exit {done.returncode}", denied=denied)
    return done.stdout


def gcloud(step: str, *args: str, secret: bool = False) -> str:
    env = {
        # gcloud writes each command's output to a log file under its config directory.
        "CLOUDSDK_CORE_DISABLE_FILE_LOGGING": "1",
        "CLOUDSDK_CORE_DISABLE_PROMPTS": "1",
    }
    return run(f"gcloud {step}", ["gcloud", *step.split(), *args], env=env, secret=secret)


def gcloud_json(step: str, *args: str) -> Any:
    try:
        return json.loads(gcloud(step, *args, "--format=json"))
    except ValueError:
        raise StepFailed(f"gcloud {step}", "no JSON in the answer") from None


def _doppler(token: str, step: str, *args: str, stdin: str = "", secret: bool = False) -> str:
    # The empty configuration keeps the CLI off its own login (see secrets_doppler_json).
    with tempfile.TemporaryDirectory() as directory:
        argv = ["doppler", "--configuration", f"{directory}/doppler.yaml", *args]
        return run(step, argv, stdin=stdin, env={"DOPPLER_TOKEN": token}, secret=secret)


class Doppler:
    """One repository's Doppler config, through its own service token."""

    def __init__(self, token: str) -> None:
        self._token = token
        listing = _doppler(token, "doppler secrets --only-names", "secrets", "--only-names", "--json")
        try:
            self.names = set(json.loads(listing))
        except (ValueError, TypeError):
            raise StepFailed("doppler secrets --only-names", "no JSON in the answer") from None

    def store(self, name: str, value: str) -> None:
        step = f"doppler secrets set {name}"
        if not value.strip():
            raise StepFailed(step, "Google returned an empty value")
        args = ("secrets", "set", name, "--no-interactive", "--silent")
        _doppler(self._token, step, *args, stdin=value, secret=True)
        self.names.add(name)


def connect(repo: str) -> Doppler | None:
    """*repo*'s Doppler config, or None until the owner has run --connect-doppler."""
    path = Path(os.environ["GOOGLE_SETUP_TOKEN_DIR"]) / f"{repo}.token"
    try:
        token = path.read_text().strip()
    except FileNotFoundError:
        return None
    return Doppler(token) if token else None


def fetch_declaration(gh_repo: str) -> bytes | None:
    """.archon/google.json on the default branch, or None when there is none."""
    path = f"repos/{gh_repo}/contents/.archon/google.json"
    argv = ["gh", "api", "-H", "Accept: application/vnd.github.raw+json", path]
    try:
        done = subprocess.run(argv, env=_child_env(), capture_output=True, timeout=60, check=False)
    except (subprocess.TimeoutExpired, OSError):
        raise StepFailed("gh api google.json", "no answer") from None
    if done.returncode == 0:
        return done.stdout
    if b"HTTP 404" in done.stderr:
        return None
    raise StepFailed("gh api google.json", f"exit {done.returncode}")


def notify(title: str, message: str, url: str = "") -> bool:
    """Send one ntfy; True when it was delivered."""
    topic = os.environ.get("NTFY_TOPIC", "")
    if not topic:
        log("cannot notify: NTFY_TOPIC not set")
        return False
    headers = {"Title": title, "Tags": "cloud", "User-Agent": "google-setup/1"}
    if url:
        headers["Click"] = url
    request = urllib.request.Request(
        f"https://ntfy.sh/{topic}", data=message.encode(), headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return 200 <= response.status < 300
    except OSError as exc:
        log(f"cannot notify: {exc}")
        return False


# ---------------------------------------------------------------------------
# What is there, and what is missing
# ---------------------------------------------------------------------------


@dataclass
class Setup:
    """One repository's setup: the declaration, its project, and what was found there."""

    repo: str
    declaration: Declaration
    project: str
    doppler: Doppler | None
    billed: bool = False
    apis: set[str] = field(default_factory=set)
    accounts: set[str] = field(default_factory=set)  # emails
    bindings: set[tuple[str, str]] = field(default_factory=set)  # (email, role)
    api_key_ids: set[str] = field(default_factory=set)
    keyed_accounts: set[str] = field(default_factory=set)  # emails that have a user-managed key

    def email(self, account: ServiceAccount) -> str:
        return f"{resource_prefix(self.repo)}{account.name}@{self.project}.iam.gserviceaccount.com"

    def key_id(self, key: ApiKey) -> str:
        return resource_prefix(self.repo) + key.name

    def stored(self, name: str) -> bool:
        return self.doppler is not None and name in self.doppler.names

    @property
    def missing_apis(self) -> list[str]:
        return [api for api in self.declaration.needed_apis if api not in self.apis]

    @property
    def missing_accounts(self) -> list[ServiceAccount]:
        return [a for a in self.declaration.service_accounts if self.email(a) not in self.accounts]

    @property
    def missing_bindings(self) -> list[tuple[str, str]]:
        wanted = [(self.email(a), role) for a in self.declaration.service_accounts for role in a.roles]
        return [binding for binding in wanted if binding not in self.bindings]

    @property
    def missing_api_keys(self) -> list[ApiKey]:
        return [key for key in self.declaration.api_keys if not self.stored(key.secret)]

    @property
    def missing_account_keys(self) -> list[tuple[ServiceAccount, str]]:
        """Service accounts whose key is not in Doppler, with the Doppler name."""
        accounts = self.declaration.service_accounts
        return [(a, a.key) for a in accounts if a.key and not self.stored(a.key)]

    @property
    def unstorable_keys(self) -> list[tuple[str, str]]:
        """(email, Doppler name) where the account already has a key but Doppler lacks the
        name. That key cannot be read again, and the app may use it under another name."""
        if self.doppler is None:
            return []
        wanted = [(self.email(account), name) for account, name in self.missing_account_keys]
        return [(email, name) for email, name in wanted if email in self.keyed_accounts]

    @property
    def ready(self) -> list[str]:
        """What stands, as the owner's issue lists it."""
        declaration = self.declaration
        lines = [f"Google project `{self.project}`"]
        lines += [f"API `{api}`" for api in declaration.needed_apis if api in self.apis]
        lines += [
            f"Service account `{self.email(a)}`"
            for a in declaration.service_accounts
            if self.email(a) in self.accounts
        ]
        lines += [f"Role `{role}` for `{email}`" for email, role in sorted(self.bindings)]
        lines += [f"`{n}` in Doppler" for n in declaration.secret_names if self.stored(n)]
        return lines


def granted(project: str) -> set[tuple[str, str]]:
    """The (member, role) pairs *project*'s own policy grants without a condition."""
    policy = gcloud_json("projects get-iam-policy", project)
    return {
        (member, binding["role"])
        for binding in policy.get("bindings", [])
        if "condition" not in binding
        for member in binding.get("members", [])
    }


def is_owned(project: str, login: str) -> bool:
    """Whether *login* holds Owner on *project* itself."""
    try:
        owners = {member.lower() for member, role in granted(project) if role == "roles/owner"}
    except StepFailed as exc:
        if exc.denied:  # an owner can always read the policy
            return False
        raise
    return f"user:{login.lower()}" in owners


def find_project(target: Target) -> str | None:
    """The ID of the owner's project that carries *target*'s label.

    Anyone can label a project of their own and let the owner's login read it, so a
    label alone proves nothing. Google makes an outsider an owner only once they
    accept an invitation, so a project the login owns is the owner's."""
    wanted = f"--filter=labels.{target.label}={target.value}"
    labelled = [
        project["projectId"]
        for project in gcloud_json("projects list", wanted)
        if project.get("labels", {}).get(target.label) == target.value
    ]
    if not labelled:
        return None
    active = gcloud_json("auth list", "--filter=status:ACTIVE")
    if len(active) != 1:
        raise StepFailed("gcloud auth list", "no active login")
    owned = [project for project in labelled if is_owned(project, active[0]["account"])]
    for project in sorted(set(labelled) - set(owned)):
        log(f"ignored project {project}: labelled {target.label}, but the login is not its owner")
    if len(owned) > 1:
        raise StepFailed("gcloud projects list", f"{len(owned)} projects labelled {target.label}")
    return owned[0] if owned else None


def has_billing(project: str) -> bool:
    info = gcloud_json("billing projects describe", project)
    if not isinstance(info, dict) or "name" not in info:
        raise StepFailed("gcloud billing projects describe", "no billing information")
    return bool(info.get("billingEnabled") or info.get("billingAccountName"))


def look(setup: Setup) -> None:
    """Read what the project already has into *setup*. Changes nothing."""
    declaration, project = setup.declaration, f"--project={setup.project}"
    setup.billed = has_billing(setup.project)
    services = gcloud_json("services list", "--enabled", project)
    setup.apis = {service["config"]["name"] for service in services}

    if IAM_API in setup.apis:
        accounts = gcloud_json("iam service-accounts list", project)
        setup.accounts = {account["email"] for account in accounts}
    if KEYS_API in setup.apis:
        keys = gcloud_json("services api-keys list", project)
        setup.api_key_ids = {key["name"].rsplit("/", 1)[-1] for key in keys}

    if any(account.roles for account in declaration.service_accounts):
        bindings = {
            (member.removeprefix("serviceAccount:"), role) for member, role in granted(setup.project)
        }
        setup.bindings = bindings & set(setup.missing_bindings)

    if setup.doppler is not None:
        for account, _ in setup.missing_account_keys:
            email = setup.email(account)
            if email in setup.accounts and gcloud_json(
                "iam service-accounts keys list", f"--iam-account={email}", "--managed-by=user", project
            ):
                setup.keyed_accounts.add(email)


# ---------------------------------------------------------------------------
# Creating it
# ---------------------------------------------------------------------------


def create_project(target: Target) -> None:
    gcloud(
        "projects create",
        target.project_id,
        f"--name={target.title}",
        f"--labels={target.label}={target.value}",
        "--no-enable-cloud-apis",
    )


def planned(setup: Setup) -> list[str]:
    """What `create_missing` would do."""
    lines = [f"enable {api}" for api in setup.missing_apis]
    lines += [f"create service account {setup.email(a)}" for a in setup.missing_accounts]
    lines += [f"grant {role} to {email}" for email, role in setup.missing_bindings]
    if setup.doppler is not None:
        lines += [f"store API key {setup.key_id(k)} as {k.secret}" for k in setup.missing_api_keys]
        unstorable = {name for _, name in setup.unstorable_keys}
        lines += [
            f"store a key of {setup.email(account)} as {name}"
            for account, name in setup.missing_account_keys
            if name not in unstorable
        ]
    return lines


def create_missing(setup: Setup, done: list[str]) -> None:
    """Create what *setup* lacks, adding each step to *done* as it succeeds."""
    project = f"--project={setup.project}"

    def did(line: str) -> None:
        log(f"{setup.repo}: {line}")
        done.append(line)

    if missing := setup.missing_apis:
        gcloud("services enable", *missing, project)
        setup.apis.update(missing)
        did(f"enabled {', '.join(missing)}")
    for account in setup.missing_accounts:
        email = setup.email(account)
        gcloud("iam service-accounts create", email.split("@")[0], project)
        setup.accounts.add(email)
        did(f"created service account {email}")
    for email, role in setup.missing_bindings:
        gcloud(
            "projects add-iam-policy-binding",
            setup.project,
            f"--member=serviceAccount:{email}",
            f"--role={role}",
            "--condition=None",
        )
        setup.bindings.add((email, role))
        did(f"granted {role} to {email}")

    if setup.doppler is None:
        return
    for key in setup.missing_api_keys:
        key_id = setup.key_id(key)
        if key_id not in setup.api_key_ids:
            targets = [f"--api-target=service={api}" for api in key.apis]
            # Prints the new key on stderr.
            gcloud(
                "services api-keys create", f"--key-id={key_id}", *targets, project, secret=True
            )
            setup.api_key_ids.add(key_id)
            did(f"created API key {key_id}")
        value = gcloud(
            "services api-keys get-key-string",
            key_id,
            "--location=global",
            "--format=value(keyString)",
            project,
            secret=True,
        )
        setup.doppler.store(key.secret, value.strip())
        did(f"stored {key.secret} in Doppler")
    unstorable = {name for _, name in setup.unstorable_keys}
    for account, name in setup.missing_account_keys:
        if name in unstorable:
            continue
        email = setup.email(account)
        value = gcloud(
            "iam service-accounts keys create", "-", f"--iam-account={email}", project, secret=True
        )
        setup.doppler.store(name, value)
        did(f"stored a key of {email} in Doppler as {name}")


# ---------------------------------------------------------------------------
# The owner's steps
# ---------------------------------------------------------------------------


def _block(values: Iterable[str]) -> str:
    return "\n".join(["```", *(list(values) or ["(none)"]), "```"])


def _connect_step(setup: Setup) -> str:
    return f"""### Connect Doppler

Run this once on the host. It lets the setup job write to the Doppler project `{setup.repo}`, config `prd`, and nothing else.

{_block([f"{CONNECT_COMMAND} --connect-doppler {setup.repo}"])}"""


def _consent_step(setup: Setup, oauth: OAuth) -> str:
    console = "https://console.cloud.google.com/auth"
    query = f"?project={setup.project}"
    shared = ""
    if setup.declaration.audience == "personal":
        shared = "\nAll personal apps share this screen. If it is already set up, only add the scopes that are missing.\n"
    return f"""### Set up the consent screen
{shared}
1. [Branding]({console}/branding{query}): fill in the app name and the contact addresses.
2. [Audience]({console}/audience{query}): user type **External**, then **Publish app** so that it is in production. In testing, refresh tokens expire after 7 days.
3. [Data access]({console}/scopes{query}): add these scopes.

{_block(oauth.scopes)}"""


def _client_step(setup: Setup, oauth: OAuth) -> str:
    create = f"https://console.cloud.google.com/auth/clients/create?project={setup.project}"
    doppler = f"https://dashboard.doppler.com/workplace/projects/{setup.repo}"
    return f"""### Create the OAuth client

[Create a client]({create}) of type **Web application**, named `{setup.repo}`. Check that every address below is yours: they come from the repository.

Authorized JavaScript origins:

{_block(oauth.origins)}

Authorized redirect URIs:

{_block(oauth.redirect_uris)}

Google shows the client secret **once**. Put both values in the [Doppler project]({doppler}) `{setup.repo}`, config `prd`:

- client ID: `{OAUTH_NAMES[0]}`
- client secret: `{OAUTH_NAMES[1]}`"""


def _billed_step(setup: Setup) -> str:
    project = f"?project={setup.project}"
    lines = [f"- enable the API `{api}`" for api in setup.missing_apis]
    lines += [
        f"- create the service account `{setup.email(a).split('@')[0]}`" for a in setup.missing_accounts
    ]
    lines += [f"- grant `{role}` to `{email}`" for email, role in setup.missing_bindings]
    lines += [
        f"- create an API key restricted to {', '.join(f'`{api}`' for api in key.apis)}"
        f" and store it in Doppler as `{key.secret}`"
        for key in setup.missing_api_keys
    ]
    lines += [
        f"- create a JSON key for `{setup.email(account)}` and store it in Doppler as `{name}`"
        for account, name in setup.missing_account_keys
    ]
    base = "https://console.cloud.google.com"
    return f"""### Finish the setup in a project with billing

`{setup.project}` has a billing account, so the job changes nothing in it. By hand, in [APIs]({base}/apis/library{project}), [service accounts]({base}/iam-admin/serviceaccounts{project}), [IAM]({base}/iam-admin/iam{project}) and [credentials]({base}/apis/credentials{project}); Doppler project `{setup.repo}`, config `prd`:

{chr(10).join(lines)}"""


def _unstorable_key_step(setup: Setup, email: str, name: str) -> str:
    console = f"https://console.cloud.google.com/iam-admin/serviceaccounts?project={setup.project}"
    return f"""### Store a key of `{email}` as `{name}`

This service account already has a key, but Doppler project `{setup.repo}`, config `prd`, has no `{name}`. Google does not show a key again, and the job cannot tell whether the app uses this one, so it makes no other. Do one of these:

- If the key is in Doppler under another name, copy the value to `{name}`, or have the declaration name it as before.
- Otherwise [open the service account]({console}), create a new JSON key and store it as `{name}`."""


def owner_steps(setup: Setup) -> dict[str, str]:
    """The steps only the owner can do that are still pending, by key, in order."""
    declaration, steps = setup.declaration, {}
    if setup.doppler is None and (declaration.secret_names or declaration.oauth):
        steps["doppler"] = _connect_step(setup)
    # Google offers no way to read either screen; the two names in Doppler are the evidence.
    if declaration.oauth and not all(setup.stored(name) for name in OAUTH_NAMES):
        steps["consent"] = _consent_step(setup, declaration.oauth)
        steps["client"] = _client_step(setup, declaration.oauth)
    if setup.billed:
        if any(
            (
                setup.missing_apis,
                setup.missing_accounts,
                setup.missing_bindings,
                setup.missing_api_keys,
                setup.missing_account_keys,
            )
        ):
            steps["billed"] = _billed_step(setup)
    else:
        for email, name in setup.unstorable_keys:
            steps[f"key:{name}"] = _unstorable_key_step(setup, email, name)
    return steps


def issue_body(steps: Mapping[str, str], ready: list[str]) -> str:
    intro = (
        "These steps need the owner. Finished steps disappear within the hour, and the"
        " issue closes when none remain."
        if steps
        else "Nothing is left for the owner to do."
    )
    parts = [
        f"{intro} Kept up to date by `ops/cron/google-setup.sh` from `.archon/google.json`.",
        *steps.values(),
        *(["### In place", "\n".join(f"- {line}" for line in ready)] if ready else []),
        "<!-- lachesis:automated -->",
    ]
    return "\n\n".join(parts) + "\n"


# ---------------------------------------------------------------------------
# State and the owner's issue
# ---------------------------------------------------------------------------


class State:
    """What this job last told the owner about one repository.

    issue: the issue's number; body: digest of the body last sent; steps: digest of
    the pending steps last sent, absent when there were none; told: the step keys the
    owner was last notified of.
    """

    def __init__(self, repo: str) -> None:
        self._path = Path.home() / STATE_DIR / f"{repo}.json"
        self.data: dict[str, Any] = {}
        if self._path.exists():
            self.data = json.loads(self._path.read_text())

    def update(self, **values: Any) -> None:
        """Set each value, or drop it when None, and save."""
        merged = {**self.data, **values}
        self.data = {name: value for name, value in merged.items() if value is not None}
        self._path.parent.mkdir(parents=True, exist_ok=True)
        scratch = self._path.with_suffix(".tmp")
        scratch.write_text(json.dumps(self.data) + "\n")
        scratch.replace(self._path)


def faults_file(repo: str) -> Path:
    """The faults the owner was told of since *repo*'s last success, one per line. Not
    part of State, because an unreadable state file is a fault to tell."""
    return Path.home() / STATE_DIR / f"{repo}.faults"


def report_fault(repo: str, fault: str) -> None:
    """Log *fault*, and send one ntfy for it until the repository succeeds again."""
    log(f"{repo}: {fault}")
    path = faults_file(repo)
    try:
        told = path.read_text().splitlines()
    except OSError:
        told = []
    if fault in told or not notify(f"Google setup failed: {repo}", f"{fault}. Retried every hour."):
        return
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a") as file:
            file.write(f"{fault}\n")
    except OSError as exc:
        log(f"{repo}: cannot record that the owner was told: {exc.strerror}")


def gh_issue(action: str, *args: str, stdin: str = "") -> str:
    return run(f"gh issue {action}", ["gh", "issue", action, *args], stdin=stdin)


def file_issue(gh_repo: str, body: str) -> int:
    name = os.environ["HUMAN_NEEDED_LABEL"]
    label = ["gh", "label", "create", name, "--repo", gh_repo]
    label += ["--color", "D93F0B", "--description", "Needs a human — not picked up by archon"]
    with contextlib.suppress(StepFailed):  # it exists already
        run("gh label create", label, secret=True)
    args = ("--repo", gh_repo, "--title", ISSUE_TITLE, "--label", name)
    url = gh_issue("create", *args, "--body-file", "-", stdin=body).strip()
    number = url.rsplit("/", 1)[-1]
    if not number.isdigit():
        raise StepFailed("gh issue create", "no issue number in the answer")
    return int(number)


def update_request(gh_repo: str, state: State, steps: Mapping[str, str], ready: list[str]) -> None:
    """Make the owner's issue say *steps*: file, edit, reopen or close it as needed. An
    issue the owner closed stays closed until the steps change."""
    issue = state.data.get("issue")
    if issue is None and not steps:
        return
    body = issue_body(steps, ready)
    body_digest = _digest(body)
    steps_digest = _digest(json.dumps(steps)) if steps else None
    if issue is None:
        state.update(issue=file_issue(gh_repo, body), body=body_digest, steps=steps_digest)
        log(f"{gh_repo}: filed #{state.data['issue']} with {len(steps)} step(s) for the owner")
        return
    if state.data.get("body") != body_digest:
        gh_issue("edit", str(issue), "--repo", gh_repo, "--body-file", "-", stdin=body)
        state.update(body=body_digest)
    if state.data.get("steps") != steps_digest:
        gh_issue("reopen" if steps else "close", str(issue), "--repo", gh_repo)
        state.update(steps=steps_digest)
        log(f"{gh_repo}: #{issue} now has {len(steps)} step(s) for the owner")


def tell_owner(
    repo: str, gh_repo: str, state: State, steps: Mapping[str, str] | None, done: list[str]
) -> None:
    """One ntfy when this run created something or a step is new to the owner. *steps* is
    None when the issue could not be brought up to date."""
    told = state.data.get("told", [])
    message = [f"Done: {line}" for line in done]
    url = ""
    if steps and steps.keys() - set(told):
        url = f"https://github.com/{gh_repo}/issues/{state.data['issue']}"
        message.append(f"{len(steps)} step(s) need you: {url}")
    if message and not notify(f"Google setup: {repo}", "\n".join(message), url):
        return
    if steps is not None and sorted(steps) != told:
        state.update(told=sorted(steps))


# ---------------------------------------------------------------------------


def preview(setup: Setup, exists: bool) -> None:
    """Print what `set_up` would do."""
    if exists:
        look(setup)
    else:
        print(f"{setup.repo}: would create Google project {setup.project}")
    if not setup.billed:
        for line in planned(setup):
            print(f"{setup.repo}: would {line}")
    for step in owner_steps(setup).values():
        print(f"{setup.repo}: would ask the owner:\n{step}\n")


def set_up(repo: str, gh_repo: str, declaration: Declaration, state: State, dry_run: bool) -> bool:
    """Create what is missing and ask the owner for the rest; False when creating failed,
    which is then already reported."""
    doppler = connect(repo)
    target = target_project(repo, declaration.audience)
    found = find_project(target)
    setup = Setup(repo, declaration, found or target.project_id, doppler)
    if dry_run:
        preview(setup, exists=found is not None)
        return True

    ok = True
    done: list[str] = []
    asked: dict[str, str] | None = None
    try:
        if found is None:
            create_project(target)
            done.append(f"created Google project {setup.project}")
            log(f"{repo}: {done[-1]}")
        # A failed look ends here: steps worked out from half a picture would drop some.
        look(setup)
        if not setup.billed:
            try:
                create_missing(setup, done)
            except StepFailed as exc:
                report_fault(repo, str(exc))
                ok = False
        steps = owner_steps(setup)
        update_request(gh_repo, state, steps, setup.ready)
        asked = steps
    finally:
        tell_owner(repo, gh_repo, state, asked, done)
    return ok


def sync(repo: str, gh_repo: str, dry_run: bool) -> bool:
    """Read *repo*'s declaration and act on it; False when a failure was reported."""
    state = State(repo)
    text = fetch_declaration(gh_repo)
    if text is None:
        if not dry_run:  # an earlier declaration may have left steps open
            update_request(gh_repo, state, {}, [])
            tell_owner(repo, gh_repo, state, {}, [])
        return True
    try:
        declaration = parse_declaration(text)
    except Invalid as exc:
        version = hashlib.sha256(text).hexdigest()[:12]
        message = f".archon/google.json (sha256 {version}) refused, nothing done: {exc}"
        raise Invalid(message) from None
    ok = set_up(repo, gh_repo, declaration, state, dry_run)
    if ok:
        log(f"{repo}: " + ("dry run, nothing changed" if dry_run else "done, nothing failed"))
    return ok


def process(repo: str, gh_repo: str, dry_run: bool) -> bool:
    """Bring one repository up to date; False when that failed."""
    try:
        ok = sync(repo, gh_repo, dry_run)
        if ok and not dry_run:
            faults_file(repo).unlink(missing_ok=True)
        return ok
    except (Invalid, StepFailed) as exc:
        fault = str(exc)
    except Exception as exc:  # the other repositories go on; the text could carry a value
        fault = f"unexpected {type(exc).__name__}"
    if dry_run:
        log(f"{repo}: {fault}")
    else:
        report_fault(repo, fault)
    return False


def refuse(repo: str, dry_run: bool) -> None:
    """Say which listed project is not set up because of its name."""
    if not _LISTED.fullmatch(repo):
        log("skipped a repository whose name has unsupported characters")
        return
    if _REPO.fullmatch(repo):
        fault = "not set up: its GitHub repository name has unsupported characters"
    else:
        fault = (
            "not set up: a project name may have only lower-case letters, digits, "
            "'.' and '-', and at most 63 characters"
        )
    if dry_run:
        log(f"{repo}: {fault}")
    else:
        report_fault(repo, fault)


def main(argv: list[str]) -> int:
    dry_run = "--dry-run" in argv
    pairs = [arg for arg in argv if arg != "--dry-run"]
    failed = 0
    for pair in pairs:
        repo, _, gh_repo = pair.partition("=")
        if not _REPO.fullmatch(repo) or not _GH_REPO.fullmatch(gh_repo):
            refuse(repo, dry_run)
            failed += 1
        elif not process(repo, gh_repo, dry_run):
            failed += 1
    # The log's mtime is this cron's heartbeat, so every run writes a line.
    log(f"checked {len(pairs)} repositories, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
