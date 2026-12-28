// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Fixed supply, minted once to the atomic launch coordinator.
contract LaunchTokenV3 is ERC20 {
    error InvalidToken();
    error Unauthorized();

    address public immutable coordinator;

    constructor(string memory name_, string memory symbol_, uint256 supply_, address recipient_)
        ERC20(name_, symbol_)
    {
        if (
            bytes(name_).length == 0 || bytes(name_).length > 64 || bytes(symbol_).length == 0
                || bytes(symbol_).length > 12 || supply_ == 0 || recipient_ == address(0)
        ) revert InvalidToken();
        coordinator = recipient_;
        _mint(recipient_, supply_);
    }

    /// @notice Remove only the rounding remainder held by the launch coordinator.
    ///         The coordinator calls this once after initial LP minting; it has
    ///         no public path for burning tokens after the launch.
    function burnLaunchRemainder(uint256 amount) external {
        if (msg.sender != coordinator) revert Unauthorized();
        _burn(msg.sender, amount);
    }
}
