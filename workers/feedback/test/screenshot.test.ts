import assert from "node:assert/strict";
import { test } from "node:test";

import { decodeScreenshot } from "../src/screenshot.ts";

const TWO_MIB = 2_097_152;

function skipReason(dataUrl: string): string | null {
  const result = decodeScreenshot(dataUrl);
  return "skipped" in result ? result.skipped : null;
}

test("a data URL and bare base64 decode to the same bytes", () => {
  const expected = { bytes: new Uint8Array([104, 105]) };
  assert.deepEqual(decodeScreenshot("data:image/png;base64,aGk="), expected);
  assert.deepEqual(decodeScreenshot("aGk="), expected);
});

test("a data URL without data is skipped as empty", () => {
  assert.equal(skipReason("data:image/png;base64,"), "empty");
});

test("a screenshot may be 2 MiB decoded but no larger", () => {
  assert.equal(skipReason(Buffer.alloc(TWO_MIB).toString("base64")), null);
  assert.equal(skipReason(Buffer.alloc(TWO_MIB + 1).toString("base64")), "too-large");
});
