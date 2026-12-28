// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Shared arithmetic and immutable-term validation for a future V4 launch template.
/// @dev This library does not collect fees or authorize a launch. A reviewed hook must
///      enforce the result on every swap and account for both swap directions.
library CreatorFeeTermsV3 {
    uint16 internal constant MAX_CREATOR_FEE_BPS = 1_000;
    uint24 internal constant V4_FEE_DENOMINATOR = 1_000_000;

    enum Destination {
        FeeWallet,
        BuybackAndVest,
        Holders
    }

    error InvalidFeeWallet();
    error InvalidCreatorFee();
    error InvalidCombinedFee();

    /// @dev V4 LP fees use millionths; creator fees use basis points.
    function validate(address feeWallet, uint16 creatorFeeBps, uint24 poolFeePips) internal pure {
        if (feeWallet == address(0)) revert InvalidFeeWallet();
        if (creatorFeeBps > MAX_CREATOR_FEE_BPS) revert InvalidCreatorFee();
        if (
            poolFeePips >= V4_FEE_DENOMINATOR
                || uint256(poolFeePips) + uint256(creatorFeeBps) * 100 >= V4_FEE_DENOMINATOR
        ) {
            revert InvalidCombinedFee();
        }
    }

    /// @notice Extra fee in the asset chosen by the hook. Floors to the token's
    ///         smallest unit. This is never a share of the pool LP fee.
    function feeUnits(uint256 quoteUnits, uint16 creatorFeeBps) internal pure returns (uint256) {
        if (creatorFeeBps > MAX_CREATOR_FEE_BPS) revert InvalidCreatorFee();
        return Math.mulDiv(quoteUnits, creatorFeeBps, 10_000);
    }
}
