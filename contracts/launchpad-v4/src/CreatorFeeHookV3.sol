// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {CreatorFeeTermsV3} from "./CreatorFeeTermsV3.sol";
import {CreatorFeeReserveV3} from "./CreatorFeeReserveV3.sol";

/// @notice Additive quote-fee Uniswap V4 hook for one canonical launch pool (direct fee-wallet mode).
/// @dev Gates pool initialization to the deploying coordinator and binds fee tier + tickSpacing.
contract CreatorFeeHookV3 is BaseHook {
    using BalanceDeltaLibrary for BalanceDelta;

    Currency public immutable quote;
    Currency public immutable token;
    uint24 public immutable poolFeePips;
    int24 public immutable tickSpacing;
    uint16 public immutable creatorFeeBps;
    address public immutable coordinator;
    CreatorFeeReserveV3 public immutable reserve;

    error UnsupportedPool();
    error UnauthorizedInitializer();
    error DestinationNotImplemented();
    error FeeTooSmall();
    error PartialFillUnsupported();

    constructor(
        IPoolManager manager_,
        Currency quote_,
        Currency token_,
        uint24 poolFeePips_,
        int24 tickSpacing_,
        uint16 creatorFeeBps_,
        address feeWallet_,
        CreatorFeeTermsV3.Destination destination_,
        address coordinator_
    ) BaseHook(manager_) {
        CreatorFeeTermsV3.validate(feeWallet_, creatorFeeBps_, poolFeePips_);
        if (destination_ != CreatorFeeTermsV3.Destination.FeeWallet) revert DestinationNotImplemented();
        if (
            Currency.unwrap(quote_) == address(0) || Currency.unwrap(token_) == address(0)
                || Currency.unwrap(quote_) == Currency.unwrap(token_) || tickSpacing_ <= 0 || tickSpacing_ > 32767
                || coordinator_ == address(0)
        ) revert UnsupportedPool();
        quote = quote_;
        token = token_;
        poolFeePips = poolFeePips_;
        tickSpacing = tickSpacing_;
        creatorFeeBps = creatorFeeBps_;
        coordinator = coordinator_;
        reserve = new CreatorFeeReserveV3(IERC20(Currency.unwrap(quote_)), address(this), feeWallet_, destination_);
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeSwap = true;
        p.afterSwap = true;
        p.beforeSwapReturnDelta = true;
        p.afterSwapReturnDelta = true;
    }

    function _checkPool(PoolKey calldata key) private view {
        if (
            address(key.hooks) != address(this) || key.fee != poolFeePips || key.tickSpacing != tickSpacing
                || !((key.currency0 == quote && key.currency1 == token) || (key.currency0 == token && key.currency1 == quote))
        ) {
            revert UnsupportedPool();
        }
    }

    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (sender != coordinator) revert UnauthorizedInitializer();
        _checkPool(key);
        return this.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkPool(key);
        bool quoteInput =
            (params.zeroForOne && key.currency0 == quote) || (!params.zeroForOne && key.currency1 == quote);
        if (creatorFeeBps == 0 || (quoteInput != (params.amountSpecified < 0))) {
            return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 specified =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        // Exact-input buy: specified quote includes the fee. Exact-output sell:
        // specified quote is the net amount the trader requests after the fee.
        uint256 fee = params.amountSpecified < 0
            ? CreatorFeeTermsV3.feeUnits(specified, creatorFeeBps)
            : Math.mulDiv(specified, creatorFeeBps, 10_000 - creatorFeeBps, Math.Rounding.Ceil);
        if (fee == 0 || (params.amountSpecified < 0 && fee >= specified) || fee > uint256(uint128(type(int128).max))) {
            revert FeeTooSmall();
        }
        poolManager.take(quote, address(reserve), fee);
        reserve.recordAccrual(fee);
        return (this.beforeSwap.selector, toBeforeSwapDelta(int128(uint128(fee)), 0), 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        _checkPool(key);
        bool quoteInput =
            (params.zeroForOne && key.currency0 == quote) || (!params.zeroForOne && key.currency1 == quote);
        if (quoteInput && params.amountSpecified < 0) {
            // beforeSwap charges against the specified quote budget. A price-limit
            // partial fill would otherwise overcharge relative to actual input.
            if (creatorFeeBps != 0) {
                uint256 specified = uint256(-params.amountSpecified);
                uint256 charged = CreatorFeeTermsV3.feeUnits(specified, creatorFeeBps);
                int128 actualPoolInput = key.currency0 == quote ? delta.amount0() : delta.amount1();
                if (actualPoolInput >= 0 || uint256(uint128(-actualPoolInput)) != specified - charged) {
                    revert PartialFillUnsupported();
                }
            }
            return (this.afterSwap.selector, 0);
        }
        if (!quoteInput && params.amountSpecified > 0) {
            // Exact-output sell already reserved its fee before the pool swap.
            if (creatorFeeBps != 0) {
                uint256 netQuote = uint256(params.amountSpecified);
                uint256 charged = Math.mulDiv(netQuote, creatorFeeBps, 10_000 - creatorFeeBps, Math.Rounding.Ceil);
                int128 grossQuoteOutput = key.currency0 == quote ? delta.amount0() : delta.amount1();
                if (grossQuoteOutput <= 0 || uint256(uint128(grossQuoteOutput)) != netQuote + charged) {
                    revert PartialFillUnsupported();
                }
            }
            return (this.afterSwap.selector, 0);
        }
        if (creatorFeeBps == 0) return (this.afterSwap.selector, 0);
        int128 quoteDelta = key.currency0 == quote ? delta.amount0() : delta.amount1();
        if (quoteInput && params.amountSpecified > 0) {
            int128 tokenOutput = key.currency0 == token ? delta.amount0() : delta.amount1();
            if (tokenOutput <= 0 || uint256(uint128(tokenOutput)) != uint256(params.amountSpecified)) {
                revert PartialFillUnsupported();
            }
        }
        if (quoteInput ? quoteDelta >= 0 : quoteDelta <= 0) revert FeeTooSmall();
        uint256 grossQuote = quoteInput ? uint256(uint128(-quoteDelta)) : uint256(uint128(quoteDelta));
        uint256 fee = CreatorFeeTermsV3.feeUnits(grossQuote, creatorFeeBps);
        if (fee == 0 || (!quoteInput && fee >= grossQuote)) revert FeeTooSmall();
        poolManager.take(quote, address(reserve), fee);
        reserve.recordAccrual(fee);
        return (this.afterSwap.selector, int128(uint128(fee)));
    }
}
