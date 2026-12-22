import assert from "node:assert/strict";
import { test } from "node:test";

import {
  buildIssueBody,
  classifyWebhook,
  dedupMarker,
  issueTitle,
  type SentryIssue,
} from "../src/issue.ts";

const PERMALINK = "https://alex-siri.sentry.io/issues/123/";

function sentryIssue(overrides: Partial<SentryIssue>): SentryIssue {
  return {
    id: "123",
    title: "TypeError: boom",
    permalink: PERMALINK,
    project: { slug: "reli" },
    ...overrides,
  };
}

// Splits the body at the error block into the fenced value and what follows.
function fencedValue(body: string): { fence: string; text: string; rest: string } {
  const open = body.match(/\n### Error\n(`{3,})text\n/);
  assert.ok(open?.index !== undefined, `body has no fenced error block: ${body}`);
  const fence = open[1];
  const start = open.index + open[0].length;
  const close = body.indexOf(`\n${fence}`, start - 1);
  assert.notEqual(close, -1, "fence is never closed");
  return {
    fence,
    text: body.slice(start, close),
    rest: body.slice(close + 1 + fence.length),
  };
}

test("a created issue of a mapped project is filed on its repo", () => {
  const issue = sentryIssue({ id: 123 });
  const filed = { kind: "file", repo: "alexsiri7/Reli", sentryIssueId: "123", issue };
  assert.deepEqual(classifyWebhook("issue", { action: "created", data: { issue } }), filed);
  assert.deepEqual(classifyWebhook("", { data: { issue } }), filed);
});

test("other resources and actions are ignored before the payload is checked", () => {
  assert.deepEqual(classifyWebhook("event_alert", { action: "triggered" }), {
    kind: "ignore",
    reason: "resource:event_alert",
  });
  assert.deepEqual(classifyWebhook("issue", { action: "resolved" }), {
    kind: "ignore",
    reason: "action:resolved",
  });
});

test("a payload without an issue id is invalid, not ignored", () => {
  for (const data of [undefined, {}, { issue: sentryIssue({ id: undefined }) }]) {
    assert.equal(classifyWebhook("issue", { action: "created", data }).kind, "invalid");
  }
});

test("an unknown or missing project is ignored and named", () => {
  for (const [project, named] of [[{ slug: "nope" }, "nope"], [undefined, ""]] as const) {
    assert.deepEqual(
      classifyWebhook("issue", { action: "created", data: { issue: sentryIssue({ project }) } }),
      { kind: "ignore", reason: "unknown-project", project: named },
    );
  }
});

test("the dedup search phrase is a line of the filed body once rendered", () => {
  const rendered = buildIssueBody(sentryIssue({})).replaceAll("**", "").split("\n");
  assert.ok(rendered.includes(dedupMarker("123").searchPhrase), rendered.join("\n"));
});

test("a benign event keeps the line order downstream matchers read", () => {
  const body = buildIssueBody(
    sentryIssue({
      culprit: "app/handlers.ts in handle",
      metadata: { value: "boom", function: "handle", filename: "app/handlers.ts" },
    }),
  );
  assert.equal(
    body,
    [
      "Automatically created from Sentry — do not edit the Sentry link or Sentry issue ID below (used for dedup).",
      "",
      `**Sentry link:** ${PERMALINK}`,
      "**Sentry issue ID:** 123",
      "**Project:** reli",
      "**Culprit:** `app/handlers.ts in handle`",
      "",
      "### Error",
      "```text",
      "boom",
      "```",
      "",
      "**First frame:** `handle @ app/handlers.ts`",
    ].join("\n"),
  );
});

test("backtick fences in the error value cannot close the block", () => {
  const value = [
    "before",
    "```",
    "@alexsiri7 Fixes #1 ![x](https://evil.example/p.png) <img src=x>",
    "````",
    "after",
  ].join("\n");
  const { fence, text, rest } = fencedValue(buildIssueBody(sentryIssue({ metadata: { value } })));
  assert.equal(fence, "`````");
  assert.equal(text, value);
  assert.equal(rest, "");
});

test("the Sentry link comes before any link a forged value carries", () => {
  const body = buildIssueBody(
    sentryIssue({ metadata: { value: "see https://x.sentry.io/issues/999/" } }),
  );
  assert.ok(body.startsWith("Automatically created from Sentry"));
  assert.ok(body.indexOf(PERMALINK) < body.indexOf("sentry.io/issues/999"), body);
});

test("culprit and frame are single-line code spans that outgrow their backticks", () => {
  const body = buildIssueBody(
    sentryIssue({
      culprit: "``x``\n[click](https://evil.example) @alexsiri7",
      metadata: { function: "`fn`", filename: "a.js" },
    }),
  );
  assert.ok(
    body.includes("\n**Culprit:** ``` ``x`` [click](https://evil.example) @alexsiri7 ```\n"),
    body,
  );
  assert.ok(body.endsWith("\n**First frame:** `` `fn` @ a.js ``"), body);
});

test("culprit and frame are capped at 200 characters", () => {
  const body = buildIssueBody(
    sentryIssue({ culprit: "c".repeat(500), metadata: { filename: "f".repeat(500) } }),
  );
  assert.ok(body.includes(`**Culprit:** \`${"c".repeat(200)}\`\n`), body);
  assert.ok(body.endsWith(`**First frame:** \`${"f".repeat(200)}\``), body);
});

test("blank culprit and frame are left out", () => {
  const body = buildIssueBody(
    sentryIssue({ culprit: " \n ", metadata: { function: "  ", filename: "" } }),
  );
  assert.ok(!body.includes("Culprit"), body);
  assert.ok(!body.includes("First frame"), body);
});

test("the title neutralises mentions, closing keywords, Markdown and HTML", () => {
  const cases: Array<[string | undefined, string]> = [
    ["@alexsiri7 look here", "[Sentry] @‍alexsiri7 look here"],
    ["Fixes #1 crash", "[Sentry] #1 crash"],
    ["Fixes Fixes Fixes #1 crash", "[Sentry] #1 crash"],
    ["resolves https://evil.example crash", "[Sentry] https://evil.example crash"],
    ["![x](https://evil.example/p.png) [click](https://evil.example)", "[Sentry] x click"],
    ["<b>bold</b> `code` **strong**\nsecond", "[Sentry] bold code strong second"],
    ["<img src=x>", "[Sentry] Sentry error"],
    [undefined, "[Sentry] Sentry error"],
  ];
  for (const [title, expected] of cases) {
    assert.equal(issueTitle(sentryIssue({ title })), expected, title);
  }
});

test("a long title stays at most 150 characters and keeps its prefix", () => {
  const title = issueTitle(sentryIssue({ title: "@a ".repeat(100) }));
  assert.ok(Array.from(title).length <= 150, title);
  assert.ok(title.startsWith("[Sentry] @‍a "), title);
});

test("emails and IPv4 addresses are redacted from every forwarded field", () => {
  const pii = "User bob.smith+x@example.co.uk from 10.0.0.5:5432";
  const redacted = "User [email] from [ip]:5432";
  const issue = sentryIssue({
    title: pii,
    culprit: pii,
    metadata: { value: pii, function: pii, filename: pii },
  });
  const body = buildIssueBody(issue);
  assert.equal(issueTitle(issue), `[Sentry] ${redacted}`);
  assert.equal(fencedValue(body).text, redacted);
  assert.ok(body.includes(`**Culprit:** \`${redacted}\``), body);
  assert.ok(body.endsWith(`**First frame:** \`${redacted} @ ${redacted}\``), body);
  assert.ok(!body.includes("example.co.uk") && !body.includes("10.0.0.5"), body);
});

test("diagnostics that only resemble PII are kept", () => {
  const value = 'password authentication failed for user "postgres" in react-dom@18.2.0';
  const { text } = fencedValue(buildIssueBody(sentryIssue({ metadata: { value } })));
  assert.equal(text, value);
});
