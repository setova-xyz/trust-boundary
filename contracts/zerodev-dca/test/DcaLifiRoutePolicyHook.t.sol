// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DcaLifiRoutePolicyHook} from "../src/DcaLifiRoutePolicyHook.sol";
import {LifiCalldataLib} from "../src/lib/LifiCalldataLib.sol";

interface Vm {
    function warp(uint256 newTimestamp) external;
    function prank(address msgSender) external;
}

contract MockRoutePolicyOracle {
    uint8 public immutable DECIMALS;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 _decimals, int256 _answer, uint256 _updatedAt) {
        DECIMALS = _decimals;
        answer = _answer;
        updatedAt = _updatedAt;
    }

    function decimals() external view returns (uint8) {
        return DECIMALS;
    }

    function setAnswer(int256 _answer) external {
        answer = _answer;
    }

    function setUpdatedAt(uint256 _updatedAt) external {
        updatedAt = _updatedAt;
    }

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer_, uint256 startedAt, uint256 updatedAt_, uint80 answeredInRound)
    {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

contract RoutePolicyKernelCaller {
    function setTarget(DcaLifiRoutePolicyHook hook, address target, bool allowed) external {
        hook.setLifiTargetAllowed(target, allowed);
    }

    function register(DcaLifiRoutePolicyHook hook, LifiCalldataLib.DcaRoutePolicy calldata policy)
        external
        returns (bytes32)
    {
        return hook.registerDcaRoutePolicy(policy);
    }

    function check(DcaLifiRoutePolicyHook hook, bytes calldata kernelCall) external {
        hook.preCheck(address(0), 0, kernelCall);
    }
}

contract DcaLifiRoutePolicyHookTest {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Execution {
        address target;
        uint256 value;
        bytes callData;
    }

    bytes4 private constant KERNEL_EXECUTE_SELECTOR = bytes4(keccak256("execute(address,uint256,bytes,uint8)"));
    bytes4 private constant KERNEL_EXECUTE_USER_OP_SELECTOR = bytes4(keccak256("executeUserOp(bytes32,bytes)"));
    bytes4 private constant ERC7579_EXECUTE_SELECTOR = bytes4(keccak256("execute(bytes32,bytes)"));
    bytes4 private constant KERNEL_EXECUTE_BATCH_SELECTOR =
        bytes4(keccak256("executeBatch((address,uint256,bytes)[])"));
    bytes4 private constant ERC20_APPROVE_SELECTOR = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant LIFI_SWAP_TOKENS_GENERIC_SELECTOR = bytes4(
        keccak256(
            "swapTokensGeneric(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    bytes4 private constant LIFI_SWAP_SINGLE_V3_ERC20_TO_ERC20_SELECTOR = bytes4(
        keccak256(
            "swapTokensSingleV3ERC20ToERC20(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool))"
        )
    );
    bytes4 private constant LIFI_SWAP_SINGLE_V3_ERC20_TO_NATIVE_SELECTOR = bytes4(
        keccak256(
            "swapTokensSingleV3ERC20ToNative(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool))"
        )
    );
    bytes4 private constant LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR = bytes4(
        keccak256(
            "swapTokensMultipleV3ERC20ToERC20(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    bytes4 private constant LIFI_SWAP_MULTIPLE_V3_ERC20_TO_NATIVE_SELECTOR = bytes4(
        keccak256(
            "swapTokensMultipleV3ERC20ToNative(bytes32,string,string,address,uint256,(address,address,address,address,uint256,bytes,bool)[])"
        )
    );
    address private constant NATIVE_TOKEN_SENTINEL = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes4 private constant LIFI_CALL_DIAMOND_WITH_PERMIT2_SELECTOR =
        bytes4(keccak256("callDiamondWithPermit2(bytes,((address,uint256),uint256,uint256),bytes)"));
    bytes4 private constant LIFI_ACROSS_V3_ERC20_PACKED_SELECTOR =
        bytes4(keccak256("startBridgeTokensViaAcrossV3ERC20Packed()"));
    bytes4 private constant LIFI_ACROSS_V3_ERC20_MIN_SELECTOR = bytes4(
        keccak256(
            "startBridgeTokensViaAcrossV3ERC20Min((bytes32,address,address,uint64,address,uint256,address,uint32,uint32,uint32,bytes),address,uint256)"
        )
    );
    bytes4 private constant LIFI_ACROSS_V4_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaAcrossV4((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,bytes32,bytes32,bytes32,uint256,uint128,bytes32,uint32,uint32,uint32,bytes))"
        )
    );
    bytes4 private constant ONE_INCH_SWAP_SELECTOR =
        bytes4(keccak256("swap(address,(address,address,address,address,uint256,uint256,uint256),bytes)"));

    bytes4 private constant ERC20_TRANSFER_SELECTOR = bytes4(keccak256("transfer(address,uint256)"));

    address private constant SOURCE_TOKEN = address(0x2000);
    address private constant APPROVAL_SPENDER = address(0x3000);
    address private constant LIFI_TARGET = address(0x4000);
    address private constant FEE_TREASURY = address(0x8000);
    uint256 private constant FEE_MAX_UNITS = 10e6; // flat ceiling (test scale)
    uint256 private constant FEE_UNITS = 5e6; // 0.20% of AMOUNT_IN (2_500e6)
    address private constant GLOBAL_TREASURY = address(0x8001); // owner-set global fee sink
    uint16 private constant GLOBAL_MAX_BPS = 100; // 1% cap ⇒ 25e6 units at AMOUNT_IN
    uint256 private constant GLOBAL_FEE_UNITS = 5e6; // 0.20% margin, well under the cap
    address private constant DESTINATION_TOKEN = address(0x5000);
    address private constant RECIPIENT = address(0x6000);
    address private constant DESTINATION_BRIDGED_TOKEN = address(0x7000);
    uint256 private constant APPROVAL_MAX_AMOUNT = 2_500e6;
    uint256 private constant AMOUNT_IN = 2_500e6;
    uint256 private constant MIN_AMOUNT_OUT = 0.99 ether;
    uint256 private constant DESTINATION_CHAIN_ID = 42161;
    uint64 private constant MIN_INTERVAL = 1 days;

    MockRoutePolicyOracle private sourceUsd = new MockRoutePolicyOracle(8, 1e8, block.timestamp);
    MockRoutePolicyOracle private destinationUsd = new MockRoutePolicyOracle(8, 2_500e8, block.timestamp);
    DcaLifiRoutePolicyHook private hook = new DcaLifiRoutePolicyHook();

    function testRegistersAndAcceptsReusableLifiExecution() external {
        bytes32 routeKey = _registerPolicy(_policy());

        hook.preCheck(
            address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT))
        );
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "first run was not recorded");

        VM.warp(block.timestamp + MIN_INTERVAL);
        hook.preCheck(
            address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(2)), AMOUNT_IN, MIN_AMOUNT_OUT))
        );
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "second run was not recorded");
    }

    function testRejectsBeforeInterval() external {
        _registerPolicy(_policy());
        hook.preCheck(
            address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT))
        );

        VM.warp(block.timestamp + MIN_INTERVAL - 1);
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(2)), AMOUNT_IN, MIN_AMOUNT_OUT))
                    )
                )
            );
        require(!ok, "expected interval revert");
    }

    function testAcceptsApprovalAndLifiBatch() external {
        _registerPolicy(_policy());

        Execution[] memory executions = new Execution[](2);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        hook.preCheck(address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions));
    }

    function testAcceptsHookExecuteUserOpWrappedBatch() external {
        _registerPolicy(_policy());

        Execution[] memory executions = new Execution[](2);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        hook.preCheck(address(0), 0, _executeUserOpWrapped(_erc7579Batch(executions)));
    }

    function testAcceptsPermit2ProxyWrappedDiamondCalldata() external {
        _registerPolicy(_policy());
        bytes memory diamondCalldata = _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT);
        bytes memory permit2Calldata = abi.encodeWithSelector(
            LIFI_CALL_DIAMOND_WITH_PERMIT2_SELECTOR,
            diamondCalldata,
            LifiCalldataLib.PermitTransferFrom({
                permitted: LifiCalldataLib.TokenPermissions({token: SOURCE_TOKEN, amount: AMOUNT_IN}),
                nonce: 1,
                deadline: block.timestamp + 1 hours
            }),
            bytes("signature")
        );

        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, permit2Calldata));
    }

    function testAcceptsAcrossV3Erc20PackedCrossChainRoute() external {
        _registerPolicy(_crossChainPolicy());

        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, _acrossV3Erc20Packed(DESTINATION_TOKEN)));
    }

    function testAcceptsAcrossV3Erc20MinCrossChainRoute() external {
        _registerPolicy(_crossChainPolicy());

        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, _acrossV3Erc20Min(DESTINATION_TOKEN)));
    }

    function testAcceptsAcrossV4WithOneInchDestinationSwap() external {
        _registerPolicy(_crossChainPolicy());

        hook.preCheck(
            address(0), 0, _kernelExecute(LIFI_TARGET, 0, _acrossV4WithOneInch(DESTINATION_TOKEN, MIN_AMOUNT_OUT))
        );
    }

    function testRejectsAcrossV4DestinationSwapBelowMinOut() external {
        _registerPolicy(_crossChainPolicy());

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(LIFI_TARGET, 0, _acrossV4WithOneInch(DESTINATION_TOKEN, MIN_AMOUNT_OUT - 1))
                    )
                )
            );
        require(!ok, "expected one inch min-out revert");
    }

    function testRejectsAcrossV3WrongDestinationToken() external {
        _registerPolicy(_crossChainPolicy());

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, _kernelExecute(LIFI_TARGET, 0, _acrossV3Erc20Packed(address(0xBAD))))
                )
            );
        require(!ok, "expected wrong destination token revert");
    }

    function testAllowsDuplicateActivePolicyAsIdempotentOverwrite() external {
        _registerPolicy(_policy());

        hook.registerDcaRoutePolicy(_policy());
    }

    function testAllowsSameRouteWithDifferentAmount() external {
        _registerPolicy(_policy());

        LifiCalldataLib.DcaRoutePolicy memory second = _policy();
        second.amountIn = AMOUNT_IN * 2;
        second.approvalMaxAmount = AMOUNT_IN * 2;
        hook.registerDcaRoutePolicy(second);
    }

    function testRejectsWrongApprovalSpenderInBatch() external {
        _registerPolicy(_policy());

        Execution[] memory executions = new Execution[](2);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(address(0xBAD), AMOUNT_IN)});
        executions[1] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
        require(!ok, "expected wrong spender revert");
    }

    // ── Bounded platform-fee transfer (0.20% DCA margin) ─────────────────────────────

    function testAcceptsBoundedFeeTransferInBatch() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        Execution[] memory executions = new Execution[](3);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[2] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        hook.preCheck(address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions));
    }

    function testAcceptsFeeAndLifiWithoutApproval() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        Execution[] memory executions = new Execution[](2);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[1] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        hook.preCheck(address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions));
    }

    function testRejectsFeeTransferWhenNoConfigSet() external {
        _registerPolicy(_policy()); // NB: no setDcaFeeConfig

        require(!_feeBatchOk(FEE_TREASURY, FEE_UNITS, SOURCE_TOKEN), "expected BadFeeTransfer (no config)");
    }

    function testRejectsFeeToWrongRecipient() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        require(!_feeBatchOk(address(0xBAD), FEE_UNITS, SOURCE_TOKEN), "expected BadFeeTransfer (wrong recipient)");
    }

    function testRejectsFeeOverCeiling() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        require(!_feeBatchOk(FEE_TREASURY, FEE_MAX_UNITS + 1, SOURCE_TOKEN), "expected BadFeeTransfer (over ceiling)");
    }

    function testRejectsFeeOnWrongToken() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        // Fee transfer against a token that is not the policy's source token.
        require(!_feeBatchOk(FEE_TREASURY, FEE_UNITS, address(0x9999)), "expected BadFeeTransfer (wrong token)");
    }

    function testRejectsDoubleFeeTransfer() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        Execution[] memory executions = new Execution[](3);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[1] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[2] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
        require(!ok, "expected BadKernelCall (double fee)");
    }

    function testRejectsFourExecutionBatch() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);

        Execution[] memory executions = new Execution[](4);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[2] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[3] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
        require(!ok, "expected BadKernelCall (4 executions)");
    }

    // Build [approve, transfer(feeTo, feeAmount) on feeToken, lifi] and return whether preCheck passes.
    function _feeBatchOk(address feeTo, uint256 feeAmount, address feeToken) private returns (bool ok) {
        Execution[] memory executions = new Execution[](3);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: feeToken, value: 0, callData: _transfer(feeTo, feeAmount)});
        executions[2] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });
        (ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
    }

    // ── Global (owner-set) fee recipient: split the skim across two wallets ──────────
    // gas → per-account `dcaFeeConfig` (paymaster collector); margin → the global slot
    // (treasury). Global by design: set once by the owner, no per-grant migration.

    function _setGlobalRecipient(address recipient, uint16 maxBps) private {
        VM.prank(hook.owner()); // onlyOwner (0xdead on the locked impl used here)
        hook.setGlobalFeeRecipient(recipient, maxBps);
    }

    // Build [approve, transfer(globalTo, amount) on token, lifi] and return whether preCheck passes.
    function _globalFeeBatchOk(address feeTo, uint256 feeAmount, address feeToken) private returns (bool ok) {
        Execution[] memory executions = new Execution[](3);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: feeToken, value: 0, callData: _transfer(feeTo, feeAmount)});
        executions[2] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });
        (ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
    }

    function testAcceptsSplitPerAccountAndGlobalFeeTransfers() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS); // gas → per-account (paymaster)
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS); // margin → global (treasury)

        Execution[] memory executions = new Execution[](4);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[2] =
            Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(GLOBAL_TREASURY, GLOBAL_FEE_UNITS)});
        executions[3] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });

        hook.preCheck(address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions));
    }

    function testAcceptsGlobalFeeTransferWithoutPerAccountConfig() external {
        _registerPolicy(_policy()); // NB: no setDcaFeeConfig — global path is independent
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);

        require(_globalFeeBatchOk(GLOBAL_TREASURY, GLOBAL_FEE_UNITS, SOURCE_TOKEN), "global-only skim should pass");
    }

    function testRejectsGlobalFeeOverBpsCap() external {
        _registerPolicy(_policy());
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);

        uint256 cap = (AMOUNT_IN * GLOBAL_MAX_BPS) / 10_000; // 25e6
        require(_globalFeeBatchOk(GLOBAL_TREASURY, cap, SOURCE_TOKEN), "at the cap should pass");
        require(!_globalFeeBatchOk(GLOBAL_TREASURY, cap + 1, SOURCE_TOKEN), "expected BadFeeTransfer (over bps cap)");
    }

    function testRejectsGlobalFeeToUnallowlistedRecipient() external {
        _registerPolicy(_policy()); // no dcaFeeConfig, no global recipient for 0xBEEF
        require(!_globalFeeBatchOk(address(0xBEEF), GLOBAL_FEE_UNITS, SOURCE_TOKEN), "expected revert (not allowlisted)");
    }

    function testRejectsGlobalFeeOnWrongToken() external {
        _registerPolicy(_policy());
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);
        require(
            !_globalFeeBatchOk(GLOBAL_TREASURY, GLOBAL_FEE_UNITS, address(0x9999)),
            "expected BadFeeTransfer (wrong token)"
        );
    }

    function testRejectsDoubleGlobalFeeTransfer() external {
        _registerPolicy(_policy());
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);

        Execution[] memory executions = new Execution[](3);
        executions[0] =
            Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(GLOBAL_TREASURY, GLOBAL_FEE_UNITS)});
        executions[1] =
            Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(GLOBAL_TREASURY, GLOBAL_FEE_UNITS)});
        executions[2] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
        require(!ok, "expected BadKernelCall (double global fee)");
    }

    function testRejectsRemovedGlobalFeeRecipient() external {
        _registerPolicy(_policy());
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);
        require(_globalFeeBatchOk(GLOBAL_TREASURY, GLOBAL_FEE_UNITS, SOURCE_TOKEN), "precondition: allowed");

        _setGlobalRecipient(GLOBAL_TREASURY, 0); // remove ⇒ fail-closed
        require(!_globalFeeBatchOk(GLOBAL_TREASURY, GLOBAL_FEE_UNITS, SOURCE_TOKEN), "expected revert after removal");
    }

    function testRejectsFiveExecutionBatch() external {
        _registerPolicy(_policy());
        hook.setDcaFeeConfig(FEE_TREASURY, FEE_MAX_UNITS);
        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);

        Execution[] memory executions = new Execution[](5);
        executions[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        executions[1] = Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(FEE_TREASURY, FEE_UNITS)});
        executions[2] =
            Execution({target: SOURCE_TOKEN, value: 0, callData: _transfer(GLOBAL_TREASURY, GLOBAL_FEE_UNITS)});
        executions[3] = Execution({
            target: LIFI_TARGET, value: 0, callData: _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT)
        });
        executions[4] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, AMOUNT_IN)});
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, executions))
                )
            );
        require(!ok, "expected BadKernelCall (5 executions)");
    }

    function testOnlyOwnerSetsGlobalFeeRecipient() external {
        // The test contract is not the owner (0xdead) → must revert.
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.setGlobalFeeRecipient, (GLOBAL_TREASURY, GLOBAL_MAX_BPS)));
        require(!ok, "non-owner must not set the global recipient");

        _setGlobalRecipient(GLOBAL_TREASURY, GLOBAL_MAX_BPS);
        require(hook.globalFeeRecipientMaxBps(GLOBAL_TREASURY) == GLOBAL_MAX_BPS, "owner set failed");
    }

    function testRejectsGlobalBpsAboveHardLimit() external {
        VM.prank(hook.owner());
        (bool ok,) =
            address(hook).call(abi.encodeCall(hook.setGlobalFeeRecipient, (GLOBAL_TREASURY, uint16(501))));
        require(!ok, "expected BadPolicy (bps over 5% hard limit)");
    }

    function testRejectsMutatedRouteAmount() external {
        _registerPolicy(_policy());

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(
                            LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN + 1, MIN_AMOUNT_OUT)
                        )
                    )
                )
            );
        require(!ok, "expected mutated route amount revert");
    }

    function testRejectsBelowOracleFloor() external {
        _registerPolicy(_policy());

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(
                            LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT - 1)
                        )
                    )
                )
            );
        require(!ok, "expected oracle floor revert");
    }

    function testRejectsStaleOracle() external {
        _registerPolicy(_policy());
        VM.warp(3 days);
        sourceUsd.setUpdatedAt(block.timestamp - 2 days);

        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT))
                    )
                )
            );
        require(!ok, "expected stale oracle revert");
    }

    function testRoutePolicyIsScopedToKernelAccount() external {
        _registerPolicy(_policy());
        RoutePolicyKernelCaller otherKernel = new RoutePolicyKernelCaller();

        (bool ok,) = address(otherKernel)
            .call(
                abi.encodeCall(
                    otherKernel.check,
                    (
                        hook,
                        _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, MIN_AMOUNT_OUT))
                    )
                )
            );
        require(!ok, "unregistered kernel should not use another account route");
    }

    function testRejectsUnsupportedLifiSelector() external {
        _registerPolicy(_policy());

        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _kernelExecute(LIFI_TARGET, 0, hex"12345678"))));
        require(!ok, "expected unsupported selector revert");
    }

    // ── GenericSwapFacetV3 same-chain optimized swaps (Single/Multiple × ERC20/Native) ──

    function testAcceptsMultipleV3Erc20ToErc20() external {
        _registerPolicy(_policy());
        hook.preCheck(
            address(0),
            0,
            _kernelExecute(
                LIFI_TARGET,
                0,
                _multipleV3CallData(LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR, DESTINATION_TOKEN, AMOUNT_IN, MIN_AMOUNT_OUT)
            )
        );
    }

    function testAcceptsMultipleV3Erc20ToNative() external {
        _registerPolicy(_nativePolicy());
        hook.preCheck(
            address(0),
            0,
            _kernelExecute(
                LIFI_TARGET,
                0,
                _multipleV3CallData(LIFI_SWAP_MULTIPLE_V3_ERC20_TO_NATIVE_SELECTOR, address(0), AMOUNT_IN, MIN_AMOUNT_OUT)
            )
        );
    }

    function testAcceptsSingleV3Erc20ToErc20() external {
        _registerPolicy(_policy());
        hook.preCheck(
            address(0),
            0,
            _kernelExecute(
                LIFI_TARGET,
                0,
                _singleV3CallData(LIFI_SWAP_SINGLE_V3_ERC20_TO_ERC20_SELECTOR, DESTINATION_TOKEN, AMOUNT_IN, MIN_AMOUNT_OUT)
            )
        );
    }

    function testAcceptsSingleV3Erc20ToNative() external {
        _registerPolicy(_nativePolicy());
        hook.preCheck(
            address(0),
            0,
            _kernelExecute(
                LIFI_TARGET,
                0,
                _singleV3CallData(LIFI_SWAP_SINGLE_V3_ERC20_TO_NATIVE_SELECTOR, address(0), AMOUNT_IN, MIN_AMOUNT_OUT)
            )
        );
    }

    function testRejectsMultipleV3WrongDestinationToken() external {
        _registerPolicy(_policy());
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (
                    address(0),
                    0,
                    _kernelExecute(
                        LIFI_TARGET,
                        0,
                        _multipleV3CallData(
                            LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR, address(0xBAD), AMOUNT_IN, MIN_AMOUNT_OUT
                        )
                    )
                )
            )
        );
        require(!ok, "expected wrong destination token revert");
    }

    // Native-out route against an ERC20-pinned policy: the sentinel destination must
    // NOT match the ERC20 destination token, so the route is rejected (never silently
    // downgraded to bounds-only).
    function testRejectsNativeOutAgainstErc20Policy() external {
        _registerPolicy(_policy());
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (
                    address(0),
                    0,
                    _kernelExecute(
                        LIFI_TARGET,
                        0,
                        _multipleV3CallData(
                            LIFI_SWAP_MULTIPLE_V3_ERC20_TO_NATIVE_SELECTOR, address(0), AMOUNT_IN, MIN_AMOUNT_OUT
                        )
                    )
                )
            )
        );
        require(!ok, "expected native-out vs erc20-policy revert");
    }

    function testRejectsMultipleV3BelowOracleFloor() external {
        _registerPolicy(_policy());
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (
                    address(0),
                    0,
                    _kernelExecute(
                        LIFI_TARGET,
                        0,
                        _multipleV3CallData(
                            LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR, DESTINATION_TOKEN, AMOUNT_IN, MIN_AMOUNT_OUT - 0.2 ether
                        )
                    )
                )
            )
        );
        require(!ok, "expected oracle floor revert");
    }


    // Real GenericSwapFacetV3 swapTokensMultipleV3ERC20ToNative calldata captured
    // live from LI.FI (Base same-chain USDC->native ETH, $1). Proves the decoder
    // parses production bytes, not just synthetic fixtures. receiver + amountIn are
    // pinned to the captured values; oracle floor skipped (decode-parity focus).
    function testDecodesRealSameChainEthCalldata() external {
        address realReceiver = 0x7df5D21f4a9A6df41de0593f87721adD51604Fbf;
        address realUsdc = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
        LifiCalldataLib.DcaRoutePolicy memory policy = _nativePolicy();
        policy.sourceToken = realUsdc;
        policy.recipient = realReceiver;
        policy.amountIn = 1_000_000;
        policy.approvalSpender = address(0);
        policy.approvalMaxAmount = 0;
        policy.sourceUsdOracle = address(0);
        policy.destinationUsdOracle = address(0);
        policy.minAmountOut = 0;
        policy.minInterval = 0;
        _registerPolicy(policy);

        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, _realSameChainEthCalldata()));
    }

    function _realSameChainEthCalldata() private pure returns (bytes memory) {
        return hex"2c57e8840c4a9d45e48fd69dc32766803c8abcd7109585482fadf96980a681f7e721f5dd00000000000000000000000000000000000000000000000000000000000000c000000000000000000000000000000000000000000000000000000000000001000000000000000000000000007df5d21f4a9a6df41de0593f87721add51604fbf0000000000000000000000000000000000000000000000000001f8021c5ee660000000000000000000000000000000000000000000000000000000000000016000000000000000000000000000000000000000000000000000000000000000086c6966692d617069000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002a30783030303030303030303030303030303030303030303030303030303030303030303030303030303000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000200000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000200000000000000000000000000c18d9e84b8687a2645447a61e52c455dac1675e1000000000000000000000000c18d9e84b8687a2645447a61e52c455dac1675e1000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda02913000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000f424000000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000a4332d746b000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000001000000000000000000000000c06ebbefd94032b85424d51906e2a335efae264b00000000000000000000000000000000000000000000000000000000000009c400000000000000000000000000000000000000000000000000000000000000000000000000000000ac4c6e212a361c968f1725b4d055b47e63f80b75000000000000000000000000ac4c6e212a361c968f1725b4d055b47e63f80b75000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda02913000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f387c00000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003a45f3bd1c8000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000f387c0000000000000000000000001231deb6f5749ef6ce6943a275a1d3e7486f4eae000000000000000000000000eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee0000000000000000000000000000000000000000000000000001f8021c5ee660000000000000000000000000c10ee9031f2a0b84766a86b55a8d90f357910fb400000000000000000000000000000000000000000000000000000000000000e00000000000000000000000000000000000000000000000000000000000000284ba3f2165000000000000000000000000de7259893af7cdbc9fd806c6ba61d22d581d56670000000000000000000000000000000000000000000000000000008127bf84b7000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000f387c000000000000000000000000eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee0000000000000000000000000000000000000000000000000001fd9bdd5f5f3f0000000000000000000000001231deb6f5749ef6ce6943a275a1d3e7486f4eae0000000000000000000000000000000000000000000000000000000000000140000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000115019f33a9c5e6000301833589fcd6edb6e08f4c7c32d4f71b54bda0291301ffff06498581ff718922c3f8e6a244956af099b2652b2bfde4c96c8593536e31f229ea8f37b2ada2699bb20100000500000100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000c10ee9031f2a0b84766a86b55a8d90f357910fb4f38804f3d90401fde4c96c8593536e31f229ea8f37b2ada2699bb201ffff01526d54cd4fac2e6b2ddcb6bc98b9292603061f8500c10ee9031f2a0b84766a86b55a8d90f357910fb400f3d904fece2101420000000000000000000000000000000000000601ffff0200c10ee9031f2a0b84766a86b55a8d90f357910fb400000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    }

    function _registerPolicy(LifiCalldataLib.DcaRoutePolicy memory policy) private returns (bytes32 routeKey) {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        routeKey = hook.registerDcaRoutePolicy(policy);
    }

    function _policy() private view returns (LifiCalldataLib.DcaRoutePolicy memory) {
        return LifiCalldataLib.DcaRoutePolicy({
            enabled: true,
            approvalSpender: APPROVAL_SPENDER,
            approvalMaxAmount: APPROVAL_MAX_AMOUNT,
            sourceToken: SOURCE_TOKEN,
            destinationToken: DESTINATION_TOKEN,
            destinationChainId: block.chainid,
            recipient: RECIPIENT,
            sourceTokenDecimals: 6,
            destinationTokenDecimals: 18,
            sourceUsdOracle: address(sourceUsd),
            destinationUsdOracle: address(destinationUsd),
            amountIn: AMOUNT_IN,
            minAmountOut: MIN_AMOUNT_OUT,
            maxSlippageBps: 100,
            maxOracleAge: 1 days,
            minInterval: MIN_INTERVAL,
            validUntil: uint64(block.timestamp + 30 days),
            spendWindow: 0,
            maxSpendPerInterval: 0
        });
    }

    function _crossChainPolicy() private view returns (LifiCalldataLib.DcaRoutePolicy memory policy) {
        policy = _policy();
        policy.destinationChainId = DESTINATION_CHAIN_ID;
    }

    function _lifiCallData(bytes32 transactionId, uint256 amountIn, uint256 minAmountOut)
        private
        pure
        returns (bytes memory)
    {
        LifiCalldataLib.SwapData[] memory swapData = new LifiCalldataLib.SwapData[](1);
        swapData[0] = LifiCalldataLib.SwapData({
            callTo: address(0xCA11),
            approveTo: address(0xA11),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: DESTINATION_TOKEN,
            fromAmount: amountIn,
            callData: hex"abcdef",
            requiresDeposit: true
        });
        return abi.encodeWithSelector(
            LIFI_SWAP_TOKENS_GENERIC_SELECTOR,
            transactionId,
            string("setova"),
            string(""),
            RECIPIENT,
            minAmountOut,
            swapData
        );
    }

    // GenericSwapFacetV3 Multiple: [fee-collector hop (SOURCE→SOURCE, full amount),
    // real swap (SOURCE→receivingAssetId, net)] — mirrors LI.FI's live same-chain
    // calldata. Source token/amount come from swap[0], destination from the last.
    function _multipleV3CallData(bytes4 selector, address receivingAssetId, uint256 amountIn, uint256 minAmountOut)
        private
        pure
        returns (bytes memory)
    {
        LifiCalldataLib.SwapData[] memory swapData = new LifiCalldataLib.SwapData[](2);
        swapData[0] = LifiCalldataLib.SwapData({
            callTo: address(0xFEE),
            approveTo: address(0xFEE),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: SOURCE_TOKEN,
            fromAmount: amountIn,
            callData: hex"abcdef",
            requiresDeposit: false
        });
        swapData[1] = LifiCalldataLib.SwapData({
            callTo: address(0xCA11),
            approveTo: address(0xA11),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: receivingAssetId,
            fromAmount: amountIn * 9975 / 10000,
            callData: hex"abcdef",
            requiresDeposit: false
        });
        return abi.encodeWithSelector(
            selector, bytes32(uint256(0x4c494649)), string("setova"), string(""), RECIPIENT, minAmountOut, swapData
        );
    }

    // GenericSwapFacetV3 Single: one SwapData struct, no array.
    function _singleV3CallData(bytes4 selector, address receivingAssetId, uint256 amountIn, uint256 minAmountOut)
        private
        pure
        returns (bytes memory)
    {
        LifiCalldataLib.SwapData memory swapData = LifiCalldataLib.SwapData({
            callTo: address(0xCA11),
            approveTo: address(0xA11),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: receivingAssetId,
            fromAmount: amountIn,
            callData: hex"abcdef",
            requiresDeposit: false
        });
        return abi.encodeWithSelector(
            selector, bytes32(uint256(0x4c494649)), string("setova"), string(""), RECIPIENT, minAmountOut, swapData
        );
    }

    function _nativePolicy() private view returns (LifiCalldataLib.DcaRoutePolicy memory policy) {
        policy = _policy();
        policy.destinationToken = NATIVE_TOKEN_SENTINEL;
    }

    function _kernelExecute(address target, uint256 value, bytes memory callData) private pure returns (bytes memory) {
        return abi.encodeWithSelector(KERNEL_EXECUTE_SELECTOR, target, value, callData, uint8(0));
    }

    function _erc7579Batch(Execution[] memory executions) private pure returns (bytes memory) {
        return abi.encodeWithSelector(ERC7579_EXECUTE_SELECTOR, bytes32(bytes1(0x01)), abi.encode(executions));
    }

    function _executeUserOpWrapped(bytes memory executeCall) private pure returns (bytes memory) {
        return bytes.concat(KERNEL_EXECUTE_USER_OP_SELECTOR, executeCall);
    }

    function _approve(address spender, uint256 amount) private pure returns (bytes memory) {
        return abi.encodeWithSelector(ERC20_APPROVE_SELECTOR, spender, amount);
    }

    function _transfer(address to, uint256 amount) private pure returns (bytes memory) {
        return abi.encodeWithSelector(ERC20_TRANSFER_SELECTOR, to, amount);
    }

    function _acrossV3Erc20Packed(address destinationToken) private pure returns (bytes memory) {
        return bytes.concat(
            LIFI_ACROSS_V3_ERC20_PACKED_SELECTOR,
            bytes8(bytes32(uint256(0xACDC))),
            bytes20(RECIPIENT),
            bytes20(address(0xDE90717)),
            bytes20(SOURCE_TOKEN),
            // AMOUNT_IN fits in Across V3 packed uint128 inputAmount for this test fixture.
            // forge-lint: disable-next-line(unsafe-typecast)
            bytes16(uint128(AMOUNT_IN)),
            // DESTINATION_CHAIN_ID is Arbitrum's 42161 and fits in Across V3 packed uint32.
            // forge-lint: disable-next-line(unsafe-typecast)
            bytes4(uint32(DESTINATION_CHAIN_ID)),
            bytes20(destinationToken),
            bytes32(MIN_AMOUNT_OUT),
            bytes20(address(0)),
            bytes4(uint32(1)),
            bytes4(uint32(2)),
            bytes4(uint32(0)),
            hex""
        );
    }

    function _acrossV3Erc20Min(address destinationToken) private view returns (bytes memory) {
        return abi.encodeWithSelector(
            LIFI_ACROSS_V3_ERC20_MIN_SELECTOR,
            LifiCalldataLib.AcrossV3Parameters({
                transactionId: bytes32(uint256(0xACDC)),
                receiver: RECIPIENT,
                depositor: address(0xDE90717),
                // DESTINATION_CHAIN_ID is Arbitrum's 42161 and fits in the LI.FI uint64 field.
                // forge-lint: disable-next-line(unsafe-typecast)
                destinationChainId: uint64(DESTINATION_CHAIN_ID),
                receivingAssetId: destinationToken,
                outputAmount: MIN_AMOUNT_OUT,
                exclusiveRelayer: address(0),
                quoteTimestamp: uint32(block.timestamp),
                fillDeadline: uint32(block.timestamp + 1 hours),
                exclusivityDeadline: 0,
                message: hex""
            }),
            SOURCE_TOKEN,
            AMOUNT_IN
        );
    }

    function _acrossV4WithOneInch(address destinationToken, uint256 minAmountOut) private view returns (bytes memory) {
        LifiCalldataLib.SwapData[] memory sourceSwaps = new LifiCalldataLib.SwapData[](1);
        sourceSwaps[0] = LifiCalldataLib.SwapData({
            callTo: address(0xFEE),
            approveTo: address(0xFEE),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: SOURCE_TOKEN,
            fromAmount: AMOUNT_IN,
            callData: hex"abcdef",
            requiresDeposit: true
        });

        LifiCalldataLib.SwapData[] memory destinationSwaps = new LifiCalldataLib.SwapData[](1);
        destinationSwaps[0] = LifiCalldataLib.SwapData({
            callTo: address(0x111111125421cA6dc452d289314280a0f8842A65),
            approveTo: address(0x111111125421cA6dc452d289314280a0f8842A65),
            sendingAssetId: DESTINATION_BRIDGED_TOKEN,
            receivingAssetId: destinationToken,
            fromAmount: AMOUNT_IN,
            callData: abi.encodeWithSelector(
                ONE_INCH_SWAP_SELECTOR,
                address(0x1111),
                LifiCalldataLib.OneInchSwapDescription({
                    srcToken: DESTINATION_BRIDGED_TOKEN,
                    dstToken: destinationToken,
                    srcReceiver: address(0x1111),
                    dstReceiver: address(0x2222),
                    amount: AMOUNT_IN,
                    minReturnAmount: minAmountOut,
                    flags: 0
                }),
                bytes("swap")
            ),
            requiresDeposit: true
        });

        bytes memory message = abi.encode(bytes32(uint256(0xACDC)), destinationSwaps, RECIPIENT);

        return abi.encodeWithSelector(
            LIFI_ACROSS_V4_SELECTOR,
            LifiCalldataLib.BridgeData({
                transactionId: bytes32(uint256(0xACDC)),
                bridge: "across",
                integrator: "lifi-api",
                referrer: address(0),
                sendingAssetId: SOURCE_TOKEN,
                receiver: address(0),
                minAmount: AMOUNT_IN,
                destinationChainId: DESTINATION_CHAIN_ID,
                hasSourceSwaps: true,
                hasDestinationCall: true
            }),
            sourceSwaps,
            LifiCalldataLib.AcrossV4Data({
                receiverAddress: _addressToBytes32(address(0xBEEF)),
                refundAddress: _addressToBytes32(RECIPIENT),
                sendingAssetId: _addressToBytes32(SOURCE_TOKEN),
                receivingAssetId: _addressToBytes32(DESTINATION_BRIDGED_TOKEN),
                outputAmount: AMOUNT_IN,
                outputAmountMultiplier: 1e18,
                exclusiveRelayer: bytes32(0),
                quoteTimestamp: uint32(block.timestamp),
                fillDeadline: uint32(block.timestamp + 1 hours),
                exclusivityParameter: 0,
                message: message
            })
        );
    }

    function _addressToBytes32(address value) private pure returns (bytes32) {
        return bytes32(uint256(uint160(value)));
    }

    // ─────────────── Bounds-only (intent/solver bridge) route tests ───────────────

    address private constant BOUNDS_RECIPIENT = 0x7df5D21f4a9A6df41de0593f87721adD51604Fbf;
    address private constant LIFI_DIAMOND = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
    bytes4 private constant LIFI_RELAY_DEPOSITORY_SWAP_SELECTOR = bytes4(
        keccak256(
            "swapAndStartBridgeTokensViaRelayDepository((bytes32,string,string,address,address,address,uint256,uint256,bool,bool),(address,address,address,address,uint256,bytes,bool)[],(bytes32,address))"
        )
    );

    function _boundsOnlyPolicy(address recipient, uint256 destChain, uint256 amountIn)
        private
        view
        returns (LifiCalldataLib.DcaRoutePolicy memory p)
    {
        p.enabled = true;
        p.approvalSpender = APPROVAL_SPENDER;
        p.approvalMaxAmount = amountIn;
        p.sourceToken = SOURCE_TOKEN;
        p.destinationToken = address(0); // bounds-only sentinel
        p.destinationChainId = destChain;
        p.recipient = recipient;
        p.sourceTokenDecimals = 6;
        p.destinationTokenDecimals = 18;
        // oracles / minAmountOut / slippage / oracleAge intentionally 0 — bounds-only skips them
        p.amountIn = amountIn;
        p.minInterval = MIN_INTERVAL;
        p.validUntil = uint64(block.timestamp + 30 days);
    }

    // Builds a synthetic RelayDepository call with a chosen receiver / dest chain / NET amount.
    function _relayDepositoryCall(address receiver, uint256 destChain, uint256 netAmount)
        private
        pure
        returns (bytes memory)
    {
        LifiCalldataLib.BridgeData memory bd = LifiCalldataLib.BridgeData({
            transactionId: bytes32(uint256(0xBEEF)),
            bridge: "relaydepository",
            integrator: "lifi-api",
            referrer: address(0),
            sendingAssetId: SOURCE_TOKEN,
            receiver: receiver,
            minAmount: netAmount,
            destinationChainId: destChain,
            hasSourceSwaps: true,
            hasDestinationCall: false
        });
        LifiCalldataLib.SwapData[] memory sw = new LifiCalldataLib.SwapData[](1);
        sw[0] = LifiCalldataLib.SwapData({
            callTo: address(0xCA11),
            approveTo: address(0xA11),
            sendingAssetId: SOURCE_TOKEN,
            receivingAssetId: SOURCE_TOKEN,
            fromAmount: netAmount,
            callData: hex"abcdef",
            requiresDeposit: true
        });
        LifiCalldataLib.RelayDepositoryData memory rd =
            LifiCalldataLib.RelayDepositoryData({requestId: bytes32(uint256(0xF00D)), relayReceiver: receiver});
        return abi.encodeWithSelector(LIFI_RELAY_DEPOSITORY_SWAP_SELECTOR, bd, sw, rd);
    }

    function _boundsOnlyBatch(address target, uint256 grossApprove, bytes memory lifiCall)
        private
        pure
        returns (bytes memory)
    {
        Execution[] memory ex = new Execution[](2);
        ex[0] = Execution({target: SOURCE_TOKEN, value: 0, callData: _approve(APPROVAL_SPENDER, grossApprove)});
        ex[1] = Execution({target: target, value: 0, callData: lifiCall});
        return abi.encodeWithSelector(KERNEL_EXECUTE_BATCH_SELECTOR, ex);
    }

    // The exact on-chain calldata LI.FI returned for a $1 Base-USDC -> Arbitrum-ETH Relay
    // route (fromAmount 1_000_000, bridged minAmount 997_500 net of fee).
    function _realRelayCalldata() private pure returns (bytes memory) {
        return hex"a3443faa00000000000000000000000000000000000000000000000000000000000000800000000000000000000000000000000000000000000000000000000000000240bf3969dfb242b7930e8719d8e89b08aa84157dff2697fb91ae6cb7f6e56b606d0000000000000000000000007df5d21f4a9a6df41de0593f87721add51604fbf1cdc9095d63db2ac8c576086779384dc5c3ebf2a29fef4e398b8a4c53ade0260000000000000000000000000000000000000000000000000000000000000014000000000000000000000000000000000000000000000000000000000000001800000000000000000000000000000000000000000000000000000000000000000000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda029130000000000000000000000007df5d21f4a9a6df41de0593f87721add51604fbf00000000000000000000000000000000000000000000000000000000000f387c000000000000000000000000000000000000000000000000000000000000a4b100000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f72656c61796465706f7369746f7279000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000086c6966692d61706900000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000020000000000000000000000000c18d9e84b8687a2645447a61e52c455dac1675e1000000000000000000000000c18d9e84b8687a2645447a61e52c455dac1675e1000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda02913000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000f424000000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000a4332d746b000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000001000000000000000000000000c06ebbefd94032b85424d51906e2a335efae264b00000000000000000000000000000000000000000000000000000000000009c400000000000000000000000000000000000000000000000000000000";
    }

    function testAcceptsBoundsOnlyRelayRoute() external {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_boundsOnlyPolicy(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN));
        // NET bridged amount is below the gross approval; the gross is pinned via the approve.
        hook.preCheck(
            address(0),
            0,
            _boundsOnlyBatch(
                LIFI_TARGET, AMOUNT_IN, _relayDepositoryCall(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN - 2500)
            )
        );
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "bounds-only run not recorded");
    }

    function testBoundsOnlyDecodesRealRelayCalldata() external {
        hook.setLifiTargetAllowed(LIFI_DIAMOND, true);
        hook.registerDcaRoutePolicy(_boundsOnlyPolicy(BOUNDS_RECIPIENT, 42161, 1_000_000));
        hook.preCheck(address(0), 0, _boundsOnlyBatch(LIFI_DIAMOND, 1_000_000, _realRelayCalldata()));
    }

    function testRejectsBoundsOnlyWrongRecipient() external {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        hook.registerDcaRoutePolicy(_boundsOnlyPolicy(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN));
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _boundsOnlyBatch(
                            LIFI_TARGET,
                            AMOUNT_IN,
                            _relayDepositoryCall(address(0xBAD), DESTINATION_CHAIN_ID, AMOUNT_IN)
                        )
                    )
                )
            );
        require(!ok, "expected wrong-recipient revert");
    }

    function testRejectsBoundsOnlyWrongDestChain() external {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        hook.registerDcaRoutePolicy(_boundsOnlyPolicy(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN));
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _boundsOnlyBatch(LIFI_TARGET, AMOUNT_IN, _relayDepositoryCall(RECIPIENT, 10, AMOUNT_IN))
                    )
                )
            );
        require(!ok, "expected wrong-dest-chain revert");
    }

    function testRejectsBoundsOnlyWithoutApproval() external {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        hook.registerDcaRoutePolicy(_boundsOnlyPolicy(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN));
        // Single execution, no approve to pin the gross amount -> rejected.
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _kernelExecute(LIFI_TARGET, 0, _relayDepositoryCall(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN))
                    )
                )
            );
        require(!ok, "expected missing-approval revert");
    }

    function testRejectsBoundsOnlyBeforeInterval() external {
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        hook.registerDcaRoutePolicy(_boundsOnlyPolicy(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN));
        hook.preCheck(
            address(0),
            0,
            _boundsOnlyBatch(LIFI_TARGET, AMOUNT_IN, _relayDepositoryCall(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN))
        );
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (
                        address(0),
                        0,
                        _boundsOnlyBatch(
                            LIFI_TARGET, AMOUNT_IN, _relayDepositoryCall(RECIPIENT, DESTINATION_CHAIN_ID, AMOUNT_IN)
                        )
                    )
                )
            );
        require(!ok, "expected interval revert");
    }

    // ─────────────── Spend-per-interval budget (fixed window) tests ───────────────

    function _policyWithCap(uint64 spendWindow, uint256 maxSpendPerInterval)
        private
        view
        returns (LifiCalldataLib.DcaRoutePolicy memory p)
    {
        p = _policy();
        p.minInterval = 1; // isolate the budget from the cooldown
        // Oracle-free token-pinned so warping the clock doesn't stale the mock oracle;
        // this test targets the spend budget, not the fair-value floor.
        p.sourceUsdOracle = address(0);
        p.destinationUsdOracle = address(0);
        p.minAmountOut = 0;
        p.maxOracleAge = 0;
        p.maxSlippageBps = 0;
        p.spendWindow = spendWindow;
        p.maxSpendPerInterval = maxSpendPerInterval;
    }

    function _buy(bytes32 txId) private {
        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(txId, AMOUNT_IN, MIN_AMOUNT_OUT)));
    }

    function _tryBuy(bytes32 txId) private returns (bool ok) {
        (ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(txId, AMOUNT_IN, MIN_AMOUNT_OUT)))
                )
            );
    }

    function testSpendCapEnforcesWindowBudgetAndResets() external {
        bytes32 routeKey = _registerPolicy(_policyWithCap(7 days, AMOUNT_IN * 2));

        _buy(bytes32(uint256(1))); // spent = AMOUNT_IN
        VM.warp(block.timestamp + 1);
        _buy(bytes32(uint256(2))); // spent = 2*AMOUNT_IN == cap, still allowed
        require(hook.spentInWindow(address(this), routeKey) == AMOUNT_IN * 2, "budget not accumulated");

        VM.warp(block.timestamp + 1);
        require(!_tryBuy(bytes32(uint256(3))), "expected budget revert"); // would be 3*AMOUNT_IN > cap

        // Roll past the window: the budget resets and a buy is allowed again.
        VM.warp(block.timestamp + 7 days);
        _buy(bytes32(uint256(4)));
        require(hook.spentInWindow(address(this), routeKey) == AMOUNT_IN, "window did not reset");
    }

    function testSpendCapDisabledWhenZero() external {
        _registerPolicy(_policyWithCap(0, 0));
        _buy(bytes32(uint256(1)));
        VM.warp(block.timestamp + 1);
        _buy(bytes32(uint256(2)));
        // Many buys, no BudgetExceeded — cap disabled.
    }

    function testRejectsSpendWindowWithoutBudget() external {
        LifiCalldataLib.DcaRoutePolicy memory p = _policy();
        p.spendWindow = 30 days; // set without maxSpendPerInterval
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        (bool ok,) = address(hook).call(abi.encodeCall(hook.registerDcaRoutePolicy, (p)));
        require(!ok, "expected BadPolicy for half-set cap");
    }

    function testRejectsBudgetBelowAmountIn() external {
        LifiCalldataLib.DcaRoutePolicy memory p = _policyWithCap(30 days, AMOUNT_IN - 1);
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        (bool ok,) = address(hook).call(abi.encodeCall(hook.registerDcaRoutePolicy, (p)));
        require(!ok, "expected BadPolicy for cap below amountIn");
    }

    // ── Feedless corridor: token-pinned with the value floor DISABLED ──────────
    // The ZEC-on-BNB shape. No Chainlink feed exists for the dest asset on the source
    // chain, so no oracle floor is possible; the previous behaviour froze the
    // grant-time quoted min-out as an absolute floor, which coin-flipped every buy as
    // price moved (0xf5fa84e6). We instead keep the token pin and set minAmountOut: 0.
    // See docs/tasks/dca-buy-reliability/crosschain-frozen-minout-floor.md.

    function _feedlessPolicy() private view returns (LifiCalldataLib.DcaRoutePolicy memory p) {
        p = _policy();
        p.sourceUsdOracle = address(0);
        p.destinationUsdOracle = address(0);
        p.sourceTokenDecimals = 0;
        p.destinationTokenDecimals = 0;
        p.minAmountOut = 0; // floor disabled
        p.maxSlippageBps = 0;
    }

    function testFeedlessTokenPinnedPolicyRegistersWithZeroMinAmountOut() external {
        // _validatePolicy only rejects minAmountOut == 0 for an ORACLED policy. An
        // oracle-free token-pinned policy with no floor must register.
        _registerPolicy(_feedlessPolicy());
    }

    function testFeedlessTokenPinnedPolicyAcceptsAnyMinAmountOut() external {
        _registerPolicy(_feedlessPolicy());
        // A min-out far below the old frozen floor now passes: this is exactly the buy
        // that used to revert InsufficientAmountOutMinimum.
        hook.preCheck(address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, 1)));
    }

    function testFeedlessTokenPinnedPolicyStillEnforcesTheDestTokenPin() external {
        _registerPolicy(_feedlessPolicy());
        // Dropping the floor must NOT drop the pin — a different dest token still fails.
        // (routeKey includes destinationToken, so this surfaces as RoutePolicyNotFound.)
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (
                    address(0),
                    0,
                    _kernelExecute(
                        LIFI_TARGET,
                        0,
                        _multipleV3CallData(
                            LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR, address(0xBAD), AMOUNT_IN, 1
                        )
                    )
                )
            )
        );
        require(!ok, "expected revert: dest-token pin must still bind with the floor disabled");
    }

    // ── staticMinAmountOutIgnored: fix ALREADY-REGISTERED grants with no re-mint ───────
    // Legacy BNB grants carry a frozen quote-time floor on-chain, so a TS-side change can
    // never reach them. The owner flag makes the hook stop honoring that field per
    // destination chain — volatile corridors only; rate-pinned USDC→USDG keeps its floor.

    /// @dev The legacy shape: token-pinned, oracle-free, non-zero frozen floor.
    function _legacyFrozenFloorPolicy() private view returns (LifiCalldataLib.DcaRoutePolicy memory p) {
        p = _feedlessPolicy();
        p.minAmountOut = MIN_AMOUNT_OUT + 1; // floor just above what the route commits
    }

    function testLegacyFrozenFloorRejectsWhileTheChainIsNotFlagged() external {
        _registerPolicy(_legacyFrozenFloorPolicy());
        require(!_tryBuy(bytes32(uint256(1))), "expected the frozen floor to still bite by default");
    }

    function testOwnerCanIgnoreTheStaticFloorPerChain() external {
        _registerPolicy(_legacyFrozenFloorPolicy());
        VM.prank(hook.owner());
        hook.setStaticMinAmountOutIgnored(block.chainid, true);
        // Same registered policy, same calldata — now passes. This is the no-migration fix.
        _buy(bytes32(uint256(1)));
    }

    function testStaticFloorIgnoreIsScopedToTheFlaggedChain() external {
        // Flag a DIFFERENT chain. The policy's own destination chain must be unaffected —
        // this is what keeps the Robinhood 4663 USDC→USDG floor intact when BNB is flagged.
        _registerPolicy(_legacyFrozenFloorPolicy());
        VM.prank(hook.owner());
        hook.setStaticMinAmountOutIgnored(DESTINATION_CHAIN_ID, true);
        require(!_tryBuy(bytes32(uint256(1))), "expected floor to bite: a different chain was flagged");
    }

    function testIgnoringTheStaticFloorDoesNotDisableTheOracleFloor() external {
        // The two gates are independent: _oracleMinAmountOut reads nothing from
        // policy.minAmountOut, so an oracled policy stays protected.
        _registerPolicy(_policy());
        VM.prank(hook.owner());
        hook.setStaticMinAmountOutIgnored(block.chainid, true);
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, 1)))
            )
        );
        require(!ok, "expected the ORACLE floor to still reject a 1-wei min-out");
    }

    function testStaticFloorIgnoreIsOwnerOnly() external {
        // The test contract is not the owner → must revert.
        (bool ok,) = address(hook).call(abi.encodeCall(hook.setStaticMinAmountOutIgnored, (block.chainid, true)));
        require(!ok, "expected onlyOwner revert");
    }

    function testStaticFloorIgnoreRejectsChainIdZero() external {
        VM.prank(hook.owner());
        (bool ok,) = address(hook).call(abi.encodeCall(hook.setStaticMinAmountOutIgnored, (uint256(0), true)));
        require(!ok, "expected BadPolicy for chainId 0");
    }

    function testBoundsOnlyPolicyIsUnreachableWhenCalldataCarriesTheDestToken() external {
        // Why we did NOT use bounds-only (destinationToken == 0) for feedless corridors:
        // Across/generic calldata commits the real dest token, so the hook always derives
        // the routeKey WITH it. A bounds-only policy therefore sits at a key preCheck
        // never computes -> RoutePolicyNotFound on every buy. This test pins that
        // reasoning so nobody "simplifies" the feedless path into bounds-only later.
        LifiCalldataLib.DcaRoutePolicy memory p = _feedlessPolicy();
        p.destinationToken = address(0);
        hook.setLifiTargetAllowed(LIFI_TARGET, true);
        hook.registerDcaRoutePolicy(p);
        (bool ok,) = address(hook).call(
            abi.encodeCall(
                hook.preCheck,
                (address(0), 0, _kernelExecute(LIFI_TARGET, 0, _lifiCallData(bytes32(uint256(1)), AMOUNT_IN, 1)))
            )
        );
        require(!ok, "expected RoutePolicyNotFound: bounds-only key is never derived for token-carrying calldata");
    }
}
