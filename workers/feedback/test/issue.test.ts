import assert from "node:assert/strict";
import { test } from "node:test";

import { buildIssue, type FeedbackBody } from "../src/issue.ts";

function feedback(overrides: Partial<FeedbackBody>): FeedbackBody {
  return { repo: "alexsiri7/cosmic-match", type: "bug", message: "hi", ...overrides };
}

// Splits the body into the fenced message and whatever follows the fence.
function fencedMessage(body: string): { fence: string; text: string; rest: string } {
  const open = body.match(/^(`{3,})text\n/);
  assert.ok(open, `body does not open with a fence: ${body}`);
  const fence = open[1];
  const close = body.indexOf(`\n${fence}`, open[0].length - 1);
  assert.notEqual(close, -1, "fence is never closed");
  return {
    fence,
    text: body.slice(open[0].length, close),
    rest: body.slice(close + 1 + fence.length),
  };
}

test("the message is fenced so mentions, images, keywords and HTML stay text", () => {
  const message = [
    "@alexsiri7 please look",
    "![x](https://evil.example/pixel.png)",
    "Fixes #1",
    "<img src=x onerror=alert(1)>",
  ].join("\n");
  const { body } = buildIssue(feedback({ message }), null);
  const { fence, text, rest } = fencedMessage(body);
  assert.equal(fence, "```");
  assert.equal(text, message);
  assert.equal(rest, "");
});

test("a backtick fence in the message cannot close the block", () => {
  const message = "before\n```\n@alexsiri7 Fixes #1\n````\nafter";
  const { body } = buildIssue(feedback({ message }), null);
  const { fence, text, rest } = fencedMessage(body);
  assert.equal(fence, "`````");
  assert.equal(text, message);
  assert.equal(rest, "");
});

test("the title neutralises mentions, closing keywords, Markdown and HTML", () => {
  const cases: Array<[string, string]> = [
    ["@alexsiri7 look here", "Bug: @‍alexsiri7 look here"],
    ["Fixes #1 crash on start", "Bug: #1 crash on start"],
    ["closes: alexsiri7/cosmic-match#2", "Bug: alexsiri7/cosmic-match#2"],
    ["Fixes Fixes #1 #2 crash", "Bug: #1 #2 crash"],
    ["closes closes alexsiri7/x#3 #4", "Bug: alexsiri7/x#3 #4"],
    ["Fixes Fixes Fixes #1 crash", "Bug: #1 crash"],
    ["Fix the crash", "Bug: Fix the crash"],
    ["![x](https://evil.example/p.png) [click](https://evil.example)", "Bug: x click"],
    ["<b>bold</b> `code` **strong**", "Bug: bold code strong"],
    ["<img src=x>", "Bug: Feedback"],
  ];
  for (const [message, expected] of cases) {
    assert.equal(buildIssue(feedback({ message }), null).title, expected, message);
  }
});

test("the title uses only the first line and stays at most 80 characters", () => {
  const { title } = buildIssue(
    feedback({ type: "feature", message: `${"@a ".repeat(40)}\nsecond line` }),
    null,
  );
  assert.ok(Array.from(title).length <= 80, title);
  assert.ok(title.startsWith("Feature: @‍a "));
  assert.ok(!title.includes("second"));
});

test("the other type gets no title prefix", () => {
  assert.equal(buildIssue(feedback({ type: "other", message: "hello" }), null).title, "hello");
});

test("context fields are capped and rendered as code spans", () => {
  const { body } = buildIssue(
    feedback({
      context: {
        appVersion: "1.2.3",
        os: `@alexsiri7 ${"x".repeat(200)}`,
        device: "`Pixel`\n![x](https://evil.example)",
      },
    }),
    null,
  );
  const { rest } = fencedMessage(body);
  assert.equal(
    rest,
    [
      "",
      "",
      "---",
      "### Context",
      "**App version:** `1.2.3`",
      `**OS:** \`@alexsiri7 ${"x".repeat(89)}\``,
      "**Device:** `` `Pixel` ![x](https://evil.example) ``",
    ].join("\n"),
  );
});

test("a context code span outgrows every backtick run in its value", () => {
  const device = "``x`` [click](https://evil.example)";
  const { body } = buildIssue(feedback({ context: { device } }), null);
  assert.ok(
    fencedMessage(body).rest.endsWith("**Device:** ``` ``x`` [click](https://evil.example) ```"),
    body,
  );
});

test("blank context fields are left out", () => {
  const { body } = buildIssue(feedback({ context: { os: "  \n " } }), null);
  assert.equal(fencedMessage(body).rest, "");
});

test("the screenshot follows the fenced message", () => {
  const { body } = buildIssue(feedback({}), "https://github.com/user-attachments/assets/1");
  assert.equal(
    fencedMessage(body).rest,
    "\n\n### Screenshot\n![screenshot](https://github.com/user-attachments/assets/1)",
  );
});
