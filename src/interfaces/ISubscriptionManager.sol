// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ISubscriptionManager
/// @notice Interface for the Universal Subscription Protocol
interface ISubscriptionManager {
    // ─── Enums ───────────────────────────────────────────────────────────────

    enum SubscriptionStatus {
        Inactive,   // Never subscribed / cancelled and fully expired
        Trialing,   // In free trial window
        Active,     // Paid and current
        PastDue,    // Within grace period, payment failed
        Paused,     // Merchant or subscriber paused
        Cancelled   // Explicitly cancelled
    }

    enum BillingInterval {
        Monthly,    // 30 days
        Quarterly,  // 90 days
        Yearly      // 365 days
    }

    // ─── Structs ──────────────────────────────────────────────────────────────

    struct Plan {
        uint256 id;
        address merchant;
        address paymentToken;   // address(0) = native ETH
        uint256 price;          // in token's smallest unit
        BillingInterval interval;
        uint256 trialPeriod;    // seconds; 0 = no trial
        uint256 gracePeriod;    // seconds after due date before PastDue → Cancelled
        bool active;
    }

    struct Subscription {
        uint256 planId;
        address subscriber;
        SubscriptionStatus status;
        uint256 startedAt;
        uint256 trialEndsAt;
        uint256 currentPeriodStart;
        uint256 currentPeriodEnd;
        uint256 pausedAt;        // 0 if not paused
        uint256 cancelledAt;     // 0 if not cancelled
        uint256 usageUnits;      // accumulated usage this period (for usage billing)
        uint8   retryCount;      // failed payment retry counter
        uint256 lastInvoiceId;
    }

    struct Invoice {
        uint256 id;
        uint256 subscriptionId;
        address subscriber;
        address merchant;
        address paymentToken;
        uint256 amount;
        uint256 fee;            // protocol fee taken
        bool    paid;
        bool    refunded;
        uint256 issuedAt;
        uint256 paidAt;
    }

    // ─── Events ───────────────────────────────────────────────────────────────

    event PlanCreated(uint256 indexed planId, address indexed merchant, address paymentToken, uint256 price, BillingInterval interval);
    event PlanUpdated(uint256 indexed planId, bool active);
    event SubscriptionCreated(uint256 indexed subscriptionId, uint256 indexed planId, address indexed subscriber);
    event SubscriptionCancelled(uint256 indexed subscriptionId, address indexed subscriber);
    event SubscriptionPaused(uint256 indexed subscriptionId, address indexed by);
    event SubscriptionResumed(uint256 indexed subscriptionId, address indexed by);
    event SubscriptionRenewed(uint256 indexed subscriptionId, uint256 invoiceId);
    event SubscriptionExpired(uint256 indexed subscriptionId);
    event InvoiceIssued(uint256 indexed invoiceId, uint256 indexed subscriptionId, uint256 amount);
    event InvoicePaid(uint256 indexed invoiceId, uint256 amount, uint256 fee);
    event InvoiceRefunded(uint256 indexed invoiceId, uint256 amount);
    event PaymentRetried(uint256 indexed subscriptionId, uint8 retryCount, bool success);
    event UsageRecorded(uint256 indexed subscriptionId, uint256 units, uint256 totalUnits);
    event ProtocolFeeUpdated(uint256 newFeeBps);
    event FeeRecipientUpdated(address newRecipient);

    // ─── Plan management ──────────────────────────────────────────────────────

    function createPlan(
        address paymentToken,
        uint256 price,
        BillingInterval interval,
        uint256 trialPeriod,
        uint256 gracePeriod
    ) external returns (uint256 planId);

    function deactivatePlan(uint256 planId) external;

    // ─── Subscription lifecycle ────────────────────────────────────────────────

    function subscribe(uint256 planId) external payable returns (uint256 subscriptionId);
    function cancel(uint256 subscriptionId) external;
    function pause(uint256 subscriptionId) external;
    function resume(uint256 subscriptionId) external;

    // ─── Billing ──────────────────────────────────────────────────────────────

    function processBilling(uint256 subscriptionId) external;
    function retryPayment(uint256 subscriptionId) external;
    function recordUsage(uint256 subscriptionId, uint256 units) external;

    // ─── Invoices & Refunds ───────────────────────────────────────────────────

    function refund(uint256 invoiceId) external;

    // ─── Views ────────────────────────────────────────────────────────────────

    function getPlan(uint256 planId) external view returns (Plan memory);
    function getSubscription(uint256 subscriptionId) external view returns (Subscription memory);
    function getInvoice(uint256 invoiceId) external view returns (Invoice memory);
    function isSubscriptionActive(uint256 subscriptionId) external view returns (bool);
    function nextBillingTimestamp(uint256 subscriptionId) external view returns (uint256);
}
