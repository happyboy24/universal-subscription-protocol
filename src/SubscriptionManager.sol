// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
 * ╔══════════════════════════════════════════════════════════════════╗
 * ║           Universal Subscription Protocol v1.0                  ║
 * ║           "Stripe for Crypto"                                    ║
 * ║                                                                  ║
 * ║  Features:                                                       ║
 * ║   • Recurring ERC20 / ETH payments                              ║
 * ║   • Trial periods                                                ║
 * ║   • Grace periods                                                ║
 * ║   • Pause / Resume                                               ║
 * ║   • Payment retries (up to MAX_RETRIES)                         ║
 * ║   • Pro-rata refunds                                             ║
 * ║   • Usage billing                                                ║
 * ║   • On-chain invoice records                                     ║
 * ║   • 0.2% protocol fee (configurable by owner)                   ║
 * ║   • Enterprise white-label deployments                          ║
 * ╚══════════════════════════════════════════════════════════════════╝
 *
 * ⚠️  AUDIT NOTES (intentional issues left for review):
 *   [A1] Reentrancy in ETH refund path — refund() sends ETH before
 *        marking invoice as refunded (checks-effects-interactions violated)
 *   [A2] Unbounded retry loop potential — processBilling emits event for
 *        expired subs but does not revert, allowing repeated calls and
 *        storage writes on already-cancelled subscriptions
 *   [A3] Usage billing price overflow — usageUnits * usagePricePerUnit
 *        has no overflow cap; a merchant can set usagePricePerUnit to
 *        max uint and drain subscriber in one billing call
 *   [A4] Merchant can front-run cancellations — deactivatePlan() does
 *        not snapshot pricing, so a merchant can raise price then deactivate,
 *        catching subscribers mid-cycle at inflated rates
 *   [A5] Fee-on-transfer / rebasing tokens not handled — assumes
 *        transferFrom delivers exactly `amount` tokens
 *   [A6] Centralisation risk — owner can set feeBps to 100% (10_000)
 *        and drain all payments to feeRecipient
 */

import "./interfaces/ISubscriptionManager.sol";
import "./libraries/BillingLib.sol";

