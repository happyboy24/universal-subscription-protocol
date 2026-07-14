// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "../interfaces/ISubscriptionManager.sol";

/// @title BillingLib
/// @notice Pure helper functions for billing interval arithmetic
library BillingLib {
    uint256 internal constant SECONDS_PER_DAY = 86_400;

    /// @notice Returns the duration in seconds for a billing interval
    function intervalSeconds(ISubscriptionManager.BillingInterval interval)
        internal
        pure
        returns (uint256)
    {
        if (interval == ISubscriptionManager.BillingInterval.Monthly)   return 30  * SECONDS_PER_DAY;
        if (interval == ISubscriptionManager.BillingInterval.Quarterly) return 90  * SECONDS_PER_DAY;
        if (interval == ISubscriptionManager.BillingInterval.Yearly)    return 365 * SECONDS_PER_DAY;
        revert("BillingLib: unknown interval");
    }

    /// @notice Calculates the next period end from a given start timestamp
    function nextPeriodEnd(
        uint256 periodStart,
        ISubscriptionManager.BillingInterval interval
    ) internal pure returns (uint256) {
        return periodStart + intervalSeconds(interval);
    }

    /// @notice Returns whether a timestamp is past due relative to the current time
    function isPastDue(uint256 periodEnd) internal view returns (bool) {
        return block.timestamp > periodEnd;
    }

    /// @notice Returns whether grace period has expired
    function isGraceExpired(uint256 periodEnd, uint256 gracePeriod) internal view returns (bool) {
        return block.timestamp > periodEnd + gracePeriod;
    }

    /// @notice Calculate pro-rated amount for a partial period
    /// @dev Used for refunds on cancellation mid-period
    function proRataAmount(
        uint256 fullAmount,
        uint256 periodStart,
        uint256 periodEnd
    ) internal view returns (uint256) {
        if (block.timestamp >= periodEnd) return 0;
        if (block.timestamp <= periodStart) return fullAmount;
        uint256 elapsed   = block.timestamp - periodStart;
        uint256 totalTime = periodEnd - periodStart;
        uint256 used      = (fullAmount * elapsed) / totalTime;
        return fullAmount - used;  // refundable remainder
    }

    /// @notice Returns fee amount given a total and basis points
    function calculateFee(uint256 amount, uint256 feeBps) internal pure returns (uint256) {
        return (amount * feeBps) / 10_000;
    }
}
