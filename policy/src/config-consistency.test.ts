import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { canonicalizeDcaConfig } from './config-consistency';

describe('canonicalizeDcaConfig', () => {
  it('derives the policy allowlist, cap, and diagnostics from the basket', () => {
    const original = {
      basket: [
        { symbol: 'btc', amountUsdCents: 200, targetNetwork: 'base' },
        { symbol: ' SPY ', amountUsdCents: 300, targetNetwork: 'robinhood' },
      ],
      policy: {
        tokensAllowed: ['BTC'],
        maxPerExecutionUsdCents: 200,
        maxPerWeekUsdCents: 2_000,
      },
      basket__diagnostics: {
        legs: [{ symbol: 'BTC', amountUsdCents: 500 }],
        weightsPct: [100],
        symbolCount: 1,
      },
    };

    const result = canonicalizeDcaConfig(original);

    assert.equal(result.ok, true);
    if (!result.ok) return;
    assert.equal(result.changed, true);
    assert.deepEqual(result.config, {
      basket: [
        { symbol: 'BTC', amountUsdCents: 200, targetNetwork: 'base' },
        { symbol: 'SPY', amountUsdCents: 300, targetNetwork: 'robinhood' },
      ],
      policy: {
        tokensAllowed: ['BTC', 'SPY'],
        maxPerExecutionUsdCents: 300,
        maxPerWeekUsdCents: 2_000,
      },
      basket__diagnostics: {
        legs: [
          { symbol: 'BTC', amountUsdCents: 200, targetNetwork: 'base' },
          { symbol: 'SPY', amountUsdCents: 300, targetNetwork: 'robinhood' },
        ],
        weightsPct: [40, 60],
        symbolCount: 2,
      },
    });
    assert.deepEqual(original.policy.tokensAllowed, ['BTC']);
  });

  it('is idempotent once the config is canonical', () => {
    const config = {
      basket: [
        { symbol: 'BTC', amountUsdCents: 200, targetNetwork: 'base' },
        { symbol: 'SPY', amountUsdCents: 300, targetNetwork: 'robinhood' },
      ],
      policy: {
        tokensAllowed: ['BTC', 'SPY'],
        maxPerExecutionUsdCents: 300,
      },
      basket__diagnostics: {
        legs: [
          { symbol: 'BTC', amountUsdCents: 200, targetNetwork: 'base' },
          { symbol: 'SPY', amountUsdCents: 300, targetNetwork: 'robinhood' },
        ],
        weightsPct: [40, 60],
        symbolCount: 2,
      },
    };

    const result = canonicalizeDcaConfig(config);

    assert.equal(result.ok, true);
    if (!result.ok) return;
    assert.equal(result.changed, false);
    assert.deepEqual(result.config, config);
  });

  it('refuses to rewrite an invalid basket', () => {
    const result = canonicalizeDcaConfig({
      basket: [
        { symbol: 'BTC', amountUsdCents: 200 },
        { symbol: '', amountUsdCents: 300 },
      ],
      policy: { tokensAllowed: ['BTC'] },
    });

    assert.deepEqual(result, {
      ok: false,
      reason: 'basket leg 2 has an invalid symbol',
    });
  });
});
