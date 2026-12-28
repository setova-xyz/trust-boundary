// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title DcaHookProxy
/// @notice Minimal ERC-1967 proxy for the UUPS `DcaLifiRoutePolicyHook`. Deploys and
///         initializes ATOMICALLY in the constructor (no separate `initialize` tx, so no
///         front-run window on ownership). The implementation is stored at the standard
///         ERC-1967 slot, which solady's `UUPSUpgradeable.upgradeToAndCall` reads/writes,
///         so upgrades keep working through this proxy with no address change.
///
///         All Kernel-account calls (`preCheck`, `registerDcaRoutePolicy`,
///         `setLifiTargetAllowed`, …) reach the impl via `delegatecall`, which preserves
///         `msg.sender` — so the impl's per-account state keying is unchanged.
contract DcaHookProxy {
    // bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    error InitFailed();

    constructor(address implementation, bytes memory initData) {
        assembly ("memory-safe") {
            sstore(_IMPLEMENTATION_SLOT, implementation)
        }
        if (initData.length != 0) {
            (bool ok,) = implementation.delegatecall(initData);
            if (!ok) revert InitFailed();
        }
    }

    fallback() external payable {
        assembly ("memory-safe") {
            let impl := sload(_IMPLEMENTATION_SLOT)
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    receive() external payable {}
}
