// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CreatorFeeTermsV3} from "../src/CreatorFeeTermsV3.sol";
import {CreatorFeeHookV3} from "../src/CreatorFeeHookV3.sol";
import {CreatorFeeReserveV3} from "../src/CreatorFeeReserveV3.sol";

contract V4TestToken is ERC20 {
    constructor(string memory symbol_) ERC20(symbol_, symbol_) {
        _mint(msg.sender, 1e30);
    }
}

contract ReserveOutsider {
    function tryClaim(CreatorFeeReserveV3 reserve) external returns (bool) {
        (bool ok,) = address(reserve).call(abi.encodeCall(reserve.claim, ()));
        return ok;
    }

    function tryInitialize(PoolManager manager, PoolKey calldata key, uint160 sqrtPriceX96) external returns (bool) {
        (bool ok,) = address(manager).call(abi.encodeCall(manager.initialize, (key, sqrtPriceX96)));
        return ok;
    }
}

/// @notice Local V4 PoolManager test. It sends no network transaction or user funds.
contract CreatorFeeHookV3IntegrationTest {
    PoolManager private manager;
    PoolModifyLiquidityTest private liquidityRouter;
    PoolSwapTest private swapRouter;
    V4TestToken private quote;
    V4TestToken private token;
    CreatorFeeHookV3 private hook;
    PoolKey private key;

    function setUp() public {
        manager = new PoolManager(address(this));
        liquidityRouter = new PoolModifyLiquidityTest(IPoolManager(address(manager)));
        swapRouter = new PoolSwapTest(IPoolManager(address(manager)));
        quote = new V4TestToken("QUOTE");
        token = new V4TestToken("TOKEN");
        hook = _deployHook();
        Currency quoteCurrency = Currency.wrap(address(quote));
        Currency tokenCurrency = Currency.wrap(address(token));
        key = PoolKey({
            currency0: address(quote) < address(token) ? quoteCurrency : tokenCurrency,
            currency1: address(quote) < address(token) ? tokenCurrency : quoteCurrency,
            fee: 10_000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        manager.initialize(key, uint160(1 << 96));
        quote.approve(address(liquidityRouter), type(uint256).max);
        token.approve(address(liquidityRouter), type(uint256).max);
        quote.approve(address(swapRouter), type(uint256).max);
        token.approve(address(swapRouter), type(uint256).max);
        liquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: int256(1e24),
                salt: bytes32(0)
            }),
            ""
        );
    }

    function _deployHook() private returns (CreatorFeeHookV3) {
        return _deployHookWithFee(1_000, address(this));
    }

    function _deployHookWithFee(uint16 feeBps, address coordinator_) private returns (CreatorFeeHookV3) {
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                type(CreatorFeeHookV3).creationCode,
                abi.encode(
                    IPoolManager(address(manager)),
                    Currency.wrap(address(quote)),
                    Currency.wrap(address(token)),
                    uint24(10_000),
                    int24(60),
                    feeBps,
                    address(this),
                    CreatorFeeTermsV3.Destination.FeeWallet,
                    coordinator_
                )
            )
        );
        for (uint256 i; i < 500_000; ++i) {
            bytes32 salt = bytes32(i);
            address predicted =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))));
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == flags && predicted.code.length == 0) {
                CreatorFeeHookV3 deployed = new CreatorFeeHookV3{salt: salt}(
                    IPoolManager(address(manager)),
                    Currency.wrap(address(quote)),
                    Currency.wrap(address(token)),
                    10_000,
                    60,
                    feeBps,
                    address(this),
                    CreatorFeeTermsV3.Destination.FeeWallet,
                    coordinator_
                );
                require(address(deployed) == predicted, "CREATE2 prediction mismatch");
                return deployed;
            }
        }
        revert("no flagged hook address found");
    }

    function _swap(bool quoteIn, uint256 input) private {
        bool zeroForOne = quoteIn == (address(quote) < address(token));
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(input),
                sqrtPriceLimitX96: zeroForOne
                    ? uint160(4295128740)
                    : uint160(1461446703485210103287273052203988822378723970341)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function testExactInputBuyAndSellCollectQuoteWithDirectClaim() public {
        uint256 quoteBefore = quote.balanceOf(address(this));
        uint256 tokenBefore = token.balanceOf(address(this));
        _swap(true, 1e18);
        require(quoteBefore - quote.balanceOf(address(this)) == 1e18, "buy budget changed");
        require(token.balanceOf(address(this)) > tokenBefore, "buy received no token");
        require(hook.reserve().totalAccrued() == 1e17, "buy fee not exact");
        uint256 reserveAfterBuy = quote.balanceOf(address(hook.reserve()));
        _swap(false, 1e17);
        uint256 accrued = hook.reserve().totalAccrued();
        require(accrued > 1e17 && quote.balanceOf(address(hook.reserve())) == accrued, "sell fee not reserved");
        require(quote.balanceOf(address(hook.reserve())) > reserveAfterBuy, "sell paid no quote fee");
        uint256 beforeClaim = quote.balanceOf(address(this));
        hook.reserve().claim();
        require(quote.balanceOf(address(this)) - beforeClaim == accrued, "claim mismatch");
        require(hook.reserve().totalClaimed() == accrued, "claim not recorded");
    }

    function testExactOutputBuyAndSellAlsoCollectQuote() public {
        bool quoteInZeroForOne = address(quote) < address(token);
        uint160 buyLimit =
            quoteInZeroForOne ? uint160(4295128740) : uint160(1461446703485210103287273052203988822378723970341);
        uint160 sellLimit =
            quoteInZeroForOne ? uint160(1461446703485210103287273052203988822378723970341) : uint160(4295128740);
        uint256 quoteBefore = quote.balanceOf(address(this));
        uint256 tokenBefore = token.balanceOf(address(this));
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: quoteInZeroForOne, amountSpecified: int256(1e17), sqrtPriceLimitX96: buyLimit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        require(token.balanceOf(address(this)) - tokenBefore == 1e17, "buy did not deliver requested token");
        uint256 buyFee = hook.reserve().totalAccrued();
        require(buyFee > 0 && quote.balanceOf(address(this)) < quoteBefore, "exact-output buy fee missing");
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: !quoteInZeroForOne, amountSpecified: int256(1e16), sqrtPriceLimitX96: sellLimit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        require(hook.reserve().totalAccrued() > buyFee, "exact-output sell fee missing");
    }

    function testPriceLimitPartialBuyRevertsInsteadOfChargingFullBudget() public {
        bool zeroForOne = address(quote) < address(token);
        uint256 beforeBalance = quote.balanceOf(address(hook.reserve()));
        (bool ok,) = address(swapRouter).call(
            abi.encodeCall(
                swapRouter.swap,
                (
                    key,
                    SwapParams({
                        zeroForOne: zeroForOne,
                        amountSpecified: -int256(1e18),
                        sqrtPriceLimitX96: zeroForOne ? uint160((1 << 96) - 1) : uint160((1 << 96) + 1)
                    }),
                    PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                    bytes("")
                )
            )
        );
        require(!ok, "partial buy should revert");
        require(quote.balanceOf(address(hook.reserve())) == beforeBalance, "partial buy charged fee");
    }

    function testOnlyFeeWalletClaimsAndHolderReserveHasNoCreatorClaim() public {
        _swap(true, 1e18);
        ReserveOutsider outsider = new ReserveOutsider();
        require(!outsider.tryClaim(hook.reserve()), "outsider claimed creator fees");
        CreatorFeeReserveV3 holderReserve =
            new CreatorFeeReserveV3(quote, address(this), address(this), CreatorFeeTermsV3.Destination.Holders);
        require(quote.transfer(address(holderReserve), 1e17), "reserve funding failed");
        holderReserve.recordAccrual(1e17);
        (bool ok,) = address(holderReserve).call(abi.encodeCall(holderReserve.claim, ()));
        require(!ok && quote.balanceOf(address(holderReserve)) == 1e17, "holder reserve diverted to creator");
    }

    function testNonCoordinatorCannotInitializePool() public {
        CreatorFeeHookV3 freshHook = _deployHookWithFee(1_000, address(this));
        PoolKey memory freshKey = PoolKey({
            currency0: key.currency0,
            currency1: key.currency1,
            fee: 10_000,
            tickSpacing: 60,
            hooks: IHooks(address(freshHook))
        });
        ReserveOutsider outsider = new ReserveOutsider();
        require(!outsider.tryInitialize(manager, freshKey, uint160(1 << 96)), "outsider initialized pool");
        // Authorized coordinator succeeds.
        manager.initialize(freshKey, uint160(1 << 96));
    }

    function testZeroCreatorFeeAllowsPartialExactOutputSell() public {
        CreatorFeeHookV3 zeroHook = _deployHookWithFee(0, address(this));
        PoolKey memory zeroKey = PoolKey({
            currency0: key.currency0,
            currency1: key.currency1,
            fee: 10_000,
            tickSpacing: 60,
            hooks: IHooks(address(zeroHook))
        });
        manager.initialize(zeroKey, uint160(1 << 96));
        liquidityRouter.modifyLiquidity(
            zeroKey,
            ModifyLiquidityParams({
                tickLower: -60,
                tickUpper: 60,
                liquidityDelta: int256(1e22),
                salt: bytes32(0)
            }),
            ""
        );
        bool quoteInZeroForOne = address(quote) < address(token);
        uint160 sellLimit = quoteInZeroForOne ? uint160((1 << 96) + (1 << 80)) : uint160((1 << 96) - (1 << 80));
        // Request far more quote than available within the tight price limit -> partial fill.
        uint256 quoteBefore = quote.balanceOf(address(this));
        swapRouter.swap(
            zeroKey,
            SwapParams({zeroForOne: !quoteInZeroForOne, amountSpecified: int256(1e22), sqrtPriceLimitX96: sellLimit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        uint256 received = quote.balanceOf(address(this)) - quoteBefore;
        require(received > 0 && received < 1e22, "zero-fee partial exact-out sell did not partially fill");
        require(zeroHook.reserve().totalAccrued() == 0, "zero-fee hook accrued fee");
    }
}
