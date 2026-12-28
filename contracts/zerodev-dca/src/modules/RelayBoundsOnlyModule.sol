// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LifiCalldataLib} from "../lib/LifiCalldataLib.sol";

/// @title RelayBoundsOnlyModule
/// @notice Decoder for LI.FI intent/solver bridges (Relay depository) that expose the
///         standard LI.FI `BridgeData` (recipient + destination chain) but commit the
///         destination token + min-out in an off-chain-signed order — so those are
///         absent from the source-chain calldata. Reads only what is on-chain and
///         leaves sourceToken/amountIn as sentinels (0); the main hook pins them from
///         the approval execution and routes the result through the bounds-only branch
///         (destinationToken == 0), verifying token + fair value off-chain.
///
///         `_decodeBoundsOnlyFromBridgeData` is intentionally BridgeData-only (it
///         decodes `(BridgeData, SwapData[])` and ignores the bridge-specific tail),
///         so it is shared by any facet whose first two args are `(BridgeData,
///         SwapData[])` — including the LI.FI Intent-escrow facet (see
///         RobinhoodIntentsModule).
abstract contract RelayBoundsOnlyModule is LifiCalldataLib {
    bytes4 public constant LIFI_RELAY_DEPOSITORY_SWAP_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaRelayDepository((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,address))"
        )
    );

    function _decodeBoundsOnlyFromBridgeData(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        (BridgeData memory bridgeData,) = abi.decode(_args(callData), (BridgeData, SwapData[]));
        if (bridgeData.receiver == address(0) || bridgeData.destinationChainId == 0) {
            revert BadLifiCalldata();
        }
        route.recipient = bridgeData.receiver;
        route.destinationChainId = bridgeData.destinationChainId;
    }
}
