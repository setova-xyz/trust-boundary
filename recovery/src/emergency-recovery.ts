import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeFunctionData,
  erc20Abi,
  getAddress,
  http,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
} from 'viem';
import {
  entryPoint07Abi,
  entryPoint07Address,
  toPackedUserOperation,
} from 'viem/account-abstraction';
import { privateKeyToAccount } from 'viem/accounts';
import { arbitrum, base, bsc } from 'viem/chains';
import { createPimlicoClient } from 'permissionless/clients/pimlico';
import { signerToEcdsaValidator } from '@zerodev/ecdsa-validator';
import {
  addressToEmptyAccount,
  createKernelAccount,
  createKernelAccountClient,
} from '@zerodev/sdk';
import { getEntryPoint, KERNEL_V3_1 } from '@zerodev/sdk/constants';
export const robinhoodChain = defineChain({
  id: 4663,
  name: 'Robinhood Chain',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: ['https://rpc.mainnet.chain.robinhood.com'] } },
});

export type RecoveryChainKey = 'base' | 'arbitrum' | 'bnb' | 'robinhood';

export const ENTRY_POINT_V07: Address = entryPoint07Address;
export const ECDSA_VALIDATOR_V07: Address = '0x845ADb2C711129d4f3966735eD98a9F09fC4cE57';

const ECDSA_VALIDATOR_STORAGE_ABI = [
  {
    type: 'function',
    name: 'ecdsaValidatorStorage',
    stateMutability: 'view',
    inputs: [{ name: 'account', type: 'address' }],
    outputs: [{ name: 'owner', type: 'address' }],
  },
] as const;

export interface RecoveryTokenSpec {
  symbol: string;
  address: Address | null;
  decimals: number;
}

export interface RecoveryChainConfig {
  key: RecoveryChainKey;
  label: string;
  chain: Chain;
  publicRpcUrl: string;
  nativeSymbol: string;
  tokens: readonly RecoveryTokenSpec[];
}

export const RECOVERY_CHAINS: Record<RecoveryChainKey, RecoveryChainConfig> = {
  base: {
    key: 'base',
    label: 'Base',
    chain: base,
    publicRpcUrl: 'https://base-rpc.publicnode.com',
    nativeSymbol: 'ETH',
    tokens: [
      { symbol: 'USDC', address: '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913', decimals: 6 },
      { symbol: 'BTC (cbBTC)', address: '0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf', decimals: 8 },
      { symbol: 'WETH', address: '0x4200000000000000000000000000000000000006', decimals: 18 },
    ],
  },
  arbitrum: {
    key: 'arbitrum',
    label: 'Arbitrum',
    chain: arbitrum,
    publicRpcUrl: 'https://arbitrum-one-rpc.publicnode.com',
    nativeSymbol: 'ETH',
    tokens: [
      { symbol: 'USDC', address: '0xaf88d065e77c8cC2239327C5EDb3A432268e5831', decimals: 6 },
      { symbol: 'WETH', address: '0x82aF49447D8a07e3bd95BD0d56f35241523fBab1', decimals: 18 },
    ],
  },
  bnb: {
    key: 'bnb',
    label: 'BNB Chain',
    chain: bsc,
    publicRpcUrl: 'https://bsc-rpc.publicnode.com',
    nativeSymbol: 'BNB',
    tokens: [
      { symbol: 'USDC', address: '0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d', decimals: 18 },
      { symbol: 'DOGE', address: '0xba2ae424d960c26247dd6c32edc70b295c744c43', decimals: 8 },
      { symbol: 'SOL', address: '0x570a5d26f7765ecb712c0924e4de545b89fd43df', decimals: 18 },
      { symbol: 'XAUT', address: '0x21caef8a43163eea865baee23b9c2e327696a3bf', decimals: 6 },
    ],
  },
  robinhood: {
    key: 'robinhood',
    label: 'Robinhood Chain',
    chain: robinhoodChain,
    publicRpcUrl: 'https://rpc.mainnet.chain.robinhood.com',
    nativeSymbol: 'ETH',
    tokens: [
      { symbol: 'USDG', address: '0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168', decimals: 6 },
      { symbol: 'NVDA', address: '0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC', decimals: 18 },
      { symbol: 'TSLA', address: '0x322F0929c4625eD5bAd873c95208D54E1c003b2d', decimals: 18 },
      { symbol: 'AAPL', address: '0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9', decimals: 18 },
      { symbol: 'SPY', address: '0x117cc2133c37B721F49dE2A7a74833232B3B4C0C', decimals: 18 },
    ],
  },
};

