// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LifiCalldataLib} from "../lib/LifiCalldataLib.sol";

/// @title AcrossRouteModule
/// @notice Decoders for LI.FI's Across bridge facets — V3 (packed + min ERC20) and V4
///         (both the swap+bridge and the plain bridge entrypoints). These carry the
///         destination token + min-out on the source chain, so they support fully
///         enforced (or oracle-free token-pinned) routes, not just bounds-only.
abstract contract AcrossRouteModule is LifiCalldataLib {
    bytes4 public constant LIFI_ACROSS_V3_ERC20_PACKED_SELECTOR =
        bytes4(keccak256("startBridgeTokensViaAcrossV3ERC20Packed()"));
    bytes4 public constant LIFI_ACROSS_V3_ERC20_MIN_SELECTOR = bytes4(
        keccak256(
            "startBridgeTokensViaAcrossV3ERC20Min((bytes32,address,address,uint64,address,uint256,address,uint32,uint32,uint32,bytes),address,uint256)"
        )
    );
    bytes4 public constant LIFI_ACROSS_V4_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaAcrossV4((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,bytes32,bytes32,uint256,uint128,bytes32,uint32,uint32,uint32,bytes))"
        )
    );
    // Plain bridge (no source swaps): source token + amount come from BridgeData, not
    // a SwapData[]. This is what LI.FI returns for a USDC→USDG Base→4663 bridge (the
    // Robinhood leg 1) — see docs/tasks/dca-robinhood-chain.
    bytes4 public constant LIFI_START_BRIDGE_ACROSS_V4_SELECTOR = bytes4(
        keccak256(
            "startBridgeTokensViaAcrossV4((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(bytes32,bytes32,bytes32,bytes32,uint256,uint128,bytes32,uint32,uint32,uint32,bytes))"
        )
    );
    bytes4 public constant ONE_INCH_SWAP_SELECTOR =
        bytes4(keccak256("swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)"));

    function _decodeAcrossV3Erc20Packed(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        if (callData.length < 176) revert BadLifiCalldata();

        route.recipient = _packedAddress(callData, 12);
        route.sourceToken = _packedAddress(callData, 52);
        route.amountIn = _packedUint128(callData, 72);
        route.destinationChainId = _packedUint32(callData, 88);
        route.destinationToken = _packedAddress(callData, 92);
        route.minAmountOut = _packedUint256(callData, 112);

        if (
            route.recipient == address(0) || route.sourceToken == address(0) || route.destinationToken == address(0)
                || route.amountIn == 0 || route.minAmountOut == 0 || route.destinationChainId == 0
        ) revert BadLifiCalldata();
    }

    function _decodeAcrossV3Erc20Min(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        (AcrossV3Parameters memory parameters, address sendingAssetId, uint256 inputAmount) =
            abi.decode(_args(callData), (AcrossV3Parameters, address, uint256));

        route.sourceToken = sendingAssetId;
        route.destinationToken = parameters.receivingAssetId;
        route.destinationChainId = parameters.destinationChainId;
        route.recipient = parameters.receiver;
        route.amountIn = inputAmount;
        route.minAmountOut = parameters.outputAmount;

        if (
            route.recipient == address(0) || route.sourceToken == address(0) || route.destinationToken == address(0)
                || route.amountIn == 0 || route.minAmountOut == 0 || route.destinationChainId == 0
        ) revert BadLifiCalldata();
    }

    function _decodeAcrossV4(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        (BridgeData memory bridgeData, SwapData[] memory sourceSwaps, AcrossV4Data memory acrossData) =
            abi.decode(_args(callData), (BridgeData, SwapData[], AcrossV4Data));

        route.sourceToken = sourceSwaps.length > 0 ? sourceSwaps[0].sendingAssetId : bridgeData.sendingAssetId;
        route.amountIn = sourceSwaps.length > 0 ? sourceSwaps[0].fromAmount : bridgeData.minAmount;
        _fillAcrossV4Destination(route, bridgeData, acrossData);
    }

    /// @dev Plain Across V4 bridge (no source swaps). Source is always BridgeData.
    function _decodeStartBridgeAcrossV4(bytes memory callData) internal pure returns (DecodedRoute memory route) {
        (BridgeData memory bridgeData, AcrossV4Data memory acrossData) =
            abi.decode(_args(callData), (BridgeData, AcrossV4Data));

        route.sourceToken = bridgeData.sendingAssetId;
        route.amountIn = bridgeData.minAmount;
        _fillAcrossV4Destination(route, bridgeData, acrossData);
    }

    /// @dev Shared destination resolution for both Across V4 entrypoints: reads the
    ///      destination token / recipient / min-out from either the destination-call
    ///      message (1inch dest swap) or directly from AcrossV4Data.
    function _fillAcrossV4Destination(
        DecodedRoute memory route,
        BridgeData memory bridgeData,
        AcrossV4Data memory acrossData
    ) private pure {
        route.destinationChainId = bridgeData.destinationChainId;

        if (bridgeData.hasDestinationCall) {
            (bytes32 transactionId, SwapData[] memory destinationSwaps, address receiver) =
                abi.decode(acrossData.message, (bytes32, SwapData[], address));
            if (transactionId != bridgeData.transactionId || destinationSwaps.length == 0) revert BadLifiCalldata();
            SwapData memory firstDestinationSwap = destinationSwaps[0];
            SwapData memory lastDestinationSwap = destinationSwaps[destinationSwaps.length - 1];
            if (firstDestinationSwap.sendingAssetId != _addressFromBytes32(acrossData.receivingAssetId)) {
                revert BadLifiCalldata();
            }
            route.destinationToken = lastDestinationSwap.receivingAssetId;
            route.recipient = receiver;
            route.minAmountOut = _decodeDestinationSwapMinAmountOut(lastDestinationSwap);
            route.oracleAmountIn = firstDestinationSwap.fromAmount;
        } else {
            route.destinationToken = _addressFromBytes32(acrossData.receivingAssetId);
            route.recipient = bridgeData.receiver;
            route.minAmountOut = acrossData.outputAmount;
        }

        if (
            route.recipient == address(0) || route.sourceToken == address(0) || route.destinationToken == address(0)
                || route.amountIn == 0 || route.destinationChainId == 0
        ) revert BadLifiCalldata();
    }

    function _decodeDestinationSwapMinAmountOut(SwapData memory swapData) private pure returns (uint256 minAmountOut) {
        if (_selectorMemory(swapData.callData) == ONE_INCH_SWAP_SELECTOR) {
            (, OneInchSwapDescription memory description,) =
                abi.decode(_args(swapData.callData), (address, OneInchSwapDescription, bytes));
            if (description.srcToken != swapData.sendingAssetId || description.dstToken != swapData.receivingAssetId) {
                revert BadLifiCalldata();
            }
            return description.minReturnAmount;
        }

        revert UnsupportedSelector();
    }
}
