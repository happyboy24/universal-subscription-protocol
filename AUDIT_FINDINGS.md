# Universal Subscription Protocol — Audit Findings Guide

This document enumerates the **intentional issues** seeded into the codebase
for use on Auditbase. Each finding is real and exploitable, not theoretical.

---

## [A1] Reentrancy in `refund()` — HIGH

**Location:** `SubscriptionManager.sol::refund()`

**Description:**
`refund()` calls `_executePayment()` (which sends ETH via `.call{value: ...}`)
**before** setting `inv.refunded = true`. This violates the
Checks-Effects-Interactions pattern and allows a malicious merchant-controlled
subscriber contract to re-enter `refund()` and drain the contract.

**Exploit path:**
1. Merchant creates a plan with `paymentToken = address(0)` (ETH).
2. Subscriber is a contract with a malicious `receive()` that calls `refund()` again.
3. Because `inv.refunded` is still `false` at re-entry, the refund is issued twice.

**Fix:** Move `inv.refunded = true` before the `.call{}`.

---

## [A2] Repeated state writes on cancelled subscriptions — MEDIUM

**Location:** `SubscriptionManager.sol::processBilling()` Cancelled/Inactive branch

**Description:**
When `processBilling` is called for a `Cancelled` or `Inactive` subscription,
instead of reverting it emits `SubscriptionExpired` and returns. This allows
any keeper or attacker to spam the function, wasting gas and polluting event
logs. Downstream indexers may misinterpret repeated `SubscriptionExpired`
events as new expiry events.

**Fix:** Add `revert("USP: subscription not billable")` or an early-exit guard
at the top of `processBilling`.

---

## [A3] Usage billing overflow / merchant drain — HIGH

**Location:** `SubscriptionManager.sol::_billingAmount()` and `setUsagePricePerUnit()`

**Description:**
`usagePricePerUnit` has no upper-bound check. A malicious merchant can set it
to `type(uint256).max`. When `_billingAmount()` computes
`sub.usageUnits * usageRate` inside an `unchecked` block, integer overflow
wraps around to a very small number — or, with a crafted `usageUnits` value,
to the exact amount that drains the subscriber's wallet.

**Fix:**
- Cap `usagePricePerUnit` to a reasonable maximum.
- Remove `unchecked` block; rely on Solidity 0.8 default overflow protection.

---

## [A4] Merchant price manipulation before deactivation — MEDIUM

**Location:** `SubscriptionManager.sol::createPlan()` / `deactivatePlan()`

**Description:**
`Plan.price` is mutable only through a new plan creation, but
`usagePricePerUnit` is freely updateable via `setUsagePricePerUnit()` at any
time. A merchant can atomically (1) raise `usagePricePerUnit` to a very high
value and (2) call `deactivatePlan()`. Any subscriber whose billing falls due
in that same block is charged the inflated rate, with no ability to cancel
first (front-running griefing).

**Fix:** Add a timelock or subscriber-protection window before price changes
take effect.

---

## [A5] Fee-on-transfer / rebasing token incompatibility — MEDIUM

**Location:** `SubscriptionManager.sol::_tryCharge()`

**Description:**
The contract assumes `transferFrom(from, to, amount)` delivers exactly
`amount` tokens. For tokens that take a fee on transfer (e.g., some tax
tokens), the recipient receives less than `amount`, but the invoice records
the full `amount` as paid. This inflates accounting and the merchant receives
fewer tokens than the subscriber was charged for.

**Fix:** Check balance before/after transfer and use the delta as the actual
received amount.

---

## [A6] Owner can set protocol fee to 100% — HIGH (Centralisation)

**Location:** `SubscriptionManager.sol::setFeeBps()`, `MAX_FEE_BPS = 10_000`

**Description:**
`MAX_FEE_BPS` is set to `10_000` (100%), meaning the owner can configure the
protocol fee to take the entire payment, leaving merchants with nothing. There
is no timelock or governance delay on fee changes.

**Fix:**
- Cap `MAX_FEE_BPS` to a reasonable maximum such as `500` (5%).
- Add a 48-hour timelock before fee changes take effect.

---

## Summary Table

| ID  | Severity | Category            | Location                        |
|-----|----------|---------------------|---------------------------------|
| A1  | HIGH     | Reentrancy          | `refund()`                      |
| A2  | MEDIUM   | Logic / DoS         | `processBilling()` dead branch  |
| A3  | HIGH     | Arithmetic overflow | `_billingAmount()` unchecked    |
| A4  | MEDIUM   | Front-running       | `setUsagePricePerUnit()`        |
| A5  | MEDIUM   | Token compatibility | `_tryCharge()` ERC20 path       |
| A6  | HIGH     | Centralisation      | `setFeeBps()` / `MAX_FEE_BPS`   |
