// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AcrossDepositModule} from "./AcrossDepositModule.sol";

/// @title LifiIntentEscrowDepositModule
/// @notice The SECOND deposit decoder `DcaSpendGrantHook` carries, alongside Across.
///
///         LI.FI's router now fills the Base->4663 hop of the stock corridor with its own
///         Intents escrow rather than Across — measured 2026-08-08 on `/advanced/routes`,
///         11 of 12 sampled tickers came back `lifiIntents` for leg 1. A decoder that knows
///         only Across therefore rejects the corridor's ordinary route with
///         `UnsupportedSelector`, which is what took every spend-grant stock buy down.
///
///         ── Why this is a decode and not a bounds-only pass ──
///
///         A bridge leg cannot be verified by outcome (the asset lands on a chain this
///         contract is not executing on), so in `MODE_BRIDGE` the decode IS the guardrail.
///         The escrow deposit commits its settlement terms on-chain — output token, min-out,
///         recipient, refund address — and LI.FI's escrow only pays the solver once it
///         delivers those terms. So all six bridge checks survive this route verbatim; none
///         of them has to be relaxed to let it through.
///
///         ── The one field that is NOT what its V1 name suggests ──
///
///         Order field 10 is a 1e18-scaled RATE in V2, not the absolute min-out that the
///         same slot held in V1. That is why LI.FI narrowed it from `uint256` to `uint128`.
///         Verified against live calldata (2026-08-08, Base USDC -> 4663 USDG):
///
///           bridgedAmount 1941135 * 990870804967197026 / 1e18 = 1923413
///           LI.FI quoted  toAmountMin                          = 1923417
///
///         Reading that slot as an absolute amount would compare ~0.99e18 against a floor
///         denominated in 6-decimal stable units — vacuously true, i.e. no floor at all.
///         `_decodeIntentEscrowDeposit` multiplies it out instead.
///
///         ── Decimal assumption, stated because the floor depends on it ──
///
///         `outputAmount` and `bridgedAmount` are compared directly by the hook's value
///         floor, which is sound only while both sides are same-decimal rate-pinned stables
///         (USDC 6dp -> USDG 6dp). That is the same assumption the Across path already
///         documents, and it is held in place by `allowedOutTokens`, which is owner-set: a
///         new out-token with different decimals needs the floor revisited, not just an
///         allowlist entry.
abstract contract LifiIntentEscrowDepositModule is AcrossDepositModule {
    /// @notice `swapAndStartBridgeTokensViaLiFiIntentEscrowV2((BridgeData),(SwapData)[],(Order))`.
    /// @dev    V2 only, deliberately. V1 (`…LiFiIntentEscrow`, 0x73e72e5a) is not reachable from
    ///         the current corridor, and its field-10 semantics differ (see above) — carrying it
    ///         here would be dead decode surface with a live footgun in it.
    bytes4 public constant INTENT_ESCROW_V2_DEPOSIT_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaLiFiIntentEscrowV2((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,address,uint256,uint32,uint32,address,bytes32,bytes32,bytes32,uint128,(address,address,address,address,uint256,bytes,bool)[],bytes))"
        )
    );

    // Byte offsets into the order tuple's head. Field 1 is the destination-side recipient
    // (bytes32, cross-VM shaped) and field 2 the source-side refund address; both are the
    // depositing account in every observed quote, and the hook binds BOTH to `msg.sender`
    // rather than picking one — the same reasoning that binds Across's `receiver` and
    // `receiverAddress` together.
    uint256 private constant ORDER_RECIPIENT_OFFSET = 1 * 32;
    uint256 private constant ORDER_REFUND_ADDRESS_OFFSET = 2 * 32;
    uint256 private constant ORDER_OUTPUT_TOKEN_OFFSET = 9 * 32;
    uint256 private constant ORDER_OUTPUT_RATE_OFFSET = 10 * 32;
    /// @dev Field 11 is the DESTINATION swap array. Non-empty means the second leg rides
    ///      inside the first, which is exactly what bridge check 4 exists to forbid — so it
    ///      is surfaced as `messageLength` and falls under that check unchanged.
    uint256 private constant ORDER_DEST_SWAPS_OFFSET = 11 * 32;
    /// @dev Field 12 is LI.FI's own order metadata blob. Intentionally unbound: it is routing
    ///      bookkeeping, not a destination execution, and it is non-empty on every real quote.
    uint256 private constant ORDER_MIN_HEAD_WORDS = 12;

    uint256 private constant RATE_SCALE = 1e18;

    function _isIntentEscrowDepositSelector(bytes4 selector) internal pure returns (bool) {
        return selector == INTENT_ESCROW_V2_DEPOSIT_SELECTOR;
    }

    /// @dev Pure decode into the SAME `BridgeDeposit` the Across path produces, so the hook's
    ///      six checks are shared rather than duplicated per bridge.
    function _decodeIntentEscrowDeposit(bytes memory callData) internal pure returns (BridgeDeposit memory deposit) {
        bytes memory args = _args(callData);

        // The order tuple is the third argument and is read by offset; the first two decode
        // normally. Decoding a prefix of the argument list is well-defined — the head slots
        // this reads are positionally fixed.
        (BridgeData memory bridgeData, SwapData[] memory sourceSwaps) = abi.decode(args, (BridgeData, SwapData[]));

        // Same split as Across: with a source step present (LI.FI's fee collection), what
        // LEAVES the account is the step's input, while what crosses is `minAmount`.
        deposit.sourceToken = sourceSwaps.length > 0 ? sourceSwaps[0].sendingAssetId : bridgeData.sendingAssetId;
        deposit.amountIn = sourceSwaps.length > 0 ? sourceSwaps[0].fromAmount : bridgeData.minAmount;
        deposit.bridgedAmount = bridgeData.minAmount;
        deposit.destinationChainId = bridgeData.destinationChainId;
        deposit.recipient = bridgeData.receiver;
        deposit.hasDestinationCall = bridgeData.hasDestinationCall;

        uint256 orderOffset = _word(args, 64);
        // Bounds-check the whole head before any `_word` read: `_word` is raw `mload` and
        // would silently return adjacent memory past the end of `args`.
        if (orderOffset > args.length || args.length - orderOffset < ORDER_MIN_HEAD_WORDS * 32) {
            revert BadLifiCalldata();
        }

        deposit.receiverAddress = _addressFromBytes32(bytes32(_word(args, orderOffset + ORDER_RECIPIENT_OFFSET)));
        deposit.refundAddress = _addressFromBytes32(bytes32(_word(args, orderOffset + ORDER_REFUND_ADDRESS_OFFSET)));
        deposit.outputToken = _addressFromBytes32(bytes32(_word(args, orderOffset + ORDER_OUTPUT_TOKEN_OFFSET)));

        // The settlement terms, multiplied out. See the note above on why this is not a
        // straight read.
        uint256 rate = _word(args, orderOffset + ORDER_OUTPUT_RATE_OFFSET);
        if (rate == 0) revert BadLifiCalldata();
        deposit.outputAmount = (deposit.bridgedAmount * rate) / RATE_SCALE;

        // Dynamic-member head slots hold an offset relative to the START OF THE TUPLE.
        uint256 destSwapsOffset = orderOffset + _word(args, orderOffset + ORDER_DEST_SWAPS_OFFSET);
        if (destSwapsOffset > args.length || args.length - destSwapsOffset < 32) revert BadLifiCalldata();
        deposit.messageLength = _word(args, destSwapsOffset);

        if (deposit.sourceToken == address(0) || deposit.outputToken == address(0)) revert BadLifiCalldata();
        if (deposit.amountIn == 0 || deposit.destinationChainId == 0) revert BadLifiCalldata();
    }
}
