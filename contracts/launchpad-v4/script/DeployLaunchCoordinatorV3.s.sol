// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LaunchCoordinatorV3} from "../src/LaunchCoordinatorV3.sol";

interface ScriptVm {
    function envUint(string calldata key) external returns (uint256);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

contract DeployLaunchCoordinatorV3 {
    ScriptVm private constant vm = ScriptVm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address public constant BASE_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address public constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    uint256 public constant BASE_MINIMUM_QUOTE = 1_000_000; // 1 USDC ($1 min)

    address public constant BNB_POOL_MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    address public constant BNB_USDT = 0x55d398326f99059fF775485246999027B3197955;
    uint256 public constant BNB_MINIMUM_QUOTE = 1_000_000_000_000_000_000; // 1 USDT ($1 min, 18 decimals)

    address public constant ROBINHOOD_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address public constant ROBINHOOD_USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    uint256 public constant ROBINHOOD_MINIMUM_QUOTE = 1_000_000; // 1 USDG ($1 min, 6 decimals)

    address public constant ARBITRUM_POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address public constant ARBITRUM_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    uint256 public constant ARBITRUM_MINIMUM_QUOTE = 1_000_000; // 1 USDC ($1 min, 6 decimals)

    uint24 public constant POOL_FEE_PIPS = 10000; // 1.00%
    int24 public constant TICK_SPACING = 60;
    uint256 public constant LAUNCH_CHARGE = 0;
    address public constant CHARGE_RECIPIENT = address(0);

    function run() external returns (LaunchCoordinatorV3 coordinator) {
        address poolManager;
        address quote;
        uint256 minimumQuote;

        if (block.chainid == 8453) {
            poolManager = BASE_POOL_MANAGER;
            quote = BASE_USDC;
            minimumQuote = BASE_MINIMUM_QUOTE;
        } else if (block.chainid == 56) {
            poolManager = BNB_POOL_MANAGER;
            quote = BNB_USDT;
            minimumQuote = BNB_MINIMUM_QUOTE;
        } else if (block.chainid == 4663) {
            poolManager = ROBINHOOD_POOL_MANAGER;
            quote = ROBINHOOD_USDG;
            minimumQuote = ROBINHOOD_MINIMUM_QUOTE;
        } else if (block.chainid == 42161) {
            poolManager = ARBITRUM_POOL_MANAGER;
            quote = ARBITRUM_USDC;
            minimumQuote = ARBITRUM_MINIMUM_QUOTE;
        } else {
            revert("Unsupported chain");
        }

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        coordinator = new LaunchCoordinatorV3(
            IPoolManager(poolManager),
            IERC20(quote),
            POOL_FEE_PIPS,
            TICK_SPACING,
            minimumQuote,
            LAUNCH_CHARGE,
            CHARGE_RECIPIENT
        );
        vm.stopBroadcast();
    }
}
