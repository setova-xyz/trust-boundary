// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {CreatorFeeTermsV3} from "../src/CreatorFeeTermsV3.sol";
import {CreatorFeeHookV3} from "../src/CreatorFeeHookV3.sol";
import {LaunchCoordinatorV3} from "../src/LaunchCoordinatorV3.sol";
import {LaunchTokenV3} from "../src/LaunchTokenV3.sol";

contract CoordinatorQuote is ERC20 {
    constructor() ERC20("Quote", "Q") {
        _mint(msg.sender, 1e30);
    }
}

contract LaunchCoordinatorV3IntegrationTest {
    PoolManager private manager;
    CoordinatorQuote private quote;
    LaunchCoordinatorV3 private coordinator;

    function setUp() public {
        manager = new PoolManager(address(this));
        quote = new CoordinatorQuote();
        coordinator = new LaunchCoordinatorV3(IPoolManager(address(manager)), quote, 10_000, 60, 1e20, 0, address(0));
        quote.approve(address(coordinator), type(uint256).max);
    }

    function _params(bytes32 intent) private view returns (LaunchCoordinatorV3.LaunchParams memory p, address token) {
        p = LaunchCoordinatorV3.LaunchParams({
            intent: intent,
            expectedConfigHash: coordinator.configHash(),
            name: "Launch",
            symbol: "LCH",
            supply: 1e24,
            liquidityQuote: 1e24,
            sqrtPriceX96: uint160(1 << 96),
            minimumTokenDeposited: 999e21,
            minimumQuoteDeposited: 999e21,
            creatorFeeBps: 1_000,
            feeWallet: address(this),
            lpFeeRecipient: address(this),
            hookSalt: bytes32(0),
            openingBuyQuote: 1e18,
            minimumOpeningTokens: 1,
            openingRecipient: address(this),
            deadline: block.timestamp + 1 hours
        });
        token = coordinator.predictToken(address(this), p);
        bytes32 initHash = coordinator.hookInitCodeHash(token, p.creatorFeeBps, p.feeWallet);
        uint160 flags = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        for (uint256 i; i < 500_000; ++i) {
            bytes32 salt = bytes32(i);
            address predicted = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(coordinator), salt, initHash))))
            );
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == flags) {
                p.hookSalt = salt;
                require(
                    coordinator.predictHook(token, p.creatorFeeBps, p.feeWallet, salt) == predicted,
                    "hook prediction mismatch"
                );
                return (p, token);
            }
        }
        revert("no flagged salt found");
    }

    function testOpeningBuyAndLiquidityAreAtomic() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(1)));
        p.lpFeeRecipient = address(0xCAFE);
        uint256 cashBefore = quote.balanceOf(address(this));
        (address token, address hookAddress) = coordinator.launch(p);
        require(token == predictedToken && token.code.length > 0, "token prediction mismatch");
        require(LaunchTokenV3(token).totalSupply() <= p.supply, "supply grew");
        require(LaunchTokenV3(token).balanceOf(address(coordinator)) == 0, "token remainder escaped LP");
        require(
            LaunchTokenV3(token).balanceOf(address(manager)) + LaunchTokenV3(token).balanceOf(address(this))
                == LaunchTokenV3(token).totalSupply(),
            "surviving supply did not enter pool"
        );
        require(LaunchTokenV3(token).balanceOf(address(this)) >= p.minimumOpeningTokens, "buy missed creator wallet");
        require(quote.balanceOf(address(this)) < cashBefore, "launch spent no quote");
        require(CreatorFeeHookV3(hookAddress).reserve().totalAccrued() == 1e17, "opening buy fee missing");
        require(coordinator.launchedToken(address(this), p.intent) == token, "intent not registered");
        (uint256 fees0, uint256 fees1) = coordinator.claimPoolFees(token);
        require(fees0 + fees1 > 0, "pool LP fees unavailable");
        require(quote.balanceOf(p.lpFeeRecipient) > 0, "LP fees missed fixed recipient");
        require(CreatorFeeHookV3(hookAddress).reserve().totalClaimed() == 0, "LP claim moved creator fees");
    }

    function testOpeningBuyFailureRollsBackTokenAndFundingThenCanRetry() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(2)));
        p.minimumOpeningTokens = p.supply;
        uint256 cashBefore = quote.balanceOf(address(this));
        (bool ok,) = address(coordinator).call(abi.encodeCall(coordinator.launch, (p)));
        require(!ok, "unsafe opening buy succeeded");
        require(predictedToken.code.length == 0, "token survived failed launch");
        require(coordinator.launchedToken(address(this), p.intent) == address(0), "intent survived failed launch");
        require(quote.balanceOf(address(this)) == cashBefore, "cash survived partial spend");
        p.minimumOpeningTokens = 1;
        (address token,) = coordinator.launch(p);
        require(token == predictedToken && token.code.length > 0, "retry failed");
    }

    function testWrongCoordinatorConfigurationCannotLaunch() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(3)));
        p.expectedConfigHash = bytes32(0);
        (bool ok,) = address(coordinator).call(abi.encodeCall(coordinator.launch, (p)));
        require(!ok && predictedToken.code.length == 0, "wrong configuration launched");
    }

    function testOnlyCoordinatorCanBurnAndBothTokenOrdersLeaveNoRemainder() public {
        bool sawTokenFirst;
        bool sawQuoteFirst;
        bool sawBurnedRemainder;
        for (uint256 i = 4; i < 24 && !(sawTokenFirst && sawQuoteFirst); ++i) {
            (LaunchCoordinatorV3.LaunchParams memory p, address predicted) = _params(bytes32(i));
            p.liquidityQuote = p.supply - p.supply / 10_000;
            p.openingBuyQuote = 0;
            p.minimumOpeningTokens = 0;
            (address token,) = coordinator.launch(p);
            require(token == predicted, "token prediction changed");
            LaunchTokenV3 launched = LaunchTokenV3(token);
            require(launched.balanceOf(address(coordinator)) == 0, "coordinator retained token dust");
            require(launched.balanceOf(address(manager)) == launched.totalSupply(), "supply not in locked pool");
            require(launched.totalSupply() >= p.minimumTokenDeposited, "too much supply burned");
            if (launched.totalSupply() < p.supply) sawBurnedRemainder = true;
            (bool burnSucceeded,) = token.call(abi.encodeCall(launched.burnLaunchRemainder, (1)));
            require(!burnSucceeded, "non-coordinator burned launch token");
            if (token < address(quote)) sawTokenFirst = true;
            else sawQuoteFirst = true;
        }
        require(sawTokenFirst && sawQuoteFirst, "both token orders not covered");
        require(sawBurnedRemainder, "rounding burn path not covered");
    }

    function testFrontRunPoolInitializeCannotGriefLaunch() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(99)));
        address predictedHook = coordinator.predictHook(predictedToken, p.creatorFeeBps, p.feeWallet, p.hookSalt);
        Currency quoteCurrency = Currency.wrap(address(quote));
        Currency tokenCurrency = Currency.wrap(predictedToken);
        PoolKey memory poolKey = PoolKey({
            currency0: address(quote) < predictedToken ? quoteCurrency : tokenCurrency,
            currency1: address(quote) < predictedToken ? tokenCurrency : quoteCurrency,
            fee: 10_000,
            tickSpacing: 60,
            hooks: IHooks(predictedHook)
        });
        (bool frontRunOk,) = address(manager).call(abi.encodeCall(manager.initialize, (poolKey, uint160(1 << 96))));
        require(!frontRunOk, "front-run pool init succeeded");
        (address token, address hookAddress) = coordinator.launch(p);
        require(token == predictedToken && hookAddress == predictedHook, "launch after blocked front-run failed");
    }

    function testCannotInitializeSecondPoolWithDifferentTickSpacing() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(100)));
        (address token, address hookAddress) = coordinator.launch(p);
        require(token == predictedToken, "launch mismatch");
        Currency quoteCurrency = Currency.wrap(address(quote));
        Currency tokenCurrency = Currency.wrap(token);
        PoolKey memory wrongSpacingKey = PoolKey({
            currency0: address(quote) < token ? quoteCurrency : tokenCurrency,
            currency1: address(quote) < token ? tokenCurrency : quoteCurrency,
            fee: 10_000,
            tickSpacing: 120,
            hooks: IHooks(hookAddress)
        });
        (bool ok,) = address(manager).call(abi.encodeCall(manager.initialize, (wrongSpacingKey, uint160(1 << 96))));
        require(!ok, "alternate tickSpacing pool initialized");
    }
}
