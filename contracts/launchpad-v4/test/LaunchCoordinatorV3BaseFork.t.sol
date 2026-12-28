// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {CreatorFeeTermsV3} from "../src/CreatorFeeTermsV3.sol";
import {CreatorFeeHookV3} from "../src/CreatorFeeHookV3.sol";
import {LaunchCoordinatorV3} from "../src/LaunchCoordinatorV3.sol";
import {LaunchTokenV3} from "../src/LaunchTokenV3.sol";

interface Vm {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256 forkId);
    function envOr(string calldata key, string calldata defaultValue) external view returns (string memory value);
    function prank(address msgSender) external;
}

contract LaunchCoordinatorV3BaseForkTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant BASE_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address private constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address private constant BASE_USDC_WHALE = 0xd0b53D9277642d899DF5C87A3966A349A798F224;

    IPoolManager private manager;
    IERC20 private usdc;
    LaunchCoordinatorV3 private coordinator;

    function setUp() public {
        string memory rpcUrl = vm.envOr("BASE_RPC_URL", "https://mainnet.base.org");
        vm.createSelectFork(rpcUrl);

        manager = IPoolManager(BASE_POOL_MANAGER);
        usdc = IERC20(BASE_USDC);

        coordinator = new LaunchCoordinatorV3(
            manager,
            usdc,
            10_000, // 1% pool fee (10,000 pips)
            60, // tick spacing 60
            1_000_000, // 1 USDC minimum quote
            0, // zero launch charge
            address(0)
        );

        // Transfer 200 USDC from whale to this test contract
        vm.prank(BASE_USDC_WHALE);
        usdc.transfer(address(this), 200_000_000); // 200 USDC
        usdc.approve(address(coordinator), type(uint256).max);
    }

    function _sqrt(uint256 x) private pure returns (uint256) {
        if (x < 2) return x;
        uint256 z = (x + 1) / 2;
        uint256 y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
        return y;
    }

    function _params(bytes32 intent) private view returns (LaunchCoordinatorV3.LaunchParams memory p, address token) {
        return _paramsCustom(intent, 500, 10_000_000, 1_000_000, 1);
    }

    function _paramsCustom(
        bytes32 intent,
        uint16 creatorFeeBps,
        uint256 liquidityQuote,
        uint256 openingBuyQuote,
        uint256 minimumOpeningTokens
    ) private view returns (LaunchCoordinatorV3.LaunchParams memory p, address token) {
        p = LaunchCoordinatorV3.LaunchParams({
            intent: intent,
            expectedConfigHash: coordinator.configHash(),
            name: "ForkToken",
            symbol: "FORK",
            supply: 1_000_000e18,
            liquidityQuote: liquidityQuote,
            sqrtPriceX96: 0,
            minimumTokenDeposited: 0,
            minimumQuoteDeposited: 0,
            creatorFeeBps: creatorFeeBps,
            feeWallet: address(0xFEE),
            lpFeeRecipient: address(0xCAFE),
            hookSalt: bytes32(0),
            openingBuyQuote: openingBuyQuote,
            minimumOpeningTokens: minimumOpeningTokens,
            openingRecipient: address(this),
            deadline: block.timestamp + 1 hours
        });
        token = coordinator.predictToken(address(this), p);

        bool tokenFirst = uint160(token) < uint160(address(usdc));
        uint256 amount0 = tokenFirst ? p.supply : p.liquidityQuote;
        uint256 amount1 = tokenFirst ? p.liquidityQuote : p.supply;
        uint256 ratio = FullMath.mulDiv(amount1, 1 << 192, amount0);
        p.sqrtPriceX96 = uint160(_sqrt(ratio));
        p.minimumTokenDeposited = (p.supply * 9990) / 10000;
        p.minimumQuoteDeposited = (p.liquidityQuote * 9990) / 10000;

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

    function testBaseForkLaunchAndOpeningBuy() public {
        (LaunchCoordinatorV3.LaunchParams memory p, address predictedToken) = _params(bytes32(uint256(1)));
        uint256 quoteBefore = usdc.balanceOf(address(this));

        (address token, address hookAddress) = coordinator.launch(p);

        require(token == predictedToken && token.code.length > 0, "token prediction mismatch");
        require(LaunchTokenV3(token).totalSupply() <= p.supply, "supply grew");
        require(LaunchTokenV3(token).balanceOf(address(coordinator)) == 0, "coordinator retained token dust");
        uint256 creatorTokens = LaunchTokenV3(token).balanceOf(address(this));
        require(creatorTokens >= p.minimumOpeningTokens, "opening buy token delivery missing");
        require(
            LaunchTokenV3(token).balanceOf(BASE_POOL_MANAGER) + creatorTokens == LaunchTokenV3(token).totalSupply(),
            "surviving supply did not enter pool"
        );
        require(
            usdc.balanceOf(address(this)) == quoteBefore - (p.liquidityQuote + p.openingBuyQuote),
            "quote balance unexpected"
        );

        // Creator fee accrued in reserve: 5% of 1 USDC = 50,000 units
        CreatorFeeHookV3 hook = CreatorFeeHookV3(hookAddress);
        require(hook.reserve().totalAccrued() == 50_000, "creator fee accrual mismatch");

        // Coordinator registered launchedToken
        require(coordinator.launchedToken(address(this), p.intent) == token, "coordinator registration missing");
    }

    function testBaseForkBurnsResidualSupply() public {
        (LaunchCoordinatorV3.LaunchParams memory p,) = _params(bytes32(uint256(2)));
        // Keep the reviewed initial price while making quote slightly limiting.
        // V4 must consume less than the minted token amount; the remainder burns.
        p.liquidityQuote -= 1_000;
        p.openingBuyQuote = 0;
        p.minimumOpeningTokens = 0;
        (address token,) = coordinator.launch(p);
        uint256 finalSupply = LaunchTokenV3(token).totalSupply();
        require(finalSupply < p.supply, "no residual supply was burned");
        require(finalSupply >= p.minimumTokenDeposited, "too much supply was burned");
        require(LaunchTokenV3(token).balanceOf(address(coordinator)) == 0, "coordinator retained supply");
        require(LaunchTokenV3(token).balanceOf(BASE_POOL_MANAGER) == finalSupply, "final supply missed pool");
    }

    struct ScenarioResult {
        uint256 actualTokensOut;
        uint256 creatorFeeAccrued;
        uint256 finalSupply;
        uint256 errorBps;
    }

    function _runScenario(
        bytes32 intent,
        uint16 creatorFeeBps,
        uint256 liquidityQuote,
        uint256 openingBuyQuote,
        uint256 expectedTokensOut,
        uint256 minimumOpeningTokens,
        uint256 expectedFee
    ) private returns (ScenarioResult memory res) {
        (LaunchCoordinatorV3.LaunchParams memory p,) =
            _paramsCustom(intent, creatorFeeBps, liquidityQuote, openingBuyQuote, minimumOpeningTokens);

        (address token, address hookAddress) = coordinator.launch(p);
        res.actualTokensOut = LaunchTokenV3(token).balanceOf(address(this));
        res.creatorFeeAccrued = CreatorFeeHookV3(hookAddress).reserve().totalAccrued();
        res.finalSupply = LaunchTokenV3(token).totalSupply();

        // 1. Delivered tokens must clear reviewed minimum
        require(res.actualTokensOut >= minimumOpeningTokens, "delivered below minimumOpeningTokens");

        // 2. Creator fee accrued in reserve must match exact fee calculation
        require(res.creatorFeeAccrued == expectedFee, "creator fee mismatch");

        // 3. Coordinator retains zero token dust (burnt remainder invariant)
        require(LaunchTokenV3(token).balanceOf(address(coordinator)) == 0, "coordinator retained dust");

        // 4. Pool manager plus recipient equals total surviving supply
        require(
            LaunchTokenV3(token).balanceOf(BASE_POOL_MANAGER) + res.actualTokensOut == res.finalSupply,
            "supply distribution mismatch"
        );

        // 5. Compute relative error in basis points between derived constant-product and actual V4 output
        uint256 diff = res.actualTokensOut > expectedTokensOut
            ? res.actualTokensOut - expectedTokensOut
            : expectedTokensOut - res.actualTokensOut;
        res.errorBps = (diff * 10_000) / expectedTokensOut;

        // Relative error between constant product approximation and V4 full-range math must be <= 10 bps (0.1%)
        require(res.errorBps <= 10, "quote approximation error exceeds 10 bps");
    }

    function testBaseForkOpeningBuyScenarioZeroFee() public {
        // Zero creator fee: 10 USDC liquidity, 1 USDC opening buy
        _runScenario(
            bytes32(uint256(3)),
            0,
            10_000_000,
            1_000_000,
            90_081_892_629_663_330_300_272,
            89_631_483_166_515_013_648_770,
            0
        );
    }

    function testBaseForkOpeningBuyScenarioTwoPointFiveFee() public {
        // 2.5% creator fee: 10 USDC liquidity, 1 USDC opening buy
        _runScenario(
            bytes32(uint256(6)),
            250,
            10_000_000,
            1_000_000,
            88_028_088_734_866_966_097_444,
            87_587_948_291_192_631_266_956,
            25_000
        );
    }

    function testBaseForkOpeningBuyScenarioTenFee() public {
        // 10% maximum creator fee: 10 USDC liquidity, 2 USDC opening buy
        _runScenario(
            bytes32(uint256(7)),
            1000,
            10_000_000,
            2_000_000,
            151_247_665_931_081_310_473_603,
            150_491_427_601_425_903_921_234,
            200_000
        );
    }

    function testBaseForkOpeningBuyScenarioHighLiquidity() public {
        // High liquidity 50 USDC with small 0.5 USDC opening buy (1% ratio)
        _runScenario(
            bytes32(uint256(8)),
            500,
            50_000_000,
            500_000,
            9_317_370_133_890_757_426_404,
            9_270_783_283_221_303_639_271,
            25_000
        );
    }

    function testBaseForkOpeningBuyScenarioReverseTokenOrdering() public {
        // Reverse token ordering (token > usdc, tokenFirst == false)
        // intent 4 produces token > usdc
        _runScenario(
            bytes32(uint256(4)),
            500,
            10_000_000,
            1_000_000,
            85_964_992_459_211_187_788_492,
            85_535_167_496_915_131_849_549,
            50_000
        );
    }

    function testBaseForkOpeningBuyRevertsOnExcessSlippage() public {
        // Minimum tokens set to 105% of expected output (impossible demand)
        uint256 expectedTokens = 85_964_992_459_211_187_788_492;
        uint256 impossibleMin = (expectedTokens * 105) / 100;
        (LaunchCoordinatorV3.LaunchParams memory p,) =
            _paramsCustom(bytes32(uint256(9)), 500, 10_000_000, 1_000_000, impossibleMin);

        try coordinator.launch(p) returns (address, address) {
            revert("launch should have reverted on slippage failure");
        } catch {
            // Reverted as expected: launch rolls back safely
        }
    }
}
