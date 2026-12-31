# Setova Trust Boundary

This repository contains Setova's **verifiable non-custodial trust boundary** — the smart contracts, deterministic policy bounds, and zero-backend recovery scripts that prove how user funds are constrained on-chain and how balances can be recovered without Setova's servers.

Setova's proprietary AI runtime, workflow orchestration, market data, and web application remain private. Nothing in this repository requires Setova's backend to verify, build, test, or recover funds.

---

## Custody & Control Summary

| Component | Custody Model | Upgradeability / Admin |
|---|---|---|
| **User Smart Accounts (Kernel v3.1 / ERC-4337 v0.7)** | Self-custodial. Owner key controls the account directly via EntryPoint `0x0000000071727De22E5E9d8BAf0edAc6f37da032`. | No Setova admin key. Users can sweep balances or uninstall session keys directly using a public RPC. |
| **AutoBuy / Session-Key Guardrail (`DcaSpendGrantHook`)** | Delegated execution bounded by user-signed `grantId` spend caps, cooldowns, and window budgets. Cannot transfer funds outside grant bounds. | **UUPS upgradeable behind `DcaHookProxy`.** Current owner is a single deployer EOA (`0x1487eB5aED25466f9bb9dd59e45Aee7f7e6A3FD7`). Owner can add/remove global swap venues, bridge out-tokens, and authorize UUPS upgrades, but cannot extract user funds directly. Moving ownership to a Safe multisig + timelock is planned. |
| **Launchpad V3.1 (`LaunchCoordinatorV3` & `CreatorFeeHookV3`)** | Immutable Uniswap V4 launch coordinator with locked pool liquidity and deterministic creator fee splits. | **Fully immutable.** No proxy, no owner, no pause switch, no admin key. |
| **Zero-Backend Recovery (`recovery/`)** | Pure client/Node scripts talking directly to public RPCs and Hyperliquid's public API. | No backend dependency. |

> **Note on storage slot hash in `HookOwnable.sol`:** `_OWNER_SLOT` is a fixed ERC-7201-style namespaced slot (`0x0df8b27ddf0769f310cb6ec176d79de476dbc783d22e9730b38db39a41c8bd87`) retained from the contract's original deployment so UUPS upgrades never collide with storage. Changing it would break upgrade safety, so `HookOwnable.sol` is preserved byte-for-byte to match verified explorer bytecode.

---

## Live Deployed Contracts

### 1. Launchpad V3.1 — Immutable (Stage A)

See [`contracts/launchpad-v4/deployments.json`](./contracts/launchpad-v4/deployments.json) for full metadata including code hashes and retired V3.0 read-only addresses.

