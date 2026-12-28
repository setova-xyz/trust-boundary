// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {IV4Router} from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {CreatorFeeHookV3} from "../src/CreatorFeeHookV3.sol";
import {CreatorFeeReserveV3} from "../src/CreatorFeeReserveV3.sol";
import {LaunchCoordinatorV3} from "../src/LaunchCoordinatorV3.sol";
import {LaunchTokenV3} from "../src/LaunchTokenV3.sol";

interface Vm {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256 forkId);
    function envOr(string calldata key, string calldata defaultValue) external view returns (string memory value);
    function prank(address msgSender) external;
    function prank(address msgSender, address txOrigin) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
}

interface IPermit2Allowance {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @notice Proves a freshly launched Stage A token is tradable both ways through the canonical Base
/// V4 Quoter and Universal Router while the creator-fee hook is enforced, and that the quote matches
/// real execution. The pool is unindexed by any aggregator; the route is built from the PoolKey alone.
contract LaunchRouteV3BaseForkTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant BASE_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address private constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address private constant BASE_USDC_WHALE = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address private constant BASE_QUOTER = 0xE1A6C5803e3c44368b171BD680c7D32dfc92CA47;
    address private constant BASE_UNIVERSAL_ROUTER = 0x6fF5693b99212Da76ad316178A184AB56D299b43;
    address private constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address private constant FEE_WALLET = address(0xFEE);
    uint256 private constant V4_SWAP = 0x10;

    IPoolManager private manager;
    IERC20 private usdc;
    LaunchCoordinatorV3 private coordinator;
    LaunchTokenV3 private token;
    CreatorFeeHookV3 private hook;
    PoolKey private key;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", "https://mainnet.base.org"));
        manager = IPoolManager(BASE_POOL_MANAGER);
        usdc = IERC20(BASE_USDC);
        coordinator = new LaunchCoordinatorV3(manager, usdc, 10_000, 60, 1_000_000, 0, address(0));
        vm.prank(BASE_USDC_WHALE);
        usdc.transfer(address(this), 200_000_000);
        usdc.approve(address(coordinator), type(uint256).max);

