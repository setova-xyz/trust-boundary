// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console2} from "forge-std/console2.sol";
import {DcaLifiRoutePolicyHook} from "../src/DcaLifiRoutePolicyHook.sol";
import {LifiCalldataLib} from "../src/lib/LifiCalldataLib.sol";

interface Vm {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256 forkId);
    function envOr(string calldata key, string calldata defaultValue) external view returns (string memory value);
}

interface IChainlinkAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

contract DcaLifiRoutePolicyHookForkTest {
    bytes4 private constant KERNEL_EXECUTE_SELECTOR = bytes4(keccak256("execute(address,uint256,bytes,uint8)"));
    bytes4 private constant LIFI_SWAP_TOKENS_GENERIC_SELECTOR = bytes4(
        keccak256(
            "swapTokensGeneric(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    uint256 private constant BPS = 10_000;

    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant BASE_LIFI_DIAMOND = 0x1231D00768B451E53DEb60f2011d13e5f8542e47;
    address private constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address private constant BASE_CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address private constant BASE_ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address private constant BASE_CBBTC_USD = 0x07DA0E54543a844a80ABE69c8A12F22B3aA59f9D;
    address private constant KERNEL_ACCOUNT = address(0xA11CE);
    uint256 private constant AMOUNT_IN = 0.01 ether;
    uint16 private constant MAX_SLIPPAGE_BPS = 500;
    uint32 private constant MAX_ORACLE_AGE = 1 days;

    function testForkRoutePolicyAcceptsRealBaseOracleFloor() external {
        if (!_selectBaseFork()) return;

        uint256 oracleFloor = _oracleMinAmountOut();
        _logOracleState(oracleFloor, oracleFloor);

        DcaLifiRoutePolicyHook hook = _routePolicyHook(oracleFloor);
        hook.preCheck(address(0), 0, _kernelExecute(BASE_LIFI_DIAMOND, 0, _lifiCallData(oracleFloor)));
    }

    function testForkRoutePolicyRejectsBelowRealBaseOracleFloor() external {
        if (!_selectBaseFork()) return;

        uint256 oracleFloor = _oracleMinAmountOut();
        uint256 committedMinOut = oracleFloor - 1;
        _logOracleState(oracleFloor, committedMinOut);

        DcaLifiRoutePolicyHook hook = _routePolicyHook(oracleFloor);
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, _kernelExecute(BASE_LIFI_DIAMOND, 0, _lifiCallData(committedMinOut)))
                )
            );
        require(!ok, "expected route-policy oracle floor revert");
    }

    function _selectBaseFork() private returns (bool) {
        string memory rpcUrl = VM.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) return false;

        VM.createSelectFork(rpcUrl);
        return true;
    }

    function _routePolicyHook(uint256 minAmountOut) private returns (DcaLifiRoutePolicyHook hook) {
        hook = new DcaLifiRoutePolicyHook();
        hook.setLifiTargetAllowed(BASE_LIFI_DIAMOND, true);
        hook.registerDcaRoutePolicy(
            LifiCalldataLib.DcaRoutePolicy({
                enabled: true,
                approvalSpender: address(0),
                approvalMaxAmount: 0,
                sourceToken: BASE_WETH,
                destinationToken: BASE_CBBTC,
                destinationChainId: block.chainid,
                recipient: KERNEL_ACCOUNT,
                sourceTokenDecimals: 18,
                destinationTokenDecimals: 8,
                sourceUsdOracle: BASE_ETH_USD,
                destinationUsdOracle: BASE_CBBTC_USD,
                amountIn: AMOUNT_IN,
                minAmountOut: minAmountOut,
                maxSlippageBps: MAX_SLIPPAGE_BPS,
                maxOracleAge: MAX_ORACLE_AGE,
                minInterval: 1 days,
                validUntil: uint64(block.timestamp + 30 days),
                spendWindow: 0,
                maxSpendPerInterval: 0
            })
        );
    }

    function _lifiCallData(uint256 minAmountOut) private pure returns (bytes memory) {
        LifiCalldataLib.SwapData[] memory swapData = new LifiCalldataLib.SwapData[](1);
        swapData[0] = LifiCalldataLib.SwapData({
            callTo: address(0xCA11),
            approveTo: address(0xA11),
            sendingAssetId: BASE_WETH,
            receivingAssetId: BASE_CBBTC,
            fromAmount: AMOUNT_IN,
            callData: hex"abcdef",
            requiresDeposit: true
        });
        return abi.encodeWithSelector(
            LIFI_SWAP_TOKENS_GENERIC_SELECTOR,
            bytes32(uint256(0x4c494649)),
            string("setova"),
            string(""),
            KERNEL_ACCOUNT,
            minAmountOut,
            swapData
        );
    }

    function _kernelExecute(address target, uint256 value, bytes memory callData) private pure returns (bytes memory) {
        return abi.encodeWithSelector(KERNEL_EXECUTE_SELECTOR, target, value, callData, uint8(0));
    }

    function _oracleMinAmountOut() private view returns (uint256) {
        (uint256 ethUsd, uint8 ethUsdDecimals) = _freshPrice(BASE_ETH_USD);
        (uint256 cbBtcUsd, uint8 cbBtcUsdDecimals) = _freshPrice(BASE_CBBTC_USD);

        uint256 numerator = AMOUNT_IN * ethUsd;
        numerator = numerator * (10 ** cbBtcUsdDecimals);
        numerator = numerator * (10 ** 8);

        uint256 denominator = cbBtcUsd * (10 ** ethUsdDecimals);
        denominator = denominator * (10 ** 18);

        uint256 quote = numerator / denominator;
        return quote * (BPS - MAX_SLIPPAGE_BPS) / BPS;
    }

    function _freshPrice(address oracleAddress) private view returns (uint256 price, uint8 priceDecimals) {
        IChainlinkAggregatorV3 oracle = IChainlinkAggregatorV3(oracleAddress);
        (, int256 answer,, uint256 updatedAt,) = oracle.latestRoundData();
        require(answer > 0, "bad oracle answer");
        require(updatedAt > 0 && block.timestamp - updatedAt <= MAX_ORACLE_AGE, "stale oracle");
        // answer is checked positive above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return (uint256(answer), oracle.decimals());
    }

    function _logOracleState(uint256 oracleFloor, uint256 committedMinOut) private view {
        (uint256 ethUsd, uint8 ethUsdDecimals) = _freshPrice(BASE_ETH_USD);
        (uint256 cbBtcUsd, uint8 cbBtcUsdDecimals) = _freshPrice(BASE_CBBTC_USD);
        console2.log("Base fork reusable LI.FI DCA route-policy oracle guardrail");
        console2.log("LI.FI target", BASE_LIFI_DIAMOND);
        console2.log("source token WETH", BASE_WETH);
        console2.log("destination token cbBTC", BASE_CBBTC);
        console2.log("ETH/USD answer", ethUsd);
        console2.log("ETH/USD decimals", ethUsdDecimals);
        console2.log("cbBTC/USD answer", cbBtcUsd);
        console2.log("cbBTC/USD decimals", cbBtcUsdDecimals);
        console2.log("amountIn WETH", AMOUNT_IN);
        console2.log("oracle floor cbBTC", oracleFloor);
        console2.log("committed minOut cbBTC", committedMinOut);
    }
}
