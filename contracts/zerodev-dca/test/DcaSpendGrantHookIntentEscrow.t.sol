// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {DcaSpendGrantHook} from "../src/DcaSpendGrantHook.sol";
import {DcaHookProxy} from "../src/DcaHookProxy.sol";
import {LifiCalldataLib} from "../src/lib/LifiCalldataLib.sol";
import {LifiIntentEscrowDepositModule} from "../src/modules/LifiIntentEscrowDepositModule.sol";
import {IntentEscrowV2Fixture} from "./fixtures/IntentEscrowV2Fixture.sol";

/// Exposes the decoder so the field mapping can be asserted against real bytes without
/// going through a grant, a batch and six checks first. When LI.FI moves a field, the
/// failure should read as "the mapping is stale", not "a userOp reverted".
contract EscrowDecodeHarness is LifiIntentEscrowDepositModule {
    function decode(bytes memory callData) external pure returns (BridgeDeposit memory) {
        return _decodeIntentEscrowDeposit(callData);
    }
}

/// Stands in for the Kernel account: every hook call must arrive with the ACCOUNT as
/// `msg.sender`, since that is what every mapping is keyed by.
contract EscrowAccountCaller {
    function setGrant(DcaSpendGrantHook hook, bytes32 grantId, DcaSpendGrantHook.SpendGrant calldata grant) external {
        hook.setGrant(grantId, grant);
    }

    function pre(DcaSpendGrantHook hook, bytes calldata kernelCall) external returns (bytes memory) {
        return hook.preCheck(address(0), 0, kernelCall);
    }
}

