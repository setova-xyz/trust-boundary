import assert from "node:assert/strict";
import test from "node:test";

import { dcaSpendWindowBudget, dcaSpendWindowSeconds } from "./spend-window";

const HOUR = 60 * 60;
const DAY = 24 * HOUR;

/** The shortest gap the scheduler can actually put between two buys, per cadence. If any of
 *  these changes in `instance-schedule.ts`, the window sizing has to move with it. */
const MIN_GAP: Record<"daily" | "weekly" | "monthly", number> = {
  daily: 18 * HOUR, // DCA_DAILY_MIN_GAP_MS
  weekly: 7 * DAY,
  monthly: 28 * DAY, // February, and the >28th anchor clamp
};

test("every window is strictly shorter than the shortest gap its cadence can produce", () => {
  // This is the property the whole design rests on: if a window can still be open when the
  // next buy arrives, that buy reverts with BudgetExceeded(). Strictly less, on every cadence.
  for (const cadence of ["daily", "weekly", "monthly"] as const) {
    assert.ok(
      dcaSpendWindowSeconds(cadence) < MIN_GAP[cadence],
      `${cadence}: window ${dcaSpendWindowSeconds(cadence)} >= min gap ${MIN_GAP[cadence]}`,
    );
  }
});

test("the margin under the minimum gap is 30%, not merely nonzero", () => {
  // A 1-second margin would satisfy the property above and still break on any clock skew.
  // Pin the actual headroom so shrinking it is a visible edit.
  for (const cadence of ["daily", "weekly", "monthly"] as const) {
    const slack = MIN_GAP[cadence] - dcaSpendWindowSeconds(cadence);
    assert.ok(
      slack >= MIN_GAP[cadence] * 0.29,
      `${cadence}: only ${slack}s of slack under a ${MIN_GAP[cadence]}s gap`,
    );
  }
});

test("the daily window still clears an hour of DST shift plus worker lateness", () => {
  // The tightest cadence is the one that can actually fail. 18h gap, 12h window: even if a
  // buy runs an hour late AND the clock shifts an hour, the window closed long before.
  assert.equal(dcaSpendWindowSeconds("daily"), 12 * HOUR + 36 * 60); // 12h36m
  assert.ok(MIN_GAP.daily - dcaSpendWindowSeconds("daily") > 2 * HOUR);
});

test("windows are ordered by cadence", () => {
  assert.ok(dcaSpendWindowSeconds("daily") < dcaSpendWindowSeconds("weekly"));
  assert.ok(dcaSpendWindowSeconds("weekly") < dcaSpendWindowSeconds("monthly"));
});

test("an unknown or missing cadence falls back to weekly, never to zero", () => {
  // Zero would DISABLE the window (`SpendIntervalCap` skips the limb on a 0 budget), turning
  // a parse miss into a silently unguarded grant. Weekly is the safe middle.
  const weekly = dcaSpendWindowSeconds("weekly");
  assert.equal(dcaSpendWindowSeconds(null), weekly);
  assert.equal(dcaSpendWindowSeconds(undefined), weekly);
  assert.equal(dcaSpendWindowSeconds("fortnightly" as never), weekly);
  assert.ok(dcaSpendWindowSeconds(null) > 0);
});

test("a source leg gets exactly one buy — no headroom on the user's own balance", () => {
  assert.equal(dcaSpendWindowBudget("5000000", "source"), "5000000");
});

test("a destination leg gets two, so one refunded async fill can be retried", () => {
  // LI.FI Intents can take the deposit, fail to fill and refund in a later tx. That attempt
  // succeeded on-chain, so it consumed budget; the resume sweep retries within 9-19 min.
  assert.equal(dcaSpendWindowBudget("5000000", "destination"), "10000000");
});

test("budgets stay in the leg's own decimals", () => {
  // Leg 2 of a BNB corridor is 18dp Binance-Peg; scaling leg 1's 6dp number would be wrong
  // by 10^12. The helper only ever multiplies by the leg multiple.
  assert.equal(dcaSpendWindowBudget("5000000000000000000", "destination"), "10000000000000000000");
});

test("bigint and decimal-string inputs agree", () => {
  assert.equal(dcaSpendWindowBudget(5_000_000n, "source"), dcaSpendWindowBudget("5000000", "source"));
});

test("a non-positive budget base is rejected rather than silently disabling the window", () => {
  // '0' is the sentinel for "window off". Returning it from a bad amount would turn a sizing
  // bug into an unguarded grant, so this throws instead.
  assert.throws(() => dcaSpendWindowBudget("0", "source"));
  assert.throws(() => dcaSpendWindowBudget(-1n, "source"));
});
