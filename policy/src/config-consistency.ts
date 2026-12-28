export type CanonicalDcaConfigResult =
  | { ok: true; config: Record<string, unknown>; changed: boolean }
  | { ok: false; reason: string };

type CanonicalBasketLeg = {
  symbol: string;
  amountUsdCents: number;
  targetNetwork?: string;
};

function asRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function weightsFromCents(cents: number[]): number[] {
  const total = cents.reduce((sum, value) => sum + value, 0);
  return total > 0 ? cents.map((value) => (value * 100) / total) : [];
}

function sameJson(left: unknown, right: unknown): boolean {
  return JSON.stringify(left) === JSON.stringify(right);
}

/**
 * Make the workflow policy projection agree with the DCA basket.
 *
 * The basket is the operator-authored source of truth. The policy allowlist,
 * per-leg cap floor, and editor diagnostics are derived projections. Invalid
 * legacy baskets fail closed so maintenance jobs never "repair" them by
 * silently dropping a leg.
 */
export function canonicalizeDcaConfig(config: unknown): CanonicalDcaConfigResult {
  const source = asRecord(config);
  if (!source) return { ok: false, reason: 'config is not an object' };
  if (!Array.isArray(source.basket) || source.basket.length === 0) {
    return { ok: false, reason: 'basket is empty or missing' };
  }

  const basket: CanonicalBasketLeg[] = [];
  for (const [index, row] of source.basket.entries()) {
    const item = asRecord(row);
    if (!item) return { ok: false, reason: `basket leg ${index + 1} is not an object` };
    const symbol = typeof item.symbol === 'string' ? item.symbol.trim().toUpperCase() : '';
    if (!symbol) return { ok: false, reason: `basket leg ${index + 1} has an invalid symbol` };
    const amountUsdCents = item.amountUsdCents;
    if (typeof amountUsdCents !== 'number' || !Number.isFinite(amountUsdCents) || amountUsdCents <= 0) {
      return { ok: false, reason: `basket leg ${index + 1} has an invalid amountUsdCents` };
    }
    basket.push({
      symbol,
      amountUsdCents,
      ...(typeof item.targetNetwork === 'string' ? { targetNetwork: item.targetNetwork } : {}),
    });
  }

  const symbols = [...new Set(basket.map((leg) => leg.symbol))];
  const previousPolicy = asRecord(source.policy) ?? {};
  const previousCap = typeof previousPolicy.maxPerExecutionUsdCents === 'number'
    && Number.isFinite(previousPolicy.maxPerExecutionUsdCents)
    ? previousPolicy.maxPerExecutionUsdCents
    : 0;
  const maxLegCents = Math.max(...basket.map((leg) => leg.amountUsdCents));
  const policy = {
    ...previousPolicy,
    tokensAllowed: symbols,
    maxPerExecutionUsdCents: Math.max(previousCap, maxLegCents),
  };
  const diagnostics = {
    legs: basket,
    weightsPct: weightsFromCents(basket.map((leg) => leg.amountUsdCents)),
    symbolCount: symbols.length,
  };
  const canonical = {
    ...source,
    basket,
    policy,
    basket__diagnostics: diagnostics,
  };

  return {
    ok: true,
    config: canonical,
    changed:
      !sameJson(source.basket, basket)
      || !sameJson(source.policy, policy)
      || !sameJson(source.basket__diagnostics, diagnostics),
  };
}
