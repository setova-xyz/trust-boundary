// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DcaSpendGrantHook} from "../src/DcaSpendGrantHook.sol";
import {DcaHookProxy} from "../src/DcaHookProxy.sol";

interface Vm {
    function warp(uint256 newTimestamp) external;
    function expectRevert(bytes4 revertData) external;
}

/// @dev Balance is directly settable so a test can simulate what the batch did between
///      `preCheck` and `postCheck` — which is exactly the window Kernel runs the batch in.
contract MockERC20 {
    mapping(address => uint256) public balanceOf;

    function setBalance(address account, uint256 amount) external {
        balanceOf[account] = amount;
    }
}

/// @dev Stands in for the Kernel account: every hook call must arrive with the ACCOUNT as
///      `msg.sender`, since that is what every mapping is keyed by.
contract AccountCaller {
    function setGrant(DcaSpendGrantHook hook, bytes32 grantId, DcaSpendGrantHook.SpendGrant calldata grant) external {
        hook.setGrant(grantId, grant);
    }

    function setFeeConfig(DcaSpendGrantHook hook, address recipient, uint256 maxUnits) external {
        hook.setFeeConfig(recipient, maxUnits);
    }

    function pre(DcaSpendGrantHook hook, bytes calldata kernelCall) external returns (bytes memory) {
        return hook.preCheck(address(0), 0, kernelCall);
    }

    function post(DcaSpendGrantHook hook, bytes calldata hookData) external {
        hook.postCheck(hookData);
    }
}

