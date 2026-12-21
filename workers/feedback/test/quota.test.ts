import assert from "node:assert/strict";
import { test } from "node:test";

import {
  admit,
  clientNetwork,
  DAILY_LIMIT_PER_NETWORK,
  DAILY_LIMIT_PER_REPO,
  secondsUntilNextUtcDay,
  utcDay,
  type QuotaState,
} from "../src/quota.ts";

const DAY = "2026-12-21";

// Admits one request from each given network in turn, failing if any is refused.
function fill(networks: string[], from?: QuotaState): QuotaState | undefined {
  let state = from;
  for (const network of networks) {
    const result = admit(state, DAY, network);
    assert.equal(result.admitted, true, `refused ${network}`);
    state = result.state;
  }
  return state;
}

test("the repo cap refuses every network once reached", () => {
  const networks = Array.from({ length: DAILY_LIMIT_PER_REPO }, (_, i) => `10.0.0.${i}`);
  const state = fill(networks);
  assert.equal(admit(state, DAY, "10.0.0.0").admitted, false);
  assert.equal(admit(state, DAY, "192.0.2.1").admitted, false);
});

test("the network cap refuses one network while others are still admitted", () => {
  const state = fill(Array(DAILY_LIMIT_PER_NETWORK).fill("192.0.2.1"));
  assert.equal(admit(state, DAY, "192.0.2.1").admitted, false);
  assert.equal(admit(state, DAY, "192.0.2.2").admitted, true);
});

test("a refusal leaves the state as it was", () => {
  const networks = Array.from({ length: DAILY_LIMIT_PER_REPO }, (_, i) => `10.0.0.${i}`);
  const state = fill(networks)!;
  const before = structuredClone(state);
  const result = admit(state, DAY, "192.0.2.9");
  assert.equal(result.admitted, false);
  assert.deepEqual(result.state, before);
  assert.equal("192.0.2.9" in result.state.byNetwork, false);
});

test("a new day starts from zero", () => {
  const networks = Array.from({ length: DAILY_LIMIT_PER_REPO }, (_, i) => `10.0.0.${i}`);
  const state = fill(networks);
  const result = admit(state, "2026-12-22", "10.0.0.0");
  assert.equal(result.admitted, true);
  assert.deepEqual(result.state, { day: "2026-12-22", total: 1, byNetwork: { "10.0.0.0": 1 } });
});

test("IPv4 addresses are their own network", () => {
  assert.equal(clientNetwork("203.0.113.7"), "203.0.113.7");
  assert.notEqual(clientNetwork("203.0.113.7"), clientNetwork("203.0.113.8"));
});

test("IPv6 addresses in one /64 share a network", () => {
  assert.equal(
    clientNetwork("2001:db8:1:2:aaaa:bbbb:cccc:dddd"),
    clientNetwork("2001:0db8:0001:0002::1"),
  );
  assert.notEqual(clientNetwork("2001:db8:1:2::1"), clientNetwork("2001:db8:1:3::1"));
});

test("a compressed IPv6 prefix expands before grouping", () => {
  assert.equal(clientNetwork("2001:db8::1"), clientNetwork("2001:db8:0:0:ffff::2"));
  assert.notEqual(clientNetwork("2001:db8::1"), clientNetwork("2001:db8:0:1::1"));
});

test("an IPv4-mapped IPv6 address counts as its IPv4 address", () => {
  assert.equal(clientNetwork("::ffff:198.51.100.4"), "198.51.100.4");
});

test("Retry-After runs to the next UTC midnight", () => {
  assert.equal(secondsUntilNextUtcDay(new Date("2026-12-21T23:59:59.500Z")), 1);
  assert.equal(secondsUntilNextUtcDay(new Date("2026-12-21T00:00:00Z")), 86400);
});

test("the day is the UTC date", () => {
  assert.equal(utcDay(new Date("2026-12-21T23:59:59Z")), "2026-12-21");
  assert.equal(utcDay(new Date("2026-12-22T00:30:00+01:00")), "2026-12-21");
});
