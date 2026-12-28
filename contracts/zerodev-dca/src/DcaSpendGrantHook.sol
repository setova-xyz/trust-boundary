// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IHook} from "kernel/src/interfaces/IERC7579Modules.sol";
import {MODULE_TYPE_HOOK} from "kernel/src/types/Constants.sol";

import {UUPSUpgradeable} from "solady/utils/UUPSUpgradeable.sol";

import {HookOwnable} from "./lib/HookOwnable.sol";
import {SpendIntervalCap} from "./modules/SpendIntervalCap.sol";
import {LifiIntentEscrowDepositModule} from "./modules/LifiIntentEscrowDepositModule.sol";

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @title DcaSpendGrantHook
/// @notice ERC-7579 execution hook that bounds a DCA session key with one primitive:
///
///           for grant `g`, the account may part with at most `maxSpend` of token A,
///           no more often than `cooldown`, at most `windowBudget` per window —
///           and the outcome must be verifiable.
///
///         No route. No aggregator. No vendor. What the *user* signs is only about their own
///         money: how much may move, how fast, and (on a swap) which token they want. What venues
///         are acceptable, which chains, which stables, and what fee floor applies are OUR
///         plumbing — global, owner-set, and changeable without anyone re-signing.
///
///         ── Two modes, split by observability rather than by vendor ──
///
///         `MODE_SWAP`   the asset lands on THIS chain. The venue call's calldata is NEVER
///                       inspected — not even its selector — so 1inch, 0x, Odos, Kyber, fly,
///                       LI.FI and raw Uniswap are literally indistinguishable here, and so are
///                       synchronous AMM fills and asynchronous escrow deposits. Adding a venue is
///                       an owner tx, not a code change. `preCheck` caps the approval at
///                       `maxSpend`; `postCheck` asserts only that no MORE than that left the
///                       account. The destination is NOT bound — see `postCheck` for why that
///                       check was removed and what carries its weight instead.
///
///         `MODE_BRIDGE` the asset lands on ANOTHER chain, so there is no balance to measure.
///                       Every bound therefore comes from the decode, against global config.
///                       The value floor IS the amount bound on this leg — there is no second
///                       layer behind it, which is why it cannot be dropped.
///
///         `MODE_CCTP_SOLANA` Base USDC to the account's OWN Solana USDC token account through
///                       Circle CCTP v2. The burn is decoded and its recipient bound to the
///                       token account the account registered itself; the TokenMessenger is
///                       this mode's only venue and never a venue of the other two.
///
///         You cannot read a balance on a chain you are not executing on. That, and nothing about
///         any particular bridge, is why the two modes differ — so the reasoning survives any
///         upstream ABI change.
///
///         Since the arrival assertion was removed, the modes differ in exactly one thing: a
///         bridge leg's venue calldata is DECODED (it is the only way to bind a destination you
///         cannot see), a swap leg's is not. Both are bounded identically on spend.
///
///         ── What the guardrail promises, unchanged from its predecessor ──
///
///         No keys are held here, nothing auto-executes, and signing stays client-side. This
///         contract can only ever cause a userOp to revert.
///
///         ── UUPS ──
///
///         Deployed behind an ERC-1967 proxy so mode logic can be extended without a new address
///         and without re-granting every account. Only `owner` may authorise an upgrade, which
///         moves the non-custody trust boundary — see
///         `docs/decisions/2026-07-10-dca-guardrail-upgradeable.md`. Grants are keyed by an
///         opaque `grantId` the caller registered, so an upgrade can never redirect funds; it can
///         only change which batch shapes are acceptable against bounds the user already pinned.
///
///         ── Owner powers, stated plainly ──
///
///         The owner can add a venue (changing where a swap may route) or an out-token/chain
///         (changing where a bridge may land) with no user re-signing. That is strictly better
///         than the status quo it replaces, where the equivalent power belonged to a third party's
///         release schedule — but it is real authority and the owner should be a multisig.
contract DcaSpendGrantHook is IHook, SpendIntervalCap, LifiIntentEscrowDepositModule, UUPSUpgradeable, HookOwnable {
    // ─────────────────────────── Kernel / ERC-20 selectors ───────────────────────────

    bytes4 private constant KERNEL_EXECUTE_SELECTOR = bytes4(keccak256("execute(address,uint256,bytes,uint8)"));
    bytes4 private constant KERNEL_EXECUTE_USER_OP_SELECTOR = bytes4(keccak256("executeUserOp(bytes32,bytes)"));
    bytes4 private constant ERC7579_EXECUTE_SELECTOR = bytes4(keccak256("execute(bytes32,bytes)"));
    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant ERC20_APPROVE_SELECTOR = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant ERC20_TRANSFER_SELECTOR = bytes4(keccak256("transfer(address,uint256)"));
    bytes4 private constant TAG_ROUTE_SELECTOR = bytes4(keccak256("tagRoute(bytes32)"));

    uint8 internal constant MODE_BRIDGE = 1;
    uint8 internal constant MODE_SWAP = 2;
    /// @dev Base USDC → the account's own Solana USDC token account, through Circle CCTP v2.
    ///      See `_checkCctpSolanaBurn` and docs/decisions/2026-10-17-solana-auto-funding-cctp.md.
    uint8 internal constant MODE_CCTP_SOLANA = 3;
    /// @dev One-time non-custodial sell authorization: swap native ETH (`venue.value > 0`) or
    ///      any ERC-20 (never `destToken`) through an `allowedVenues` router, asserting in
    ///      `postCheck` that the account's `destToken` (USDC) balance strictly increased.
    uint8 internal constant MODE_SELL = 4;

    /// @dev `depositForBurn(uint256,uint32,bytes32,address,bytes32,uint256,uint32)` on Circle's
    ///      TokenMessengerV2. The hook variant (`depositForBurnWithHook`) is deliberately absent:
    ///      its payload can trigger logic on the destination, outside every bound here.
    bytes4 private constant CCTP_DEPOSIT_FOR_BURN_SELECTOR =
        bytes4(keccak256("depositForBurn(uint256,uint32,bytes32,address,bytes32,uint256,uint32)"));
    /// @dev Circle's domain id for Solana.
    uint32 internal constant CCTP_SOLANA_DOMAIN = 5;
    /// @dev CCTP v2 finality thresholds: 1000 = Fast ("confirmed"), 2000 = Standard ("finalized").
    uint32 internal constant CCTP_FAST_FINALITY = 1000;
    uint32 internal constant CCTP_STANDARD_FINALITY = 2000;

    /// @dev tagRoute + approve + venue call + up to two bounded fee transfers.
    uint256 private constant MAX_EXECUTIONS = 5;

    // ─────────────────────────── State ───────────────────────────

    /// @notice Per-user, and it holds LIMITS ONLY — plus, on a swap, the token the user chose.
    /// @dev    Deliberately absent: `recipient` (implicit — the account's own balance),
    ///         `destinationChainId` (implicit — which deployment is running, or the global
    ///         out-token allowlist), `approvalSpender` (global venue allowlist), and every oracle
    ///         field (this contract does not price anything). Each of those used to be registered
    ///         per user, which is what made changing our own plumbing a user-visible migration.
    struct SpendGrant {
        uint8 mode;
        address sourceToken;
        /// @dev DECLARATIVE ONLY — read by nothing in this contract, on either mode. It records
        ///      which token the grant was minted for so an on-chain event can be reconciled back
        ///      to a plan; it does NOT bind what the venue delivers or to whom. Do not reintroduce
        ///      a check against it without also restoring the arrival assertion it belonged to.
        address destToken;
        /// @dev A CEILING, never an equality. The predecessor pinned this exactly only because it
        ///      was part of the lookup key; as a ceiling it cannot mismatch, and it is tighter in
        ///      the normal case because the caller may approve what it actually intends to spend.
        uint256 maxSpend;
        uint64 cooldown;
        uint64 window;
        uint256 windowBudget;
        /// @dev 0 = never expires.
        uint64 validUntil;
        bool enabled;
    }

    /// @notice Per-account platform-fee bound: one extra `sourceToken.transfer(recipient, amount)`
    ///         with `amount <= maxUnits` is permitted in the batch. Unset ⇒ no fee call allowed.
    struct FeeConfig {
        address recipient;
        uint256 maxUnits;
    }

    /// @notice Grants, keyed by an OPAQUE id the account chose. No route fact is hashed in, which
    ///         is what lets a swap be looked up without decoding anything.
    mapping(address kernelAccount => mapping(bytes32 grantId => SpendGrant grant)) public grants;
    mapping(address kernelAccount => FeeConfig config) public feeConfig;

    // ── Global, owner-set. Changing any of these re-grants nobody. ──

    /// @notice Vetted venues — approval spender and call target for MODE_SWAP, and the bridge
    ///         entrypoint for MODE_BRIDGE. With calldata unread on the swap leg this list is the
    ///         security perimeter, not a convenience.
    mapping(address venue => bool allowed) public allowedVenues;
    mapping(uint256 destinationChainId => mapping(address token => bool allowed)) public allowedOutTokens;
    /// @notice Bridge value floor, term one: proportional.
    mapping(uint256 destinationChainId => uint16 bps) public floorBps;
    /// @notice Bridge value floor, term two: absolute.
    /// @dev    A bps-only floor is SIZE-BLIND while a bridge's relayer-gas component is
    ///         fixed-cost — at 100 bps a $1 bridge allows one cent of total fee, so a gas spike
    ///         reverts the smallest buys while a large one would not notice. The floor is
    ///         `max(proportional, absolute)` so small buys survive without loosening the
    ///         percentage where it actually bites.
    mapping(uint256 destinationChainId => uint256 units) public flatAllowance;
    /// @notice Global fee recipients, each bounded by a bps ceiling on the route amount.
    mapping(address recipient => uint16 maxBps) public globalFeeRecipientMaxBps;

    // ── Appended for MODE_CCTP_SOLANA (2026-10-17). New state goes BELOW this line only: the
    //    contract is behind a UUPS proxy and nothing may move the slots above. ──

    /// @notice The one Solana USDC token account a MODE_CCTP_SOLANA burn may mint to, per account.
    /// @dev    Set by the account itself (`setSolanaMintRecipient`), which in practice means the
    ///         user's owner-signed userOp: a session-key batch can call nothing on this contract
    ///         but `tagRoute`. Zero means unset, and every CCTP burn then reverts.
    mapping(address kernelAccount => bytes32 usdcTokenAccount) public solanaMintRecipient;
    /// @notice Ceiling on a CCTP burn's `maxFee`, as bps of the burned amount plus a flat term.
    ///         Owner-set. Zero for both refuses any non-zero fee (Standard transfers only).
    uint16 public cctpMaxFeeBps;
    uint256 public cctpFlatFee;
    /// @notice Circle's TokenMessengerV2 — the ONLY venue a MODE_CCTP_SOLANA batch may call.
    /// @dev    Kept apart from `allowedVenues` on purpose, and never to be added there: swap mode
    ///         does not read venue calldata, so a TokenMessenger in that list would let any swap
    ///         grant burn USDC to a recipient of its choosing. Here it is reachable only through
    ///         the mode that decodes and binds the recipient.
    address public cctpTokenMessenger;

    // ─────────────────────────── Errors ───────────────────────────

    error BadGrant();
    error BadMode();
    error CctpBadDestination();
    error CctpBadFinality();
    error CctpCallerNotOpen();
    error CctpFeeTooHigh();
    error CctpRecipientUnset();
    error BridgeFloorBreached();
    error DestBalanceDidNotIncrease();
    error DuplicateExecution();
    error GrantDisabled();
    error GrantExpired();
    error GrantNotFound();
    error MessageNotEmpty();
    error MissingApproval();
    error MissingGrantTag();
    error MissingVenueCall();
    error OutTokenNotAllowed();
    error SourceOverspent();
    error SpenderIsNotVenue();
    error UnexpectedRecipient();
    error UnexpectedRefundAddress();
    error VenueNotAllowed();

    event SpendGrantChecked(address indexed kernelAccount, bytes32 indexed grantId, uint8 mode);
    event SolanaMintRecipientSet(address indexed kernelAccount, bytes32 usdcTokenAccount);

    // ─────────────────────────── Init / module lifecycle ───────────────────────────

    /// @dev Locks the implementation so only the proxy is ever usable.
    constructor() {
        _initializeOwner(address(this));
    }

    function initialize(address initialOwner) external {
        _initializeOwner(initialOwner);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    function onInstall(bytes calldata) external payable override {}

    function onUninstall(bytes calldata) external payable override {}

    function isModuleType(uint256 moduleTypeId) external pure override returns (bool) {
        return moduleTypeId == MODULE_TYPE_HOOK;
    }

    function isInitialized(address) external pure override returns (bool) {
        return true;
    }

    /// @notice A literal no-op whose only purpose is to carry `grantId` into the batch.
    /// @dev    This is the decoder-free lookup: the key arrives through OUR ABI, so no third
    ///         party's calldata layout can affect whether a policy is found. Reads nothing,
    ///         writes nothing, and is safe to call by anyone at any time.
    function tagRoute(bytes32) external {}

    // ─────────────────────────── Registration (account-scoped) ───────────────────────────

    /// @notice Register or replace a grant. Keyed by `msg.sender`, so an account can only ever
    ///         bind itself — this is never owner-gated.
    function setGrant(bytes32 grantId, SpendGrant calldata grant) external {
        if (grantId == bytes32(0)) revert BadGrant();
        if (grant.sourceToken == address(0) || grant.maxSpend == 0) revert BadGrant();
        // `destToken` is accepted on a swap grant and is NOT validated, because nothing reads it
        // any more (see `postCheck`). It was mandatory while the arrival assertion existed. It is
        // kept as a declared intent for reconciliation and for the UI, and a caller that has no
        // single destination — an escrow route whose output token is settled by the solver — may
        // now leave it zero rather than inventing one.
        if (
            grant.mode != MODE_SWAP &&
            grant.mode != MODE_BRIDGE &&
            grant.mode != MODE_CCTP_SOLANA &&
            grant.mode != MODE_SELL
        ) revert BadMode();
        if (grant.mode == MODE_SELL && grant.destToken == address(0)) revert BadGrant();
        if (grant.windowBudget != 0 && grant.window == 0) revert BadGrant();
        grants[msg.sender][grantId] = grant;
    }

    function setGrantEnabled(bytes32 grantId, bool enabled) external {
        SpendGrant storage grant = grants[msg.sender][grantId];
        if (grant.sourceToken == address(0)) revert GrantNotFound();
        grant.enabled = enabled;
    }

    function setFeeConfig(address recipient, uint256 maxUnits) external {
        feeConfig[msg.sender] = FeeConfig({recipient: recipient, maxUnits: maxUnits});
    }

    /// @notice Register the Solana USDC token account this account's CCTP burns may mint to.
    ///         Keyed by `msg.sender`, so an account can only ever bind itself. Zero clears it.
    function setSolanaMintRecipient(bytes32 usdcTokenAccount) external {
        solanaMintRecipient[msg.sender] = usdcTokenAccount;
        emit SolanaMintRecipientSet(msg.sender, usdcTokenAccount);
    }

    // ─────────────────────────── Global config (owner) ───────────────────────────

    function setVenueAllowed(address venue, bool allowed) external onlyOwner {
        if (venue == address(0)) revert BadGrant();
        allowedVenues[venue] = allowed;
    }

    function setOutTokenAllowed(uint256 destinationChainId, address token, bool allowed) external onlyOwner {
        if (destinationChainId == 0 || token == address(0)) revert BadGrant();
        allowedOutTokens[destinationChainId][token] = allowed;
    }

    /// @notice Set both floor terms for a destination chain. `bps == 0 && units == 0` disables the
    ///         floor entirely, which is only ever correct on a chain with no bridge grants.
    function setBridgeFloor(uint256 destinationChainId, uint16 bps, uint256 units) external onlyOwner {
        if (destinationChainId == 0 || bps > 10000) revert BadGrant();
        floorBps[destinationChainId] = bps;
        flatAllowance[destinationChainId] = units;
    }

    /// @notice Set Circle's TokenMessengerV2 for MODE_CCTP_SOLANA. Zero disables the mode.
    function setCctpTokenMessenger(address tokenMessenger) external onlyOwner {
        cctpTokenMessenger = tokenMessenger;
    }

    /// @notice The CCTP fee ceiling: `maxFee <= amount * bps / 10000 + flat`.
    function setCctpMaxFee(uint16 bps, uint256 flat) external onlyOwner {
        if (bps > 10000) revert BadGrant();
        cctpMaxFeeBps = bps;
        cctpFlatFee = flat;
    }

    function setGlobalFeeRecipientMaxBps(address recipient, uint16 maxBps) external onlyOwner {
        if (recipient == address(0) || maxBps > 10000) revert BadGrant();
        globalFeeRecipientMaxBps[recipient] = maxBps;
    }

    // ─────────────────────────── preCheck ───────────────────────────

    /// @dev Kernel calls this, then the whole batch, then `postCheck` with whatever is returned
    ///      here. Because the batch runs BETWEEN the two calls, swap deltas are batch-NET: the
    ///      approve, the venue call and any fee skim all land inside one measurement, so no
    ///      ordering reasoning is needed.
    function preCheck(address, uint256 msgValue, bytes calldata msgData)
        external
        payable
        override
        returns (bytes memory hookData)
    {
        if (msgValue != 0) revert BadMsgValue();

        Execution[] memory executions = _decodeExecutions(msgData);
        if (executions.length == 0 || executions.length > MAX_EXECUTIONS) revert BadKernelCall();

        // ── Pass 1: classify. The venue call is "the one execution that is none of the others",
        //    which is what keeps this loop free of any third-party knowledge.
        bytes32 grantId;
        bool sawTag;
        uint256 venueIndex = type(uint256).max;
        uint256 approvalIndex = type(uint256).max;

        for (uint256 i = 0; i < executions.length; i++) {
            Execution memory ex = executions[i];
            bytes4 selector = _selectorMemory(ex.callData);

            if (ex.target == address(this)) {
                if (ex.value != 0) revert BadKernelCall();
                if (selector != TAG_ROUTE_SELECTOR || ex.callData.length != 4 + 32) revert BadKernelCall();
                if (sawTag) revert DuplicateExecution();
                sawTag = true;
                grantId = bytes32(_word(ex.callData, 4));
            } else if (selector == ERC20_APPROVE_SELECTOR) {
                if (ex.value != 0) revert BadKernelCall();
                if (approvalIndex != type(uint256).max) revert DuplicateExecution();
                approvalIndex = i;
            } else if (selector == ERC20_TRANSFER_SELECTOR) {
                if (ex.value != 0) revert BadKernelCall();
                // Fee transfers are validated in pass 2, once the grant is known.
                continue;
            } else {
                if (venueIndex != type(uint256).max) revert DuplicateExecution();
                venueIndex = i;
            }
        }

        if (!sawTag) revert MissingGrantTag();
        if (venueIndex == type(uint256).max) revert MissingVenueCall();

        SpendGrant storage grant = grants[msg.sender][grantId];
        if (grant.sourceToken == address(0)) revert GrantNotFound();
        if (!grant.enabled) revert GrantDisabled();
        if (grant.validUntil != 0 && block.timestamp > grant.validUntil) revert GrantExpired();

        Execution memory venue = executions[venueIndex];
        if (grant.mode == MODE_CCTP_SOLANA) {
            if (venue.target == address(0) || venue.target != cctpTokenMessenger) revert VenueNotAllowed();
        } else {
            // The TokenMessenger is never a venue for the other modes, even if it were listed.
            if (!allowedVenues[venue.target] || venue.target == cctpTokenMessenger) revert VenueNotAllowed();
        }

        if (grant.mode == MODE_SELL) {
            return _preCheckSell(grantId, grant, executions, venue, approvalIndex);
        }

        if (venue.value != 0) revert BadKernelCall();
        if (approvalIndex == type(uint256).max) revert MissingApproval();

        // ── The approval is the authorised outflow. It doubles as the spend-cap debit, which is
        //    why the window bills what was actually authorised rather than a frozen ceiling.
        uint256 authorized = _validateApproval(executions[approvalIndex], venue.target, grant);

        // ── Pass 2: bounded fee transfers, now that `grant.sourceToken` is known.
        uint256 feeTotal =
            _validateFeeTransfers(executions, venueIndex, approvalIndex, grant.sourceToken, authorized);

        // ── Rate limits. Keyed by the opaque grantId, so two plans identical in every route fact
        //    still occupy distinct slots with distinct counters.
        _enforceAndRecordSpend(grantId, authorized, grant.cooldown, grant.window, grant.windowBudget);

        emit SpendGrantChecked(msg.sender, grantId, grant.mode);

        if (grant.mode == MODE_BRIDGE) {
            _checkBridgeDeposit(venue.callData, grant, authorized);
            // Nothing to measure on another chain: empty hookData, and `postCheck` early-returns
            // on it, so this leg pays zero extra gas.
            return bytes("");
        }
        if (grant.mode == MODE_CCTP_SOLANA) {
            _checkCctpSolanaBurn(venue.callData, grant, authorized);
            // Falls through to the source-outflow measurement below: a burn pulls exactly its
            // amount from the account, so measuring it costs one balance read and catches a
            // draw against a residual allowance, as on a swap.
        }

        // Swap mode measures the SOURCE only. The destination snapshot went with the arrival
        // assertion — see `postCheck` — which also removes an external call per buy.
        //
        // The outflow bound is `authorized + feeTotal`, not `authorized`: the fee transfers this
        // batch is allowed to make are themselves source-token outflows that land between the two
        // balance reads. Both addends are already individually bounded above — `authorized` by the
        // window debit two lines up, each fee by its bps/units cap — so the sum is not a new
        // allowance, just an honest accounting of the one already granted.
        return abi.encode(
            msg.sender,
            grant.sourceToken,
            authorized + feeTotal,
            IERC20Balance(grant.sourceToken).balanceOf(msg.sender)
        );
    }

    // ─────────────────────────── postCheck ───────────────────────────

    /// @notice Asserts what actually LEFT the account. Assert-only: this writes NO state.
    /// @dev    Because nothing is written, a direct call with a forged context can only revert or
    ///         pass harmlessly — there is no context to bind and no counter to corrupt, which is
    ///         why no transient-storage guard exists here.
    ///
    ///         ── What this deliberately no longer does ──
    ///
    ///         An earlier version also asserted that the destination balance ROSE, which bound the
    ///         destination token and the recipient together. It was removed, on purpose, because it
    ///         is only satisfiable by a fill that settles INSIDE this transaction — and a growing
    ///         share of real liquidity does not. An intent/escrow venue deposits here and the
    ///         solver delivers in a later transaction of its own; measuring arrival makes that
    ///         class unreachable no matter how well it prices. The Robinhood 4663 leg 2 is exactly
    ///         this shape, and under the arrival assertion it could not run on this hook at all.
    ///
    ///         What that check was actually worth is smaller than it reads. It never bound the
    ///         AMOUNT — one wei of the declared token satisfied it — so it stopped outright
    ///         redirection and nothing else. Value was, and still is, bounded off-chain.
    ///
    ///         So the bound that remains is a pure SPEND bound, which is the guardrail's stated
    ///         job: at most `authorized + feeTotal` of the source token may leave — the approval
    ///         plus the fee transfers `preCheck` cleared, since both are source-token outflows
    ///         landing between the two balance reads. Billing the approval alone would revert
    ///         every fee-bearing batch, which is why this is a sum and not a single term.
    ///
    ///         `preCheck` already bounds each addend — the approval by the window debit, each fee
    ///         by its bps/units cap — so this catches what `preCheck` structurally cannot see: a
    ///         draw against a residual allowance left by an EARLIER batch, which inflates actual
    ///         outflow above what this batch authorised.
    ///
    ///         Non-delivery is now detected off-chain, where an async fill has to be tracked
    ///         anyway: `lifiIntentStatus`' three-way filled/refunded/pending guard and the
    ///         pending-settlement ledger (migration 090).
    function postCheck(bytes calldata hookData) external payable override {
        if (hookData.length == 0) return;

        if (hookData.length == 32 * 6) {
            (
                address sellAccount,
                address sellSourceToken,
                address sellDestToken,
                uint256 sellMaxOutflow,
                uint256 sellSourceBefore,
                uint256 sellDestBefore
            ) = abi.decode(hookData, (address, address, address, uint256, uint256, uint256));

            if (sellSourceToken != address(0)) {
                uint256 sellSourceAfter = IERC20Balance(sellSourceToken).balanceOf(sellAccount);
                if (sellSourceBefore > sellSourceAfter && sellSourceBefore - sellSourceAfter > sellMaxOutflow) {
                    revert SourceOverspent();
                }
            }
            uint256 sellDestAfter = IERC20Balance(sellDestToken).balanceOf(sellAccount);
            if (sellDestAfter <= sellDestBefore) revert DestBalanceDidNotIncrease();
            return;
        }

        (address account, address sourceToken, uint256 maxOutflow, uint256 sourceBefore) =
            abi.decode(hookData, (address, address, uint256, uint256));

        uint256 sourceAfter = IERC20Balance(sourceToken).balanceOf(account);
        // Catches a draw against a residual allowance left by an earlier buy: more source left
        // the account than this batch authorised. `maxOutflow` is the approval PLUS the fee
        // transfers `preCheck` cleared, because both leave the account inside this window.
        if (sourceBefore > sourceAfter && sourceBefore - sourceAfter > maxOutflow) revert SourceOverspent();
    }

    // ─────────────────────────── Internals ───────────────────────────

    /// @dev MODE_SELL pre-check: either a native ETH sell (`[tagRoute, venue{value > 0}]`) or
    ///      an ERC-20 sell (`[tagRoute, approve(venue, amount), venue{value: 0}]`). No fee
    ///      transfers permitted, never approves `destToken` (USDC), and `postCheck` asserts
    ///      `destToken` balance strictly increased inside the account.
    function _preCheckSell(
        bytes32 grantId,
        SpendGrant storage grant,
        Execution[] memory executions,
        Execution memory venue,
        uint256 approvalIndex
    ) private returns (bytes memory) {
        if (grant.destToken == address(0)) revert BadGrant();
        bool isNative = approvalIndex == type(uint256).max;
        if (executions.length != (isNative ? 2 : 3)) revert BadKernelCall();

        uint256 destBefore = IERC20Balance(grant.destToken).balanceOf(msg.sender);

        if (isNative) {
            if (venue.value == 0 || venue.value > grant.maxSpend) revert BadApprovalAmount();
            _enforceAndRecordSpend(grantId, venue.value, grant.cooldown, grant.window, grant.windowBudget);
            emit SpendGrantChecked(msg.sender, grantId, grant.mode);
            return abi.encode(msg.sender, address(0), grant.destToken, venue.value, uint256(0), destBefore);
        }

        if (venue.value != 0) revert BadKernelCall();
        Execution memory approval = executions[approvalIndex];
        if (approval.target == address(0) || approval.target == grant.destToken) revert BadTarget();
        if (approval.callData.length != 4 + 32 * 2) revert BadApprovalCalldata();

        address spender = address(uint160(_word(approval.callData, 4)));
        if (spender != venue.target) revert SpenderIsNotVenue();

        uint256 authorized = _word(approval.callData, 36);
        if (authorized == 0) revert BadApprovalAmount();

        _enforceAndRecordSpend(grantId, 1, grant.cooldown, 0, 0);
        emit SpendGrantChecked(msg.sender, grantId, grant.mode);
        return abi.encode(
            msg.sender,
            approval.target,
            grant.destToken,
            authorized,
            IERC20Balance(approval.target).balanceOf(msg.sender),
            destBefore
        );
    }

    function _decodeExecutions(bytes calldata msgData) private pure returns (Execution[] memory executions) {
        bytes calldata kernelMsgData = msgData;
        bytes4 selector = _selectorCalldata(kernelMsgData);
        if (selector == KERNEL_EXECUTE_USER_OP_SELECTOR) {
            if (kernelMsgData.length < 8) revert BadKernelCall();
            kernelMsgData = kernelMsgData[4:];
            selector = _selectorCalldata(kernelMsgData);
        }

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
    }

    /// @dev The approve pins the source token and caps the outflow. `spender == venue` is what
    ///      stops an allowance being left with a contract the batch never calls — a dangling
    ///      approval is drainable in a LATER transaction, beyond the reach of any single-tx
    ///      outcome check, so it cannot be left to `postCheck`.
    function _validateApproval(Execution memory approval, address venue, SpendGrant storage grant)
        private
        view
        returns (uint256 authorized)
    {
        if (approval.target != grant.sourceToken) revert BadTarget();
        if (approval.callData.length != 4 + 32 * 2) revert BadApprovalCalldata();

        address spender = address(uint160(_word(approval.callData, 4)));
        if (spender != venue) revert SpenderIsNotVenue();

        authorized = _word(approval.callData, 36);
        if (authorized == 0 || authorized > grant.maxSpend) revert BadApprovalAmount();
    }

    function _validateFeeTransfers(
        Execution[] memory executions,
        uint256 venueIndex,
        uint256 approvalIndex,
        address sourceToken,
        uint256 authorized
    ) private view returns (uint256 feeTotal) {
        bool sawPerAccountFee;
        bool sawGlobalFee;

        for (uint256 i = 0; i < executions.length; i++) {
            if (i == venueIndex || i == approvalIndex) continue;
            Execution memory ex = executions[i];
            if (ex.target == address(this)) continue; // the tag
            if (_selectorMemory(ex.callData) != ERC20_TRANSFER_SELECTOR) revert UnsupportedSelector();
            if (ex.callData.length != 4 + 32 * 2) revert BadFeeTransfer();
            if (ex.target != sourceToken) revert BadFeeTransfer();

            address to = address(uint160(_word(ex.callData, 4)));
            uint256 amount = _word(ex.callData, 36);
            if (amount == 0) revert BadFeeTransfer();
            // Summed so `postCheck` can bill it. A fee transfer moves the SOURCE token out of the
            // account inside the measurement window, so an outflow bound of `authorized` alone
            // would flag every fee-bearing batch as an overspend.
            feeTotal += amount;

            uint16 maxBps = globalFeeRecipientMaxBps[to];
            if (maxBps > 0) {
                if (sawGlobalFee) revert DuplicateExecution();
                sawGlobalFee = true;
                if (amount > (authorized * maxBps) / 10000) revert BadFeeTransfer();
            } else {
                if (sawPerAccountFee) revert DuplicateExecution();
                sawPerAccountFee = true;
                FeeConfig storage cfg = feeConfig[msg.sender];
                if (cfg.recipient == address(0) || to != cfg.recipient) revert BadFeeTransfer();
                if (amount > cfg.maxUnits) revert BadFeeTransfer();
            }
        }
    }

    /// @dev The six bridge checks. Note that NONE of them reads user-registered destination data:
    ///      the out-token, the chain and the floor are all global config, and recipient plus
    ///      refund address are implicit in `msg.sender`. That is what makes changing a corridor an
    ///      owner tx instead of a migration.
    function _checkBridgeDeposit(bytes memory callData, SpendGrant storage grant, uint256 authorized) private view {
        // Two bridges, one deposit shape. Either Across V4 entrypoint — the swap-and-bridge
        // variant is what LI.FI returns whenever the route carries a fee-collection step, i.e.
        // on every real buy for our integrator — or LI.FI's own Intents escrow, which its
        // router now picks for this corridor more often than Across. Both decode to the same
        // `BridgeDeposit`, so the six checks below are shared and neither bridge gets a
        // weaker set of bounds than the other.
        bytes4 selector = _selectorMemory(callData);
        BridgeDeposit memory deposit;
        if (_isBridgeDepositSelector(selector)) {
            deposit = _decodeBridgeDeposit(callData);
        } else if (_isIntentEscrowDepositSelector(selector)) {
            deposit = _decodeIntentEscrowDeposit(callData);
        } else {
            revert UnsupportedSelector();
        }

        if (deposit.sourceToken != grant.sourceToken) revert BadTarget();
        if (deposit.amountIn > authorized) revert BadApprovalAmount();

        // 1 — the destination asset is one we vetted, on a chain we vetted.
        if (!allowedOutTokens[deposit.destinationChainId][deposit.outputToken]) revert OutTokenNotAllowed();

        // 2 — it lands on the account itself. Both recipient fields are bound; see BridgeDeposit.
        if (deposit.recipient != msg.sender) revert UnexpectedRecipient();
        if (deposit.receiverAddress != address(0) && deposit.receiverAddress != msg.sender) {
            revert UnexpectedRecipient();
        }

        // 3 — an unfilled deposit refunds to the account, not to somebody else. This pairs with
        //     the floor below: the floor is a MINIMUM, so an absurdly HIGH `outputAmount` passes
        //     it, goes unfilled, expires, and refunds — which is a theft vector unless the refund
        //     address is bound. Neither check covers for the other.
        if (deposit.refundAddress != address(0) && deposit.refundAddress != msg.sender) {
            revert UnexpectedRefundAddress();
        }

        // 4 — no destination payload. A non-empty message can carry a destination execution, which
        //     would let the second leg ride inside the first and never face its own guardrail.
        //     Pinning it empty is what makes the two legs independently verifiable. On the escrow
        //     route the payload is the order's destination-swap array rather than a bridge
        //     message; the decoder surfaces its length here so this check covers both unchanged.
        if (deposit.hasDestinationCall || deposit.messageLength != 0) revert MessageNotEmpty();

        // 5 — value floor, two terms. Sound here only because both sides are rate-pinned
        //     stablecoins: a flat percentage on a volatile destination would be wrong by
        //     construction, which is exactly the workaround the previous hook needed.
        //     Measured on `bridgedAmount`, not `amountIn`: a source step legitimately consumes the
        //     difference, so comparing the pre-step amount to the output would charge LI.FI's fee
        //     collection against the bridge's slippage budget and reject sound routes.
        uint256 proportional = (deposit.bridgedAmount * floorBps[deposit.destinationChainId]) / 10000;
        uint256 absolute = flatAllowance[deposit.destinationChainId];
        uint256 tolerated = proportional > absolute ? proportional : absolute;
        if (deposit.outputAmount + tolerated < deposit.bridgedAmount) revert BridgeFloorBreached();
    }

    /// @dev The CCTP checks. Unlike `_checkBridgeDeposit`, the destination is USER-registered
    ///      data (`solanaMintRecipient`), because a Solana token account cannot be implied by
    ///      `msg.sender`. Everything else matches the other modes: the approval already capped
    ///      the amount and debited the window.
    function _checkCctpSolanaBurn(bytes memory callData, SpendGrant storage grant, uint256 authorized) private view {
        if (_selectorMemory(callData) != CCTP_DEPOSIT_FOR_BURN_SELECTOR) revert UnsupportedSelector();
        // Seven static words after the selector; anything else is not this function's encoding.
        if (callData.length != 4 + 32 * 7) revert BadKernelCall();

        uint256 amount = _word(callData, 4);
        uint256 destinationDomain = _word(callData, 36);
        bytes32 mintRecipient = bytes32(_word(callData, 68));
        address burnToken = address(uint160(_word(callData, 100)));
        bytes32 destinationCaller = bytes32(_word(callData, 132));
        uint256 maxFee = _word(callData, 164);
        uint256 minFinalityThreshold = _word(callData, 196);

        // 1 — burns the grant's token, no more than the approval cleared.
        if (burnToken != grant.sourceToken) revert BadTarget();
        if (amount == 0 || amount > authorized) revert BadApprovalAmount();

        // 2 — to Solana, into the one token account the account registered for itself.
        if (destinationDomain != CCTP_SOLANA_DOMAIN) revert CctpBadDestination();
        bytes32 registered = solanaMintRecipient[msg.sender];
        if (registered == bytes32(0)) revert CctpRecipientUnset();
        if (mintRecipient != registered) revert UnexpectedRecipient();

        // 3 — anyone may complete the mint, so arrival never depends on Setova being up.
        if (destinationCaller != bytes32(0)) revert CctpCallerNotOpen();

        // 4 — Circle's fee stays under the owner-set ceiling.
        if (maxFee > (amount * cctpMaxFeeBps) / 10000 + cctpFlatFee) revert CctpFeeTooHigh();

        // 5 — a finality level CCTP defines.
        if (minFinalityThreshold != CCTP_FAST_FINALITY && minFinalityThreshold != CCTP_STANDARD_FINALITY) {
            revert CctpBadFinality();
        }
    }
}
