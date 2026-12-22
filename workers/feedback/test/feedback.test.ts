import assert from "node:assert/strict";
import { test } from "node:test";

import { labelsFor, validateFeedback } from "../src/feedback.ts";

const valid = { repo: "alexsiri7/cosmic-match", type: "bug", message: "hi" };

function rejectedStatus(overrides: Record<string, unknown>): number | null {
  const result = validateFeedback({ ...valid, ...overrides });
  return "error" in result ? result.status : null;
}

test("a submission for each allowlisted repo and type is accepted as sent", () => {
  for (const repo of ["alexsiri7/cosmic-match", "alexsiri7/un-reminder"]) {
    for (const type of ["bug", "feature", "other"]) {
      const body = { ...valid, repo, type };
      assert.deepEqual(validateFeedback(body), { ok: body });
    }
  }
});

test("a repo off the allowlist is forbidden, whatever else is wrong", () => {
  assert.equal(rejectedStatus({ repo: "alexsiri7/interstellarai.net" }), 403);
  assert.equal(rejectedStatus({ repo: undefined, type: "nope", message: "" }), 403);
});

test("a missing or unknown type is refused", () => {
  assert.equal(rejectedStatus({ type: undefined }), 400);
  assert.equal(rejectedStatus({ type: "praise" }), 400);
});

test("a missing or blank message is refused", () => {
  assert.equal(rejectedStatus({ message: undefined }), 400);
  assert.equal(rejectedStatus({ message: " \n " }), 400);
});

test("a message may be 10,000 characters but no longer", () => {
  assert.equal(rejectedStatus({ message: "x".repeat(10_000) }), null);
  assert.equal(rejectedStatus({ message: "x".repeat(10_001) }), 400);
});

test("each type maps to its GitHub label", () => {
  assert.deepEqual(labelsFor("bug"), ["bug"]);
  assert.deepEqual(labelsFor("feature"), ["enhancement"]);
  assert.deepEqual(labelsFor("other"), ["feedback"]);
});