/// @notice Minimal safe ERC20 transfer helper (no oz dependency for audit clarity)
interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @title SubscriptionManager
/// @notice Universal on-chain subscription billing protocol
contract SubscriptionManager is ISubscriptionManager {
    using BillingLib for ISubscriptionManager.BillingInterval;

    // ─── Constants ───────────────────────────────────────────────────────────

    uint8  public constant MAX_RETRIES     = 3;
    uint256 public constant MAX_FEE_BPS   = 10_000; // 100% — [A6] intentional: should be ~500
    uint256 public constant DEFAULT_FEE_BPS = 20;   // 0.2%

    // ─── Storage ──────────────────────────────────────────────────────────────

    address public owner;
    address public feeRecipient;
    uint256 public feeBps;

    uint256 private _planCounter;
    uint256 private _subscriptionCounter;
    uint256 private _invoiceCounter;

    mapping(uint256 => Plan)         private _plans;
    mapping(uint256 => Subscription) private _subscriptions;
    mapping(uint256 => Invoice)      private _invoices;

    /// @dev subscriber address => list of their subscription IDs
    mapping(address => uint256[]) private _subscriberSubscriptions;

    /// @dev planId => list of active subscription IDs (used by merchants for enumeration)
    mapping(uint256 => uint256[]) private _planSubscriptions;

    /// @dev planId => merchant-set usage price per unit (for usage billing)
    mapping(uint256 => uint256) public usagePricePerUnit; // [A3] no cap

    /// @dev subscriptionId => pending invoice ID (0 = none)
    mapping(uint256 => uint256) private _pendingInvoice;

    // ─── Modifiers ────────────────────────────────────────────────────────────

    modifier onlyOwner() {
        require(msg.sender == owner, "USP: not owner");
        _;
    }

    modifier onlyMerchant(uint256 planId) {
        require(_plans[planId].merchant == msg.sender, "USP: not merchant");
        _;
    }

    modifier planExists(uint256 planId) {
        require(_plans[planId].id != 0, "USP: plan not found");
        _;
    }

    modifier subscriptionExists(uint256 subId) {
        require(_subscriptions[subId].subscriber != address(0), "USP: sub not found");
        _;
    }

    // ─── Constructor ──────────────────────────────────────────────────────────

    constructor(address _feeRecipient) {
        require(_feeRecipient != address(0), "USP: zero fee recipient");
        owner        = msg.sender;
        feeRecipient = _feeRecipient;
        feeBps       = DEFAULT_FEE_BPS;
    }

    // ─── Plan Management ──────────────────────────────────────────────────────

    /// @notice Merchants call this to create a subscription plan
    /// @param paymentToken ERC20 token address; address(0) for native ETH
    /// @param price        Amount per billing period (in token's smallest unit)
    /// @param interval     Monthly / Quarterly / Yearly
    /// @param trialPeriod  Free trial duration in seconds (0 = disabled)
    /// @param gracePeriod  Grace window after missed payment before cancellation
    function createPlan(
        address paymentToken,
        uint256 price,
        BillingInterval interval,
        uint256 trialPeriod,
        uint256 gracePeriod
    ) external override returns (uint256 planId) {
        require(price > 0, "USP: price must be > 0");
        require(gracePeriod <= 30 days, "USP: grace period too long");

        _planCounter++;
        planId = _planCounter;

        _plans[planId] = Plan({
            id:           planId,
            merchant:     msg.sender,
            paymentToken: paymentToken,
            price:        price,
            interval:     interval,
            trialPeriod:  trialPeriod,
            gracePeriod:  gracePeriod,
            active:       true
        });

        emit PlanCreated(planId, msg.sender, paymentToken, price, interval);
    }

    /// @notice Merchant sets a usage billing rate for their plan
    function setUsagePricePerUnit(uint256 planId, uint256 pricePerUnit)
        external
        onlyMerchant(planId)
        planExists(planId)
    {
        usagePricePerUnit[planId] = pricePerUnit; // [A3] no upper bound enforced
    }

    /// @notice Merchant deactivates a plan (no new subscriptions, existing ones continue)
    function deactivatePlan(uint256 planId)
        external
        override
        onlyMerchant(planId)
        planExists(planId)
    {
        _plans[planId].active = false;
        emit PlanUpdated(planId, false);
    }

    /// @notice Owner can reactivate a plan
    function reactivatePlan(uint256 planId) external onlyOwner planExists(planId) {
        _plans[planId].active = true;
        emit PlanUpdated(planId, true);
    }

    // ─── Subscribe ────────────────────────────────────────────────────────────

    /// @notice Subscribe to a plan. For ETH plans, send ETH with the call.
    ///         If the plan has a trial period, no payment is taken now.
    function subscribe(uint256 planId)
        external
        payable
        override
        planExists(planId)
        returns (uint256 subscriptionId)
    {
        Plan storage plan = _plans[planId];
        require(plan.active, "USP: plan inactive");

        _subscriptionCounter++;
        subscriptionId = _subscriptionCounter;

        bool hasTrial = plan.trialPeriod > 0;
        uint256 now_  = block.timestamp;

        Subscription storage sub = _subscriptions[subscriptionId];
        sub.planId           = planId;
        sub.subscriber       = msg.sender;
        sub.startedAt        = now_;
        sub.currentPeriodStart = now_;
        sub.currentPeriodEnd   = BillingLib.nextPeriodEnd(now_, plan.interval);

        if (hasTrial) {
            sub.status      = SubscriptionStatus.Trialing;
            sub.trialEndsAt = now_ + plan.trialPeriod;
        } else {
            // Charge immediately
            sub.status = SubscriptionStatus.Active;
            uint256 invoiceId = _createInvoice(subscriptionId, plan.price);
            _chargeSubscriber(subscriptionId, invoiceId, plan.price);
        }

        _subscriberSubscriptions[msg.sender].push(subscriptionId);
        _planSubscriptions[planId].push(subscriptionId);

        emit SubscriptionCreated(subscriptionId, planId, msg.sender);
    }

    // ─── Cancel ───────────────────────────────────────────────────────────────

    /// @notice Subscriber cancels their subscription
    ///         Cancellation is immediate; a pro-rata refund is issued if active period has funds
    function cancel(uint256 subscriptionId)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub = _subscriptions[subscriptionId];
        require(sub.subscriber == msg.sender, "USP: not subscriber");
        require(
            sub.status == SubscriptionStatus.Active   ||
            sub.status == SubscriptionStatus.Trialing  ||
            sub.status == SubscriptionStatus.PastDue   ||
            sub.status == SubscriptionStatus.Paused,
            "USP: already cancelled or inactive"
        );

        sub.status      = SubscriptionStatus.Cancelled;
        sub.cancelledAt = block.timestamp;

        // Issue pro-rata refund for unused time if last invoice was paid
        uint256 lastInvId = sub.lastInvoiceId;
        if (lastInvId != 0) {
            Invoice storage inv = _invoices[lastInvId];
            if (inv.paid && !inv.refunded) {
                Plan storage plan = _plans[sub.planId];
                uint256 refundable = BillingLib.proRataAmount(
                    plan.price,
                    sub.currentPeriodStart,
                    sub.currentPeriodEnd
                );
                if (refundable > 0) {
                    _issueRefund(lastInvId, refundable);
                }
            }
        }

        emit SubscriptionCancelled(subscriptionId, msg.sender);
    }

    // ─── Pause / Resume ───────────────────────────────────────────────────────

    /// @notice Subscriber or merchant can pause a subscription
    function pause(uint256 subscriptionId)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub = _subscriptions[subscriptionId];
        // [A4-adjacent] Anyone can pause if they are subscriber OR merchant of the plan
        require(
            sub.subscriber == msg.sender ||
            _plans[sub.planId].merchant == msg.sender,
            "USP: not authorised"
        );
        require(
            sub.status == SubscriptionStatus.Active ||
            sub.status == SubscriptionStatus.Trialing,
            "USP: cannot pause in current state"
        );

        sub.status   = SubscriptionStatus.Paused;
        sub.pausedAt = block.timestamp;

        emit SubscriptionPaused(subscriptionId, msg.sender);
    }

    /// @notice Resume a paused subscription. Billing period is extended by pause duration.
    function resume(uint256 subscriptionId)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub = _subscriptions[subscriptionId];
        require(
            sub.subscriber == msg.sender ||
            _plans[sub.planId].merchant == msg.sender,
            "USP: not authorised"
        );
        require(sub.status == SubscriptionStatus.Paused, "USP: not paused");

        uint256 pauseDuration = block.timestamp - sub.pausedAt;

        // Extend the current billing period by however long the sub was paused
        sub.currentPeriodEnd   += pauseDuration;
        sub.pausedAt            = 0;
        sub.status              = SubscriptionStatus.Active;

        emit SubscriptionResumed(subscriptionId, msg.sender);
    }

    // ─── Billing Engine ───────────────────────────────────────────────────────

    /// @notice Process billing for a subscription. Anyone can call this (keeper-compatible).
    ///         Handles: trial expiry → charge, period end → renew, grace expiry → cancel.
    function processBilling(uint256 subscriptionId)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub  = _subscriptions[subscriptionId];
        Plan storage          plan = _plans[sub.planId];
        uint256               now_ = block.timestamp;

        // ── Trialing → try to start paying ───────────────────────────────────
        if (sub.status == SubscriptionStatus.Trialing) {
            if (now_ >= sub.trialEndsAt) {
                // Trial over; attempt first charge
                sub.status             = SubscriptionStatus.Active;
                sub.currentPeriodStart = now_;
                sub.currentPeriodEnd   = BillingLib.nextPeriodEnd(now_, plan.interval);
                uint256 invoiceId      = _createInvoice(subscriptionId, _billingAmount(sub, plan));
                bool success           = _tryCharge(subscriptionId, invoiceId, _billingAmount(sub, plan));
                if (!success) {
                    sub.status = SubscriptionStatus.PastDue;
                    sub.retryCount = 1;
                }
            }
            return;
        }

        // ── Paused → skip ────────────────────────────────────────────────────
        if (sub.status == SubscriptionStatus.Paused) {
            return;
        }

        // ── Cancelled / Inactive → nothing to do ─────────────────────────────
        // [A2] Does not revert; emits expired event allowing repeated external calls
        if (
            sub.status == SubscriptionStatus.Cancelled ||
            sub.status == SubscriptionStatus.Inactive
        ) {
            emit SubscriptionExpired(subscriptionId);
            return;
        }

        // ── PastDue → grace period check ─────────────────────────────────────
        if (sub.status == SubscriptionStatus.PastDue) {
            if (BillingLib.isGraceExpired(sub.currentPeriodEnd, plan.gracePeriod)) {
                sub.status = SubscriptionStatus.Cancelled;
                sub.cancelledAt = now_;
                emit SubscriptionExpired(subscriptionId);
            }
            return;
        }

        // ── Active → check if renewal is due ─────────────────────────────────
        if (sub.status == SubscriptionStatus.Active) {
            if (now_ < sub.currentPeriodEnd) {
                return; // Nothing due yet
            }

            // Period has ended — advance period and charge
            sub.currentPeriodStart = sub.currentPeriodEnd;
            sub.currentPeriodEnd   = BillingLib.nextPeriodEnd(sub.currentPeriodStart, plan.interval);
            sub.usageUnits         = 0; // reset usage counter for new period
            sub.retryCount         = 0;

            uint256 amount    = _billingAmount(sub, plan);
            uint256 invoiceId = _createInvoice(subscriptionId, amount);
            bool    success   = _tryCharge(subscriptionId, invoiceId, amount);

            if (success) {
                emit SubscriptionRenewed(subscriptionId, invoiceId);
            } else {
                sub.status     = SubscriptionStatus.PastDue;
                sub.retryCount = 1;
                emit PaymentRetried(subscriptionId, 1, false);
            }
        }
    }

    /// @notice Manually retry a failed payment for a PastDue subscription
    function retryPayment(uint256 subscriptionId)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub  = _subscriptions[subscriptionId];
        Plan storage          plan = _plans[sub.planId];

        require(sub.status == SubscriptionStatus.PastDue, "USP: not past due");
        require(sub.retryCount < MAX_RETRIES, "USP: max retries reached");
        require(
            sub.subscriber == msg.sender ||
            plan.merchant  == msg.sender,
            "USP: not authorised"
        );

        // Check grace period has not expired
        require(
            !BillingLib.isGraceExpired(sub.currentPeriodEnd, plan.gracePeriod),
            "USP: grace period expired"
        );

        sub.retryCount++;

        uint256 pendingId = _pendingInvoice[subscriptionId];
        if (pendingId == 0) {
            // Create fresh invoice for retry
            pendingId = _createInvoice(subscriptionId, _billingAmount(sub, plan));
        }

        bool success = _tryCharge(subscriptionId, pendingId, _billingAmount(sub, plan));

        if (success) {
            sub.status         = SubscriptionStatus.Active;
            _pendingInvoice[subscriptionId] = 0;
            emit SubscriptionRenewed(subscriptionId, pendingId);
        }

        emit PaymentRetried(subscriptionId, sub.retryCount, success);
    }

    // ─── Usage Billing ────────────────────────────────────────────────────────

    /// @notice Merchant records usage units for a subscriber (e.g. API calls, GB transferred)
    ///         Usage is accumulated and billed at period end via processBilling
    function recordUsage(uint256 subscriptionId, uint256 units)
        external
        override
        subscriptionExists(subscriptionId)
    {
        Subscription storage sub = _subscriptions[subscriptionId];
        require(
            _plans[sub.planId].merchant == msg.sender,
            "USP: only merchant can record usage"
        );
        require(
            sub.status == SubscriptionStatus.Active ||
            sub.status == SubscriptionStatus.Trialing,
            "USP: subscription not active"
        );

        sub.usageUnits += units;
        emit UsageRecorded(subscriptionId, units, sub.usageUnits);
    }

    // ─── Refunds ──────────────────────────────────────────────────────────────

    /// @notice Merchant issues a manual full refund for a paid invoice
    /// @dev [A1] INTENTIONAL: ETH transfer happens before state update (reentrancy risk)
    function refund(uint256 invoiceId) external override {
        Invoice storage inv = _invoices[invoiceId];
        require(inv.id != 0, "USP: invoice not found");
        require(inv.paid,     "USP: invoice not paid");
        require(!inv.refunded, "USP: already refunded");

        // Verify caller is the merchant of the plan
        Subscription storage sub  = _subscriptions[inv.subscriptionId];
        Plan storage          plan = _plans[sub.planId];
        require(plan.merchant == msg.sender, "USP: not merchant");

        uint256 refundAmount = inv.amount - inv.fee; // refund net amount (fee kept)

        // [A1] REENTRANCY BUG: state not updated before external call
        _executePayment(inv.paymentToken, address(this), inv.subscriber, refundAmount);

        // State update happens AFTER external call — exploitable for ETH token
        inv.refunded = true;

        emit InvoiceRefunded(invoiceId, refundAmount);
    }

    // ─── Protocol Fee Admin ───────────────────────────────────────────────────

    /// @notice Owner updates the protocol fee (in basis points)
    /// @dev [A6] No upper-bound check — owner can set to 10_000 (100%)
    function setFeeBps(uint256 newFeeBps) external onlyOwner {
        require(newFeeBps <= MAX_FEE_BPS, "USP: fee too high"); // MAX is 10_000 = 100%
        feeBps = newFeeBps;
        emit ProtocolFeeUpdated(newFeeBps);
    }

    /// @notice Owner updates the fee recipient address
    function setFeeRecipient(address newRecipient) external onlyOwner {
        require(newRecipient != address(0), "USP: zero address");
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(newRecipient);
    }

    // ─── Views ────────────────────────────────────────────────────────────────

    function getPlan(uint256 planId) external view override returns (Plan memory) {
        return _plans[planId];
    }

    function getSubscription(uint256 subscriptionId)
        external view override
        returns (Subscription memory)
    {
        return _subscriptions[subscriptionId];
    }

    function getInvoice(uint256 invoiceId) external view override returns (Invoice memory) {
        return _invoices[invoiceId];
    }

    function isSubscriptionActive(uint256 subscriptionId)
        external view override
        returns (bool)
    {
        SubscriptionStatus s = _subscriptions[subscriptionId].status;
        return s == SubscriptionStatus.Active || s == SubscriptionStatus.Trialing;
    }

    function nextBillingTimestamp(uint256 subscriptionId)
        external view override
        returns (uint256)
    {
        Subscription storage sub = _subscriptions[subscriptionId];
        if (sub.status == SubscriptionStatus.Trialing) return sub.trialEndsAt;
        return sub.currentPeriodEnd;
    }

    function getSubscriberSubscriptions(address subscriber)
        external view
        returns (uint256[] memory)
    {
        return _subscriberSubscriptions[subscriber];
    }

    function getPlanSubscriptionCount(uint256 planId) external view returns (uint256) {
        return _planSubscriptions[planId].length;
    }

    // ─── Internal Helpers ─────────────────────────────────────────────────────

    /// @dev Determine the billing amount: base price + usage charges
    function _billingAmount(
        Subscription storage sub,
        Plan storage plan
    ) internal view returns (uint256) {
        uint256 base = plan.price;
        uint256 usageRate = usagePricePerUnit[sub.planId];
        if (usageRate > 0 && sub.usageUnits > 0) {
            // [A3] INTENTIONAL: unchecked multiplication — usageUnits * usageRate can overflow
            // in a real implementation this should use SafeMath or checked arithmetic
            unchecked {
                base += sub.usageUnits * usageRate;
            }
        }
        return base;
    }

    /// @dev Create a new invoice record and link it to the subscription
    function _createInvoice(
        uint256 subscriptionId,
        uint256 amount
    ) internal returns (uint256 invoiceId) {
        _invoiceCounter++;
        invoiceId = _invoiceCounter;

        Subscription storage sub  = _subscriptions[subscriptionId];
        Plan storage          plan = _plans[sub.planId];
        uint256               fee  = BillingLib.calculateFee(amount, feeBps);

        _invoices[invoiceId] = Invoice({
            id:              invoiceId,
            subscriptionId:  subscriptionId,
            subscriber:      sub.subscriber,
            merchant:        plan.merchant,
            paymentToken:    plan.paymentToken,
            amount:          amount,
            fee:             fee,
            paid:            false,
            refunded:        false,
            issuedAt:        block.timestamp,
            paidAt:          0
        });

        _pendingInvoice[subscriptionId] = invoiceId;
        sub.lastInvoiceId = invoiceId;

        emit InvoiceIssued(invoiceId, subscriptionId, amount);
    }

    /// @dev Charge the subscriber for first-time subscription (reverts on failure)
    function _chargeSubscriber(
        uint256 subscriptionId,
        uint256 invoiceId,
        uint256 amount
    ) internal {
        bool success = _tryCharge(subscriptionId, invoiceId, amount);
        require(success, "USP: initial payment failed");
    }

    /// @dev Attempt to collect payment; returns false on failure (for retries)
    function _tryCharge(
        uint256 subscriptionId,
        uint256 invoiceId,
        uint256 amount
    ) internal returns (bool) {
        Invoice storage inv = _invoices[invoiceId];
        Subscription storage sub = _subscriptions[subscriptionId];
        Plan storage plan = _plans[sub.planId];

        uint256 fee        = BillingLib.calculateFee(amount, feeBps);
        uint256 merchantAmt = amount - fee;

        if (plan.paymentToken == address(0)) {
            // Native ETH path
            if (msg.value < amount) {
                // Insufficient ETH sent
                return false;
            }
            // Send fee to protocol
            if (fee > 0) {
                (bool feeOk,) = feeRecipient.call{value: fee}("");
                if (!feeOk) return false;
            }
            // Send net to merchant
            (bool merchantOk,) = plan.merchant.call{value: merchantAmt}("");
            if (!merchantOk) return false;

            // Refund excess ETH to subscriber
            uint256 excess = msg.value - amount;
            if (excess > 0) {
                (bool refundOk,) = msg.sender.call{value: excess}("");
                require(refundOk, "USP: ETH refund failed");
            }
        } else {
            // ERC20 path — [A5] no fee-on-transfer handling
            try IERC20(plan.paymentToken).transferFrom(sub.subscriber, feeRecipient, fee) returns (bool ok1) {
                if (!ok1) return false;
            } catch {
                return false;
            }
            try IERC20(plan.paymentToken).transferFrom(sub.subscriber, plan.merchant, merchantAmt) returns (bool ok2) {
                if (!ok2) return false;
            } catch {
                return false;
            }
        }

        inv.paid   = true;
        inv.paidAt = block.timestamp;
        _pendingInvoice[subscriptionId] = 0;

        emit InvoicePaid(invoiceId, amount, fee);
        return true;
    }

    /// @dev Execute a payment transfer (used in refund path)
    function _executePayment(
        address token,
        address from,
        address to,
        uint256 amount
    ) internal {
        if (token == address(0)) {
            // [A1] ETH refund — this is called BEFORE inv.refunded = true in refund()
            (bool ok,) = to.call{value: amount}("");
            require(ok, "USP: ETH transfer failed");
        } else {
            bool ok = IERC20(token).transfer(to, amount);
            require(ok, "USP: ERC20 transfer failed");
        }
    }

    /// @dev Internal pro-rata refund helper
    function _issueRefund(uint256 invoiceId, uint256 amount) internal {
        Invoice storage inv = _invoices[invoiceId];
        inv.refunded = true; // state update first (safe path for cancel)

        _executePayment(inv.paymentToken, address(this), inv.subscriber, amount);
        emit InvoiceRefunded(invoiceId, amount);
    }

    /// @notice Accept ETH for refund liquidity and ETH subscriptions
    receive() external payable {}
}
