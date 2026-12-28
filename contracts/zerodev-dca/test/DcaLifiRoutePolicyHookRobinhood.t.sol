// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {DcaLifiRoutePolicyHook} from "../src/DcaLifiRoutePolicyHook.sol";
import {RobinhoodFixtures} from "./fixtures/RobinhoodFixtures.sol";

interface Vm {
    function chainId(uint256) external;
}

/// Unit tests: the Robinhood 2-leg guardrail decodes the REAL mainnet calldata and
/// enforces its bounds — no fork required (the hook is deterministic calldata decoding
/// + policy state; the Robinhood routes read no oracle).
contract DcaLifiRoutePolicyHookRobinhoodTest is RobinhoodFixtures {
    DcaLifiRoutePolicyHook private hook = new DcaLifiRoutePolicyHook();
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    // ───────────────────────── leg 1: token-pinned (USDC → USDG) ─────────────────────────

    function testAcceptsRobinhoodLeg1BridgeTokenPinned() external {
        hook.setLifiTargetAllowed(LIFI_DIAMOND, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg1Policy(USDG_4663));

        hook.preCheck(address(0), 0, _batch(USDC_BASE, LIFI_DIAMOND, LEG1_AMOUNT, _leg1Calldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "leg1 not recorded");
    }

    function testRejectsRobinhoodLeg1WrongDestinationToken() external {
        hook.setLifiTargetAllowed(LIFI_DIAMOND, true);
        // Policy pins the wrong dest token; the decoded route (USDG) yields a different
        // routeKey, so no policy is found — the key can only bridge to the pinned token.
        hook.registerDcaRoutePolicy(_leg1Policy(address(0xBAD)));
        (bool ok,) = address(hook)
            .call(
                abi.encodeCall(
                    hook.preCheck, (address(0), 0, _batch(USDC_BASE, LIFI_DIAMOND, LEG1_AMOUNT, _leg1Calldata()))
                )
            );
        require(!ok, "expected wrong-dest-token revert");
    }

    // ───────────────────────── leg 2: token-pinned (USDG → stock intent) ─────────────────────────

    function testAcceptsRobinhoodLeg2IntentTokenPinned() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        // Pin the exact stock (NVDA) the order buys; min-out floor 0 (price fairness off-chain).
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));

        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "leg2 not recorded");
    }

    function testRejectsRobinhoodLeg2WrongStock() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        // Policy pins a DIFFERENT stock; the decoded order buys NVDA -> different routeKey
        // -> no policy. The key can only buy the exact stock the user registered.
        hook.registerDcaRoutePolicy(_leg2Policy(address(0xBAD), LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()))));
        require(!ok, "expected wrong-stock revert");
    }

    function testRejectsRobinhoodLeg2BelowMinOut() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        // Floor above the order's declared min-out -> InsufficientAmountOutMinimum.
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, LEG2_MIN_OUT + 1));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()))));
        require(!ok, "expected below-min-out revert");
    }

    function testAcceptsRobinhoodLeg2AtMinOutFloor() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        // Floor exactly at the order's declared min-out -> accepted.
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, LEG2_MIN_OUT));
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
    }

    function testRejectsRobinhoodLeg2SettlerNotAllowlisted() external {
        // Settler NOT allowlisted -> intent call not recognised -> MissingLifiExecution.
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()))));
        require(!ok, "expected settler-not-allowlisted revert");
    }

    function testRejectsRobinhoodLeg2OverApproval() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL * 2, _leg2Calldata()))));
        require(!ok, "expected over-approval revert");
    }

    function testRejectsRobinhoodLeg2BeforeInterval() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()))));
        require(!ok, "expected interval revert");
    }

    // ───────────────────── leg 2 V2: LI.FI Intents escrow V1 -> V2 migration ─────────────────────

    // Locks the V2 selector: if the constant ever drifts this fails loudly.
    function testIntentEscrowV2SelectorConstant() external view {
        require(hook.LIFI_INTENT_ESCROW_V2_SWAP_SELECTOR() == bytes4(0x6d21c5df), "V2 selector drift");
    }

    // The V2 escrow calldata decodes through the SAME decoder and enforces the same bounds.
    function testAcceptsRobinhoodLeg2V2IntentTokenPinned() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));

        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2CalldataV2()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "leg2 V2 not recorded");
    }

    // Policy enforcement is intact under V2: the decoded stock (NVDA) must match the pin.
    function testRejectsRobinhoodLeg2V2WrongStock() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(address(0xBAD), LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2CalldataV2()))));
        require(!ok, "expected wrong-stock revert under V2");
    }

    // The min-out floor still applies under V2 (decoded from the order's committed minAmount).
    function testRejectsRobinhoodLeg2V2BelowMinOut() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, LEG2_MIN_OUT + 1));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2CalldataV2()))));
        require(!ok, "expected below-min-out revert under V2");
    }

    // ───────────────────── leg 2 fly: same-chain GenericSwapFacetV3 (0x5fd9ae2e) ─────────────────────

    // Locks the fly selector: the hook has always decoded this GenericSwapFacetV3 selector;
    // if the constant ever drifts (or the assumption that fly uses it), this fails loudly.
    function testFlySwapSelectorConstant() external view {
        require(hook.LIFI_SWAP_MULTIPLE_V3_ERC20_TO_ERC20_SELECTOR() == bytes4(0x5fd9ae2e), "fly selector drift");
    }

    // THE fix: the fly leg-2 decodes to a same-chain swap whose input (LEG2_FLY_SWAP_INPUT)
    // is BELOW the USDG approval. On 4663 the hook pins amountIn from the approval ceiling
    // (not the variable swap input), so the routeKey matches the pinned policy and the buy
    // is accepted. Without _clearVariableInputOnRobinhood this would revert RoutePolicyNotFound.
    function testAcceptsRobinhoodLeg2FlyPinnedFromApproval() external {
        VM.chainId(ROBINHOOD_CHAIN_ID);
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        require(LEG2_FLY_SWAP_INPUT != LEG2_APPROVAL, "fixture: swap input must differ from approval");
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));

        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2FlyCalldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "fly leg2 not recorded");
    }

    // The stock pin still binds for fly: decoded dest (NVDA) must match the policy.
    function testRejectsRobinhoodLeg2FlyWrongStock() external {
        VM.chainId(ROBINHOOD_CHAIN_ID);
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(address(0xBAD), LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2FlyCalldata()))));
        require(!ok, "expected wrong-stock revert (fly)");
    }

    // The min-out floor binds for fly (decoded from the swap's committed minAmount).
    function testRejectsRobinhoodLeg2FlyBelowMinOut() external {
        VM.chainId(ROBINHOOD_CHAIN_ID);
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, LEG2_FLY_MIN_OUT + 1));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2FlyCalldata()))));
        require(!ok, "expected below-min-out revert (fly)");
    }

    function testAcceptsRobinhoodLeg2FlyAtMinOutFloor() external {
        VM.chainId(ROBINHOOD_CHAIN_ID);
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, LEG2_FLY_MIN_OUT));
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2FlyCalldata()));
    }

    // Over-approval still reverts for fly (the approval must equal the pinned policy amount).
    function testRejectsRobinhoodLeg2FlyOverApproval() external {
        VM.chainId(ROBINHOOD_CHAIN_ID);
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL * 2, _leg2FlyCalldata()))));
        require(!ok, "expected over-approval revert (fly)");
    }
}
