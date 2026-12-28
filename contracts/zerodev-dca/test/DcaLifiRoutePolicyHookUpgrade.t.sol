// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {DcaLifiRoutePolicyHook} from "../src/DcaLifiRoutePolicyHook.sol";
import {DcaHookProxy} from "../src/DcaHookProxy.sol";
import {HookOwnable} from "../src/lib/HookOwnable.sol";
import {RobinhoodFixtures} from "./fixtures/RobinhoodFixtures.sol";

/// A drop-in successor implementation used to prove upgrades take effect and preserve state.
contract DcaHookV2Mock is DcaLifiRoutePolicyHook {
    function version() external pure returns (uint256) {
        return 2;
    }
}

/// Upgradeability tests: the guardrail runs behind an ERC-1967 proxy (UUPS). These prove
/// (1) it behaves identically through the proxy, (2) only the owner can upgrade,
/// (3) per-account state survives an upgrade, and (4) the implementation is locked.
contract DcaLifiRoutePolicyHookUpgradeTest is Test, RobinhoodFixtures {
    DcaLifiRoutePolicyHook private impl;
    DcaLifiRoutePolicyHook private hook; // proxy, typed as the hook

    function setUp() external {
        impl = new DcaLifiRoutePolicyHook();
        DcaHookProxy proxy =
            new DcaHookProxy(address(impl), abi.encodeCall(DcaLifiRoutePolicyHook.initialize, (address(this))));
        hook = DcaLifiRoutePolicyHook(payable(address(proxy)));
    }

    // ───────────────────────── behaves the same through the proxy ─────────────────────────

    function testProxyDecodesLeg2AndEnforcesBounds() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "proxy leg2 not recorded");
    }

    // State is keyed by msg.sender, preserved through the proxy's delegatecall.
    function testProxyPreservesPerAccountKeying() external {
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        // A different caller has no policy registered -> its call finds none and reverts.
        vm.prank(address(0xCAFE));
        (bool ok,) = address(hook)
            .call(abi.encodeCall(hook.preCheck, (address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()))));
        require(!ok, "policy must be scoped to the registering account");
    }

    // ───────────────────────── ownership + upgrade authority ─────────────────────────

    function testOwnerIsInitialized() external view {
        require(hook.owner() == address(this), "owner not set");
    }

    function testNonOwnerCannotUpgrade() external {
        DcaHookV2Mock next = new DcaHookV2Mock();
        vm.prank(address(0xBEEF));
        (bool ok,) = address(hook).call(abi.encodeCall(hook.upgradeToAndCall, (address(next), "")));
        require(!ok, "non-owner must not upgrade");
    }

    function testOwnerCanUpgradeAndStatePersists() external {
        // Register a policy and record a buy on the CURRENT implementation.
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        uint64 recordedAt = hook.lastExecutedAt(address(this), routeKey);
        require(recordedAt == block.timestamp, "precondition: buy recorded");

        // Upgrade to the successor implementation (owner == address(this)).
        DcaHookV2Mock next = new DcaHookV2Mock();
        hook.upgradeToAndCall(address(next), "");

        // New behaviour is live...
        require(DcaHookV2Mock(payable(address(hook))).version() == 2, "upgrade did not take effect");
        // ...and per-account guardrail state survived the upgrade (same proxy storage).
        require(hook.lastExecutedAt(address(this), routeKey) == recordedAt, "spend state lost on upgrade");
        require(hook.owner() == address(this), "owner lost on upgrade");
    }

    // The global fee-recipient mapping was appended to storage in an upgrade; prove it
    // coexists with pre-existing per-account state and survives a further upgrade.
    function testGlobalFeeRecipientPersistsAcrossUpgrade() external {
        // Pre-existing per-account state + the new global slot, set on the current impl.
        hook.setLifiTargetAllowed(INTENTS_SETTLER, true);
        bytes32 routeKey = hook.registerDcaRoutePolicy(_leg2Policy(NVDA, LEG2_APPROVAL, 0));
        hook.setGlobalFeeRecipient(address(0x7615), 100); // owner == address(this)
        require(hook.globalFeeRecipientMaxBps(address(0x7615)) == 100, "precondition: global set");

        // Upgrade, then confirm BOTH the appended mapping and the older per-account
        // mappings still read correctly (layout preserved — no slot collision).
        hook.upgradeToAndCall(address(new DcaHookV2Mock()), "");

        require(hook.globalFeeRecipientMaxBps(address(0x7615)) == 100, "global recipient lost on upgrade");
        require(hook.allowedLifiTargets(address(this), INTENTS_SETTLER), "lifi allow lost on upgrade");
        // Route policy still keyed + usable.
        hook.preCheck(address(0), 0, _batch(USDG_4663, INTENTS_SETTLER, LEG2_APPROVAL, _leg2Calldata()));
        require(hook.lastExecutedAt(address(this), routeKey) == block.timestamp, "route policy lost on upgrade");
    }

    // ───────────────────────── implementation lock-down ─────────────────────────

    function testProxyCannotBeReinitialized() external {
        vm.expectRevert(HookOwnable.OwnerAlreadyInitialized.selector);
        hook.initialize(address(0xBEEF));
    }

    function testImplementationIsLocked() external {
        // The logic contract was locked in its constructor (owner == 0xdead).
        require(impl.owner() == address(0xdead), "impl not locked");
        vm.expectRevert(HookOwnable.OwnerAlreadyInitialized.selector);
        impl.initialize(address(this));
    }

    function testImplementationCannotBeUpgradedDirectly() external {
        // upgradeToAndCall is onlyProxy: calling it on the impl itself must revert.
        DcaHookV2Mock next = new DcaHookV2Mock();
        (bool ok,) = address(impl).call(abi.encodeCall(impl.upgradeToAndCall, (address(next), "")));
        require(!ok, "impl must not be upgradeable directly");
    }
}