export interface DerivedKernelVerification {
  chainKey: RecoveryChainKey;
  chainId: number;
  kernelAccountAddress: Address;
  deployed: boolean;
  onchainOwner: Address | null;
  ownerVerified: boolean;
}

export function normalizePrivateKeyHex(raw: string): Hex {
  const trimmed = raw.trim();
  const hex = trimmed.startsWith('0x') ? trimmed : `0x${trimmed}`;
  if (!/^0x[0-9a-fA-F]{64}$/.test(hex)) {
    throw new Error('Private key must be a 32-byte (64-char hex) key');
  }
  return hex as Hex;
}

export function parseRecoverPrivateKeyAccount(rawPrivateKey: string) {
  const pk = normalizePrivateKeyHex(rawPrivateKey);
  return privateKeyToAccount(pk);
}

export async function signTypedDataWithPrivateKey(
  rawPrivateKey: string,
  typedData: {
    domain: Record<string, unknown>;
    types: Record<string, readonly { name: string; type: string }[]>;
    primaryType: string;
    message: Record<string, unknown>;
  },
): Promise<Hex> {
  const account = parseRecoverPrivateKeyAccount(rawPrivateKey);
  return account.signTypedData(typedData as Parameters<typeof account.signTypedData>[0]);
}

export async function sweepEoaBalanceZeroBackend(input: {
  signer: EmergencyEvmSigner;
  chainKey: RecoveryChainKey;
  tokenAddress: string | null;
  amountUnits: bigint;
  destinationAddress: string;
  rpcUrl?: string;
}): Promise<{ txHash: Hex }> {
  const spec = RECOVERY_CHAINS[input.chainKey];
  const rpcUrl = input.rpcUrl?.trim() || spec.publicRpcUrl;
  const publicClient = buildRecoveryPublicClient(input.chainKey, rpcUrl);
  const destination = getAddress(input.destinationAddress.trim());
  const token = input.tokenAddress ? getAddress(input.tokenAddress.trim()) : null;
  const call = buildTransferCall(destination, token, input.amountUnits);

  if (input.signer.kind === 'privateKey') {
    const account = parseRecoverPrivateKeyAccount(input.signer.privateKey);
    const walletClient = createWalletClient({
      account,
      chain: spec.chain,
      transport: http(rpcUrl),
    });
    const txHash = await walletClient.sendTransaction({
      to: call.to,
      data: call.data,
      value: call.value,
    });
    const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });
    if (receipt.status !== 'success') {
      throw new Error('EOA sweep transaction reverted on-chain');
    }
    return { txHash };
  }

  const { hash: txHash } = await input.signer.sendEoaTx({
    ...call,
    chainId: spec.chain.id,
  });
  const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });
  if (receipt.status !== 'success') {
    throw new Error('EOA sweep transaction reverted on-chain');
  }
  return { txHash };
}

export function buildRecoveryPublicClient(
  chainKey: RecoveryChainKey,
  customRpcUrl?: string,
): PublicClient {
  const spec = RECOVERY_CHAINS[chainKey];
  const rpcUrl = customRpcUrl?.trim() || spec.publicRpcUrl;
  return createPublicClient({
    chain: spec.chain,
    transport: http(rpcUrl),
  });
}