contract DcaSpendGrantHookTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    struct BridgeData {
        bytes32 transactionId;
        string bridge;
        string integrator;
        address referrer;
        address sendingAssetId;
        address receiver;
        uint256 minAmount;
        uint256 destinationChainId;
        bool hasSourceSwaps;
        bool hasDestinationCall;
    }

    struct AcrossV4Data {
        bytes32 receiverAddress;
        bytes32 refundAddress;
        bytes32 sendingAssetId;
        bytes32 receivingAssetId;
        uint256 outputAmount;
        uint128 outputAmountMultiplier;
        bytes32 exclusiveRelayer;
        uint32 quoteTimestamp;
        uint32 fillDeadline;
        uint32 exclusivityParameter;
        bytes message;
    }

    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant ERC20_APPROVE_SELECTOR = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant ERC20_TRANSFER_SELECTOR = bytes4(keccak256("transfer(address,uint256)"));
    bytes4 private constant TAG_ROUTE_SELECTOR = bytes4(keccak256("tagRoute(bytes32)"));

    uint8 private constant MODE_BRIDGE = 1;
    uint8 private constant MODE_SWAP = 2;
    uint8 private constant MODE_SELL = 4;
    address private constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    uint256 private constant DEST_CHAIN = 4663;
    uint256 private constant SPEND = 10_000_000; // $10, 6dp
    bytes32 private constant GRANT_A = keccak256("grant-a");
    bytes32 private constant GRANT_B = keccak256("grant-b");

    DcaSpendGrantHook private hook;
    AccountCaller private account;
    MockERC20 private stable; // USDC / USDG
    MockERC20 private stock; // NVDA
    MockERC20 private other; // TSLA
    address private venue = address(0xBEEF);
    address private treasury = address(0xFEE0);

    function setUp() public {
        // Through the proxy, as production does: the implementation's constructor locks itself,
        // so the impl is never directly usable and ownership has no front-run window.
        DcaSpendGrantHook impl = new DcaSpendGrantHook();
        DcaHookProxy proxy =
            new DcaHookProxy(address(impl), abi.encodeCall(DcaSpendGrantHook.initialize, (address(this))));
        hook = DcaSpendGrantHook(payable(address(proxy)));
        account = new AccountCaller();
        stable = new MockERC20();
        stock = new MockERC20();
        other = new MockERC20();

        hook.setVenueAllowed(venue, true);
        hook.setOutTokenAllowed(DEST_CHAIN, address(stock), false); // bridge out-token set per test
        VM.warp(1_800_000_000);
    }

    // ─────────────────────────── helpers ───────────────────────────

    function _swapGrant() private view returns (DcaSpendGrantHook.SpendGrant memory) {
        return DcaSpendGrantHook.SpendGrant({
            mode: MODE_SWAP,
            sourceToken: address(stable),
            destToken: address(stock),
            maxSpend: SPEND,
            cooldown: 0,
            window: 0,
            windowBudget: 0,
            validUntil: 0,
            enabled: true
        });
    }

    function _bridgeGrant() private view returns (DcaSpendGrantHook.SpendGrant memory) {
        return DcaSpendGrantHook.SpendGrant({
            mode: MODE_BRIDGE,
            sourceToken: address(stable),
            destToken: address(0),
            maxSpend: SPEND,
            cooldown: 0,
            window: 0,
            windowBudget: 0,
            validUntil: 0,
            enabled: true
        });
    }

    function _batch(Execution[] memory executions) private pure returns (bytes memory) {
        return abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions);
    }

    function _tag(bytes32 grantId) private view returns (Execution memory) {
        return Execution({
            target: address(hook),
            value: 0,
            callData: abi.encodeWithSelector(TAG_ROUTE_SELECTOR, grantId)
        });
    }

    function _approve(address token, address spender, uint256 amount) private pure returns (Execution memory) {
        return Execution({
            target: token,
            value: 0,
            callData: abi.encodeWithSelector(ERC20_APPROVE_SELECTOR, spender, amount)
        });
    }

    /// @dev Deliberately meaningless calldata: the swap leg must not care.
    function _opaqueVenueCall(address target, bytes4 selector) private pure returns (Execution memory) {
        return Execution({target: target, value: 0, callData: abi.encodeWithSelector(selector, uint256(1), uint256(2))});
    }

    function _swapBatch(uint256 approveAmount) private view returns (bytes memory) {
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, approveAmount);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        return _batch(ex);
    }

    function _bridgeCallData(
        address outToken,
        address recipient,
        address refundAddress,
        uint256 amountIn,
        uint256 outputAmount,
        bool hasDestinationCall,
        bytes memory message
    ) private view returns (bytes memory) {
        BridgeData memory bd = BridgeData({
            transactionId: keccak256("tx"),
            bridge: "across",
            integrator: "setova",
            referrer: address(0),
            sendingAssetId: address(stable),
            receiver: recipient,
            minAmount: amountIn,
            destinationChainId: DEST_CHAIN,
            hasSourceSwaps: false,
            hasDestinationCall: hasDestinationCall
        });
        AcrossV4Data memory ad = AcrossV4Data({
            receiverAddress: bytes32(uint256(uint160(recipient))),
            refundAddress: bytes32(uint256(uint160(refundAddress))),
            sendingAssetId: bytes32(uint256(uint160(address(stable)))),
            receivingAssetId: bytes32(uint256(uint160(outToken))),
            outputAmount: outputAmount,
            outputAmountMultiplier: 0,
            exclusiveRelayer: bytes32(0),
            quoteTimestamp: 0,
            fillDeadline: 0,
            exclusivityParameter: 0,
            message: message
        });
        return abi.encodeWithSelector(hook.BRIDGE_DEPOSIT_SELECTOR(), bd, ad);
    }

    struct SwapData {
        address callTo;
        address approveTo;
        address sendingAssetId;
        address receivingAssetId;
        uint256 fromAmount;
        bytes callData;
        bool requiresDeposit;
    }

    /// `swapAndStartBridgeTokensViaAcrossV4` — BridgeData, one source step, AcrossV4Data.
    function _bridgeSwapCallData(uint256 leavesAccount, uint256 reachesBridge, uint256 outputAmount)
        private
        view
        returns (bytes memory)
    {
        BridgeData memory bd = BridgeData({
            transactionId: keccak256("tx"),
            bridge: "across",
            integrator: "setova",
            referrer: address(0),
            sendingAssetId: address(stable),
            receiver: address(account),
            minAmount: reachesBridge, // post-step: what actually crosses
            destinationChainId: DEST_CHAIN,
            hasSourceSwaps: true,
            hasDestinationCall: false
        });
        SwapData[] memory steps = new SwapData[](1);
        steps[0] = SwapData({
            callTo: venue,
            approveTo: venue,
            sendingAssetId: address(stable),
            receivingAssetId: address(stable),
            fromAmount: leavesAccount, // pre-step: what leaves the account
            callData: hex"",
            requiresDeposit: true
        });
        AcrossV4Data memory ad = AcrossV4Data({
            receiverAddress: bytes32(uint256(uint160(address(account)))),
            refundAddress: bytes32(uint256(uint160(address(account)))),
            sendingAssetId: bytes32(uint256(uint160(address(stable)))),
            receivingAssetId: bytes32(uint256(uint160(address(stock)))),
            outputAmount: outputAmount,
            outputAmountMultiplier: 0,
            exclusiveRelayer: bytes32(0),
            quoteTimestamp: 0,
            fillDeadline: 0,
            exclusivityParameter: 0,
            message: ""
        });
        return abi.encodeWithSelector(hook.BRIDGE_SWAP_DEPOSIT_SELECTOR(), bd, steps, ad);
    }

    function _bridgeBatch(bytes memory depositCallData, uint256 approveAmount) private view returns (bytes memory) {
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, approveAmount);
        ex[2] = Execution({target: venue, value: 0, callData: depositCallData});
        return _batch(ex);
    }

    /// @dev Fund, then run `preCheck`. Split from settlement so a test can put `expectRevert`
    ///      immediately before the call it expects to revert — `expectRevert` binds to the NEXT
    ///      call, so a combined helper would attach it to a `setBalance`.
    function _preSwap(uint256 approveAmount) private returns (bytes memory) {
        stable.setBalance(address(account), 1_000_000_000);
        stock.setBalance(address(account), 0);
        other.setBalance(address(account), 0);
        return account.pre(hook, _swapBatch(approveAmount));
    }

    /// @dev Simulate what the batch did in the window Kernel runs it in.
    function _settle(uint256 sourceSpent, address arriving, uint256 arrivingAmount) private {
        stable.setBalance(address(account), 1_000_000_000 - sourceSpent);
        MockERC20(arriving).setBalance(address(account), arrivingAmount);
    }

    function _runSwap(uint256 approveAmount, uint256 sourceSpent, address arriving, uint256 arrivingAmount) private {
        bytes memory hookData = _preSwap(approveAmount);
        _settle(sourceSpent, arriving, arrivingAmount);
        account.post(hook, hookData);
    }

    // ─────────────────────────── SWAP ───────────────────────────

    function test_swap_happyPath() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        _runSwap(SPEND, SPEND, address(stock), 5e18);
    }

    /// The uptime claim: an unrecognised venue selector is not merely tolerated — it is never read.
    function test_swap_opaqueCalldata_anySelector() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        stable.setBalance(address(account), 1_000_000_000);
        stock.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0x00000000));
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND);
        stock.setBalance(address(account), 1e18);
        account.post(hook, hookData);
    }

    /// THE reason the arrival assertion was removed, stated as a test rather than a comment.
    ///
    /// An intent/escrow venue takes the source token here and the solver delivers in a LATER
    /// transaction of its own. Nothing arrives inside this one. Under the old `postCheck` that
    /// reverted `DestinationTokenDidNotArrive`, which made the whole async venue class — the
    /// Robinhood 4663 leg 2 among them — unreachable on this hook. It must now pass.
    function test_swap_asyncFill_nothingArrivesInTx_passes() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        bytes memory hookData = _preSwap(SPEND);
        _settle(SPEND, address(stock), 0); // deposited to an escrow; the fill lands later
        account.post(hook, hookData);
    }

    /// The honest cost of that removal, also stated as a test so it can never be mistaken for an
    /// oversight: the destination is NO LONGER BOUND. A venue that delivers the wrong token, or
    /// the right token to somebody else, passes this hook. What still binds is the spend — see
    /// `test_swap_overspendBeyondApproval_reverts` — plus the owner venue allowlist, and the
    /// off-chain fair-value floor. Deliberate: see docs/decisions/2026-09-16-spend-permission-only-guardrail.md.
    function test_swap_divertedRecipient_nowPasses() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        bytes memory hookData = _preSwap(SPEND);
        _settle(SPEND, address(other), 5e18); // TSLA arrived, grant declared NVDA
        account.post(hook, hookData);
    }

    /// A draw against an allowance left by an earlier buy: more source left than was authorised.
    function test_swap_overspendBeyondApproval_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        bytes memory hookData = _preSwap(SPEND);
        _settle(SPEND + 1, address(stock), 5e18);
        VM.expectRevert(DcaSpendGrantHook.SourceOverspent.selector);
        account.post(hook, hookData);
    }

    /// A bridge deposit smuggled through an allowlisted venue. It no longer reverts — a bridge
    /// deposit and an intent-escrow deposit are indistinguishable at this layer, and permitting the
    /// second necessarily permits the first. The spend bound still applies to it.
    function test_swap_disguisedBridge_boundedBySpendOnly() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        stable.setBalance(address(account), 1_000_000_000);
        stock.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = Execution({
            target: venue,
            value: 0,
            callData: _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND, false, "")
        });
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND);
        account.post(hook, hookData);
    }

    /// Overspending is still caught on that same disguised-bridge shape, so "bounded by spend
    /// only" is a real bound and not an absence of one.
    function test_swap_disguisedBridge_stillCannotOverspend() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        bytes memory hookData = _preSwap(SPEND);
        _settle(SPEND + 1, address(stock), 0);
        VM.expectRevert(DcaSpendGrantHook.SourceOverspent.selector);
        account.post(hook, hookData);
    }

    /// A swap grant may now be minted with no destination token at all — an escrow route whose
    /// output the solver settles has no single one to declare, and the field binds nothing.
    function test_swap_registrationAcceptsZeroDestToken() public {
        DcaSpendGrantHook.SpendGrant memory g = _swapGrant();
        g.destToken = address(0);
        account.setGrant(hook, GRANT_A, g);
        bytes memory hookData = _preSwap(SPEND);
        _settle(SPEND, address(stock), 5e18);
        account.post(hook, hookData);
    }

    // ─────────────────────────── BRIDGE ───────────────────────────

    function _enableBridgeCorridor() private {
        hook.setOutTokenAllowed(DEST_CHAIN, address(stock), true);
        hook.setBridgeFloor(DEST_CHAIN, 100, 150_000); // 1% or 0.15 USDC, whichever is larger
    }

    function test_bridge_happyPath() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND - 50_000, false, "");
        bytes memory hookData = account.pre(hook, _bridgeBatch(deposit, SPEND));
        require(hookData.length == 0, "bridge must return empty hookData");
        account.post(hook, hookData); // early-returns, no measurement
    }

    /// The variant LI.FI ACTUALLY returns. A fee-collection step in the route switches the
    /// entrypoint from `startBridgeTokensViaAcrossV4` to `swapAndStartBridgeTokensViaAcrossV4`, and
    /// the first end-to-end worker run reverted `UnsupportedSelector` on every attempt because the
    /// decoder only accepted the plain one. Every earlier test passed while being wrong, because
    /// they all built the calldata from the same mistaken assumption instead of from a live quote.
    function test_bridge_swapAndBridgeVariant_isAccepted() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        // One source step consuming 0.02 (LI.FI's fee collection): 10.00 leaves the account, 9.98
        // reaches the bridge, 9.85 arrives — inside the 0.15 flat allowance measured on 9.98.
        bytes memory deposit = _bridgeSwapCallData(SPEND, SPEND - 20_000, SPEND - 170_000);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    /// The floor must be measured on what CROSSES the bridge, not on what leaves the account —
    /// otherwise the source step's spend is charged against the bridge's slippage budget and sound
    /// routes are rejected.
    function test_bridge_swapAndBridgeVariant_floorMeasuredOnBridgedAmount() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        // Output is exactly at the floor relative to the BRIDGED 9.98 (9.98 − 0.15 = 9.83).
        bytes memory ok = _bridgeSwapCallData(SPEND, SPEND - 20_000, SPEND - 170_000);
        account.pre(hook, _bridgeBatch(ok, SPEND));
        // One wei below it must still revert — the relaxation is about the basis, not the bound.
        bytes memory bad = _bridgeSwapCallData(SPEND, SPEND - 20_000, SPEND - 170_001);
        VM.expectRevert(DcaSpendGrantHook.BridgeFloorBreached.selector);
        account.pre(hook, _bridgeBatch(bad, SPEND));
    }

    function test_bridge_outTokenNotAllowed_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        hook.setBridgeFloor(DEST_CHAIN, 100, 150_000);
        bytes memory deposit =
            _bridgeCallData(address(other), address(account), address(account), SPEND, SPEND, false, "");
        VM.expectRevert(DcaSpendGrantHook.OutTokenNotAllowed.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    function test_bridge_divertedRecipient_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(0xBAD), address(account), SPEND, SPEND, false, "");
        VM.expectRevert(DcaSpendGrantHook.UnexpectedRecipient.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    function test_bridge_foreignRefundAddress_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(0xBAD), SPEND, SPEND, false, "");
        VM.expectRevert(DcaSpendGrantHook.UnexpectedRefundAddress.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    /// The floor is a MINIMUM, so an absurdly high outputAmount sails through it — goes unfilled,
    /// expires, and refunds. Only the refund binding catches this, which is why the two checks are
    /// a pair and neither covers for the other.
    function test_bridge_absurdlyHighOutput_caughtOnlyByRefundBinding() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        // Passes the floor happily with an own-account refund address.
        bytes memory ok =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND * 1000, false, "");
        account.pre(hook, _bridgeBatch(ok, SPEND));
        // Same absurd amount, foreign refund address → the actual vector, and it reverts.
        bytes memory bad =
            _bridgeCallData(address(stock), address(account), address(0xBAD), SPEND, SPEND * 1000, false, "");
        VM.expectRevert(DcaSpendGrantHook.UnexpectedRefundAddress.selector);
        account.pre(hook, _bridgeBatch(bad, SPEND));
    }

    function test_bridge_nonEmptyMessage_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND, false, hex"1234");
        VM.expectRevert(DcaSpendGrantHook.MessageNotEmpty.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    function test_bridge_destinationCallFlag_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND, true, "");
        VM.expectRevert(DcaSpendGrantHook.MessageNotEmpty.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    /// 1 wei of USDG for $10 of USDC: correct token, correct address, value gone. The floor is the
    /// only thing here, because nothing on this leg is measured.
    function test_bridge_dustOutput_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit = _bridgeCallData(address(stock), address(account), address(account), SPEND, 1, false, "");
        VM.expectRevert(DcaSpendGrantHook.BridgeFloorBreached.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    function test_bridge_exactlyAtFloor_passes() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        // $10 at 1% → tolerated 100_000; flat is 150_000, so max() picks the flat term.
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND - 150_000, false, "");
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    function test_bridge_oneWeiBelowFloor_reverts() public {
        account.setGrant(hook, GRANT_A, _bridgeGrant());
        _enableBridgeCorridor();
        bytes memory deposit =
            _bridgeCallData(address(stock), address(account), address(account), SPEND, SPEND - 150_001, false, "");
        VM.expectRevert(DcaSpendGrantHook.BridgeFloorBreached.selector);
        account.pre(hook, _bridgeBatch(deposit, SPEND));
    }

    /// Why the floor needs a second term: at 1%, a $1 bridge tolerates one cent, which a
    /// fixed-cost relayer fee blows through. The flat term keeps the smallest buys alive.
    function test_bridge_smallBuySurvivesViaFlatTerm() public {
        DcaSpendGrantHook.SpendGrant memory g = _bridgeGrant();
        g.maxSpend = 1_000_000; // $1
        account.setGrant(hook, GRANT_A, g);
        _enableBridgeCorridor();
        // 12c of fee: 1200 bps of a $1 buy — far past the percentage, inside the flat allowance.
        bytes memory deposit = _bridgeCallData(
            address(stock), address(account), address(account), 1_000_000, 1_000_000 - 120_000, false, ""
        );
        account.pre(hook, _bridgeBatch(deposit, 1_000_000));
    }

    // ─────────────────────────── batch shape + limits ───────────────────────────

    function test_approvalAboveMaxSpend_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        stable.setBalance(address(account), 1_000_000_000);
        VM.expectRevert(bytes4(keccak256("BadApprovalAmount()")));
        account.pre(hook, _swapBatch(SPEND + 1));
    }

    /// A ceiling, not an equality: approving less than the cap is normal and must pass.
    function test_approvalBelowMaxSpend_passes() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        _runSwap(SPEND - 200_000, SPEND - 200_000, address(stock), 5e18);
    }

    /// A dangling allowance is drainable in a LATER transaction, beyond any single-tx outcome
    /// check — so this cannot be deferred to postCheck.
    function test_approvalSpenderNotVenue_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), address(0xBAD), SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        VM.expectRevert(DcaSpendGrantHook.SpenderIsNotVenue.selector);
        account.pre(hook, _batch(ex));
    }

    function test_venueNotAllowed_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), address(0xBAD), SPEND);
        ex[2] = _opaqueVenueCall(address(0xBAD), bytes4(0xdeadbeef));
        VM.expectRevert(DcaSpendGrantHook.VenueNotAllowed.selector);
        account.pre(hook, _batch(ex));
    }

    function test_missingTag_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](2);
        ex[0] = _approve(address(stable), venue, SPEND);
        ex[1] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        VM.expectRevert(DcaSpendGrantHook.MissingGrantTag.selector);
        account.pre(hook, _batch(ex));
    }

    function test_missingApproval_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        VM.expectRevert(DcaSpendGrantHook.MissingApproval.selector);
        account.pre(hook, _batch(ex));
    }

    function test_twoVenueCalls_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = _opaqueVenueCall(venue, bytes4(0xfeedface));
        VM.expectRevert(DcaSpendGrantHook.DuplicateExecution.selector);
        account.pre(hook, _batch(ex));
    }

    function test_unknownGrant_reverts() public {
        VM.expectRevert(DcaSpendGrantHook.GrantNotFound.selector);
        account.pre(hook, _swapBatch(SPEND));
    }

    function test_disabledGrant_reverts() public {
        DcaSpendGrantHook.SpendGrant memory g = _swapGrant();
        g.enabled = false;
        account.setGrant(hook, GRANT_A, g);
        VM.expectRevert(DcaSpendGrantHook.GrantDisabled.selector);
        account.pre(hook, _swapBatch(SPEND));
    }

    function test_expiredGrant_reverts() public {
        DcaSpendGrantHook.SpendGrant memory g = _swapGrant();
        g.validUntil = uint64(block.timestamp - 1);
        account.setGrant(hook, GRANT_A, g);
        VM.expectRevert(DcaSpendGrantHook.GrantExpired.selector);
        account.pre(hook, _swapBatch(SPEND));
    }

    function test_cooldownEnforced() public {
        DcaSpendGrantHook.SpendGrant memory g = _swapGrant();
        g.cooldown = 1 days;
        account.setGrant(hook, GRANT_A, g);
        _runSwap(SPEND, SPEND, address(stock), 1e18);
        VM.expectRevert(bytes4(keccak256("IntervalNotElapsed()")));
        account.pre(hook, _swapBatch(SPEND));
        VM.warp(block.timestamp + 1 days);
        _runSwap(SPEND, SPEND, address(stock), 2e18);
    }

    function test_windowBudgetEnforced() public {
        DcaSpendGrantHook.SpendGrant memory g = _swapGrant();
        g.window = 7 days;
        g.windowBudget = SPEND + SPEND / 2; // room for one buy, not two
        account.setGrant(hook, GRANT_A, g);
        _runSwap(SPEND, SPEND, address(stock), 1e18);
        VM.expectRevert(bytes4(keccak256("BudgetExceeded()")));
        account.pre(hook, _swapBatch(SPEND));
    }

    /// The collision an opaque grantId exists to prevent: two plans identical in EVERY route fact,
    /// differing only by destination token, must not share one counter.
    function test_keySeparation_identicalRouteFactsDistinctCounters() public {
        DcaSpendGrantHook.SpendGrant memory a = _swapGrant();
        a.window = 7 days;
        a.windowBudget = SPEND;
        DcaSpendGrantHook.SpendGrant memory b = _swapGrant();
        b.destToken = address(other);
        b.window = 7 days;
        b.windowBudget = SPEND;
        account.setGrant(hook, GRANT_A, a);
        account.setGrant(hook, GRANT_B, b);

        _runSwap(SPEND, SPEND, address(stock), 1e18);

        // Grant A's budget is now exhausted; grant B's must be untouched.
        stable.setBalance(address(account), 1_000_000_000);
        other.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_B);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND);
        other.setBalance(address(account), 4e18);
        account.post(hook, hookData);
    }

    /// Grant selection still picks the right LIMITS — B's own maxSpend and counters — but no
    /// longer constrains which token comes back, because nothing does. Renamed rather than deleted
    /// so the change in meaning is visible in the diff.
    function test_grantSelection_deliveredTokenNoLongerConstrained() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        DcaSpendGrantHook.SpendGrant memory b = _swapGrant();
        b.destToken = address(other);
        account.setGrant(hook, GRANT_B, b);

        stable.setBalance(address(account), 1_000_000_000);
        other.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_B);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND);
        stock.setBalance(address(account), 5e18); // A's token arrived, not B's
        account.post(hook, hookData);
    }

    // ─────────────────────────── fee transfers ───────────────────────────

    /// The fee LEAVES the account, so the post-balance must reflect it. An earlier version of this
    /// test deducted only `SPEND`, which made it pass against an outflow bound of `authorized`
    /// alone — the bound was wrong and the test could not see it. Deduct both.
    function test_boundedGlobalFeeTransfer_passes() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        hook.setGlobalFeeRecipientMaxBps(treasury, 50); // 0.50% ceiling
        stable.setBalance(address(account), 1_000_000_000);
        stock.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, treasury, uint256(20_000))
        });
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND - 20_000);
        stock.setBalance(address(account), 5e18);
        account.post(hook, hookData);
    }

    /// Same shape with the per-account fee config rather than a global bps recipient — the other
    /// branch of `_validateFeeTransfers`, and it has to be summed too.
    function test_boundedPerAccountFeeTransfer_passes() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        account.setFeeConfig(hook, treasury, 30_000);
        stable.setBalance(address(account), 1_000_000_000);
        stock.setBalance(address(account), 0);
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, treasury, uint256(25_000))
        });
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND - 25_000);
        stock.setBalance(address(account), 5e18);
        account.post(hook, hookData);
    }

    /// The bound widens by the fee and NOT ONE UNIT MORE. One wei past `authorized + feeTotal` is
    /// still an overspend — this is what stops the sum from becoming a free allowance.
    function test_outflowOneUnitAboveApprovalPlusFee_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        hook.setGlobalFeeRecipientMaxBps(treasury, 50);
        stable.setBalance(address(account), 1_000_000_000);
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, treasury, uint256(20_000))
        });
        bytes memory hookData = account.pre(hook, _batch(ex));
        // A residual allowance from an earlier batch let the venue pull one unit extra.
        stable.setBalance(address(account), 1_000_000_000 - SPEND - 20_000 - 1);
        VM.expectRevert(bytes4(keccak256("SourceOverspent()")));
        account.post(hook, hookData);
    }

    /// With no fee in the batch the bound is unchanged — `feeTotal` is zero, so a fee-free
    /// overspend still reverts exactly where it did before.
    function test_feeFreeOverspend_stillReverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        stable.setBalance(address(account), 1_000_000_000);
        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        bytes memory hookData = account.pre(hook, _batch(ex));
        stable.setBalance(address(account), 1_000_000_000 - SPEND - 1);
        VM.expectRevert(bytes4(keccak256("SourceOverspent()")));
        account.post(hook, hookData);
    }

    function test_globalFeeAboveBps_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        hook.setGlobalFeeRecipientMaxBps(treasury, 50);
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, treasury, uint256(60_000))
        });
        VM.expectRevert(bytes4(keccak256("BadFeeTransfer()")));
        account.pre(hook, _batch(ex));
    }

    function test_unregisteredFeeRecipient_reverts() public {
        account.setGrant(hook, GRANT_A, _swapGrant());
        Execution[] memory ex = new Execution[](4);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));
        ex[3] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, address(0xBAD), uint256(1_000))
        });
        VM.expectRevert(bytes4(keccak256("BadFeeTransfer()")));
        account.pre(hook, _batch(ex));
    }

    // ─────────────────────────── postCheck is inert on its own ───────────────────────────

    /// Assert-only means a forged direct call has nothing to corrupt: it either reverts or passes,
    /// and in neither case does any state change. This is why no transient-storage guard exists.
    function test_postCheckDirectCall_isHarmless() public {
        stock.setBalance(address(this), 1);
        hook.postCheck(
            abi.encode(address(this), address(stable), address(stock), uint256(0), uint256(0), uint256(0))
        );
    }

    // ─────────────────────────── MODE_SELL (one-time EVM sell authorization) ───────────────────────────

    function _sellGrant() private view returns (DcaSpendGrantHook.SpendGrant memory) {
        return DcaSpendGrantHook.SpendGrant({
            mode: MODE_SELL,
            sourceToken: NATIVE_ETH,
            destToken: address(stable),
            maxSpend: 100 ether,
            cooldown: 0,
            window: 0,
            windowBudget: 0,
            validUntil: 0,
            enabled: true
        });
    }

    function test_sell_zeroDestToken_reverts() public {
        DcaSpendGrantHook.SpendGrant memory g = _sellGrant();
        g.destToken = address(0);
        VM.expectRevert(bytes4(keccak256("BadGrant()")));
        account.setGrant(hook, GRANT_A, g);
    }

    function test_sell_nativeEth_happyPath() public {
        account.setGrant(hook, GRANT_A, _sellGrant());
        stable.setBalance(address(account), 1_000_000);

        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: venue,
            value: 0.5 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        bytes memory hookData = account.pre(hook, _batch(ex));
        // Venue delivered USDC into the account.
        stable.setBalance(address(account), 1_000_000 + 900_000_000);
        account.post(hook, hookData);
    }

    function test_sell_nativeEth_noUsdcReceived_reverts() public {
        account.setGrant(hook, GRANT_A, _sellGrant());
        stable.setBalance(address(account), 1_000_000);

        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: venue,
            value: 0.5 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        bytes memory hookData = account.pre(hook, _batch(ex));
        // Diverted recipient: account's USDC balance did not increase.
        VM.expectRevert(bytes4(keccak256("DestBalanceDidNotIncrease()")));
        account.post(hook, hookData);
    }

    function test_sell_nativeEth_zeroValue_reverts() public {
        account.setGrant(hook, GRANT_A, _sellGrant());

        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: venue,
            value: 0,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        VM.expectRevert(bytes4(keccak256("BadApprovalAmount()")));
        account.pre(hook, _batch(ex));
    }

    function test_sell_nativeEth_aboveMaxSpend_reverts() public {
        account.setGrant(hook, GRANT_A, _sellGrant());

        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: venue,
            value: 101 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        VM.expectRevert(bytes4(keccak256("BadApprovalAmount()")));
        account.pre(hook, _batch(ex));
    }

    function test_sell_erc20_happyPath() public {
        account.setGrant(hook, GRANT_A, _sellGrant());
        stock.setBalance(address(account), 500);
        stable.setBalance(address(account), 1_000_000);

        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stock), venue, 500);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));

        bytes memory hookData = account.pre(hook, _batch(ex));
        stock.setBalance(address(account), 0);
        stable.setBalance(address(account), 1_000_000 + 25_000_000);
        account.post(hook, hookData);
    }

    function test_sell_erc20_cannotApproveDestTokenUsdc() public {
        account.setGrant(hook, GRANT_A, _sellGrant());

        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, 1_000_000);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));

        VM.expectRevert(bytes4(keccak256("BadTarget()")));
        account.pre(hook, _batch(ex));
    }

    function test_sell_erc20_overspendSource_reverts() public {
        account.setGrant(hook, GRANT_A, _sellGrant());
        stock.setBalance(address(account), 1_000);
        stable.setBalance(address(account), 1_000_000);

        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stock), venue, 500);
        ex[2] = _opaqueVenueCall(venue, bytes4(0xdeadbeef));

        bytes memory hookData = account.pre(hook, _batch(ex));
        // Residual allowance drained 501 instead of 500.
        stock.setBalance(address(account), 499);
        stable.setBalance(address(account), 2_000_000);
        VM.expectRevert(bytes4(keccak256("SourceOverspent()")));
        account.post(hook, hookData);
    }

    function test_sell_feeTransferRejected() public {
        account.setGrant(hook, GRANT_A, _sellGrant());
        hook.setGlobalFeeRecipientMaxBps(treasury, 50);

        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: venue,
            value: 0.5 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });
        ex[2] = Execution({
            target: address(stable),
            value: 0,
            callData: abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, treasury, uint256(100))
        });

        VM.expectRevert(bytes4(keccak256("BadKernelCall()")));
        account.pre(hook, _batch(ex));
    }

    function test_sell_unallowlistedVenue_reverts() public {
        account.setGrant(hook, GRANT_A, _sellGrant());

        Execution[] memory ex = new Execution[](2);
        ex[0] = _tag(GRANT_A);
        ex[1] = Execution({
            target: address(0xBAD),
            value: 0.5 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        VM.expectRevert(bytes4(keccak256("VenueNotAllowed()")));
        account.pre(hook, _batch(ex));
    }

    function test_swap_stillRejectsNativeValue() public {
        account.setGrant(hook, GRANT_A, _swapGrant());

        Execution[] memory ex = new Execution[](3);
        ex[0] = _tag(GRANT_A);
        ex[1] = _approve(address(stable), venue, SPEND);
        ex[2] = Execution({
            target: venue,
            value: 0.1 ether,
            callData: abi.encodeWithSelector(bytes4(0xdeadbeef), uint256(1))
        });

        VM.expectRevert(bytes4(keccak256("BadKernelCall()")));
        account.pre(hook, _batch(ex));
    }
}
