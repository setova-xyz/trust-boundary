// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RelayBoundsOnlyModule} from "./RelayBoundsOnlyModule.sol";

/// @title RobinhoodIntentsModule
/// @notice Decoder for LI.FI's Intent-escrow facet, used by the Robinhood Chain (4663)
///         DCA leg 2 (USDG -> tokenized stock). The escrow deposit is filled by a
///         solver in a later transaction, but the order's settlement terms —
///         `(outputToken, minAmount, receiver)` — are committed ON-CHAIN in the deposit
///         calldata, and LI.FI's escrow only pays the solver once it delivers
///         >= minAmount of outputToken to receiver. So those terms are enforceable, not
///         hints: we decode the output token + min-out and treat leg 2 as a TOKEN-PINNED
///         route (which stock, and >= a floor), not merely bounds-only.
///
///         The route's source token + amount are still left as sentinels (0) so the main
///         hook pins them from the approval (a fixed USDG ceiling) — leg-2's USDG input
///         varies with the bridge fee, so pinning it from calldata would make the
///         routeKey unstable across buys. What stays OFF-chain is only price fairness:
///         whether `minAmount` is fair vs the live stock price (no on-chain stock oracle).
abstract contract RobinhoodIntentsModule is RelayBoundsOnlyModule {
    bytes4 public constant LIFI_INTENT_ESCROW_SWAP_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaLiFiIntentEscrow((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,address,uint256,uint32,uint32,address,bytes32,bytes32,bytes32,uint256,(address,address,address,address,uint256,bytes,bool)[],bytes))"
        )
    );

    // V2 of the same escrow facet (LI.FI migrated the Intents escrow V1 -> V2, 2026-07-10).
    // The ONLY ABI difference is the order tuple's field 10 (minAmount): `uint256` in V1,
    // `uint128` in V2. Both are static value types occupying exactly one 32-byte head slot,
    // so the field offsets below are IDENTICAL for V1 and V2 and `_decodeIntentEscrow`
    // decodes both unchanged (a `uint128` value is left-padded to a full word, so `_word`
    // reads the same numeric value). The selector dispatch just needs to recognise V2 too.
    bytes4 public constant LIFI_INTENT_ESCROW_V2_SWAP_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaLiFiIntentEscrowV2((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,address,uint256,uint32,uint32,address,bytes32,bytes32,bytes32,uint128,(address,address,address,address,uint256,bytes,bool)[],bytes))"
        )
    );

    // The intent order is the 3rd argument; within its tuple head, field 9 is the
    // outputToken and field 10 is the minAmount (verified against real mainnet calldata,
    // tx 0xf99664c2…672162c5). Byte offsets into the order tuple:
    uint256 private constant ORDER_OUTPUT_TOKEN_OFFSET = 9 * 32;
    uint256 private constant ORDER_MIN_AMOUNT_OFFSET = 10 * 32;

    function _decodeIntentEscrow(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        bytes memory args = _args(callData);

        // Recipient + destination chain from the standard LI.FI BridgeData (arg 1).
        (BridgeData memory bridgeData,) = abi.decode(args, (BridgeData, SwapData[]));
        if (bridgeData.receiver == address(0) || bridgeData.destinationChainId == 0) revert BadLifiCalldata();
        route.recipient = bridgeData.receiver;
        route.destinationChainId = bridgeData.destinationChainId;

        // Output token + min-out from the intent order (arg 3). The order tuple offset is
        // the 3rd word of the args head; its head fields 9/10 are the settlement terms.
        uint256 orderOffset = _word(args, 64);
        if (orderOffset + ORDER_MIN_AMOUNT_OFFSET + 32 > args.length) revert BadLifiCalldata();
        route.destinationToken = address(uint160(_word(args, orderOffset + ORDER_OUTPUT_TOKEN_OFFSET)));
        route.minAmountOut = _word(args, orderOffset + ORDER_MIN_AMOUNT_OFFSET);
        if (route.destinationToken == address(0) || route.minAmountOut == 0) revert BadLifiCalldata();

        // sourceToken + amountIn intentionally left 0 -> the main hook pins them from the
        // approval (the USDG ceiling), keeping the routeKey stable across buys.
    }
}
