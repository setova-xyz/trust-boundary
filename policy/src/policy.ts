import { z } from "zod";

export const DCA_LIFI_CHAINLINK_MIN_DEVIATION_BPS = 1000;
const DCA_LIFI_CHAINLINK_BUFFER_BPS = 100;
export const DCA_LIFI_CHAINLINK_MAX_DEVIATION_BPS = 5000;

export function lifiChainlinkMaxDeviationBps(slippageCapBps: number): number {
  if (!Number.isFinite(slippageCapBps)) return DCA_LIFI_CHAINLINK_MIN_DEVIATION_BPS;
  return Math.min(
    DCA_LIFI_CHAINLINK_MAX_DEVIATION_BPS,
    Math.max(
      DCA_LIFI_CHAINLINK_MIN_DEVIATION_BPS,
      Math.round(slippageCapBps),
    ) + DCA_LIFI_CHAINLINK_BUFFER_BPS,
  );
}

// W2 DCA — wallet-level retail workflow types + pure logic.
//
// DCA runs at WALLET granularity: each end-user wallet is its own workspace
// (`walletWorkspaceId`), unlike the vault-level hydrex/yuzu workflows. The
// retail trust model is delegated-execution — the user signs a bounded policy
// ONCE; the workflow executes within it. See W2_DCA_workflow_halfpage.md.
//
// Doctrine split: the model does ONLY natural-language field extraction
// (DcaIntentExtraction). All judgment that can be deterministic — applying
// defaults, deciding whether a plan is complete, composing the receipt — lives
// here as pure code. "Skills carry judgment, code carries data."

export const DcaPolicy = z.object({
  tokensAllowed: z.array(z.string().min(1)).min(1),
  maxPerExecutionUsdCents: z.number().int().positive(),
  maxPerWeekUsdCents: z.number().int().positive(),
  slippageCapBps: z.number().int().min(0).max(1000), // hard ceiling 10%: >=10000 zeroes minOut → sandwich drain
  gasCapWei: z.string(),
  oracleDeviationPauseBps: z.number().int().nonnegative(),
  maxConsecutiveFailures: z.number().int().positive(),
  // Optional chain allowlist for multi-bucket baskets — when present, every
  // buy's effective chain must be listed. USDC funding across chains is still
  // a one-time user-signed setup transfer, never the recurring signer.
  targetNetworksAllowed: z.array(z.string().min(1)).optional(),
});
export type DcaPolicy = z.infer<typeof DcaPolicy>;

// The Uniswap Trade API rejects a `slippageTolerance` above ~20% with
// ResourceNotFound / "No quotes available" — it is NOT an amount-floor issue
// (a $0.10 buy quotes fine at 2%, fails at 30%/50%). A DCA policy may set
// slippageCapBps up to its hard ceiling of 1000 (10%); on routes where an
// on-chain CallPolicy is the load-bearing bound (e.g. the kernel-session-key
// route) slippage is effectively non-binding. Clamp ONLY the value
// sent to the Trade API to a safe ceiling; the raw slippageCapBps still drives
// Setova's own price-impact gate + minOut floor. Percent units (10 = 10%).
const UNISWAP_TRADE_API_MAX_SLIPPAGE_PCT = 20;

/** Clamp a slippage-tolerance percent to the max the Uniswap Trade API accepts. */
export function clampUniswapTradeApiSlippagePct(pct: number): number {
  if (!Number.isFinite(pct) || pct <= 0)
    return UNISWAP_TRADE_API_MAX_SLIPPAGE_PCT;
  return Math.min(pct, UNISWAP_TRADE_API_MAX_SLIPPAGE_PCT);
}

// ── Auto-funding aggregation (pure) ───────────────────────────────────────
// The per-chain monthly auto-funding pull covers EVERY active DCA on that chain.
// Each DCA instance's monthly need = per-buy total × buys/month at its cadence;
// the pull sizes to the sum across all instances, plus a small buffer.

/** Template slugs whose instances are DCA buys (funding tops up the wallet they spend from). */
export const DCA_BUY_TEMPLATE_SLUGS = [
  'dca-kernel-session-key',
] as const;

/** Headroom over the aggregated monthly need so a buy never just barely stalls. */
export const DCA_FUNDING_BUFFER = 1.1;

/** USDC reserved from each kernel-route buy to cover gas (paid in USDC via the
 *  Pimlico paymaster). A reserve, not a fee — unused gas stays in the wallet. 5¢. */
export const KERNEL_GAS_RESERVE_CENTS = 5;

/** Buys per calendar month for a cron — day-of-month set → monthly, day-of-week set → weekly, else daily. */
function dcaBuysPerMonthFromCron(cron: unknown): number {
  if (typeof cron !== 'string') return 1;
  const parts = cron.trim().split(/\s+/);
  if (parts.length !== 5) return 1;
  const [, , dom, , dow] = parts;
  if (dom !== '*' && dom !== '?') return 1; // monthly
  if (dow !== '*' && dow !== '?') return 4; // weekly
  return 30; // daily
}

/** Per-buy USDC total (cents) = sum of every basket leg's amountUsdCents. */
/**
 * `routeVenue` written by the worker when a buy executed through the Kernel
 * session key — the cross-layer discriminator for cost basis.
 *
 * It lives here because BOTH sides had it as a bare string:
 * `apps/worker/src/products/dca/adapters/privy-swap-executor.ts` wrote the literal
 * "kernel-session-key" in three places, and `apps/web/lib/product/dca-weekly.ts`
 * declared its own constant to compare against.
 *
 * That is a contract with no shared definition, and the failure is silent: web's
 * `dcaSwapCostBasisCents` branches on this exact match, so if the writer's spelling
 * ever changed, cost basis would quietly fall to the wrong branch and every P&L
 * number derived from it would be wrong with nothing failing.
 */
export const KERNEL_DCA_ROUTE_VENUE = 'kernel-session-key';

export function dcaPerBuyCentsFromConfig(configBlob: unknown): number {
  const basket = (configBlob as { basket?: unknown } | null)?.basket;
  if (!Array.isArray(basket)) return 0;
  let total = 0;
  for (const item of basket) {
    const cents = (item as { amountUsdCents?: unknown } | null)?.amountUsdCents;
    if (typeof cents === 'number' && Number.isFinite(cents) && cents > 0) total += cents;
  }
  return total;
}

/** Monthly USDC need (cents) for ONE DCA instance = per-buy total × buys/month. */
export function dcaMonthlyNeedCentsFromConfig(configBlob: unknown): number {
  const perBuy = dcaPerBuyCentsFromConfig(configBlob);
  if (perBuy <= 0) return 0;
  const cron = (configBlob as { schedule?: { cron?: unknown } } | null)?.schedule?.cron;
  return Math.round(perBuy * dcaBuysPerMonthFromCron(cron));
}

/** Buffered monthly pull amount (cents) for a chain, given each active DCA's config_blob. */
export function dcaAggregateFundingCents(configBlobs: unknown[]): number {
  const monthly = configBlobs.reduce<number>(
    (sum, cfg) => sum + dcaMonthlyNeedCentsFromConfig(cfg),
    0,
  );
  return Math.ceil(monthly * DCA_FUNDING_BUFFER);
}
