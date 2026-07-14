# Universal Subscription Protocol

> **Stripe for Crypto** — on-chain recurring payments for ERC20 tokens and ETH.

---

## Overview

A single smart contract protocol that gives any on-chain business the billing
primitives they need:

| Feature            | Description                                              |
|--------------------|----------------------------------------------------------|
| Recurring billing  | Monthly / Quarterly / Yearly billing cycles             |
| Trial periods      | Free trial windows before first charge                  |
| Grace periods      | Configurable window between missed payment and cancel    |
| Pause / Resume     | Subscriber or merchant can freeze billing mid-cycle     |
| Payment retries    | Up to 3 automatic retry attempts on failure             |
| Pro-rata refunds   | Cancel mid-cycle and receive unused time back            |
| Usage billing      | Record API calls / data usage; billed at period end     |
| Invoice records    | Every charge is an immutable on-chain invoice            |
| Multi-token        | USDC, USDT, any ERC20, or native ETH                    |
| Protocol fee       | 0.2% processing fee (configurable by owner)             |

---

## Architecture

```
src/
├── SubscriptionManager.sol          # Core protocol contract
├── interfaces/
│   └── ISubscriptionManager.sol     # Full ABI interface + structs/events
├── libraries/
│   └── BillingLib.sol               # Interval math, fee calc, pro-rata
└── mocks/
    └── MockERC20.sol                # MockUSDC, MockUSDT, generic MockERC20
```

---

## Key Flows

### Subscribe (ERC20 plan, no trial)
```
subscriber.approve(SubscriptionManager, price)
SubscriptionManager.subscribe(planId)
  → creates Subscription (Active)
  → creates Invoice, charges subscriber
  → emits SubscriptionCreated, InvoiceIssued, InvoicePaid
```

### Subscribe (with trial)
```
SubscriptionManager.subscribe(planId)   // no payment taken
  → Subscription status: Trialing
  → at trialEndsAt, keeper calls processBilling(subId)
  → first charge taken, status → Active
```

### Keeper / Automation loop
```
// Call periodically for each active subscription
SubscriptionManager.processBilling(subscriptionId)
```

### Cancel with pro-rata refund
```
subscriber.cancel(subscriptionId)
  → calculates unused time fraction
  → sends refund to subscriber
  → status → Cancelled
```

---

## Revenue Model

- **0.2% protocol fee** on every successful payment
- **Enterprise deployments**: white-label deployments with custom fee tiers

---

## Audit Issues

See [AUDIT_FINDINGS.md](./AUDIT_FINDINGS.md) for the 6 intentional issues
seeded for Auditbase:

- [A1] Reentrancy in `refund()` — HIGH
- [A2] Repeated writes on cancelled subs — MEDIUM
- [A3] Usage billing overflow — HIGH
- [A4] Merchant price front-run — MEDIUM
- [A5] Fee-on-transfer token incompatibility — MEDIUM
- [A6] Owner can set fee to 100% — HIGH

---

## License

MIT
# universal-subscription-protocol
