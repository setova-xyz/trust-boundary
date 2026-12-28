// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title HookOwnable
/// @notice Minimal single-owner auth for the UUPS `DcaLifiRoutePolicyHook`. The owner is
///         ONLY the upgrade authority — per-account guardrail calls stay permissionless
///         (keyed by `msg.sender`), never owner-gated.
///
///         Uses a fixed (namespaced) storage slot rather than a sequential state variable,
///         so it never collides with the hook's per-account mappings across upgrades. Error
///         names are deliberately distinct from kernel's `IERC7579Modules.AlreadyInitialized`
///         (solady's `Ownable` clashes with it, which is why this local mixin exists).
abstract contract HookOwnable {
    // keccak256("elitra.dca.hook.owner")
    bytes32 private constant _OWNER_SLOT = 0x0df8b27ddf0769f310cb6ec176d79de476dbc783d22e9730b38db39a41c8bd87;

    error NotOwner();
    error OwnerAlreadyInitialized();
    error OwnerIsZeroAddress();

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        _checkOwner();
        _;
    }

    function _checkOwner() internal view {
        if (msg.sender != owner()) revert NotOwner();
    }

    function owner() public view returns (address result) {
        assembly ("memory-safe") {
            result := sload(_OWNER_SLOT)
        }
    }

    /// @dev Single-shot: reverts once an owner is set. Called by the impl constructor
    ///      (locking the logic contract) and by the proxy's atomic `initialize`.
    function _initializeOwner(address newOwner) internal {
        if (owner() != address(0)) revert OwnerAlreadyInitialized();
        if (newOwner == address(0)) revert OwnerIsZeroAddress();
        _setOwner(newOwner);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert OwnerIsZeroAddress();
        _setOwner(newOwner);
    }

    function _setOwner(address newOwner) private {
        address previous = owner();
        assembly ("memory-safe") {
            sstore(_OWNER_SLOT, newOwner)
        }
        emit OwnershipTransferred(previous, newOwner);
    }
}
