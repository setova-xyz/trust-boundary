// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {CreatorFeeTermsV3} from "./CreatorFeeTermsV3.sol";

/// @notice Prototype per-launch quote reserve. Non-wallet destinations are held
///         without a release path until independently reviewed claim modules exist.
contract CreatorFeeReserveV3 is ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable quote;
    address public immutable hook;
    address public immutable feeWallet;
    CreatorFeeTermsV3.Destination public immutable destination;
    uint256 public totalAccrued;
    uint256 public totalClaimed;

    error Unauthorized();
    error Unavailable();
    error InvalidAccrual();

    event Accrued(uint256 amount);
    event Claimed(address indexed wallet, uint256 amount);

    constructor(IERC20 quote_, address hook_, address feeWallet_, CreatorFeeTermsV3.Destination destination_) {
        if (address(quote_).code.length == 0 || hook_ == address(0) || feeWallet_ == address(0)) {
            revert InvalidAccrual();
        }
        quote = quote_;
        hook = hook_;
        feeWallet = feeWallet_;
        destination = destination_;
    }

    function recordAccrual(uint256 amount) external {
        if (msg.sender != hook) revert Unauthorized();
        if (amount == 0 || quote.balanceOf(address(this)) < totalAccrued - totalClaimed + amount) {
            revert InvalidAccrual();
        }
        totalAccrued += amount;
        emit Accrued(amount);
    }

    function claim() external nonReentrant returns (uint256 amount) {
        if (destination != CreatorFeeTermsV3.Destination.FeeWallet) revert Unavailable();
        if (msg.sender != feeWallet) revert Unauthorized();
        amount = totalAccrued - totalClaimed;
        if (amount == 0) revert Unavailable();
        totalClaimed += amount;
        quote.safeTransfer(feeWallet, amount);
        emit Claimed(feeWallet, amount);
    }
}
