// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LifiCalldataLib} from "../lib/LifiCalldataLib.sol";

/// @title LifiSwapModule
/// @notice Decoders for LI.FI's generic same-chain swap and the Permit2 / EIP-2612
///         diamond wrappers. The wrappers only unwrap to the inner diamond calldata +
///         permit token/amount; the main hook re-dispatches the inner calldata through
///         `_decodeLifi` so wrapping composes with every bridge decoder.
abstract contract LifiSwapModule is LifiCalldataLib {
    bytes4 public constant LIFI_SWAP_TOKENS_GENERIC_SELECTOR = bytes4(
        keccak256(
            "swapTokensGeneric(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    // GenericSwapFacetV3 gas-optimized same-chain swaps. LI.FI's API returns these
    // (not the generic variant) for same-chain routes — Single = one SwapData,
    // Multiple = SwapData[]; "ToNative" delivers the chain's native asset (the last
    // swap's receivingAssetId is address(0), remapped to NATIVE_TOKEN_SENTINEL so the
    // route-policy token+oracle floor still binds instead of falling through to the
    // bounds-only path).
    bytes4 public constant LIFI_SWAP_SINGLE_V3_ERC20_TO_ERC20_SELECTOR = bytes4(
        keccak256(
            "swapTokensSingleV3ERC20ToERC20(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool))"
        )
    );
    bytes4 public constant LIFI_SWAP_SINGLE_V3_ERC20_TO_NATIVE_SELECTOR = bytes4(
        keccak256(
            "swapTokensSingleV3ERC20ToNative(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool))"
        )
    );
    bytes4 public constant LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR = bytes4(
        keccak256(
            "swapTokensMultipleV3ERC20ToERC20(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    bytes4 public constant LIFI_SWAP_MULTIPLE_V3_ERC20_TO_NATIVE_SELECTOR = bytes4(
        keccak256(
            "swapTokensMultipleV3ERC20ToNative(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    // Canonical native-asset placeholder. Native-out LI.FI swaps encode the output
    // as address(0) in swapData; the decoder remaps to this so route.destinationToken
    // is non-zero and the token match + oracle floor in _validateRoutePolicy apply.
    address internal constant NATIVE_TOKEN_SENTINEL = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    // Robinhood Chain. On 4663 the DCA leg-2 (USDG -> tokenized stock) is a same-chain
    // GenericSwapFacetV3 swap (e.g. the `fly` solver), but its USDG input VARIES per buy
    // (the Across bridge fee on leg-1 makes the bridged USDG non-constant). Like the
    // intent leg, its amountIn therefore can't be pinned from calldata — see
    // _clearVariableInputOnRobinhood.
    uint256 internal constant ROBINHOOD_CHAIN_ID = 4663;

    /// @dev On Robinhood (4663), clear a same-chain swap route's sourceToken/amountIn so
    ///      the main hook pins them from the approval ceiling (the exact USDG the diamond
    ///      is authorised to pull) instead of the variable per-buy swap input — keeping the
    ///      routeKey stable across buys, exactly as RobinhoodIntentsModule does for the
    ///      intent leg. destinationToken + minAmountOut stay pinned. No-op on every other
    ///      chain, so Base/Unichain same-chain swaps keep their exact-amount pinning.
    function _clearVariableInputOnRobinhood(DecodedRoute memory route) internal view {
        if (block.chainid == ROBINHOOD_CHAIN_ID) {
            route.sourceToken = address(0);
            route.amountIn = 0;
        }
    }

    bytes4 public constant LIFI_CALL_DIAMOND_WITH_PERMIT2_SELECTOR =
        bytes4(keccak256("callDiamondWithPermit2(bytes,((address,uint256),uint256,uint256),bytes)"));
    bytes4 public constant LIFI_CALL_DIAMOND_WITH_PERMIT2_WITNESS_SELECTOR =
        bytes4(keccak256("callDiamondWithPermit2Witness(bytes,address,((address,uint256),uint256,uint256),bytes)"));
    bytes4 public constant LIFI_CALL_DIAMOND_WITH_EIP2612_SELECTOR =
        bytes4(keccak256("callDiamondWithEIP2612Signature(address,uint256,uint256,uint8,bytes32,bytes32,bytes)"));

    function _decodeSwapTokensGeneric(bytes memory callData) internal view returns (DecodedRoute memory route) {
        (,,, address receiver, uint256 minAmount, SwapData[] memory swapData) =
            abi.decode(_args(callData), (bytes32, string, string, address, uint256, SwapData[]));
        if (swapData.length == 0) revert BadLifiCalldata();

        SwapData memory firstSwap = swapData[0];
        SwapData memory lastSwap = swapData[swapData.length - 1];
        if (firstSwap.sendingAssetId == address(0) || lastSwap.receivingAssetId == address(0)) {
            revert BadLifiCalldata();
        }
        if (receiver == address(0) || firstSwap.fromAmount == 0 || minAmount == 0) revert BadLifiCalldata();

        route.sourceToken = firstSwap.sendingAssetId;
        route.destinationToken = lastSwap.receivingAssetId;
        route.destinationChainId = block.chainid;
        route.recipient = receiver;
        route.amountIn = firstSwap.fromAmount;
        route.minAmountOut = minAmount;
        _clearVariableInputOnRobinhood(route);
    }

    /// @dev Decode a GenericSwapFacetV3 `swapTokensMultipleV3ERC20To{ERC20,Native}`
    ///      call (SwapData[] tail, identical layout to swapTokensGeneric). LI.FI may
    ///      prepend a fee-collector hop (USDC→USDC), so the source token/amount come
    ///      from the first swap and the destination from the last.
    function _decodeSwapTokensMultipleV3(bytes memory callData, bool nativeOut)
        internal
        view
        returns (DecodedRoute memory route)
    {
        (,,, address receiver, uint256 minAmount, SwapData[] memory swapData) =
            abi.decode(_args(callData), (bytes32, string, string, address, uint256, SwapData[]));
        if (swapData.length == 0) revert BadLifiCalldata();
        route = _v3SwapRoute(swapData[0], swapData[swapData.length - 1], receiver, minAmount, nativeOut);
    }

    /// @dev Decode a GenericSwapFacetV3 `swapTokensSingleV3ERC20To{ERC20,Native}` call
    ///      (a single SwapData struct). Source and destination come from the same swap.
    function _decodeSwapTokensSingleV3(bytes memory callData, bool nativeOut)
        internal
        view
        returns (DecodedRoute memory route)
    {
        (,,, address receiver, uint256 minAmount, SwapData memory swapData) =
            abi.decode(_args(callData), (bytes32, string, string, address, uint256, SwapData));
        route = _v3SwapRoute(swapData, swapData, receiver, minAmount, nativeOut);
    }

    /// @dev Shared route builder for the V3-optimized swap decoders. For native-out
    ///      routes the last swap's receivingAssetId is address(0); it is remapped to
    ///      NATIVE_TOKEN_SENTINEL so the destination-token pin still binds.
    function _v3SwapRoute(
        SwapData memory firstSwap,
        SwapData memory lastSwap,
        address receiver,
        uint256 minAmount,
        bool nativeOut
    ) private view returns (DecodedRoute memory route) {
        if (firstSwap.sendingAssetId == address(0)) revert BadLifiCalldata();
        if (receiver == address(0) || firstSwap.fromAmount == 0 || minAmount == 0) revert BadLifiCalldata();

        address destinationToken;
        if (nativeOut) {
            if (lastSwap.receivingAssetId != address(0)) revert BadLifiCalldata();
            destinationToken = NATIVE_TOKEN_SENTINEL;
        } else {
            if (lastSwap.receivingAssetId == address(0)) revert BadLifiCalldata();
            destinationToken = lastSwap.receivingAssetId;
        }

        route.sourceToken = firstSwap.sendingAssetId;
        route.destinationToken = destinationToken;
        route.destinationChainId = block.chainid;
        route.recipient = receiver;
        route.amountIn = firstSwap.fromAmount;
        route.minAmountOut = minAmount;
        _clearVariableInputOnRobinhood(route);
    }

    /// @dev Unwraps a Permit2 / EIP-2612 diamond wrapper to the inner diamond calldata
    ///      and the permit token/amount. The caller recurses into `_decodeLifi(inner)`.
    ///      Returns (inner, 0-addr, 0) when `selector` is not a wrapper.
    function _unwrapPermit(bytes4 selector, bytes memory callData)
        internal
        pure
        returns (bool matched, bytes memory inner, address permitToken, uint256 permitAmount)
    {
        if (selector == LIFI_CALL_DIAMOND_WITH_PERMIT2_SELECTOR) {
            (bytes memory diamondCalldata, PermitTransferFrom memory permit,) =
                abi.decode(_args(callData), (bytes, PermitTransferFrom, bytes));
            return (true, diamondCalldata, permit.permitted.token, permit.permitted.amount);
        }
        if (selector == LIFI_CALL_DIAMOND_WITH_PERMIT2_WITNESS_SELECTOR) {
            (bytes memory diamondCalldata,, PermitTransferFrom memory permit,) =
                abi.decode(_args(callData), (bytes, address, PermitTransferFrom, bytes));
            return (true, diamondCalldata, permit.permitted.token, permit.permitted.amount);
        }
        if (selector == LIFI_CALL_DIAMOND_WITH_EIP2612_SELECTOR) {
            (address tokenAddress, uint256 amount,,,,, bytes memory diamondCalldata) =
                abi.decode(_args(callData), (address, uint256, uint256, uint8, bytes32, bytes32, bytes));
            return (true, diamondCalldata, tokenAddress, amount);
        }
        return (false, callData, address(0), 0);
    }
}
