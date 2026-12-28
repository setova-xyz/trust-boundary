/**
 * How big the on-chain spend window is, and how much may be spent inside it.
 *
 * ── The whole guardrail, in one sentence ──
 *
 * In this interval, the most this plan may spend is one buy. That is the entire bound. There
 * is no cooldown limb and no meaningful per-buy ceiling behind it — the window IS the cap,
 * which is why sizing it correctly matters more than any other number in the grant.
 *
 * ── Why the window is SHORTER than the cadence ──
 *
 * The obvious sizing — daily plan, 1-day window — is wrong, and wrong in the direction that
 * breaks real buys. Two buys are never exactly one cadence apart:
 *
 *   - creation fires an immediate buy at whatever wall-clock time the user pressed the button,
 *     and only then does the cron take over on a fixed local slot (`anchorDcaScheduleToNextSlot`),
 *     so the FIRST gap is arbitrary — as little as 18h for a daily plan;
 *   - the cron runs on LOCAL wall-clock time, so a DST boundary moves a gap by ±1h;
 *   - a monthly plan anchored past the 28th is pinned to the 28th, and month lengths differ.
 *
 * `SpendIntervalCap` re-anchors its window to `block.timestamp` on each reset rather than to a
 * fixed grid, so a window at or above the true minimum gap RATCHETS: one late buy pushes the
 * next window's start later, and the buy after that lands inside the previous window and reverts
 * with `BudgetExceeded()`. Sizing the window below the shortest possible gap removes that failure
 * mode entirely — every buy lands in a window that has already expired and reset — which is why
 * this needs no contract change to be correct.
 *
 * So: take the SHORTEST real gap the scheduler can produce, and keep 70% of it.
 */

export type DcaSpendCadence = 'daily' | 'weekly' | 'monthly';

/** The shortest gap between two consecutive buys the scheduler can actually produce, per
 *  cadence. Not the nominal cadence — the worst case after the create-time immediate buy,
 *  DST, and short months. */
const MIN_GAP_SECONDS: Record<DcaSpendCadence, number> = {
  daily: 18 * 60 * 60, // create-time buy → next 09:00/18:00 slot, per DCA_DAILY_MIN_GAP_MS
  weekly: 7 * 24 * 60 * 60,
  monthly: 28 * 24 * 60 * 60, // February, and the day>28 anchor clamp
};

/** Fraction of the minimum gap the window occupies. 70% — a 30% margin under the shortest
 *  gap the scheduler can produce, which absorbs DST, clock skew between the worker and the
 *  chain, and late execution without ever letting a window still be open when the next buy
 *  arrives. Widening this TIGHTENS the guardrail (the window is the denominator): at 100% a
 *  buy one minute early reverts. */
const WINDOW_FRACTION_BPS = 7_000;

/** Window length in seconds for a cadence. `daily` → 12h, `weekly` → ~4.9d, `monthly` → ~19.6d.
 *
 *  An unrecognised or missing cadence falls back to `weekly`, the middle of the three: too
 *  short for a monthly plan is merely a wider guardrail than intended, never a false revert. */
export function dcaSpendWindowSeconds(cadence: DcaSpendCadence | null | undefined): number {
  const gap = MIN_GAP_SECONDS[cadence ?? 'weekly'] ?? MIN_GAP_SECONDS.weekly;
  return Math.floor((gap * WINDOW_FRACTION_BPS) / 10_000);
}

/** Retry headroom on a leg's window budget, as a multiple of one buy.
 *
 *  `source` legs (leg 1 of a corridor, and the single leg of a same-chain plan) get exactly
 *  one buy. This is the real bound: it is the only leg that spends the user's own balance.
 *
 *  `destination` legs (leg 2, on the far side of a bridge) get two. Not slack for its own
 *  sake — a leg-2 attempt can succeed ON-CHAIN and still deliver nothing, which is exactly
 *  the LI.FI Intents shape: the solver takes the deposit, fails to fill, and auto-refunds in
 *  a later transaction. The resume sweep retries that buy within 9–19 minutes, far inside any
 *  window here, and at 1× the retry would revert with `BudgetExceeded()` and pause the plan.
 *  A reverted attempt costs nothing — the hook's counter write reverts with the userOp — so
 *  this covers only the succeeded-then-refunded case. It widens no real exposure: leg 2 spends
 *  a bridged stable that leg 1 already committed and that has nowhere else to go. */
export type SpendGrantLegKind = 'source' | 'destination';

const LEG_BUDGET_MULTIPLE: Record<SpendGrantLegKind, bigint> = {
  source: 1n,
  destination: 2n,
};

/** The window budget for one leg: its own per-buy amount times the leg's retry multiple.
 *
 *  Denominated in the leg's OWN token and decimals — leg 1 of a BNB corridor is 6dp Base USDC
 *  and leg 2 is 18dp Binance-Peg, so the two legs can never share one number. */
export function dcaSpendWindowBudget(amountIn: string | bigint, leg: SpendGrantLegKind): string {
  const base = typeof amountIn === 'bigint' ? amountIn : BigInt(amountIn);
  if (base <= 0n) throw new Error('spend grant window budget base must be positive');
  return (base * LEG_BUDGET_MULTIPLE[leg]).toString();
}
