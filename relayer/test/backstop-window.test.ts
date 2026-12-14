import { test } from "node:test";
import assert from "node:assert/strict";
import { PriceWindows, TIMER_MS } from "../src/backstop/window.ts";
import { pythToE8, type PythUpdate } from "../src/backstop/hermes.ts";

const F = "aa".repeat(32);
const u = (px: bigint, t: number): PythUpdate => ({ feed: F, priceE8: px, publishTime: t, payload: `p${t}`, recvMs: t * 1000 });

test("pyth exponent to 1e8", () => {
  assert.equal(pythToE8("9123456789012", -8), 9123456789012n);
  assert.equal(pythToE8("912345", -5), 912345000n);
  assert.equal(pythToE8("123456789012", -10), 1234567890n);
});

test("window keeps high and low with their payloads, then restarts empty", () => {
  const w = new PriceWindows([{ index: 2, feed: F }]);
  w.update(u(100_000n, 1)); w.update(u(100_050n, 2)); w.update(u(99_990n, 3)); w.update(u(100_010n, 4));
  const [c] = w.take(10_000);
  assert.equal(c.index, 2);
  assert.equal(c.high.payload, "p2");
  assert.equal(c.low.payload, "p3");
  assert.deepEqual(w.take(10_001), [], "no update since the check: coin left out");
  w.update(u(100_020n, 5));
  assert.equal(w.take(10_002)[0].high.payload, "p5");
});

test("a 0.1% move from the last check price triggers, smaller moves do not", () => {
  const w = new PriceWindows([{ index: 0, feed: F }]);
  assert.equal(w.update(u(1_000_000n, 1)), false, "no check yet: no move baseline");
  w.take(0);
  assert.equal(w.update(u(1_000_999n, 2)), false);
  assert.equal(w.update(u(1_001_000n, 3)), true);
  assert.equal(w.update(u(999_000n, 4)), true);
  assert.equal(w.update(u(999_500n, 3)), false, "older publish time ignored");
});

test("timer is due 60 s after the last check, only for coins with a window", () => {
  const w = new PriceWindows([{ index: 0, feed: F }]);
  w.update(u(1n, 1));
  w.take(1_000);
  assert.equal(w.timerDue(1_000 + TIMER_MS), false, "empty window");
  w.update(u(2n, 2));
  assert.equal(w.timerDue(1_000 + TIMER_MS - 1), false);
  assert.equal(w.timerDue(1_000 + TIMER_MS), true);
});

test("an update with the same publish time as the last window is not reused", () => {
  const w = new PriceWindows([{ index: 0, feed: F }]);
  w.update(u(100n, 7));
  w.commit(w.take(0));
  w.update(u(101n, 7));
  assert.deepEqual(w.take(1), []);
  w.update(u(102n, 8));
  assert.equal(w.take(2)[0].low.publishTime, 8);
});

test("a check that failed before post_window gives its extremes back", () => {
  const w = new PriceWindows([{ index: 0, feed: F }]);
  w.update(u(100n, 1)); w.update(u(90n, 2));
  const taken = w.take(0);
  w.update(u(95n, 3));
  w.restore(taken);
  const [c] = w.take(1);
  assert.equal(c.low.publishTime, 2, "the crossing low survives the failed check");
  assert.equal(c.high.publishTime, 1);
});

test("restore skips windows the program already holds; commit drops same-second leftovers", () => {
  const w = new PriceWindows([{ index: 0, feed: F }]);
  w.update(u(100n, 1)); w.update(u(90n, 2));
  const taken = w.take(0);
  w.update(u(91n, 2)); w.update(u(92n, 3));
  w.commit(taken);
  w.restore(taken);
  const [c] = w.take(1);
  assert.equal(c.low.publishTime, 3, "publish time 2 is in the program's window: not reused");
  assert.equal(c.high.publishTime, 3, "one remaining update serves as both high and low");
});

test("extremes older than the program's price-age rule give way to the latest update", () => {
  const w = new PriceWindows([{ index: 1, feed: F }]);
  // A window held through failed checks: the high is 400 s old, the low and the latest are fresh.
  w.update(u(101_000n, 1_000)); w.update(u(99_000n, 1_350)); w.update(u(100_000n, 1_390));
  const [c] = w.take(1_400_000);
  assert.equal(c.high.payload, "p1390", "stale high replaced by the latest update");
  assert.equal(c.low.payload, "p1350", "fresh low kept");
  assert.ok(c.high.priceE8 >= c.low.priceE8);
  // Everything stale: the coin is left out (the program would refuse it).
  w.update(u(100_500n, 1_500));
  assert.deepEqual(w.take(1_800_000), [], "nothing fresh enough to post");
});