        LaunchCoordinatorV3.LaunchParams memory p = _params(bytes32(uint256(1)));
        (address tokenAddress, address hookAddress) = coordinator.launch(p);
        token = LaunchTokenV3(tokenAddress);
        hook = CreatorFeeHookV3(hookAddress);
        bool tokenFirst = uint160(tokenAddress) < uint160(BASE_USDC);
        key = PoolKey({
            currency0: Currency.wrap(tokenFirst ? tokenAddress : BASE_USDC),
            currency1: Currency.wrap(tokenFirst ? BASE_USDC : tokenAddress),
            fee: 10_000,
            tickSpacing: 60,
            hooks: IHooks(hookAddress)
        });
    }

    function _sqrt(uint256 x) private pure returns (uint256 y) {
        if (x < 2) return x;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    function _params(bytes32 intent) private view returns (LaunchCoordinatorV3.LaunchParams memory p) {
        p = LaunchCoordinatorV3.LaunchParams({
            intent: intent,
            expectedConfigHash: coordinator.configHash(),
            name: "RouteToken",
            symbol: "ROUTE",
            supply: 1_000_000e18,
            liquidityQuote: 10_000_000,
            sqrtPriceX96: 0,
            minimumTokenDeposited: 0,
            minimumQuoteDeposited: 0,
            creatorFeeBps: 500,
            feeWallet: FEE_WALLET,
            lpFeeRecipient: address(0xCAFE),
            hookSalt: bytes32(0),
            openingBuyQuote: 1_000_000,
            minimumOpeningTokens: 1,
            openingRecipient: address(this),
            deadline: block.timestamp + 1 hours
        });
        address predicted = coordinator.predictToken(address(this), p);
        bool tokenFirst = uint160(predicted) < uint160(BASE_USDC);
        uint256 amount0 = tokenFirst ? p.supply : p.liquidityQuote;
        uint256 amount1 = tokenFirst ? p.liquidityQuote : p.supply;
        p.sqrtPriceX96 = uint160(_sqrt(FullMath.mulDiv(amount1, 1 << 192, amount0)));
        p.minimumTokenDeposited = (p.supply * 9990) / 10000;
        p.minimumQuoteDeposited = (p.liquidityQuote * 9990) / 10000;
        bytes32 initHash = coordinator.hookInitCodeHash(predicted, p.creatorFeeBps, p.feeWallet);
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        for (uint256 i; i < 500_000; ++i) {
            address candidate = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(coordinator), bytes32(i), initHash))))
            );
            if (uint160(candidate) & Hooks.ALL_HOOK_MASK == flags) {
                p.hookSalt = bytes32(i);
                return p;
            }
        }
        revert("no flagged salt found");
    }

    function _quote(bool zeroForOne, uint128 amountIn) private returns (uint256 amountOut) {
        (amountOut,) = IV4Quoter(BASE_QUOTER).quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                exactAmount: amountIn,
                hookData: bytes("")
            })
        );
    }

    /// @dev Exact-input single-hop swap through the canonical Universal Router with a Permit2 allowance.
    function _swap(address tokenIn, bool zeroForOne, uint128 amountIn, uint128 minOut) private {
        IERC20(tokenIn).approve(PERMIT2, type(uint256).max);
        IPermit2Allowance(PERMIT2).approve(
            tokenIn, BASE_UNIVERSAL_ROUTER, uint160(amountIn), uint48(block.timestamp + 600)
        );
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        Currency output = zeroForOne ? key.currency1 : key.currency0;
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE_ALL));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                hookData: bytes("")
            })
        );
        params[1] = abi.encode(input, uint256(amountIn));
        params[2] = abi.encode(output, uint256(minOut));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouter(BASE_UNIVERSAL_ROUTER).execute(abi.encodePacked(uint8(V4_SWAP)), inputs, block.timestamp + 600);
    }

    /// @dev Mirrors packages/ingest launch-pool-swap-v4.ts: SWAP_EXACT_IN_SINGLE + SETTLE_ALL + TAKE(recipient, OPEN_DELTA).
    function _swapToRecipient(address tokenIn, bool zeroForOne, uint128 amountIn, uint128 minOut, address recipient)
        private
    {
        IERC20(tokenIn).approve(PERMIT2, amountIn);
        IPermit2Allowance(PERMIT2).approve(
            tokenIn, BASE_UNIVERSAL_ROUTER, uint160(amountIn), uint48(block.timestamp + 1800)
        );
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        Currency output = zeroForOne ? key.currency1 : key.currency0;
        bytes memory actions =
            abi.encodePacked(uint8(Actions.SWAP_EXACT_IN_SINGLE), uint8(Actions.SETTLE_ALL), uint8(Actions.TAKE));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minOut,
                hookData: bytes("")
            })
        );
        params[1] = abi.encode(input, uint256(amountIn));
        params[2] = abi.encode(output, recipient, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouter(BASE_UNIVERSAL_ROUTER).execute(
            abi.encodePacked(uint8(V4_SWAP)), inputs, block.timestamp + 1800
        );
    }

    function testRoutePlanLayoutDeliversToExplicitRecipientBothWays() public {
        bool quoteIsZero = Currency.unwrap(key.currency0) == BASE_USDC;
        address recipient = address(0xB0B5);
        uint128 spend = 1_500_000;
        uint256 quotedTokens = _quote(quoteIsZero, spend);
        uint256 recipientTokensBefore = token.balanceOf(recipient);
        uint256 callerTokensBefore = token.balanceOf(address(this));
        _swapToRecipient(BASE_USDC, quoteIsZero, spend, uint128(quotedTokens), recipient);
        require(token.balanceOf(recipient) - recipientTokensBefore == quotedTokens, "recipient did not receive quote");
        require(token.balanceOf(address(this)) == callerTokensBefore, "caller received buy output");

        uint128 sell = uint128(token.balanceOf(address(this)) / 4);
        uint256 quotedUsdc = _quote(!quoteIsZero, sell);
        uint256 recipientUsdcBefore = usdc.balanceOf(recipient);
        _swapToRecipient(address(token), !quoteIsZero, sell, uint128(quotedUsdc), recipient);
        require(usdc.balanceOf(recipient) - recipientUsdcBefore == quotedUsdc, "recipient did not receive sell quote");
    }

    function testRouteBuyQuoteMatchesExecutionAndAccruesFee() public {
        CreatorFeeReserveV3 reserve = hook.reserve();
        bool quoteIsZero = Currency.unwrap(key.currency0) == BASE_USDC;
        uint128 spend = 2_000_000; // 2 USDC exact input
        uint256 quoted = _quote(quoteIsZero, spend);
        require(quoted > 0, "empty quote");

        uint256 accruedBefore = reserve.totalAccrued();
        uint256 tokensBefore = token.balanceOf(address(this));
        uint256 usdcBefore = usdc.balanceOf(address(this));
        _swap(BASE_USDC, quoteIsZero, spend, uint128(quoted));

        require(token.balanceOf(address(this)) - tokensBefore == quoted, "buy output differs from quote");
        require(usdcBefore - usdc.balanceOf(address(this)) == spend, "buy spent unexpected quote");
        // Additive creator fee: 5% of exact quote input, ceil-rounded by the hook terms.
        require(reserve.totalAccrued() - accruedBefore == 100_000, "buy creator fee mismatch");
        require(
            usdc.balanceOf(address(reserve)) >= reserve.totalAccrued() - reserve.totalClaimed(), "reserve insolvent"
        );
    }

    function testRouteSellQuoteMatchesExecutionAndAccruesFee() public {
        CreatorFeeReserveV3 reserve = hook.reserve();
        bool tokenIsZero = Currency.unwrap(key.currency0) == address(token);
        uint128 sell = uint128(token.balanceOf(address(this)) / 2);
        require(sell > 0, "no opening-buy tokens to sell");
        uint256 quoted = _quote(tokenIsZero, sell);
        require(quoted > 0, "empty quote");

        uint256 accruedBefore = reserve.totalAccrued();
        uint256 usdcBefore = usdc.balanceOf(address(this));
        _swap(address(token), tokenIsZero, sell, uint128(quoted));

        require(usdc.balanceOf(address(this)) - usdcBefore == quoted, "sell output differs from quote");
        require(reserve.totalAccrued() > accruedBefore, "sell creator fee not accrued");
        require(
            usdc.balanceOf(address(reserve)) >= reserve.totalAccrued() - reserve.totalClaimed(), "reserve insolvent"
        );
    }

    function testRouteRejectsUnreasonableMinimumOutput() public {
        bool quoteIsZero = Currency.unwrap(key.currency0) == BASE_USDC;
        uint128 spend = 1_000_000;
        uint256 quoted = _quote(quoteIsZero, spend);
        usdc.approve(PERMIT2, type(uint256).max);
        try this.externalSwap(BASE_USDC, quoteIsZero, spend, uint128(quoted + quoted / 10)) {
            revert("swap should have reverted on min output");
        } catch {}
    }

    function externalSwap(address tokenIn, bool zeroForOne, uint128 amountIn, uint128 minOut) external {
        require(msg.sender == address(this), "self only");
        _swap(tokenIn, zeroForOne, amountIn, minOut);
    }

    function testRouteFeesClaimOnlyToConfiguredWallet() public {
        CreatorFeeReserveV3 reserve = hook.reserve();
        bool quoteIsZero = Currency.unwrap(key.currency0) == BASE_USDC;
        uint256 quoted = _quote(quoteIsZero, 2_000_000);
        _swap(BASE_USDC, quoteIsZero, 2_000_000, uint128(quoted));
        uint256 accrued = reserve.totalAccrued();
        require(accrued > 0, "no fee accrued");

        uint256 walletBefore = usdc.balanceOf(FEE_WALLET);
        // Only the configured fee wallet may trigger a claim; any other caller reverts and nothing moves.
        address stranger = address(0xBEEF);
        uint256 strangerBefore = usdc.balanceOf(stranger);
        vm.prank(stranger);
        try reserve.claim() returns (uint256) {
            revert("stranger claim should have reverted");
        } catch {}
        require(
            usdc.balanceOf(stranger) == strangerBefore && usdc.balanceOf(FEE_WALLET) == walletBefore,
            "stranger claim moved funds"
        );

        vm.prank(FEE_WALLET);
        require(reserve.claim() == accrued, "claim amount mismatch");
        require(usdc.balanceOf(FEE_WALLET) - walletBefore == accrued, "fee wallet not paid in full");
        require(reserve.totalClaimed() == accrued, "claim not recorded");

        // Nothing left: a second claim must not pay again.
        vm.prank(FEE_WALLET);
        try reserve.claim() returns (uint256) {
            revert("double claim should have reverted");
        } catch {}
        require(usdc.balanceOf(FEE_WALLET) - walletBefore == accrued, "double claim paid twice");
    }
}
