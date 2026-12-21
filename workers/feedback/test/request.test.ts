import assert from "node:assert/strict";
import { test } from "node:test";

import { isJson } from "../src/request.ts";

test("JSON is accepted with or without parameters, in any case", () => {
  assert.equal(isJson("application/json"), true);
  assert.equal(isJson("application/json; charset=utf-8"), true);
  assert.equal(isJson("Application/JSON;charset=UTF-8"), true);
});

test("content types a browser may send cross-site without a preflight are refused", () => {
  assert.equal(isJson("text/plain"), false);
  assert.equal(isJson("text/plain;x=application/json"), false);
  assert.equal(isJson("application/x-www-form-urlencoded"), false);
  assert.equal(isJson("multipart/form-data; boundary=json"), false);
});

test("a missing or JSON-like content type is refused", () => {
  assert.equal(isJson(null), false);
  assert.equal(isJson(""), false);
  assert.equal(isJson("application/json-patch+json"), false);
  assert.equal(isJson("text/json"), false);
});