export async function deriveAndVerifyKernelAccount(input: {
  ownerAddress: string;
  chainKey: RecoveryChainKey;
  rpcUrl?: string;
}): Promise<DerivedKernelVerification> {
  const spec = RECOVERY_CHAINS[input.chainKey];
  const owner = getAddress(input.ownerAddress.trim());
  const publicClient = buildRecoveryPublicClient(input.chainKey, input.rpcUrl);
  const entryPoint = getEntryPoint('0.7');
  const sudoValidator = await signerToEcdsaValidator(publicClient, {
    signer: addressToEmptyAccount(owner),
    entryPoint,
    kernelVersion: KERNEL_V3_1,
  });
  const sudoAccount = await createKernelAccount(publicClient, {
    entryPoint,
    kernelVersion: KERNEL_V3_1,
    plugins: { sudo: sudoValidator },
  });

  const code = await publicClient.getCode({ address: sudoAccount.address });
  const deployed = Boolean(code && code !== '0x');
  let onchainOwner: Address | null = null;
  let ownerVerified = false;

  if (deployed) {
    const stored = await publicClient.readContract({
      address: ECDSA_VALIDATOR_V07,
      abi: ECDSA_VALIDATOR_STORAGE_ABI,
      functionName: 'ecdsaValidatorStorage',
      args: [sudoAccount.address],
    });
    onchainOwner = getAddress(stored);
    ownerVerified = onchainOwner.toLowerCase() === owner.toLowerCase();
  }

  return {
    chainKey: input.chainKey,
    chainId: spec.chain.id,
    kernelAccountAddress: sudoAccount.address,
    deployed,
    onchainOwner,
    ownerVerified,
  };
}

export type EmergencyEvmSigner =
  | {
      kind: 'privateKey';
      privateKey: string;
    }
  | {
      kind: 'custom';
      account: ReturnType<typeof privateKeyToAccount>;
      sendEoaTx: (tx: {
        to: Address;
        data: Hex;
        value: bigint;
        chainId: number;
      }) => Promise<{ hash: Hex }>;
    };

export function buildTransferCall(
  destinationAddress: Address,
  tokenAddress: Address | null,
  amountUnits: bigint,
): { to: Address; value: bigint; data: Hex } {
  const recipient = getAddress(destinationAddress);
  if (amountUnits <= 0n) {
    throw new Error('Transfer amount must be positive');
  }
  if (tokenAddress === null) {
    return { to: recipient, value: amountUnits, data: '0x' };
  }
  return {
    to: getAddress(tokenAddress),
    value: 0n,
    data: encodeFunctionData({
      abi: erc20Abi,
      functionName: 'transfer',
      args: [recipient, amountUnits],
    }),
  };
}

export async function encodeDirectHandleOpsTransaction(input: {
  account: Awaited<ReturnType<typeof createKernelAccount>>;
  calls: { to: Address; value: bigint; data: Hex }[];
  beneficiary: Address;
}): Promise<{ to: Address; value: bigint; data: Hex }> {
  const callData = await input.account.encodeCalls(input.calls);
  const nonce = await input.account.getNonce();
  const { factory, factoryData } = await input.account.getFactoryArgs();
  const unsignedOp = {
    sender: input.account.address,
    nonce,
    ...(factory && factoryData ? { factory, factoryData } : {}),
    callData,
    callGasLimit: 300_000n,
    verificationGasLimit: factory ? 650_000n : 250_000n,
    preVerificationGas: 0n,
    maxFeePerGas: 0n,
    maxPriorityFeePerGas: 0n,
  };
  const signature = await input.account.signUserOperation(
    unsignedOp as Parameters<typeof input.account.signUserOperation>[0],
  );
  const packed = toPackedUserOperation({
    ...unsignedOp,
    signature,
  });
  const data = encodeFunctionData({
    abi: entryPoint07Abi,
    functionName: 'handleOps',
    args: [[packed], getAddress(input.beneficiary)],
  });
  return {
    to: ENTRY_POINT_V07,
    value: 0n,
    data,
  };
}

