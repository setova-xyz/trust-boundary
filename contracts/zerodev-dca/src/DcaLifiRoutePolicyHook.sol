// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHook} from "kernel/src/interfaces/IERC7579Modules.sol";
import {MODULE_TYPE_HOOK} from "kernel/src/types/Constants.sol";

import {UUPSUpgradeable} from "solady/utils/UUPSUpgradeable.sol";

import {HookOwnable} from "./lib/HookOwnable.sol";
import {SpendIntervalCap} from "./modules/SpendIntervalCap.sol";
import {LifiSwapModule} from "./modules/LifiSwapModule.sol";
import {AcrossRouteModule} from "./modules/AcrossRouteModule.sol";
import {RobinhoodIntentsModule} from "./modules/RobinhoodIntentsModule.sol";

interface IDcaLifiRoutePolicyOracle {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title DcaLifiRoutePolicyHook
/// @notice ERC-7579 execution hook that bounds a DCA session key to a pre-registered
///         route. `preCheck` decodes the LI.FI/Across/Relay/Intent calldata the key is
///         about to execute and validates it against a `DcaRoutePolicy`: recipient,
///         chain, source token, exact spend, cooldown, spend-per-interval budget, and
///         approval bound are always enforced on-chain; the destination token + oracle
///         fair-value floor are enforced on-chain only for routes that carry them
///         (Across), and deferred to an off-chain verifier for bounds-only intent
///         bridges (destinationToken == 0 sentinel — Relay, Robinhood leg 2).
///
///         The per-bridge decoders and the time/spend accounting live in inherited
///         modules; this contract owns policy state, the selector dispatch, route
///         validation, and the oracle floor.
///
///         UPGRADEABILITY (UUPS): deployed behind an ERC-1967 proxy so the decoder set can
///         track upstream LI.FI ABI changes (e.g. the Intents escrow V1->V2 migration)
///         WITHOUT a new hook address and WITHOUT re-granting every account. Only `owner`
///         (set once at `initialize`, intended to be a multisig/timelock) may authorise an
///         upgrade. Per-account guardrail state (policies, spend windows, allowlists) lives
///         in the proxy and survives upgrades. This moves the non-custody trust boundary:
///         the upgrade key can change how the guardrail decodes — see the decision record
///         `docs/decisions/2026-07-10-dca-guardrail-upgradeable.md`. Route policies remain
///         keyed by `routeKeyFor` (selector-independent), so a decoder upgrade never
///         redirects funds; it can only make new calldata shapes decodable against the
///         user's already-pinned recipient/token/amount.
contract DcaLifiRoutePolicyHook is
    IHook,
    SpendIntervalCap,
    LifiSwapModule,
    AcrossRouteModule,
    RobinhoodIntentsModule,
    UUPSUpgradeable,
    HookOwnable
{
    bytes4 private constant KERNEL_EXECUTE_SELECTOR = bytes4(keccak256("execute(address,uint256,bytes,uint8)"));
    bytes4 private constant KERNEL_EXECUTE_USER_OP_SELECTOR = bytes4(keccak256("executeUserOp(bytes32,bytes)"));
    bytes4 private constant ERC7579_EXECUTE_SELECTOR = bytes4(keccak256("execute(bytes32,bytes)"));
    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant ERC20_APPROVE_SELECTOR = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant ERC20_TRANSFER_SELECTOR = bytes4(keccak256("transfer(address,uint256)"));

    /// @notice Per-account platform-fee bound. When set, `preCheck` permits ONE extra
    ///         `sourceToken.transfer(recipient, amount)` call (amount <= maxUnits, value 0)
    ///         in the route batch — the 0.20% DCA margin. Unset ⇒ no fee call is allowed
    ///         and the batch stays capped at [approve, route].
    struct DcaFeeConfig {
        address recipient;
        uint256 maxUnits;
    }

    mapping(address kernelAccount => mapping(address lifiTarget => bool allowed)) public allowedLifiTargets;
    mapping(address kernelAccount => mapping(bytes32 routeKey => DcaRoutePolicy policy)) public routePolicies;
    mapping(address kernelAccount => DcaFeeConfig config) public dcaFeeConfig;

    /// @notice Global (owner-set, NOT per-account) allowlist of fee-transfer recipients,
    ///         each with a bps ceiling. When `> 0`, `preCheck` permits ONE extra
    ///         `sourceToken.transfer(recipient, amount)` where `amount <= route.amountIn *
    ///         maxBps / 10000` — on top of the per-account `dcaFeeConfig` transfer, so a
    ///         batch can split the skim across two wallets (e.g. gas → paymaster collector
    ///         via `dcaFeeConfig`, margin → treasury via this global slot). Global by
    ///         design: set once by the upgrade owner, applies to every account, so routing
    ///         the margin to a new treasury needs NO per-grant migration. `0` ⇒ not allowed.
    ///         APPENDED IN UPGRADE — keep at the end of storage (UUPS layout).
    mapping(address recipient => uint16 maxBps) public globalFeeRecipientMaxBps;

    /// @notice Destination chains where the STATIC `policy.minAmountOut` floor is ignored.
    /// @dev    `policy.minAmountOut` is an absolute destination-token QUANTITY frozen at
    ///         grant time. That is a sound, non-decaying bound only for a RATE-PINNED
    ///         corridor (e.g. Robinhood leg-1 USDC→USDG: both ~$1, so an absolute floor is
    ///         effectively a permanent percentage bound). For a VOLATILE destination it is
    ///         wrong by construction: the same fixed USDC input buys fewer tokens as price
    ///         rises, so a fresh quote's min-out drops under a floor set minutes earlier and
    ///         the userOp reverts `InsufficientAmountOutMinimum`. Measured on the BNB
    ///         corridor: a buy missed the floor by 0.0052 bps twenty-one seconds after the
    ///         grant, with both quotes pinned to the same bridge and DEX.
    ///
    ///         Widening the floor by a band does not fix it — a band buys N bps of price
    ///         appreciation and then bricks the plan one-way. Only a live oracle can track
    ///         price, and the registered policy cannot be rewritten without an owner-signed
    ///         re-grant. So for volatile corridors the floor is disabled here, per chain,
    ///         and fair value is enforced off-chain instead.
    ///
    ///         Global by design: set once by the upgrade owner, applies to every account, so
    ///         already-registered grants are fixed with NO per-grant migration. Scoped per
    ///         destination chain rather than removed outright precisely so rate-pinned
    ///         corridors (4663 USDC→USDG) keep their floor.
    ///
    ///         Does NOT affect the oracle fair-value floor (`_oracleMinAmountOut`), which is
    ///         a separate gate keyed on `policy.sourceUsdOracle` and reads nothing from
    ///         `policy.minAmountOut`.
    ///
    ///         See docs/tasks/dca-buy-reliability/crosschain-frozen-minout-floor.md.
    ///         APPENDED IN UPGRADE — keep at the end of storage (UUPS layout).
    mapping(uint256 destinationChainId => bool ignored) public staticMinAmountOutIgnored;

    /// @dev Hard ceiling on the global bps cap — a fat-finger guard, well above the real
    ///      0.20% margin. The owner sets the operative cap under this (e.g. 100 = 1%).
    uint16 private constant GLOBAL_FEE_MAX_BPS_LIMIT = 500; // 5%

    event LifiTargetAllowed(address indexed kernelAccount, address indexed lifiTarget, bool allowed);
    event DcaRoutePolicyRegistered(address indexed kernelAccount, bytes32 indexed routeKey);
    event DcaRoutePolicyEnabled(address indexed kernelAccount, bytes32 indexed routeKey, bool enabled);
    event DcaRoutePolicyChecked(address indexed kernelAccount, bytes32 indexed routeKey);
    event DcaFeeConfigSet(address indexed kernelAccount, address indexed recipient, uint256 maxUnits);
    event GlobalFeeRecipientSet(address indexed recipient, uint16 maxBps);
    event StaticMinAmountOutIgnoredSet(uint256 indexed destinationChainId, bool ignored);

    // ─────────────────────────── Upgradeability (UUPS) ───────────────────────────

    constructor() {
        // Lock the implementation contract so it can only be used behind a proxy.
        // (`upgradeToAndCall` is additionally `onlyProxy`, so the impl can never be
        // upgraded even if this owner slot were somehow set — defence in depth.)
        _initializeOwner(address(0xdead));
    }

    /// @notice One-time initializer, called atomically by the proxy constructor.
    ///         `initialOwner` is the upgrade authority (multisig/timelock per doctrine).
    function initialize(address initialOwner) external {
        _initializeOwner(initialOwner); // reverts OwnerIsZeroAddress on address(0)
    }

    /// @dev Only the owner may upgrade the guardrail implementation.
    function _authorizeUpgrade(address) internal override onlyOwner {}

    function onInstall(bytes calldata) external payable override {}

    function onUninstall(bytes calldata) external payable override {}

    function isModuleType(uint256 moduleTypeId) external pure override returns (bool) {
        return moduleTypeId == MODULE_TYPE_HOOK;
    }

    function isInitialized(address) external pure override returns (bool) {
        return true;
    }

    function setLifiTargetAllowed(address lifiTarget, bool allowed) external {
        if (lifiTarget == address(0)) revert BadPolicy();
        allowedLifiTargets[msg.sender][lifiTarget] = allowed;
        emit LifiTargetAllowed(msg.sender, lifiTarget, allowed);
    }

    /// @notice Register (or update) the platform-fee bound for the calling account. Set at
    ///         DCA setup time (self-call in the setup userOp, same pattern as
    ///         `setLifiTargetAllowed`). `recipient` is the fee treasury; `maxUnits` is the
    ///         flat ceiling on the per-buy fee transfer (the dynamic 0.20% is always well
    ///         under it). Both must be non-zero.
    function setDcaFeeConfig(address recipient, uint256 maxUnits) external {
        if (recipient == address(0) || maxUnits == 0) revert BadPolicy();
        dcaFeeConfig[msg.sender] = DcaFeeConfig({recipient: recipient, maxUnits: maxUnits});
        emit DcaFeeConfigSet(msg.sender, recipient, maxUnits);
    }

    /// @notice Owner-only: register (or update/remove) a GLOBAL fee-transfer recipient with
    ///         a bps ceiling. Unlike `setDcaFeeConfig` (permissionless, per-account), this is
    ///         a single global slot the upgrade owner controls — so a new margin treasury can
    ///         be enabled for every account at once, with NO per-grant re-mint. `maxBps == 0`
    ///         removes the recipient (fail-closed: its transfers are no longer permitted).
    ///         The cap is a % of the on-chain route amount, a fail-closed backstop — the real
    ///         take is still the off-chain-pinned 0.20% margin; this only bounds it.
    function setGlobalFeeRecipient(address recipient, uint16 maxBps) external onlyOwner {
        if (recipient == address(0)) revert BadPolicy();
        if (maxBps > GLOBAL_FEE_MAX_BPS_LIMIT) revert BadPolicy();
        globalFeeRecipientMaxBps[recipient] = maxBps;
        emit GlobalFeeRecipientSet(recipient, maxBps);
    }

    /// @notice Owner-only: ignore the static `policy.minAmountOut` floor for a destination
    ///         chain. Set for corridors with a VOLATILE destination, where a frozen absolute
    ///         quantity false-rejects as price moves; leave unset for rate-pinned corridors
    ///         (USDC→USDG), where the static floor is a durable percentage bound.
    ///         Reversible, and applies to already-registered grants with no re-mint.
    function setStaticMinAmountOutIgnored(uint256 destinationChainId, bool ignored) external onlyOwner {
        if (destinationChainId == 0) revert BadPolicy();
        staticMinAmountOutIgnored[destinationChainId] = ignored;
        emit StaticMinAmountOutIgnoredSet(destinationChainId, ignored);
    }

    function registerDcaRoutePolicy(DcaRoutePolicy calldata policy) external returns (bytes32 routeKey) {
        _validatePolicy(policy);
        routeKey = routeKeyFor(
            policy.sourceToken, policy.destinationToken, policy.destinationChainId, policy.recipient, policy.amountIn
        );

        routePolicies[msg.sender][routeKey] = policy;
        emit DcaRoutePolicyRegistered(msg.sender, routeKey);
    }

    function setDcaRoutePolicyEnabled(bytes32 routeKey, bool enabled) external {
        DcaRoutePolicy storage policy = routePolicies[msg.sender][routeKey];
        if (policy.sourceToken == address(0)) revert RoutePolicyNotFound();
        policy.enabled = enabled;
        emit DcaRoutePolicyEnabled(msg.sender, routeKey, enabled);
    }

    function routeKeyFor(
        address sourceToken,
        address destinationToken,
        uint256 destinationChainId,
        address recipient,
        uint256 amountIn
    ) public pure returns (bytes32) {
        // forge-lint: disable-next-line(asm-keccak256)
        return keccak256(abi.encode(sourceToken, destinationToken, destinationChainId, recipient, amountIn));
    }

    function oracleMinAmountOut(address kernelAccount, bytes32 routeKey) public view returns (uint256) {
        DcaRoutePolicy storage policy = routePolicies[kernelAccount][routeKey];
        if (policy.sourceToken == address(0)) revert RoutePolicyNotFound();
        return _oracleMinAmountOut(policy, policy.amountIn);
    }

    function preCheck(address, uint256 msgValue, bytes calldata msgData)
        external
        payable
        override
        returns (bytes memory hookData)
    {
        if (msgValue != 0) revert BadMsgValue();

        bytes calldata kernelMsgData = msgData;
        bytes4 selector = _selectorCalldata(kernelMsgData);
        if (selector == KERNEL_EXECUTE_USER_OP_SELECTOR) {
            if (kernelMsgData.length < 8) revert BadKernelCall();
            kernelMsgData = kernelMsgData[4:];
            selector = _selectorCalldata(kernelMsgData);
        }
        DecodedRoute memory route;
        bool sawLifiExecution;
        Execution[] memory executions;

        if (selector == KERNEL_EXECUTE_SELECTOR) {
            (address target, uint256 value, bytes memory callData, uint8 operation) =
                abi.decode(kernelMsgData[4:], (address, uint256, bytes, uint8));
            if (operation != 0) revert BadOperation();
            executions = new Execution[](1);
            executions[0] = Execution({target: target, value: value, callData: callData});
        } else if (selector == ERC7579_EXECUTE_SELECTOR) {
            (bytes32 mode, bytes memory executionData) = abi.decode(kernelMsgData[4:], (bytes32, bytes));
            // forge-lint: disable-next-line(unsafe-typecast)
            bytes1 callType = bytes1(mode);
            if (callType == ERC7579_CALLTYPE_SINGLE) {
                (address target, uint256 value, bytes memory callData) =
                    _decodeErc7579SingleExecution(mode, executionData);
                executions = new Execution[](1);
                executions[0] = Execution({target: target, value: value, callData: callData});
            } else if (callType == ERC7579_CALLTYPE_BATCH) {
                executions = abi.decode(executionData, (Execution[]));
            } else {
                revert BadKernelCall();
            }
        } else if (selector == KERNEL_EXECUTE_BATCH_SELECTOR) {
            executions = abi.decode(kernelMsgData[4:], (Execution[]));
        } else {
            revert UnsupportedSelector();
        }

        // At most 4 executions: the LI.FI route, an optional approval, and up to TWO
        // bounded fee transfers — the per-account `dcaFeeConfig` skim and one global
        // (owner-allowlisted) skim (see the classification loop below). Any extra call
        // reverts.
        if (executions.length == 0 || executions.length > 4) revert BadKernelCall();
        for (uint256 i = 0; i < executions.length; i++) {
            if (!allowedLifiTargets[msg.sender][executions[i].target]) continue;
            if (sawLifiExecution) revert BadKernelCall();
            route = _decodeLifi(executions[i].callData);
            sawLifiExecution = true;
        }

        if (!sawLifiExecution) revert MissingLifiExecution();

        // Some routes don't carry the source token / gross amount on-chain: intent
        // bridges commit a net (post-fee) amount, and the Robinhood intent leg's USDG
        // input varies with the bridge fee. Their decoders leave sourceToken == 0; pin
        // the source token + amount from the approval (the exact amount the diamond is
        // authorised to pull) so the routeKey is stable across buys. This applies to both
        // bounds-only routes (destinationToken == 0) and token-pinned intent routes
        // (destinationToken == the stock, but amount still ceilinged via the approval).
        if (route.sourceToken == address(0)) {
            (address src, uint256 amt) = _resolveBoundsOnlyApproval(executions);
            route.sourceToken = src;
            route.amountIn = amt;
        }

        bytes32 routeKey = routeKeyFor(
            route.sourceToken, route.destinationToken, route.destinationChainId, route.recipient, route.amountIn
        );
        DcaRoutePolicy storage policy = routePolicies[msg.sender][routeKey];
        _validateRoutePolicy(route, policy);

        // Each non-route execution is the ERC20 approval, the per-account `dcaFeeConfig`
        // fee transfer, or one global (owner-allowlisted) fee transfer — at most one of
        // each, nothing else. A transfer is classified by its recipient: a `to` with a
        // nonzero `globalFeeRecipientMaxBps` takes the global path (bounded by a % of the
        // route amount); otherwise it must match the per-account `dcaFeeConfig`.
        bool sawApproval;
        bool sawPerAccountFee;
        bool sawGlobalFee;
        for (uint256 i = 0; i < executions.length; i++) {
            if (allowedLifiTargets[msg.sender][executions[i].target]) continue;
            if (executions[i].value != 0) revert BadKernelCall();
            bytes4 callSelector = _selectorMemory(executions[i].callData);
            if (callSelector == ERC20_APPROVE_SELECTOR) {
                if (sawApproval) revert BadKernelCall();
                sawApproval = true;
                _validateApprovalAgainstPolicy(executions[i].target, executions[i].callData, policy);
            } else if (callSelector == ERC20_TRANSFER_SELECTOR) {
                if (executions[i].callData.length != 4 + 32 * 2) revert BadFeeTransfer();
                address to = address(uint160(_word(executions[i].callData, 4)));
                uint16 gBps = globalFeeRecipientMaxBps[to];
                if (gBps > 0) {
                    // Global skim: bounded by a % of the pinned route amount. Same source
                    // token as the swap; the real take is the off-chain-pinned margin.
                    if (sawGlobalFee) revert BadKernelCall();
                    sawGlobalFee = true;
                    if (executions[i].target != policy.sourceToken) revert BadFeeTransfer();
                    uint256 amount = _word(executions[i].callData, 36);
                    if (amount == 0 || amount > (route.amountIn * gBps) / 10000) revert BadFeeTransfer();
                } else {
                    // Per-account `dcaFeeConfig` skim (existing, flat-unit bound).
                    if (sawPerAccountFee) revert BadKernelCall();
                    sawPerAccountFee = true;
                    _validateFeeTransfer(executions[i].target, executions[i].callData, policy);
                }
            } else {
                revert UnsupportedSelector();
            }
        }

        _enforceAndRecordSpend(
            routeKey, route.amountIn, policy.minInterval, policy.spendWindow, policy.maxSpendPerInterval
        );
        emit DcaRoutePolicyChecked(msg.sender, routeKey);
        return hookData;
    }

    function postCheck(bytes calldata) external payable override {}

    /// @dev Dispatch decoded LI.FI calldata to the matching module. Permit2/EIP-2612
    ///      wrappers unwrap to the inner diamond calldata and recurse, so wrapping
    ///      composes with every bridge decoder.
    function _decodeLifi(bytes memory callData) private view returns (DecodedRoute memory route) {
        bytes4 selector = _selectorMemory(callData);

        (bool wrapped, bytes memory inner, address permitToken, uint256 permitAmount) =
            _unwrapPermit(selector, callData);
        if (wrapped) {
            route = _decodeLifi(inner);
            route.permitToken = permitToken;
            route.permitAmount = permitAmount;
            return route;
        }

        if (selector == LIFI_SWAP_TOKENS_GENERIC_SELECTOR) return _decodeSwapTokensGeneric(callData);
        if (selector == LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR) return _decodeSwapTokensMultipleV3(callData, false);
        if (selector == LIFI_SWAP_MULTIPLE_V3_ERC20_TO_NATIVE_SELECTOR) return _decodeSwapTokensMultipleV3(callData, true);
        if (selector == LIFI_SWAP_SINGLE_V3_ERC20_TO_ERC20_SELECTOR) return _decodeSwapTokensSingleV3(callData, false);
        if (selector == LIFI_SWAP_SINGLE_V3_ERC20_TO_NATIVE_SELECTOR) return _decodeSwapTokensSingleV3(callData, true);
        if (selector == LIFI_ACROSS_V3_ERC20_PACKED_SELECTOR) return _decodeAcrossV3Erc20Packed(callData);
        if (selector == LIFI_ACROSS_V3_ERC20_MIN_SELECTOR) return _decodeAcrossV3Erc20Min(callData);
        if (selector == LIFI_ACROSS_V4_SELECTOR) return _decodeAcrossV4(callData);
        if (selector == LIFI_START_BRIDGE_ACROSS_V4_SELECTOR) return _decodeStartBridgeAcrossV4(callData);
        if (selector == LIFI_RELAY_DEPOSITORY_SWAP_SELECTOR) return _decodeBoundsOnlyFromBridgeData(callData);
        if (selector == LIFI_INTENT_ESCROW_SWAP_SELECTOR) return _decodeIntentEscrow(callData);
        if (selector == LIFI_INTENT_ESCROW_V2_SWAP_SELECTOR) return _decodeIntentEscrow(callData);
        revert UnsupportedSelector();
    }

    function _validateRoutePolicy(DecodedRoute memory route, DcaRoutePolicy storage policy) private view {
        if (policy.sourceToken == address(0)) revert RoutePolicyNotFound();
        if (!policy.enabled) revert BadPolicy();
        if (policy.validUntil != 0 && block.timestamp > policy.validUntil) revert ExpiredRoutePolicy();
        if (policy.sourceToken != route.sourceToken) revert BadRoute();
        if (policy.destinationChainId != route.destinationChainId) revert BadRoute();
        if (policy.recipient != route.recipient) revert BadRoute();
        if (policy.amountIn != route.amountIn) revert BadRoute();

        // Bounds-only routes (destinationToken == 0): the destination token and fair-value
        // floor are enforced off-chain (the data isn't on the source chain for intent
        // bridges). Skip the on-chain token match + floors; every other bound —
        // recipient, chain, source, amount, interval, spend cap, approval — still applies.
        if (policy.destinationToken != address(0)) {
            if (policy.destinationToken != route.destinationToken) revert BadRoute();
            // Configured STATIC min-out floor — an absolute quantity frozen at grant time.
            // Skipped for destination chains the owner has flagged volatile: there a fixed
            // quantity false-rejects as price moves (see staticMinAmountOutIgnored). The
            // oracle floor below is unaffected either way.
            if (
                policy.minAmountOut != 0 && !staticMinAmountOutIgnored[policy.destinationChainId]
                    && route.minAmountOut < policy.minAmountOut
            ) {
                revert InsufficientAmountOutMinimum();
            }
            // Oracle fair-value floor, only when an oracle is configured. Oracle-free
            // token-pinned routes (e.g. USDC→USDG, a ~$1 stable with no feed) skip it.
            if (policy.sourceUsdOracle != address(0)) {
                uint256 oracleAmountIn = route.oracleAmountIn == 0 ? route.amountIn : route.oracleAmountIn;
                if (route.minAmountOut < _oracleMinAmountOut(policy, oracleAmountIn)) {
                    revert InsufficientAmountOutMinimum();
                }
            }
        }

        if (route.permitToken != address(0)) {
            if (route.permitToken != policy.sourceToken) revert BadRoute();
            if (route.permitAmount != policy.amountIn || route.permitAmount > policy.approvalMaxAmount) {
                revert BadApprovalAmount();
            }
        }
    }

    function _validateApprovalAgainstPolicy(address target, bytes memory callData, DcaRoutePolicy storage policy)
        private
        view
    {
        if (policy.approvalSpender == address(0) || policy.approvalMaxAmount == 0) revert ApprovalDisabled();
        if (target != policy.sourceToken) revert BadTarget();
        if (callData.length != 4 + 32 * 2) revert BadApprovalCalldata();
        if (_selectorMemory(callData) != ERC20_APPROVE_SELECTOR) revert UnsupportedSelector();

        address spender = address(uint160(_word(callData, 4)));
        uint256 amount = _word(callData, 36);
        if (spender != policy.approvalSpender) revert BadApprovalSpender();
        if (amount != policy.amountIn || amount > policy.approvalMaxAmount) revert BadApprovalAmount();
    }

    // Validate the bounded platform-fee transfer: `sourceToken.transfer(recipient, amount)`
    // where recipient == the registered fee treasury and amount is within the flat ceiling.
    // The fee is skimmed from the same source token (USDC) as the swap input, so the target
    // must be the policy's sourceToken. Reverts (fail-closed) if no fee config is set.
    function _validateFeeTransfer(address target, bytes memory callData, DcaRoutePolicy storage policy)
        private
        view
    {
        DcaFeeConfig storage cfg = dcaFeeConfig[msg.sender];
        if (cfg.recipient == address(0)) revert BadFeeTransfer();
        if (target != policy.sourceToken) revert BadFeeTransfer();
        if (callData.length != 4 + 32 * 2) revert BadFeeTransfer();
        address to = address(uint160(_word(callData, 4)));
        uint256 amount = _word(callData, 36);
        if (to != cfg.recipient || amount == 0 || amount > cfg.maxUnits) revert BadFeeTransfer();
    }

    // Find the single non-LI.FI execution (the ERC20 approval) and return its token +
    // amount. Used to pin a bounds-only route's source token and gross spend for the
    // routeKey. Reverts if there isn't exactly one, or it isn't a well-formed approve().
    function _resolveBoundsOnlyApproval(Execution[] memory executions)
        private
        view
        returns (address token, uint256 amount)
    {
        bool found;
        for (uint256 i = 0; i < executions.length; i++) {
            if (allowedLifiTargets[msg.sender][executions[i].target]) continue;
            bytes memory cd = executions[i].callData;
            // The platform-fee transfer is a second non-LI.FI call; skip it here (it is
            // validated in the preCheck classification loop). Pin the source token/amount
            // from the approval only.
            if (_selectorMemory(cd) == ERC20_TRANSFER_SELECTOR) continue;
            if (found) revert BadKernelCall();
            if (cd.length != 4 + 32 * 2) revert BadApprovalCalldata();
            if (_selectorMemory(cd) != ERC20_APPROVE_SELECTOR) revert UnsupportedSelector();
            token = executions[i].target;
            amount = _word(cd, 36);
            found = true;
        }
        if (!found) revert MissingLifiExecution();
    }

    function _validatePolicy(DcaRoutePolicy calldata policy) private pure {
        if (!policy.enabled) revert BadPolicy();
        if (policy.sourceToken == address(0)) revert BadPolicy();
        if (policy.destinationChainId == 0 || policy.recipient == address(0)) revert BadPolicy();
        if (policy.amountIn == 0) revert BadPolicy();
        if (policy.approvalSpender == address(0) != (policy.approvalMaxAmount == 0)) revert BadPolicy();
        if (policy.approvalMaxAmount != 0 && policy.approvalMaxAmount < policy.amountIn) revert BadPolicy();

        if (policy.destinationToken == address(0)) {
            // Bounds-only route: spend must be bounded by an approval (destination token +
            // fair value are verified off-chain, so there is no on-chain oracle floor).
            if (policy.approvalSpender == address(0)) revert BadPolicy();
        } else {
            // Token-pinned route. The oracle fair-value floor is optional; if any oracle
            // field is set, require the full oracle config. Oracle-free routes (e.g.
            // USDC→USDG) rely on the token pin (+ optional configured minAmountOut).
            bool oracled = policy.sourceUsdOracle != address(0) || policy.destinationUsdOracle != address(0);
            if (oracled) {
                if (policy.sourceUsdOracle == address(0) || policy.destinationUsdOracle == address(0)) {
                    revert BadPolicy();
                }
                if (policy.minAmountOut == 0) revert BadPolicy();
                if (policy.maxSlippageBps >= BPS || policy.maxOracleAge == 0) revert BadPolicy();
            }
        }

        // Spend-per-interval budget: both fields set together, and the window must allow
        // at least one buy. Both zero ⇒ cap disabled.
        if ((policy.spendWindow == 0) != (policy.maxSpendPerInterval == 0)) revert BadPolicy();
        if (policy.maxSpendPerInterval != 0 && policy.maxSpendPerInterval < policy.amountIn) revert BadPolicy();
    }

    function _oracleMinAmountOut(DcaRoutePolicy storage policy, uint256 amountIn) private view returns (uint256) {
        (uint256 sourcePrice, uint8 sourcePriceDecimals) =
            _freshPrice(IDcaLifiRoutePolicyOracle(policy.sourceUsdOracle), policy.maxOracleAge);
        (uint256 destinationPrice, uint8 destinationPriceDecimals) =
            _freshPrice(IDcaLifiRoutePolicyOracle(policy.destinationUsdOracle), policy.maxOracleAge);

        uint256 numerator = amountIn * sourcePrice;
        numerator = numerator * (10 ** destinationPriceDecimals);
        numerator = numerator * (10 ** policy.destinationTokenDecimals);

        uint256 denominator = destinationPrice * (10 ** sourcePriceDecimals);
        denominator = denominator * (10 ** policy.sourceTokenDecimals);

        uint256 quote = numerator / denominator;
        return quote * (BPS - policy.maxSlippageBps) / BPS;
    }

    function _freshPrice(IDcaLifiRoutePolicyOracle oracle, uint32 maxOracleAge)
        private
        view
        returns (uint256 price, uint8 priceDecimals)
    {
        (, int256 answer,, uint256 updatedAt,) = oracle.latestRoundData();
        if (answer <= 0 || updatedAt == 0 || block.timestamp - updatedAt > maxOracleAge) revert BadOraclePrice();
        // answer is checked positive above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return (uint256(answer), oracle.decimals());
    }
}
