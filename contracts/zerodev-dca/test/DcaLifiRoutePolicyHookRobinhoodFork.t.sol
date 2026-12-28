// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DcaLifiRoutePolicyHook} from "../src/DcaLifiRoutePolicyHook.sol";
import {RobinhoodFixtures} from "./fixtures/RobinhoodFixtures.sol";

interface Vm {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function envOr(string calldata name, string calldata defaultValue) external returns (string memory);
}

/// Feasibility fork test: proves the route-policy hook works in the real Robinhood
/// Chain (4663) EVM — the go/no-go signal for demoting the current sudo 4663 grant to
/// a token-pinned hooked key. Self-skips unless ROBINHOOD_RPC_URL is set.
///
///   ROBINHOOD_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test \
///     --match-contract DcaLifiRoutePolicyHookRobinhoodForkTest
contract DcaLifiRoutePolicyHookRobinhoodForkTest is RobinhoodFixtures {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function _selectRobinhoodFork() private returns (bool selected) {
        string memory rpc = VM.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return false;
        VM.createSelectFork(rpc);
        return true;
    }

    function testForkAcceptsRealLeg2IntentTokenPinned() external {
        if (!_selectRobinhoodFork()) return; // skip without an RPC
        require(block.chainid == ROBINHOOD_CHAIN_ID, "not on 4663 fork");

        DcaLifiRoutePolicyHook hook = new DcaLifiRoutePolicyHook();
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));

        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "leg2 not recorded on 4663");
    }

    function testForkRejectsRealLeg2OverApproval() external {
        if (!_selectRobinhoodFork()) return; // skip without an RPC
        require(block.chainid == ROBINHOOD_CHAIN_ID, "not on 4663 fork");

        DcaLifiRoutePolicyHook hook = new DcaLifiRoutePolicyHook();
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));

        // Spend beyond the pinned gross approval -> different routeKey -> no policy.
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck,
                    (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL * 2, _leg2Calldata()))
                )
            );
        require(!ok, "expected over-approval revert on 4663");
    }
}
