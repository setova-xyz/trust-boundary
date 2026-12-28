// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LifiCalldataLib
/// @notice Shared types, errors, constants and pure calldata helpers for the DCA
///         route-policy hook and its per-bridge decoder modules. Holds NO storage —
///         safe to appear multiple times in the inheritance DAG (diamond) of the
///         concrete hook. Every module and the main hook inherit this base so that
///         `DcaLifiRoutePolicyHook.<StructName>` keeps resolving for consumers.
abstract contract LifiCalldataLib {
    // ─────────────────────────── Shared structs ───────────────────────────

    struct Execution {
        address target;
        uint256 value;
        bytes callData;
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

    struct TokenPermissions {
        address token;
        uint256 amount;
    }

    struct PermitTransferFrom {
        TokenPermissions permitted;
        uint256 nonce;
        uint256 deadline;
    }

    struct AcrossV3Parameters {
        bytes32 transactionId;
        address receiver;
        address depositor;
        uint64 destinationChainId;
        address receivingAssetId;
        uint256 outputAmount;
        address exclusiveRelayer;
        uint32 quoteTimestamp;
        uint32 fillDeadline;
        uint32 exclusivityDeadline;
        bytes message;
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

    struct OneInchSwapDescription {
        address srcToken;
        address dstToken;
        address srcReceiver;
        address dstReceiver;
        uint256 amount;
        uint256 minReturnAmount;
        uint256 flags;
    }

    // Bridge-specific tail for LI.FI's RelayFacet swapAndStartBridgeTokensViaRelayDepository.
    // (requestId, receivingAssetId-or-signer) — retained for ABI documentation; the
    // bounds-only decoder ignores it (dest token/amount are committed off-chain).
    struct RelayDepositoryData {
        bytes32 requestId;
        address relayReceiver;
    }

    struct DcaRoutePolicy {
        bool enabled;
        address approvalSpender;
        uint256 approvalMaxAmount;
        address sourceToken;
        address destinationToken;
        uint256 destinationChainId;
        address recipient;
        uint8 sourceTokenDecimals;
        uint8 destinationTokenDecimals;
        address sourceUsdOracle;
        address destinationUsdOracle;
        uint256 amountIn;
        uint256 minAmountOut;
        uint16 maxSlippageBps;
        uint32 maxOracleAge;
        uint64 minInterval;
        uint64 validUntil;
        // Spend-per-interval budget (fixed window). Both zero ⇒ cap disabled; the
        // existing exact `amountIn` pin + `minInterval` cooldown are unaffected.
        uint64 spendWindow;
        uint256 maxSpendPerInterval;
    }

    struct DecodedRoute {
        address sourceToken;
        address destinationToken;
        uint256 destinationChainId;
        address recipient;
        uint256 amountIn;
        uint256 minAmountOut;
        address permitToken;
        uint256 permitAmount;
        uint256 oracleAmountIn;
    }

    // ─────────────────────────── Shared errors ───────────────────────────

    error ApprovalDisabled();
    error BadApprovalAmount();
    error BadApprovalCalldata();
    error BadApprovalSpender();
    error BadFeeTransfer();
    error BadKernelCall();
    error BadLifiCalldata();
    error BadMsgValue();
    error BadOperation();
    error BadOraclePrice();
    error BadPolicy();
    error BadRoute();
    error BadTarget();
    error BudgetExceeded();
    error ExpiredRoutePolicy();
    error InsufficientAmountOutMinimum();
    error IntervalNotElapsed();
    error MissingLifiExecution();
    error RoutePolicyNotFound();
    error UnsupportedSelector();

    // ─────────────────────────── Shared constants ───────────────────────────

    bytes1 internal constant ERC7579_CALLTYPE_SINGLE = 0x00;
    bytes1 internal constant ERC7579_CALLTYPE_BATCH = 0x01;
    uint256 internal constant BPS = 10_000;

    // ─────────────────────────── Pure calldata helpers ───────────────────────────

    function _addressFromBytes32(bytes32 value) internal pure returns (address) {
        if (uint256(value) >> 160 != 0) revert BadLifiCalldata();
        return address(uint160(uint256(value)));
    }

    function _decodeErc7579SingleExecution(bytes32 mode, bytes memory executionData)
        internal
        pure
        returns (address target, uint256 value, bytes memory callData)
    {
        if (mode != bytes32(0)) revert BadKernelCall();
        if (executionData.length < 52) revert BadKernelCall();

        uint256 callDataLength = executionData.length - 52;
        callData = new bytes(callDataLength);
        assembly ("memory-safe") {
            target := shr(96, mload(add(executionData, 32)))
            value := mload(add(executionData, 52))
            let source := add(executionData, 84)
            let dest := add(callData, 32)
            for { let offset := 0 } lt(offset, callDataLength) { offset := add(offset, 32) } {
                mstore(add(dest, offset), mload(add(source, offset)))
            }
        }
    }

    function _args(bytes memory data) internal pure returns (bytes memory out) {
        if (data.length < 4) revert BadLifiCalldata();
        out = new bytes(data.length - 4);
        uint256 length = out.length;
        assembly ("memory-safe") {
            let source := add(data, 36)
            let dest := add(out, 32)
            for { let offset := 0 } lt(offset, length) { offset := add(offset, 32) } {
                mstore(add(dest, offset), mload(add(source, offset)))
            }
        }
    }

    function _selectorCalldata(bytes calldata data) internal pure returns (bytes4 selector) {
        if (data.length < 4) revert BadKernelCall();
        assembly ("memory-safe") {
            selector := calldataload(data.offset)
        }
    }

    function _selectorMemory(bytes memory data) internal pure returns (bytes4 selector) {
        if (data.length < 4) revert BadKernelCall();
        assembly ("memory-safe") {
            selector := mload(add(data, 32))
        }
    }

    function _word(bytes memory data, uint256 offset) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 32), offset))
        }
    }

    function _packedAddress(bytes memory data, uint256 offset) internal pure returns (address value) {
        assembly ("memory-safe") {
            value := shr(96, mload(add(add(data, 32), offset)))
        }
    }

    function _packedUint32(bytes memory data, uint256 offset) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := shr(224, mload(add(add(data, 32), offset)))
        }
    }

    function _packedUint128(bytes memory data, uint256 offset) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := shr(128, mload(add(add(data, 32), offset)))
        }
    }

    function _packedUint256(bytes memory data, uint256 offset) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 32), offset))
        }
    }
}
