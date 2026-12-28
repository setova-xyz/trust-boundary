import {
  deriveAndVerifyKernelAccount,
  ECDSA_VALIDATOR_V07,
  ENTRY_POINT_V07,
  parseRecoverPrivateKeyAccount,
  RECOVERY_CHAINS,
  signTypedDataWithPrivateKey,
  sweepEoaBalanceZeroBackend,
  sweepKernelBalanceDirectOrSponsored,
  type DerivedKernelVerification,
  type EmergencyEvmSigner,
  type RecoveryChainKey,
} from './emergency-recovery';

export {
  deriveAndVerifyKernelAccount,
  ECDSA_VALIDATOR_V07,
  ENTRY_POINT_V07,
  parseRecoverPrivateKeyAccount,
  RECOVERY_CHAINS,
  signTypedDataWithPrivateKey,
  sweepEoaBalanceZeroBackend,
  sweepKernelBalanceDirectOrSponsored,
  type DerivedKernelVerification,
  type EmergencyEvmSigner,
  type RecoveryChainKey,
};

const ADDRESS_RE = /^0x[0-9a-fA-F]{40}$/;
const BALANCE_OF_SELECTOR = '0x70a08231';
const ZERO_ADDRESS = '0x0000000000000000000000000000000000000000' as const;

export interface EmergencyBalanceItem {
  chainKey: RecoveryChainKey;
  chainLabel: string;
  chainId: number;
  holderKind: 'kernel' | 'eoa';
  holderAddress: string;
  symbol: string;
  tokenAddress: `0x${string}` | null;
  decimals: number;
  balanceUnits: bigint;
  formatted: string;
}

export interface EmergencyScanResult {
  evmBalances: EmergencyBalanceItem[];
  hyperliquidWithdrawableUsd: string | null;
  hyperliquidAccountValueUsd: string | null;
}

function formatUnitsReadable(units: bigint, decimals: number): string {
  const base = 10n ** BigInt(decimals);
  const whole = units / base;
  const frac = units % base;
  const displayDecimals = decimals <= 6 ? decimals : 6;
  const fracStr = frac
    .toString()
    .padStart(decimals, '0')
    .slice(0, displayDecimals)
    .replace(/0+$/, '');
  return fracStr ? `${whole}.${fracStr}` : whole.toString();
}

async function rpcRead(
  rpcUrl: string,
  method: string,
  params: unknown[],
  fetcher: typeof fetch,
): Promise<string | null> {
  try {
    const res = await fetcher(rpcUrl, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ id: 1, jsonrpc: '2.0', method, params }),
    });
    if (!res.ok) return null;
    const json = (await res.json()) as { result?: unknown; error?: unknown };
    if (json.error || typeof json.result !== 'string') return null;
    return json.result;
  } catch {
    return null;
  }
}

function hexToBigInt(raw: string | null): bigint {
  if (!raw || raw === '0x') return 0n;
  try {
    return BigInt(raw);
  } catch {
    return 0n;
  }
}

export async function scanEmergencyBalances(input: {
  ownerAddress: string;
  kernelAddressByChain?: Partial<Record<RecoveryChainKey, string>>;
  customRpcs?: Partial<Record<RecoveryChainKey, string>>;
  fetcher?: typeof fetch;
}): Promise<EmergencyScanResult> {
  const owner = input.ownerAddress.trim();
  if (!ADDRESS_RE.test(owner)) {
    throw new Error('Invalid owner address');
  }
  const fetcher = input.fetcher ?? globalThis.fetch;
  const evmBalances: EmergencyBalanceItem[] = [];

  const chainKeys = Object.keys(RECOVERY_CHAINS) as RecoveryChainKey[];
  await Promise.all(
    chainKeys.map(async (chainKey) => {
      const spec = RECOVERY_CHAINS[chainKey];
      const rpcUrl = input.customRpcs?.[chainKey]?.trim() || spec.publicRpcUrl;
      const kernelAddress = input.kernelAddressByChain?.[chainKey];
      const holders: Array<{ kind: 'kernel' | 'eoa'; address: string }> = [
        ...(kernelAddress && ADDRESS_RE.test(kernelAddress)
          ? [{ kind: 'kernel' as const, address: kernelAddress }]
          : []),
        { kind: 'eoa' as const, address: owner },
      ];

      await Promise.all(
        holders.map(async (holder) => {
          const nativeHex = await rpcRead(
            rpcUrl,
            'eth_getBalance',
            [holder.address, 'latest'],
            fetcher,
          );
          const nativeBal = hexToBigInt(nativeHex);
          if (nativeBal > 0n) {
            evmBalances.push({
              chainKey,
              chainLabel: spec.label,
              chainId: spec.chain.id,
              holderKind: holder.kind,
              holderAddress: holder.address,
              symbol: spec.nativeSymbol,
              tokenAddress: null,
              decimals: 18,
              balanceUnits: nativeBal,
              formatted: formatUnitsReadable(nativeBal, 18),
            });
          }

          await Promise.all(
            spec.tokens.map(async (token) => {
              if (!token.address) return;
              const callData = `${BALANCE_OF_SELECTOR}${holder.address
                .toLowerCase()
                .replace(/^0x/, '')
                .padStart(64, '0')}`;
              const rawHex = await rpcRead(
                rpcUrl,
                'eth_call',
                [{ to: token.address, data: callData }, 'latest'],
                fetcher,
              );
              const bal = hexToBigInt(rawHex);
              if (bal > 0n) {
                evmBalances.push({
                  chainKey,
                  chainLabel: spec.label,
                  chainId: spec.chain.id,
                  holderKind: holder.kind,
                  holderAddress: holder.address,
                  symbol: token.symbol,
                  tokenAddress: token.address,
                  decimals: token.decimals,
                  balanceUnits: bal,
                  formatted: formatUnitsReadable(bal, token.decimals),
                });
              }
            }),
          );
        }),
      );
    }),
  );

  let hyperliquidWithdrawableUsd: string | null = null;
  let hyperliquidAccountValueUsd: string | null = null;
  try {
    const hlRes = await fetcher('https://api.hyperliquid.xyz/info', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ type: 'clearinghouseState', user: owner }),
    });
    if (hlRes.ok) {
      const json = (await hlRes.json()) as {
        withdrawable?: unknown;
        marginSummary?: { accountValue?: unknown };
      };
      if (typeof json.withdrawable === 'string') {
        hyperliquidWithdrawableUsd = json.withdrawable;
      }
      if (typeof json.marginSummary?.accountValue === 'string') {
        hyperliquidAccountValueUsd = json.marginSummary.accountValue;
      }
    }
  } catch {
    // Non-fatal: Hyperliquid scan unavailable
  }

  return {
    evmBalances,
    hyperliquidWithdrawableUsd,
    hyperliquidAccountValueUsd,
  };
}

