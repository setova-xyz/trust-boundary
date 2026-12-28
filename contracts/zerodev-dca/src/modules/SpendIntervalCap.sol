// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {LifiCalldataLib} from "../lib/LifiCalldataLib.sol";

/// @title SpendIntervalCap
/// @notice Owns all time- and spend-based rate limiting for a route, keyed per
///         `(kernelAccount, routeKey)`. Two orthogonal limits:
///           1. `minInterval` — minimum gap between executions (the existing cooldown).
///           2. a fixed-window spend budget — at most `maxSpendPerInterval` of the
///              source token may be spent within any `spendWindow` seconds.
///         The window cap is layered on top of the caller's exact-`amountIn` pin; it
///         does not replace it. `maxSpendPerInterval == 0` disables the budget.
abstract contract SpendIntervalCap is LifiCalldataLib {
    mapping(address kernelAccount => mapping(bytes32 routeKey => uint64 lastExecutedAt)) public lastExecutedAt;
    mapping(address kernelAccount => mapping(bytes32 routeKey => uint64 windowStart)) public spendWindowStart;
    mapping(address kernelAccount => mapping(bytes32 routeKey => uint256 spent)) public spentInWindow;

    /// @dev Enforces the cooldown + fixed-window budget for `msg.sender`'s route, then
    ///      records this execution. Reverts `IntervalNotElapsed` / `BudgetExceeded`.
    ///      Must be called after route validation and exactly once per preCheck.
    function _enforceAndRecordSpend(
        bytes32 routeKey,
        uint256 amountIn,
        uint64 minInterval,
        uint64 spendWindow,
        uint256 maxSpendPerInterval
    ) internal {
        uint64 previousExecution = lastExecutedAt[msg.sender][routeKey];
        if (previousExecution != 0 && block.timestamp < previousExecution + minInterval) {
            revert IntervalNotElapsed();
        }

        if (maxSpendPerInterval != 0) {
            uint64 windowStart = spendWindowStart[msg.sender][routeKey];
            uint256 spent = spentInWindow[msg.sender][routeKey];
            if (windowStart == 0 || block.timestamp >= windowStart + spendWindow) {
                windowStart = uint64(block.timestamp);
                spent = 0;
            }
            spent += amountIn;
            if (spent > maxSpendPerInterval) revert BudgetExceeded();
            spendWindowStart[msg.sender][routeKey] = windowStart;
            spentInWindow[msg.sender][routeKey] = spent;
        }

        lastExecutedAt[msg.sender][routeKey] = uint64(block.timestamp);
    }
}
