// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {CreatorFeeTermsV3} from "./CreatorFeeTermsV3.sol";
import {CreatorFeeHookV3} from "./CreatorFeeHookV3.sol";
import {LaunchTokenV3} from "./LaunchTokenV3.sol";

/// @notice Immutable Stage A direct-claim Uniswap V4 launch coordinator.
/// @dev Mints a fixed-supply token, deploys a coordinator-gated fee hook and canonical pool,
///      locks full-range LP permanently (fee-only claims), and optionally executes an atomic opening buy.
contract LaunchCoordinatorV3 is IUnlockCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using BalanceDeltaLibrary for BalanceDelta;

    IPoolManager public immutable manager;
    IERC20 public immutable quote;
    uint24 public immutable poolFeePips;
    int24 public immutable tickSpacing;
    uint256 public immutable minimumQuote;
    uint256 public immutable launchCharge;
    address public immutable chargeRecipient;
    bytes32 public immutable configHash;
    mapping(address => mapping(bytes32 => address)) public launchedToken;
    uint8 private activeOperation;
    mapping(address => Position) public position;

    struct Position {
        address hook;
        address lpFeeRecipient;
        int24 lower;
        int24 upper;
    }

    struct LaunchParams {
        bytes32 intent;
        bytes32 expectedConfigHash;
        string name;
        string symbol;
        uint256 supply;
        uint256 liquidityQuote;
        uint160 sqrtPriceX96;
        uint256 minimumTokenDeposited;
        uint256 minimumQuoteDeposited;
        uint16 creatorFeeBps;
        address feeWallet;
        address lpFeeRecipient;
        bytes32 hookSalt;
        uint256 openingBuyQuote;
        uint256 minimumOpeningTokens;
        address openingRecipient;
        uint256 deadline;
    }

    struct CallbackData {
        PoolKey key;
        int24 lower;
        int24 upper;
        uint128 liquidity;
        uint256 openingBuyQuote;
        uint256 minimumOpeningTokens;
        address openingRecipient;
    }

    error InvalidConfiguration();
    error InvalidLaunch();
    error InvalidFunding();
    error InvalidCallback();
    error PartialLiquidity();

    event Launched(
        address indexed creator,
        bytes32 indexed intent,
        address indexed token,
        address hook,
        address reserve,
        uint256 tokenDeposited,
        uint256 quoteDeposited,
        uint256 openingBuyQuote,
        uint256 openingTokens,
        uint256 quoteRefund
    );
    event PoolFeesClaimed(address indexed token, address indexed recipient, uint256 amount0, uint256 amount1);

    constructor(
        IPoolManager manager_,
        IERC20 quote_,
        uint24 poolFeePips_,
        int24 tickSpacing_,
        uint256 minimumQuote_,
        uint256 launchCharge_,
        address chargeRecipient_
    ) {
        if (
            address(manager_).code.length == 0 || address(quote_).code.length == 0 || tickSpacing_ <= 0
                || tickSpacing_ > 32767 || minimumQuote_ == 0 || (launchCharge_ != 0 && chargeRecipient_ == address(0))
        ) revert InvalidConfiguration();
        manager = manager_;
        quote = quote_;
        poolFeePips = poolFeePips_;
        tickSpacing = tickSpacing_;
        minimumQuote = minimumQuote_;
        launchCharge = launchCharge_;
        chargeRecipient = chargeRecipient_;
        configHash = keccak256(
            abi.encode(
                "setova-launch-v3-fee-routing-prototype",
                block.chainid,
                address(this),
                address(manager_),
                address(quote_),
                poolFeePips_,
                tickSpacing_,
                minimumQuote_,
                launchCharge_,
                chargeRecipient_
            )
        );
    }

    function predictToken(address creator, LaunchParams calldata p) external view returns (address) {
        bytes32 salt = keccak256(abi.encode(creator, p.intent));
        bytes32 codeHash = keccak256(
            abi.encodePacked(type(LaunchTokenV3).creationCode, abi.encode(p.name, p.symbol, p.supply, address(this)))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, codeHash)))));
    }

    /// @notice The exact CREATE2 initcode hash used by this coordinator for a
    ///         direct-claim hook. A review service can mine a valid V4 salt
    ///         against this value without trusting a separately built artifact.
    function hookInitCodeHash(address token, uint16 creatorFeeBps, address feeWallet) public view returns (bytes32) {
        CreatorFeeTermsV3.validate(feeWallet, creatorFeeBps, poolFeePips);
        if (token == address(0) || token == address(quote)) revert InvalidLaunch();
        return keccak256(
            abi.encodePacked(
                type(CreatorFeeHookV3).creationCode,
                abi.encode(
                    manager,
                    Currency.wrap(address(quote)),
                    Currency.wrap(token),
                    poolFeePips,
                    tickSpacing,
                    creatorFeeBps,
                    feeWallet,
                    CreatorFeeTermsV3.Destination.FeeWallet,
                    address(this)
                )
            )
        );
    }

    function predictHook(address token, uint16 creatorFeeBps, address feeWallet, bytes32 salt)
        external
        view
        returns (address)
    {
        return address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff), address(this), salt, hookInitCodeHash(token, creatorFeeBps, feeWallet)
                        )
                    )
                )
            )
        );
    }

    function launch(LaunchParams calldata p) external nonReentrant returns (address token, address hookAddress) {
        CreatorFeeTermsV3.validate(p.feeWallet, p.creatorFeeBps, poolFeePips);
        if (
            p.expectedConfigHash != configHash || p.intent == bytes32(0) || p.deadline < block.timestamp
                || p.supply == 0 || p.lpFeeRecipient == address(0) || p.liquidityQuote < minimumQuote
                || p.sqrtPriceX96 <= TickMath.MIN_SQRT_PRICE || p.sqrtPriceX96 >= TickMath.MAX_SQRT_PRICE
                || p.minimumTokenDeposited == 0 || p.minimumTokenDeposited > p.supply || p.minimumQuoteDeposited == 0
                || p.minimumQuoteDeposited > p.liquidityQuote || (p.openingBuyQuote == 0 && p.minimumOpeningTokens != 0)
                || (p.openingBuyQuote != 0 && (p.minimumOpeningTokens == 0 || p.openingRecipient != msg.sender))
        ) {
            revert InvalidLaunch();
        }
        if (launchedToken[msg.sender][p.intent] != address(0)) revert InvalidLaunch();
        token = address(
            new LaunchTokenV3{salt: keccak256(abi.encode(msg.sender, p.intent))}(
                p.name, p.symbol, p.supply, address(this)
            )
        );
        launchedToken[msg.sender][p.intent] = token;
        CreatorFeeHookV3 hook = new CreatorFeeHookV3{salt: p.hookSalt}(
            manager,
            Currency.wrap(address(quote)),
            Currency.wrap(token),
            poolFeePips,
            tickSpacing,
            p.creatorFeeBps,
            p.feeWallet,
            CreatorFeeTermsV3.Destination.FeeWallet,
            address(this)
        );
        hookAddress = address(hook);
        Currency quoteCurrency = Currency.wrap(address(quote));
        Currency tokenCurrency = Currency.wrap(token);
        PoolKey memory key = PoolKey({
            currency0: address(quote) < token ? quoteCurrency : tokenCurrency,
            currency1: address(quote) < token ? tokenCurrency : quoteCurrency,
            fee: poolFeePips,
            tickSpacing: tickSpacing,
            hooks: IHooks(hookAddress)
        });
        manager.initialize(key, p.sqrtPriceX96);
        uint256 funding = p.liquidityQuote + p.openingBuyQuote + launchCharge;
        uint256 beforeFunding = quote.balanceOf(address(this));
        quote.safeTransferFrom(msg.sender, address(this), funding);
        if (quote.balanceOf(address(this)) - beforeFunding != funding) revert InvalidFunding();
        int24 upper = (int24(887272) / tickSpacing) * tickSpacing;
        int24 lower = -upper;
        uint256 amount0 = address(quote) < token ? p.liquidityQuote : p.supply;
        uint256 amount1 = address(quote) < token ? p.supply : p.liquidityQuote;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            p.sqrtPriceX96, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), amount0, amount1
        );
        if (liquidity == 0 || liquidity > uint128(type(int128).max)) revert PartialLiquidity();
        position[token] = Position({hook: hookAddress, lpFeeRecipient: p.lpFeeRecipient, lower: lower, upper: upper});
        activeOperation = 1;
        (uint256 tokenPaid, uint256 quotePaid, uint256 openingTokens) = abi.decode(
            manager.unlock(
                abi.encode(
                    CallbackData({
                        key: key,
                        lower: lower,
                        upper: upper,
                        liquidity: liquidity,
                        openingBuyQuote: p.openingBuyQuote,
                        minimumOpeningTokens: p.minimumOpeningTokens,
                        openingRecipient: p.openingRecipient
                    })
                )
            ),
            (uint256, uint256, uint256)
        );
        activeOperation = 0;
        if (
            tokenPaid < p.minimumTokenDeposited || quotePaid < p.minimumQuoteDeposited
                || p.supply - tokenPaid > p.supply / 1000 || p.liquidityQuote - quotePaid > p.liquidityQuote / 1000
        ) {
            revert PartialLiquidity();
        }
        // V4 LP rounding can leave a small part of the minted launch supply
        // outside the pool. Burn that remainder so every surviving token was
        // first deposited into the permanently locked LP position.
        uint256 tokenRemainder = p.supply - tokenPaid;
        if (tokenRemainder != 0) LaunchTokenV3(token).burnLaunchRemainder(tokenRemainder);
        if (launchCharge != 0) quote.safeTransfer(chargeRecipient, launchCharge);
        uint256 quoteRefund = quote.balanceOf(address(this)) - beforeFunding;
        if (quoteRefund != 0) quote.safeTransfer(msg.sender, quoteRefund);
        emit Launched(
            msg.sender,
            p.intent,
            token,
            hookAddress,
            address(hook.reserve()),
            tokenPaid,
            quotePaid,
            p.openingBuyQuote,
            openingTokens,
            quoteRefund
        );
    }

    /// @notice Anyone may trigger LP-fee collection; assets always go to the
    ///         immutable per-launch recipient. Principal cannot be removed.
    function claimPoolFees(address token) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        Position memory p = position[token];
        if (p.hook == address(0)) revert InvalidLaunch();
        activeOperation = 2;
        (amount0, amount1) = abi.decode(manager.unlock(abi.encode(token)), (uint256, uint256));
        activeOperation = 0;
        emit PoolFeesClaimed(token, p.lpFeeRecipient, amount0, amount1);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert InvalidCallback();
        if (activeOperation == 2) {
            address token = abi.decode(data, (address));
            Position memory p = position[token];
            if (p.hook == address(0)) revert InvalidCallback();
            Currency quoteCurrency = Currency.wrap(address(quote));
            Currency tokenCurrency = Currency.wrap(token);
            PoolKey memory pool = PoolKey({
                currency0: address(quote) < token ? quoteCurrency : tokenCurrency,
                currency1: address(quote) < token ? tokenCurrency : quoteCurrency,
                fee: poolFeePips,
                tickSpacing: tickSpacing,
                hooks: IHooks(p.hook)
            });
            (BalanceDelta fees,) = manager.modifyLiquidity(
                pool,
                ModifyLiquidityParams({tickLower: p.lower, tickUpper: p.upper, liquidityDelta: 0, salt: bytes32(0)}),
                ""
            );
            int128 fee0 = fees.amount0();
            int128 fee1 = fees.amount1();
            if (fee0 < 0 || fee1 < 0) revert InvalidCallback();
            if (fee0 != 0) manager.take(pool.currency0, p.lpFeeRecipient, uint256(uint128(fee0)));
            if (fee1 != 0) manager.take(pool.currency1, p.lpFeeRecipient, uint256(uint128(fee1)));
            return abi.encode(uint256(uint128(fee0)), uint256(uint128(fee1)));
        }
        if (activeOperation != 1) revert InvalidCallback();
        CallbackData memory c = abi.decode(data, (CallbackData));
        (BalanceDelta liquidityDelta,) = manager.modifyLiquidity(
            c.key,
            ModifyLiquidityParams({
                tickLower: c.lower,
                tickUpper: c.upper,
                liquidityDelta: int256(uint256(c.liquidity)),
                salt: bytes32(0)
            }),
            ""
        );
        uint256 tokenPaid = _payLiquidity(c.key, liquidityDelta);
        uint256 quotePaid = c.key.currency0 == Currency.wrap(address(quote))
            ? uint256(uint128(-liquidityDelta.amount0()))
            : uint256(uint128(-liquidityDelta.amount1()));
        uint256 openingTokens;
        if (c.openingBuyQuote != 0) {
            bool zeroForOne = c.key.currency0 == Currency.wrap(address(quote));
            BalanceDelta swapDelta = manager.swap(
                c.key,
                SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: -int256(c.openingBuyQuote),
                    sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
                }),
                ""
            );
            int128 cashDelta = zeroForOne ? swapDelta.amount0() : swapDelta.amount1();
            int128 tokenDelta = zeroForOne ? swapDelta.amount1() : swapDelta.amount0();
            if (
                cashDelta != -int256(c.openingBuyQuote) || tokenDelta <= 0
                    || uint256(uint128(tokenDelta)) < c.minimumOpeningTokens
            ) revert InvalidLaunch();
            _settle(Currency.wrap(address(quote)), uint256(uint128(-cashDelta)));
            openingTokens = uint256(uint128(tokenDelta));
            manager.take(
                Currency.wrap(
                    c.key.currency0 == Currency.wrap(address(quote))
                        ? Currency.unwrap(c.key.currency1)
                        : Currency.unwrap(c.key.currency0)
                ),
                c.openingRecipient,
                openingTokens
            );
        }
        return abi.encode(tokenPaid, quotePaid, openingTokens);
    }

    function _payLiquidity(PoolKey memory key, BalanceDelta delta) private returns (uint256 tokenPaid) {
        int128 delta0 = delta.amount0();
        int128 delta1 = delta.amount1();
        if (delta0 >= 0 || delta1 >= 0) revert PartialLiquidity();
        _settle(key.currency0, uint256(uint128(-delta0)));
        _settle(key.currency1, uint256(uint128(-delta1)));
        tokenPaid =
            key.currency0 == Currency.wrap(address(quote)) ? uint256(uint128(-delta1)) : uint256(uint128(-delta0));
    }

    function _settle(Currency currency, uint256 amount) private {
        manager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransfer(address(manager), amount);
        manager.settle();
    }
}