export async function sweepKernelBalanceDirectOrSponsored(input: {
  signer: EmergencyEvmSigner;
  chainKey: RecoveryChainKey;
  tokenAddress: string | null;
  amountUnits: bigint;
  destinationAddress: string;
  rpcUrl?: string | undefined;
  pimlicoApiKey?: string | undefined;
  pimlicoSponsorshipPolicyId?: string | undefined;
  kernelAddressOverride?: string | undefined;
}): Promise<{
  mode: 'sponsored' | 'direct-eoa';
  txHash: Hex;
  userOpHash?: Hex;
}> {
  const spec = RECOVERY_CHAINS[input.chainKey];
  const rpcUrl = input.rpcUrl?.trim() || spec.publicRpcUrl;
  const publicClient = buildRecoveryPublicClient(input.chainKey, rpcUrl);
  const entryPoint = getEntryPoint('0.7');
  const destination = getAddress(input.destinationAddress.trim());
  const token = input.tokenAddress ? getAddress(input.tokenAddress.trim()) : null;
  const calls = [buildTransferCall(destination, token, input.amountUnits)];

  const rawAccount =
    input.signer.kind === 'privateKey'
      ? parseRecoverPrivateKeyAccount(input.signer.privateKey)
      : null;

  const ownerSigner =
    input.signer.kind === 'privateKey'
      ? rawAccount!
      : input.signer.account;

  const sudoValidator = await signerToEcdsaValidator(publicClient, {
    signer: ownerSigner,
    entryPoint,
    kernelVersion: KERNEL_V3_1,
  });
  const account = await createKernelAccount(publicClient, {
    entryPoint,
    kernelVersion: KERNEL_V3_1,
    ...(input.kernelAddressOverride
      ? { address: getAddress(input.kernelAddressOverride.trim()) }
      : {}),
    plugins: { sudo: sudoValidator },
  });

  const pimlicoKey = input.pimlicoApiKey?.trim();
  if (pimlicoKey) {
    const pimlicoUrl = `https://api.pimlico.io/v2/${spec.chain.id}/rpc?apikey=${encodeURIComponent(pimlicoKey)}`;
    const pimlico = createPimlicoClient({
      chain: spec.chain,
      transport: http(pimlicoUrl),
      entryPoint: { address: ENTRY_POINT_V07, version: '0.7' },
    });
    const policyId = input.pimlicoSponsorshipPolicyId?.trim();
    const client = createKernelAccountClient({
      account,
      chain: spec.chain,
      bundlerTransport: http(pimlicoUrl),
      client: publicClient,
      paymaster: pimlico,
      ...(policyId ? { paymasterContext: { sponsorshipPolicyId: policyId } } : {}),
      userOperation: {
        estimateFeesPerGas: async () => (await pimlico.getUserOperationGasPrice()).fast,
      },
    });
    const userOpHash = await client.sendUserOperation({ calls });
    const receipt = await client.waitForUserOperationReceipt({ hash: userOpHash });
    if (!receipt.success) {
      throw new Error(receipt.reason || 'Sponsored UserOp reverted on-chain');
    }
    return {
      mode: 'sponsored',
      txHash: receipt.receipt.transactionHash,
      userOpHash,
    };
  }

  const handleOpsTx = await encodeDirectHandleOpsTransaction({
    account,
    calls,
    beneficiary: getAddress(ownerSigner.address),
  });

  if (input.signer.kind === 'privateKey') {
    const walletClient = createWalletClient({
      account: rawAccount!,
      chain: spec.chain,
      transport: http(rpcUrl),
    });
    const txHash = await walletClient.sendTransaction({
      to: handleOpsTx.to,
      data: handleOpsTx.data,
      value: handleOpsTx.value,
    });
    const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });
    if (receipt.status !== 'success') {
      throw new Error('EntryPoint handleOps transaction reverted on-chain');
    }
    return { mode: 'direct-eoa', txHash };
  }

  const { hash: txHash } = await input.signer.sendEoaTx({
    ...handleOpsTx,
    chainId: spec.chain.id,
  });
  const receipt = await publicClient.waitForTransactionReceipt({ hash: txHash });
  if (receipt.status !== 'success') {
    throw new Error('EntryPoint handleOps transaction reverted on-chain');
  }
  return { mode: 'direct-eoa', txHash };
}