export function buildHyperliquidWithdrawPayload(input: {
  destinationAddress: string;
  amountUsd: string;
  nonce?: number;
  network?: 'mainnet' | 'testnet';
}) {
  const destination = input.destinationAddress.trim();
  if (!ADDRESS_RE.test(destination)) {
    throw new Error('Invalid Hyperliquid withdrawal destination address');
  }
  const amount = input.amountUsd.trim();
  if (!/^(0|[1-9]\d*)(\.\d{1,6})?$/.test(amount) || Number(amount) <= 0) {
    throw new Error('Withdrawal amount must be a positive USD decimal (up to 6 decimal places)');
  }
  const network = input.network ?? 'mainnet';
  const time = input.nonce ?? Date.now();
  const action = {
    type: 'withdraw3' as const,
    hyperliquidChain: network === 'mainnet' ? 'Mainnet' : 'Testnet',
    signatureChainId: '0x66eee',
    destination: destination.toLowerCase(),
    amount,
    time,
  };
  const typedData = {
    domain: {
      name: 'HyperliquidSignTransaction',
      version: '1',
      chainId: 421614,
      verifyingContract: ZERO_ADDRESS,
    },
    types: {
      'HyperliquidTransaction:Withdraw': [
        { name: 'hyperliquidChain', type: 'string' },
        { name: 'destination', type: 'string' },
        { name: 'amount', type: 'string' },
        { name: 'time', type: 'uint64' },
      ],
    },
    primaryType: 'HyperliquidTransaction:Withdraw' as const,
    message: action,
  };
  return { action, typedData };
}

export function parseHexSignatureRsv(signature: string): {
  r: `0x${string}`;
  s: `0x${string}`;
  v: 27 | 28;
} {
  const clean = signature.trim();
  if (!/^0x[0-9a-fA-F]{130}$/.test(clean)) {
    throw new Error('Expected 65-byte hex ECDSA signature');
  }
  const r = `0x${clean.slice(2, 66)}` as `0x${string}`;
  const s = `0x${clean.slice(66, 130)}` as `0x${string}`;
  const rawV = Number.parseInt(clean.slice(130, 132), 16);
  const v = rawV === 0 || rawV === 27 ? 27 : rawV === 1 || rawV === 28 ? 28 : null;
  if (v === null) {
    throw new Error(`Invalid ECDSA recovery byte: ${rawV}`);
  }
  return { r, s, v };
}

export async function withdrawHyperliquidDirectToArbitrum(input: {
  destinationAddress: string;
  amountUsd: string;
  signTypedData: (typedData: ReturnType<typeof buildHyperliquidWithdrawPayload>['typedData']) => Promise<string>;
  network?: 'mainnet' | 'testnet';
  nonce?: number;
  fetcher?: typeof fetch;
}): Promise<{ status: string; response: unknown }> {
  const { action, typedData } = buildHyperliquidWithdrawPayload({
    destinationAddress: input.destinationAddress,
    amountUsd: input.amountUsd,
    ...(input.nonce !== undefined ? { nonce: input.nonce } : {}),
    ...(input.network !== undefined ? { network: input.network } : {}),
  });
  const sigHex = await input.signTypedData(typedData);
  const signature = parseHexSignatureRsv(sigHex);
  const endpoint =
    (input.network ?? 'mainnet') === 'testnet'
      ? 'https://api.hyperliquid-testnet.xyz/exchange'
      : 'https://api.hyperliquid.xyz/exchange';
  const fetcher = input.fetcher ?? globalThis.fetch;
  const res = await fetcher(endpoint, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      action,
      nonce: action.time,
      signature,
    }),
  });
  const payload = (await res.json().catch(() => null)) as { status?: string; response?: unknown } | null;
  if (!res.ok || payload?.status === 'err') {
    throw new Error(
      typeof payload?.response === 'string'
        ? payload.response
        : 'Hyperliquid withdrawal request was rejected',
    );
  }
  return {
    status: payload?.status ?? 'ok',
    response: payload?.response ?? payload,
  };
}
