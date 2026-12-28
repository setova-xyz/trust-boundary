/**
 * How many wallet approvals a basket costs — predicted from the legs alone.
 *
 * ── Why this exists as a shared, pure function ──────────────────────────────
 *
 * A card that says "confirm" and then produces three unexplained wallet dialogs
 * is lying by omission. The count therefore has to be on screen BEFORE the
 * wallet opens — which means a surface with no RPC access, no quotes and no
 * kernel account still has to know it.
 *
 * The authority on what grants a basket actually needs is
 * `apps/web/lib/products/dca/kernel-grant/kernel-grant-build.ts`
 * (`classifyBasketCorridors` → `buildBasketGrantOpts`). That module quotes
 * routes and cannot run outside the browser. This file mirrors only its
 * ARITHMETIC:
 *
 *   same-chain leg   1 grant each (hooked lifi, one per asset)
 *   cross-chain leg  1 grant each (hooked lifi, Across + Relay dual policy)
 *   Robinhood stock  2 grants each (Base bridge leg + 4663 swap leg)
 *   BNB token        2 grants each (Base bridge leg + BSC swap leg)
 *   Solana legs      1 approval in all (the plan's Privy signer; no Kernel grant)
 *
 * BNB is a two-leg corridor for the same reason Robinhood is, and it is worth
 * stating because the single-leg reading looks plausible: LI.FI's best Base→BSC
 * route is `mayan`, an async intent bridge whose fill is not measurable on Base,
 * so no on-chain guardrail can bound the destination. Splitting gives leg 1 a
 * decodable Across deposit and leg 2 an outcome-measured same-chain swap.
 *
 * The mirror is pinned by a test in apps/web that runs both over the same
 * baskets, and the prediction is never load-bearing: `mintInstanceGrants`
 * returns the count it actually signed, and that is the number a launch reports.
 *
 * The one case this deliberately does not model is the kill-switched hook
 * (`DCA_LIFI_ROUTE_POLICY_HOOK_DISABLED`), where every same-chain leg collapses
 * into a single bounded `buy` grant. That is a fallback path, it makes the real
 * count SMALLER than predicted, and over-stating an approval count is the safe
 * direction to be wrong in.
 */

export type DcaCorridorLeg = {
  symbol: string;
  /** Where the token trades. Defaults to the funding network when unset. */
  targetNetwork?: string | undefined;
};

export type DcaCorridorSplit<T> = {
  sameChain: T[];
  crossChain: T[];
  robinhood: T[];
  bnbTwoLeg: T[];
  /** Bought from the user's own Solana wallet through the plan's signer, not Kernel. */
  solana: T[];
};

/** Chains reached by a two-leg corridor rather than one cross-chain hop. Both are
 *  bridge-then-swap, so both cost two approvals and neither belongs in `crossChain`. */
const TWO_LEG_TARGETS = new Set(['robinhood', 'bnb']);

/** Group legs the way `classifyBasketCorridors` does, without touching a chain. */
export function splitDcaCorridors<T extends DcaCorridorLeg>(
  legs: readonly T[],
  fundingNetwork: string,
): DcaCorridorSplit<T> {
  const source = fundingNetwork.trim().toLowerCase() || 'base';
  const target = (leg: T) => (leg.targetNetwork ?? source).trim().toLowerCase() || source;
  return {
    sameChain: legs.filter((l) => target(l) === source),
    crossChain: legs.filter((l) => target(l) !== source && !TWO_LEG_TARGETS.has(target(l)) && target(l) !== 'solana'),
    robinhood: legs.filter((l) => target(l) === 'robinhood'),
    bnbTwoLeg: legs.filter((l) => target(l) !== source && target(l) === 'bnb'),
    solana: legs.filter((l) => target(l) === 'solana'),
  };
}

/** Wallet approvals the launch will ask for. One per grant; two-leg corridors take two.
 *  Solana legs take one (the plan's Solana signer), plus one more when the plan funds them
 *  from Base automatically (its CCTP grant). */
export function dcaApprovalCount(
  legs: readonly DcaCorridorLeg[],
  fundingNetwork: string,
  options: { solanaAutoFunding?: boolean } = {},
): number {
  const { sameChain, crossChain, robinhood, bnbTwoLeg, solana } = splitDcaCorridors(legs, fundingNetwork);
  const solanaApprovals = solana.length > 0 ? 1 + (options.solanaAutoFunding ? 1 : 0) : 0;
  return sameChain.length + crossChain.length + robinhood.length * 2 + bnbTwoLeg.length * 2 + solanaApprovals;
}