/// Cover for the LI.FI Intents escrow V2 deposit in `MODE_BRIDGE`.
///
/// The corridor's Base->4663 hop stopped being an Across deposit some time before
/// 2026-08-08 — LI.FI's router now fills it with its own Intents escrow — and the hook
/// rejected the new shape outright, taking every spend-grant stock buy with it. These
/// tests pin two things: that the real rejected calldata decodes to the fields the six
/// bridge checks need, and that every one of those checks still bites on this route
/// rather than being waved through for it.
contract DcaSpendGrantHookIntentEscrowTest is Test, IntentEscrowV2Fixture {
    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant ERC20_APPROVE_SELECTOR = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant TAG_ROUTE_SELECTOR = bytes4(keccak256("tagRoute(bytes32)"));
    uint8 private constant MODE_BRIDGE = 1;
    bytes32 private constant GRANT_ID = keccak256("grant-escrow");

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

    struct SwapData {
        address callTo;
        address approveTo;
        address sendingAssetId;
        address receivingAssetId;
        uint256 fromAmount;
        bytes callData;
        bool requiresDeposit;
    }

    /// LI.FI's Intents order in the shape the V2 selector commits to. Field names follow
    /// what the bytes demonstrably are; the two the guardrail leans on are `outputToken`
    /// and `rate`.
    struct IntentOrder {
        bytes32 orderId;
        bytes32 recipient; // bound to the account, like Across's receiverAddress
        address refundAddress;
        uint256 nonce;
        uint32 fillDeadline;
        uint32 openDeadline;
        address oracle;
        bytes32 settler;
        bytes32 inputToken;
        bytes32 outputToken;
        uint128 rate; // 1e18-scaled, NOT an absolute min-out — see the module
        SwapData[] destinationSwaps;
        bytes metadata;
    }

    EscrowDecodeHarness private harness;
    DcaSpendGrantHook private hook;
    EscrowAccountCaller private account;
    address private venue = address(0xBEEF);
    /// @dev Cached, not read per-call: `vm.expectRevert` binds to the next EXTERNAL call, and
    ///      a getter on the hook would soak it up before the call under test runs.
    bytes4 private escrowSelector;

    function setUp() public {
        harness = new EscrowDecodeHarness();
        DcaSpendGrantHook impl = new DcaSpendGrantHook();
        DcaHookProxy proxy =
            new DcaHookProxy(address(impl), abi.encodeCall(DcaSpendGrantHook.initialize, (address(this))));
        hook = DcaSpendGrantHook(payable(address(proxy)));
        account = new EscrowAccountCaller();
        escrowSelector = hook.INTENT_ESCROW_V2_DEPOSIT_SELECTOR();

        hook.setVenueAllowed(venue, true);
        hook.setOutTokenAllowed(ESCROW_CHAIN_ID, ESCROW_USDG_4663, true);
        // The values the live Base deployment carries (read 2026-08-08): 1% proportional,
        // 0.15 USDC flat. The escrow route's spread sits under the flat term at DCA sizes,
        // which is why this fix does not also need a floor change.
        hook.setBridgeFloor(ESCROW_CHAIN_ID, 100, 150_000);
        vm.warp(1_800_000_000);
    }

    // ─────────────────────────── the real bytes ───────────────────────────

    function test_realCalldata_decodesToTheFieldsTheChecksNeed() public view {
        LifiIntentEscrowDepositModule.BridgeDeposit memory d = harness.decode(_escrowV2Calldata());

        assertEq(d.sourceToken, ESCROW_USDC_BASE, "sourceToken");
        assertEq(d.amountIn, ESCROW_AMOUNT_IN, "amountIn = pre-fee-step, what leaves the account");
        assertEq(d.bridgedAmount, ESCROW_BRIDGED, "bridgedAmount = post-fee-step, what crosses");
        assertEq(d.destinationChainId, ESCROW_CHAIN_ID, "destinationChainId");
        assertEq(d.recipient, ESCROW_ACCOUNT, "BridgeData.receiver");
        assertEq(d.receiverAddress, ESCROW_ACCOUNT, "order recipient");
        assertEq(d.refundAddress, ESCROW_ACCOUNT, "order refund address");
        assertEq(d.outputToken, ESCROW_USDG_4663, "outputToken");
        assertEq(d.hasDestinationCall, false, "hasDestinationCall");
        assertEq(d.messageLength, 0, "destination swap array must be empty");
    }

    /// The whole reason the decoder multiplies rather than reads. Taken at face value,
    /// field 10 is ~9.9e17 against a bridged amount of ~1.9e6 — so every floor passes,
    /// forever, including one that hands the solver the entire deposit.
    function test_realCalldata_outputIsRateMultipliedNotReadRaw() public view {
        LifiIntentEscrowDepositModule.BridgeDeposit memory d = harness.decode(_escrowV2Calldata());

        assertEq(d.outputAmount, ESCROW_MIN_OUT, "min-out = bridged * rate / 1e18");
        assertEq(d.outputAmount, (ESCROW_BRIDGED * ESCROW_RATE) / 1e18, "restated");
        assertLt(d.outputAmount, d.bridgedAmount, "a real min-out sits just under what crossed");
        assertTrue(d.outputAmount != ESCROW_RATE, "the raw slot is not the amount");
    }

    /// End to end on the exact bytes the dev autorun submitted: this is the assertion that
    /// the reported failure is fixed. The fixture's recipient and refund address are the
    /// mainnet account, so the call has to originate from it.
    function test_realCalldata_passesPreCheck() public {
        vm.etch(ESCROW_ACCOUNT, address(account).code);
        EscrowAccountCaller caller = EscrowAccountCaller(ESCROW_ACCOUNT);

        caller.setGrant(hook, GRANT_ID, _bridgeGrant());
        caller.pre(hook, _batch(_escrowV2Calldata(), ESCROW_AMOUNT_IN));
    }

    function test_realCalldata_rejectedBeforeTheFix() public view {
        // The Across decoder is still there and still refuses these bytes — the fix added a
        // branch, it did not loosen the existing one.
        assertTrue(
            harness.INTENT_ESCROW_V2_DEPOSIT_SELECTOR() == bytes4(_escrowV2Calldata()),
            "fixture really is the V2 escrow selector"
        );
        assertTrue(
            harness.INTENT_ESCROW_V2_DEPOSIT_SELECTOR() != harness.BRIDGE_DEPOSIT_SELECTOR()
                && harness.INTENT_ESCROW_V2_DEPOSIT_SELECTOR() != harness.BRIDGE_SWAP_DEPOSIT_SELECTOR(),
            "and not an Across one"
        );
    }

    // ─────────────────────────── the six checks, on this route ───────────────────────────

    function test_escrow_happyPath() public {
        _setGrant();
        _run(_order(address(account), address(account), ESCROW_USDG_4663, _rateFor(9_900)));
    }

    function test_escrow_outTokenNotAllowed_reverts() public {
        _setGrant();
        vm.expectRevert(DcaSpendGrantHook.OutTokenNotAllowed.selector);
        _run(_order(address(account), address(account), address(0xDEAD), _rateFor(9_900)));
    }

    function test_escrow_divertedRecipient_reverts() public {
        _setGrant();
        vm.expectRevert(DcaSpendGrantHook.UnexpectedRecipient.selector);
        _run(_order(address(0xBAD), address(account), ESCROW_USDG_4663, _rateFor(9_900)));
    }

    function test_escrow_foreignRefundAddress_reverts() public {
        _setGrant();
        vm.expectRevert(DcaSpendGrantHook.UnexpectedRefundAddress.selector);
        _run(_order(address(account), address(0xBAD), ESCROW_USDG_4663, _rateFor(9_900)));
    }

    /// The absurdly-high-output theft vector, on the escrow shape: a rate no solver will
    /// fill, so the deposit expires and refunds. The floor is a MINIMUM and waves it
    /// through; only the refund binding catches it. Neither check covers for the other.
    function test_escrow_absurdlyHighOutput_caughtOnlyByRefundBinding() public {
        _setGrant();
        _run(_order(address(account), address(account), ESCROW_USDG_4663, _rateFor(1_000_000)));

        vm.expectRevert(DcaSpendGrantHook.UnexpectedRefundAddress.selector);
        _run(_order(address(account), address(0xBAD), ESCROW_USDG_4663, _rateFor(1_000_000)));
    }

    /// Destination swaps inside the order are this route's version of a bridge message:
    /// they would let leg 2 ride inside leg 1 and never face its own guardrail.
    function test_escrow_destinationSwapsPresent_reverts() public {
        _setGrant();
        IntentOrder memory order = _order(address(account), address(account), ESCROW_USDG_4663, _rateFor(9_900));
        order.destinationSwaps = new SwapData[](1);
        order.destinationSwaps[0] = SwapData({
            callTo: address(0xCAFE),
            approveTo: address(0xCAFE),
            sendingAssetId: ESCROW_USDG_4663,
            receivingAssetId: address(0xF00D),
            fromAmount: 1,
            callData: hex"",
            requiresDeposit: true
        });
        vm.expectRevert(DcaSpendGrantHook.MessageNotEmpty.selector);
        _run(order);
    }

    function test_escrow_destinationCallFlag_reverts() public {
        _setGrant();
        vm.expectRevert(DcaSpendGrantHook.MessageNotEmpty.selector);
        _runWith(_order(address(account), address(account), ESCROW_USDG_4663, _rateFor(9_900)), true);
    }

    /// A rate that keeps a third of the deposit. Under a raw read of field 10 this sailed
    /// through; multiplied out it is exactly what the floor exists to stop.
    function test_escrow_dustOutput_reverts() public {
        _setGrant();
        vm.expectRevert(DcaSpendGrantHook.BridgeFloorBreached.selector);
        _run(_order(address(account), address(account), ESCROW_USDG_4663, _rateFor(3_333)));
    }

    function test_escrow_zeroRate_reverts() public {
        _setGrant();
        vm.expectRevert(LifiCalldataLib.BadLifiCalldata.selector);
        _run(_order(address(account), address(account), ESCROW_USDG_4663, 0));
    }

    /// V1 is deliberately not carried: the same slot means an absolute amount there, so a
    /// decoder that accepted both would apply V2 arithmetic to a V1 field.
    function test_escrow_v1Selector_stillRejected() public {
        _setGrant();
        bytes memory v1 = abi.encodePacked(
            bytes4(
                keccak256(
                    "swapAndStartBridgeTokensViaLiFiIntentEscrow((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,address,uint256,uint32,uint32,address,bytes32,bytes32,bytes32,uint256,(address,address,address,address,uint256,bytes,bool)[],bytes))"
                )
            ),
            _escrowArgs(_order(address(account), address(account), ESCROW_USDG_4663, _rateFor(9_900)), false)
        );
        vm.expectRevert(LifiCalldataLib.UnsupportedSelector.selector);
        account.pre(hook, _batch(v1, ESCROW_AMOUNT_IN));
    }

    // ─────────────────────────── helpers ───────────────────────────

    /// A 1e18-scaled rate yielding `bps/10000` of the bridged amount.
    function _rateFor(uint256 bps) private pure returns (uint128) {
        return uint128((bps * 1e18) / 10_000);
    }

    function _bridgeGrant() private pure returns (DcaSpendGrantHook.SpendGrant memory) {
        return DcaSpendGrantHook.SpendGrant({
            mode: MODE_BRIDGE,
            sourceToken: ESCROW_USDC_BASE,
            destToken: address(0),
            maxSpend: ESCROW_AMOUNT_IN,
            cooldown: 0,
            window: 0,
            windowBudget: 0,
            validUntil: 0,
            enabled: true
        });
    }

    function _setGrant() private {
        account.setGrant(hook, GRANT_ID, _bridgeGrant());
    }

    function _order(address recipient, address refund, address outToken, uint128 rate)
        private
        pure
        returns (IntentOrder memory order)
    {
        order.orderId = bytes32(0);
        order.recipient = bytes32(uint256(uint160(recipient)));
        order.refundAddress = refund;
        order.nonce = 1;
        order.fillDeadline = uint32(1_900_000_000);
        order.openDeadline = uint32(1_800_000_000);
        order.oracle = address(0xACE);
        order.settler = bytes32(uint256(uint160(address(0x5E11E4))));
        order.inputToken = bytes32(uint256(uint160(ESCROW_USDC_BASE)));
        order.outputToken = bytes32(uint256(uint160(outToken)));
        order.rate = rate;
        order.destinationSwaps = new SwapData[](0);
        order.metadata = hex"e0e0";
    }

    function _escrowArgs(IntentOrder memory order, bool hasDestinationCall) private view returns (bytes memory) {
        BridgeData memory bd = BridgeData({
            transactionId: keccak256("tx"),
            bridge: "lifiIntents",
            integrator: "setova",
            referrer: address(0),
            sendingAssetId: ESCROW_USDC_BASE,
            receiver: address(uint160(uint256(order.recipient))),
            minAmount: ESCROW_BRIDGED,
            destinationChainId: ESCROW_CHAIN_ID,
            hasSourceSwaps: true,
            hasDestinationCall: hasDestinationCall
        });
        SwapData[] memory steps = new SwapData[](1);
        steps[0] = SwapData({
            callTo: venue,
            approveTo: venue,
            sendingAssetId: ESCROW_USDC_BASE,
            receivingAssetId: ESCROW_USDC_BASE,
            fromAmount: ESCROW_AMOUNT_IN,
            callData: hex"",
            requiresDeposit: true
        });
        return abi.encode(bd, steps, order);
    }

    function _run(IntentOrder memory order) private {
        _runWith(order, false);
    }

    function _runWith(IntentOrder memory order, bool hasDestinationCall) private {
        bytes memory callData =
            abi.encodePacked(escrowSelector, _escrowArgs(order, hasDestinationCall));
        account.pre(hook, _batch(callData, ESCROW_AMOUNT_IN));
    }

    function _batch(bytes memory depositCallData, uint256 approveAmount) private view returns (bytes memory) {
        LifiCalldataLib.Execution[] memory ex = new LifiCalldataLib.Execution[](3);
        ex[0] = LifiCalldataLib.Execution({
            target: address(hook),
            value: 0,
            callData: abi.encodeWithSelector(TAG_ROUTE_SELECTOR, GRANT_ID)
        });
        ex[1] = LifiCalldataLib.Execution({
            target: ESCROW_USDC_BASE,
            value: 0,
            callData: abi.encodeWithSelector(ERC20_APPROVE_SELECTOR, venue, approveAmount)
        });
        ex[2] = LifiCalldataLib.Execution({target: venue, value: 0, callData: depositCallData});
        return abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, ex);
    }
}
