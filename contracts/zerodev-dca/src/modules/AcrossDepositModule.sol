// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LifiCalldataLib} from "../lib/LifiCalldataLib.sol";

/// @title AcrossDepositModule
/// @notice The ONE deposit decoder `DcaSpendGrantHook` carries, and the only third-party ABI
///         anywhere on its critical path.
///
///         A bridge leg cannot be verified by outcome: the asset lands on a chain this contract
///         is not executing on, so there is no balance to measure. That is physics, not a vendor
///         concession — and it is the entire reason a decoder exists here at all. Every other
///         mode (`MODE_SWAP`) measures instead, and reads no calldata whatsoever.
///
///         Scope is deliberately one function. `startBridgeTokensViaAcrossV4` is what LI.FI
///         returns for a plain USDC->USDG Base->4663 bridge (no source swaps), which is the only
///         bridge shape the DCA stock corridor produces. The four-selector Across surface the
///         previous hook carried existed for corridors this contract does not serve; carrying
///         them here would be dead decode surface.
///
///         Adding a second bridge (CCTP v2, direct-to-SpokePool) costs one function plus one
///         `mode` constant — registration, not redesign. Notably, going direct to Across's
///         SpokePool would remove LI.FI's *wrapper* (`transactionId`, `integrator`, `referrer`,
///         the hand-packed byte layouts) which versions on LI.FI's schedule independently of
///         Across. That is a route-source change, not a guardrail change, and is deferred.
abstract contract AcrossDepositModule is LifiCalldataLib {
    /// @notice `startBridgeTokensViaAcrossV4((BridgeData),(AcrossV4Data))` — the plain-bridge
    ///         entrypoint (no source swaps: source token + amount come from `BridgeData`).
    bytes4 public constant BRIDGE_DEPOSIT_SELECTOR = bytes4(
        keccak256(
            "startBridgeTokensViaAcrossV4((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(bytes32,bytes32,bytes32,bytes32,uint256,uint128,bytes32,uint32,uint32,uint32,bytes))"
        )
    );

    /// @notice `swapAndStartBridgeTokensViaAcrossV4((BridgeData),(SwapData)[],(AcrossV4Data))` —
    ///         the SAME Across deposit with source steps in front of it.
    ///
    ///         Required, not optional: LI.FI returns this variant whenever the route carries a
    ///         `feeCollection` step, which it does for our integrator. A live USDC→USDG Base→4663
    ///         quote comes back as this selector, so a decoder that accepts only the plain
    ///         entrypoint reverts `UnsupportedSelector` on every real buy — which is exactly what
    ///         the first end-to-end worker run hit. Both are listed in the predecessor's
    ///         allowlist for the same reason.
    bytes4 public constant BRIDGE_SWAP_DEPOSIT_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaAcrossV4((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,bytes32,bytes32,uint256,uint128,bytes32,uint32,uint32,uint32,bytes))"
        )
    );

    /// @dev True for either Across V4 deposit entrypoint.
    function _isBridgeDepositSelector(bytes4 selector) internal pure returns (bool) {
        return selector == BRIDGE_DEPOSIT_SELECTOR || selector == BRIDGE_SWAP_DEPOSIT_SELECTOR;
    }

    /// @notice Every field the six BRIDGE checks need, and nothing else.
    /// @dev    `recipient` and `receiverAddress` are BOTH surfaced deliberately. The deposit
    ///         carries the destination recipient twice — once in LI.FI's `BridgeData.receiver`
    ///         and once in Across's own `AcrossV4Data.receiverAddress`. The previous hook read
    ///         only the former. Binding both costs one comparison and removes any question about
    ///         which one the bridge actually honours.
    struct BridgeDeposit {
        address sourceToken;
        /// @dev What LEAVES the account — the pre-source-step amount when steps are present.
        uint256 amountIn;
        /// @dev What actually crosses the bridge. Equals `amountIn` on the plain entrypoint; on the
        ///      swap-and-bridge variant it is the post-step amount, which is what the value floor
        ///      must be measured against.
        uint256 bridgedAmount;
        uint256 destinationChainId;
        address recipient; // BridgeData.receiver
        address receiverAddress; // AcrossV4Data.receiverAddress
        address outputToken;
        uint256 outputAmount;
        address refundAddress;
        bool hasDestinationCall;
        uint256 messageLength;
    }

    /// @dev Pure decode. Validation lives in the hook, so this stays a lens over calldata with
    ///      no policy opinion of its own.
    function _decodeBridgeDeposit(bytes memory callData) internal pure returns (BridgeDeposit memory deposit) {
        bytes4 selector = _selectorMemory(callData);
        BridgeData memory bridgeData;
        AcrossV4Data memory acrossData;
        address sourceToken;
        uint256 amountIn;

        if (selector == BRIDGE_SWAP_DEPOSIT_SELECTOR) {
            SwapData[] memory sourceSwaps;
            (bridgeData, sourceSwaps, acrossData) = abi.decode(_args(callData), (BridgeData, SwapData[], AcrossV4Data));
            // With source steps present, `BridgeData.minAmount` is what remains AFTER them, so the
            // spend the account actually authorises is the first step's input. Reading minAmount
            // here would under-state the outflow and make the floor compare the wrong two numbers.
            sourceToken = sourceSwaps.length > 0 ? sourceSwaps[0].sendingAssetId : bridgeData.sendingAssetId;
            amountIn = sourceSwaps.length > 0 ? sourceSwaps[0].fromAmount : bridgeData.minAmount;
            // The bridged amount is still what the floor must be measured against — a source step
            // legitimately consumes the difference (LI.FI's fee collection), so compare the
            // post-step amount to the output, not the pre-step one.
            deposit.bridgedAmount = bridgeData.minAmount;
        } else if (selector == BRIDGE_DEPOSIT_SELECTOR) {
            (bridgeData, acrossData) = abi.decode(_args(callData), (BridgeData, AcrossV4Data));
            sourceToken = bridgeData.sendingAssetId;
            amountIn = bridgeData.minAmount;
            deposit.bridgedAmount = bridgeData.minAmount;
        } else {
            revert UnsupportedSelector();
        }

        deposit.sourceToken = sourceToken;
        deposit.amountIn = amountIn;
        deposit.destinationChainId = bridgeData.destinationChainId;
        deposit.recipient = bridgeData.receiver;
        deposit.receiverAddress = _addressFromBytes32(acrossData.receiverAddress);
        deposit.outputToken = _addressFromBytes32(acrossData.receivingAssetId);
        deposit.outputAmount = acrossData.outputAmount;
        deposit.refundAddress = _addressFromBytes32(acrossData.refundAddress);
        deposit.hasDestinationCall = bridgeData.hasDestinationCall;
        deposit.messageLength = acrossData.message.length;

        if (deposit.sourceToken == address(0) || deposit.outputToken == address(0)) revert BadLifiCalldata();
        if (deposit.amountIn == 0 || deposit.destinationChainId == 0) revert BadLifiCalldata();
    }
}