| Network | Chain ID | `LaunchCoordinatorV3` | Explorer Verification |
|---|---|---|---|
| Base | 8453 | [`0x184D8dE5Fde62f478630CA18f6E077C21a29c878`](https://basescan.org/address/0x184D8dE5Fde62f478630CA18f6E077C21a29c878) | BaseScan: **Verified** |
| Arbitrum One | 42161 | [`0x99Ec053568c708c4EE46e681f1be85E632E88e15`](https://arbiscan.io/address/0x99Ec053568c708c4EE46e681f1be85E632E88e15) | Arbiscan: **Verified** |
| BNB Chain | 56 | [`0x99Ec053568c708c4EE46e681f1be85E632E88e15`](https://bscscan.com/address/0x99Ec053568c708c4EE46e681f1be85E632E88e15) | BscScan: **Verified** |
| Robinhood Chain | 4663 | [`0x00C3B7ba21F8DA4E41CF692BAc40aa928a53d0e0`](https://robinhoodchain.blockscout.com/address/0x00C3B7ba21F8DA4E41CF692BAc40aa928a53d0e0) | Blockscout: manual upload pending |

Stage B/C prototype contracts (`BuybackVestingVaultV3`, `HolderFeeEscrowV3`, `HolderTimeTokenV3`) are **not deployed** and are intentionally excluded from this release.

### 2. ZeroDev DCA Guardrail (`DcaHookProxy` + `DcaSpendGrantHook`)

See [`contracts/zerodev-dca/deployments.json`](./contracts/zerodev-dca/deployments.json).

| Network | Chain ID | Proxy (`DcaHookProxy`) | Implementation (`DcaSpendGrantHook`) | Owner | Explorer Verification |
|---|---|---|---|---|---|
| Base | 8453 | [`0xedF4B23B458d7bc4a15d52d554257fAf4948d21B`](https://basescan.org/address/0xedF4B23B458d7bc4a15d52d554257fAf4948d21B) | [`0x702cF0b8d4E1D03494a00d776E6cD7b629DbBd79`](https://basescan.org/address/0x702cF0b8d4E1D03494a00d776E6cD7b629DbBd79) | `0x1487…3FD7` | Proxy: **Verified** · Impl: submitted/pending |
| Arbitrum One | 42161 | [`0xedF4B23B458d7bc4a15d52d554257fAf4948d21B`](https://arbiscan.io/address/0xedF4B23B458d7bc4a15d52d554257fAf4948d21B) | [`0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF`](https://arbiscan.io/address/0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF) | `0x1487…3FD7` | Proxy: **Verified** · Impl: bytecode matched locally |
| BNB Chain | 56 | [`0xedF4B23B458d7bc4a15d52d554257fAf4948d21B`](https://bscscan.com/address/0xedF4B23B458d7bc4a15d52d554257fAf4948d21B) | [`0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF`](https://bscscan.com/address/0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF) | `0x1487…3FD7` | Proxy: **Verified** · Impl: **Verified** |
| Robinhood Chain | 4663 | [`0xedF4B23B458d7bc4a15d52d554257fAf4948d21B`](https://robinhoodchain.blockscout.com/address/0xedF4B23B458d7bc4a15d52d554257fAf4948d21B) | [`0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF`](https://robinhoodchain.blockscout.com/address/0x39f8379Cc45524297C1609e6Cd9fD3EA6EdD97AF) | `0x1487…3FD7` | Blockscout: manual upload pending (identical bytecode to BNB) |

> Base includes the `MODE_CCTP_SOLANA` and `MODE_SELL` upgrades; BNB and Robinhood currently run the prior implementation (`0x39f8…97AF`).

---

## Repository Layout

```text
contracts/
  zerodev-dca/      ERC-7579 session-key guardrail contracts, tests, vendored Kernel lib, deployments.json
  launchpad-v4/     Stage A immutable Uniswap V4 launchpad contracts, tests, deploy script, deployments.json
policy/             Pure TypeScript DCA policy schemas, spend-window sizing, corridor math, and unit tests
recovery/           Zero-backend emergency balance scanner & sweeper (EVM EOA, Kernel v3.1, Hyperliquid)
```

---

## Reproducible Build & Test

Requires [Foundry](https://getfoundry.sh/) (`forge 1.3.5+`) and Node.js `>= 22`.

```bash
# 1. Launchpad V3.1 (Stage A immutable contracts)
cd contracts/launchpad-v4
npm ci --ignore-scripts
forge test --no-match-path '*Fork*'

# 2. ZeroDev DCA Guardrail contracts (lib/kernel is vendored for reproducibility)
cd ../zerodev-dca
forge test --no-match-path '*Fork*'

# 3. Pure DCA policy modules
cd ../../policy
npm install
npx tsc --noEmit
npx tsx --test src/*.test.ts

# 4. Zero-backend recovery TypeScript type-check
cd ../recovery
npm install
npx tsc --noEmit
```

---

## Zero-Backend Emergency Recovery

If Setova's web app or backend is ever unreachable, you can recover funds using only your exported owner key and a public RPC:

1. **Scan balances** across Base, Arbitrum, BNB Chain, Robinhood Chain, and Hyperliquid using `scanEmergencyBalances` in `recovery/src/zero-backend-recovery.ts`.
2. **Verify Kernel ownership** on-chain via `deriveAndVerifyKernelAccount` (reads `ecdsaValidatorStorage(account)` on ECDSA validator `0x845ADb2C711129d4f3966735eD98a9F09fC4cE57`).
3. **Sweep smart-account funds** directly via `EntryPoint.handleOps` (no bundler or paymaster needed) using `sweepKernelBalanceDirectOrSponsored({ signer: { kind: 'privateKey', privateKey }, ... })`, paying gas from your EOA.
4. **Sweep EOA funds** via `sweepEoaBalanceZeroBackend`.
5. **Withdraw Hyperliquid margin** directly to Arbitrum via `withdrawHyperliquidDirectToArbitrum` (signs EIP-712 `withdraw3` and posts straight to `https://api.hyperliquid.xyz/exchange`).

> Never paste your private key into any website you do not control. Run recovery locally from a machine you trust.

---

## License

MIT — see [`LICENSE`](./LICENSE). Third-party libraries vendored under `contracts/zerodev-dca/lib/kernel/` retain their own upstream MIT licenses.
