# ShopifyOrderSyncBatch — how every staging order is processed

The reference for what `ShopifyOrderSyncBatch` does with each `Staging_Order__c` record, and what the Order trigger does after it. It describes the code as built. The decisions behind it (A-numbers) are in [Shopify_Order_To_Order_OrderItem.md](Shopify_Order_To_Order_OrderItem.md).

| | |
|---|---|
| Class | `force-app/main/default/classes/ShopifyOrderSyncBatch.cls` |
| Reads | `Staging_Order__c` with Processing Status = **New**, oldest first |
| Writes | Order, Order Product (OrderItem), Account and Contact (only when missing), and the staging record's outcome. No Lead and no enquiry Case is raised from an order |
| Loyalty | Not done by the batch. `OrderTrigger` earns points when an Order becomes paid. They are held as **Pending** for the cancellation period (7 days) and then released. An Order cancelled or fully refunded inside the period never releases them |
| Last updated | 2026-12-14 |

---

## 1. Running it

| What | How |
|---|---|
| One run by hand | Anonymous Apex: `ShopifyOrderSyncBatch.run();` — nothing happens if a run is already queued or running |
| Every 15 minutes | `ShopifyOrderSyncBatch.scheduleEvery15Minutes();` creates four jobs named "Shopify Order Sync" at :10, :25, :40 and :55 |
| Job order | Customers at :00, products at :05, orders at :10, so each order finds its customer and products |
| Records per execution | 10. Each record can create a customer, the Order and its lines, and the loyalty work of the trigger; more than 10 would break the 150-DML limit |
| Access | Runs in system mode; it does not depend on who scheduled it |

---

## 2. One run, step by step

1. **Read** every staging record with Processing Status **New**, oldest first (received time, then Id).
2. **Group** the records of one execution by Shopify order id. `gid://shopify/Order/6001` and `6001` are the same order.
3. **Pick the newest record of each order**: the latest `updated_at` wins; on a tie, the one received later; on a tie again, the higher Id. A record without `updated_at` loses to one that has it. Every older record of the same order is **Skipped** (superseded).
4. **Read once, for the whole execution**: the existing Orders and their lines, Contacts by Shopify customer id, products by variant id and SKU, Standard Price Book entries, and the "Order" record type.
5. **Decide each record** with the checks in section 3, in that order.
6. **Save the outcome** on every staging record: Processing Status, Processed At, and the Order it produced.

Each record is handled inside its own savepoint. When anything fails, everything done for that record is rolled back: no half-made Order, no customer, no points. The record is marked Failed with the reason.

---

## 3. The decision for one record (checked in this order)

| # | Check | Outcome |
|---|---|---|
| 1 | A newer record of the same order is in this run | **Skipped** (superseded) |
| 2 | The Order already exists and is **Cancelled** | **Skipped** — a cancellation is final, whatever the record says |
| 3 | The record has no payment status | **Failed** — it cannot be saved as an Order |
| 4 | The Order is **not** in Salesforce | **Create the Order** at the payment status sent (sections 4–7). A cancelled record creates it as **Cancelled** (section 8) |
| 5 | The Order exists and the record is older than (or as old as) what it carries (`updated_at` compared with Shopify Updated At) | **Skipped** |
| 6 | The Order exists and the record is cancelled (`cancelled_at` set) | **Cancel the Order** (section 8) |
| 7 | The Order exists and the record is not cancelled | **Update the Order**: payment status, amounts, addresses, lines |

Every one of the nine payment statuses Shopify sends becomes an Order: `authorized`, `expired`, `paid`, `partially_paid`, `partially_refunded`, `pending`, `refunded`, `unpaid`, `voided`.

---

## 4. By payment status — at a glance

| Record arrives as | Order not in Salesforce | Order in Draft (not paid yet) | Order Activated (was paid) | Order Cancelled |
|---|---|---|---|---|
| `paid` | Created → products → **Activated**; points earned once | Updated → **Activated**; points earned now, once | Updated; never earns twice | Skipped |
| `pending` `authorized` `unpaid` `expired` `voided` `partially_paid` | Created in **Draft** with its customer and products; no points | Updated; stays Draft; no points | Updated; stays Activated, keeps its points | Skipped |
| `partially_refunded` | Created in **Draft**; no points | Updated; stays Draft | Updated; stays Activated, **keeps its points** | Skipped |
| `refunded` (whole payment returned) | Created in **Draft**; no points | Updated; stays Draft | Updated; stays Activated; **loyalty reversed** (section 8) | Skipped |
| any status, **cancelled** | Created as **Cancelled**; never earns | **Cancelled**; nothing to reverse | **Cancelled** + loyalty reversed | Skipped |

Draft, Activated and Cancelled are the Order Status. The Shopify status is the separate **Payment Status** field on the Order, always the last one Shopify sent.

An Order is Activated only by `paid`, and an Activated Order is never stepped back to Draft by a later status.

---

## 5. The customer (every order)

The customer details come from the order's `customer` object (id, first and last name, phone, email, accepts marketing, tags, default address). The staging record's own phone and email fill in when the customer object leaves them out.

| Found in Salesforce | What happens |
|---|---|
| A Contact carries the Shopify customer id and has an Account | Used as it is |
| That Contact has no Account | An Account is created and the Contact moved under it |
| The phone or email belongs to exactly one Account, and the same person is among its Contacts | That Contact is linked: it gets the Shopify customer id and its blank fields filled |
| One Account matches, but the person is not among its Contacts | A new Contact is added to that Account |
| Only a Contact without an Account matches | An Account is created around it |
| Nothing matches | A new Account and Contact are created; the Order lands on them |
| The phone and email belong to two different Accounts | **Failed**, naming both Accounts — merge or correct them, then retry |
| The phone and email belong to two different Contacts that have no Account | **Failed**, naming both Contacts |
| No phone and no email at all | **Failed** |
| No name and no phone | **Failed** |

Rules shared with the customer sync (`ShopifyCustomerSyncBatch.customerForOrder`):

- Phones are matched in their 10-digit form; they are saved as sent.
- New Accounts are named like the customer sync names them ("Mehta Family (Rohan)"). They are B2C, with Source = Shopify and are owned by the user the batch runs as.
- With no name at all, the phone is the Last Name.
- An order only **adds what is missing**. It never renames an Account, never overwrites a Contact, and never changes Email Opt In on an existing Account.

The Order's Account is the customer's Account; Bill To Contact is the Contact.

---

## 6. The products and lines

| Rule | Detail |
|---|---|
| Which lines | Every entry of `line_items` with a quantity above 0. Quantity 0 is not sold |
| Product lookup | By Shopify variant id; else by SKU on the Product SKU field; else by Product Code when exactly one product has it |
| Product not found | **Failed** — the whole order is not saved. The reason names the line, its variant id and its SKU. Load the product, then retry |
| Product is a gift card | The product batch **skips** gift cards for now (Shopify `gift_card?` flag, or Product Type containing "gift"), so it never becomes a Product. An order selling one is therefore **Failed** as "product not found" and stays Failed until gift cards are handled; then set it back to New. A gift Product already in Salesforce (e.g. "Surprise Gift") is still found |
| SKU on two products | **Failed**, naming the SKU and the count |
| No Standard Price Book price | **Failed**, naming the product |
| Line without an id | **Failed** — it could not be matched when the order is sent again |
| No sold line at all | **Failed** — an Order cannot be saved without a product |
| Order sent again | Lines are matched by Shopify line id. Changed lines are updated, new lines added, missing lines removed. A line whose product changed is replaced. Adding or removing a line on an Activated Order steps it back to Draft for a moment and activates it again |

---

## 7. What is written where

**Amounts arrive in paise and are divided by 100 here, and only here.** Every amount on the Order is in rupees.

### Order — set once, when it is created

| Order field | From |
|---|---|
| Account / Bill To Contact | The customer (section 5) |
| Status | Draft; then Activated when `paid`, or Cancelled when the record is cancelled |
| Order Start Date | Date of `created_at`; else the date the record was received |
| Purchase Date | `created_at`; else when the record was received |
| Price Book | Standard Price Book |
| Channel | Shopify |
| Shopify Order Id | `id` (without `gid://` prefix) |
| Record Type | "Order" when the org has it |

### Order — brought up to date on every push

| Order field | From |
|---|---|
| Payment Status | `financial_status` |
| Fulfillment Status | `fulfillment_status` |
| Order Reference Number | `name` (e.g. #1042) |
| Description | `note` |
| Confirmation Number | `confirmation_number` |
| Pickup In Store | `pickup_in_store` |
| Shopify Updated At | `updated_at` |
| Bill Amount | (`total_price` + `total_discounts`) ÷ 100 — the price before discounts |
| Line Items Price | `line_items_subtotal_price` ÷ 100 — the products, before order-level discounts, shipping and duties |
| Subtotal Price | `subtotal_price` ÷ 100 — the products after all discounts |
| Total Discounts | `total_discounts` ÷ 100 |
| Tax Price | `tax_price` ÷ 100 |
| Shipping Price | `shipping_price` ÷ 100 |
| Total Duties | `total_duties` ÷ 100 (Shopify has sent none so far) |
| Total Refunded Amount | `total_refunded_amount` ÷ 100 |
| Discount Codes | Titles of `discount_code` and `manual` discounts, comma separated (not automatic discounts) |
| Payment Gateway | Distinct gateway names of `transactions` |
| Payment Mode | `attributes.payment_method` (cod, upi, card, netbanking, wallet), else Cash on Delivery when the gateway is; otherwise left as it is |
| Billing / Shipping address | `billing_address` / `shipping_address` |
| Net Amount | Stamped by the trigger: Bill Amount − Total Discounts − voucher discount − points redeemed (the last two are 0 for Shopify) |

**What makes up Bill Amount** (checked against the orders in UAT staging): Bill Amount = Line Items Price + Shipping Price + Total Duties, and Net Amount = Bill Amount − Total Discounts. Tax Price is already inside the prices, so it is shown for information and is not added on top. Example, order #11286: 2,600 + 45 = ₹2,645 bill, less 500 = ₹2,145 net, of which ₹61.17 is tax.

### Order Product

| Field | From |
|---|---|
| Product / Price Book Entry | Section 6 lookup, Standard Price Book |
| Quantity | `quantity` |
| Unit Price | `final_price` ÷ 100; else `price` ÷ 100; else 0 |
| Description | `title` |
| Shopify Line Item Id | `id` |
| SKU | `sku` |
| Variant Title | `variant_title` |
| Line Discount | `line_level_total_discount` (else `total_discount`) ÷ 100 |
| Line Tax | Sum of `tax_lines` prices ÷ 100 |

---

## 8. Cancelled and refunded orders

### What the batch does with a cancelled record

**The Order exists** (Draft or Activated). The batch saves on it:

| Field | Value |
|---|---|
| Status | **Cancelled** |
| Cancelled At | `cancelled_at`. If Shopify sent none, the time of the run |
| Cancel Reason | `cancel_reason`: customer, declined, fraud, inventory, staff or other |
| Payment Status | `financial_status` as sent (often `refunded` or `voided`) |
| Total Refunded Amount | `total_refunded_amount` ÷ 100 |
| Shopify Updated At | `updated_at` |

The other amounts and the lines stay as the bill was.

**The Order is not in Salesforce** (cancelled before any record of it was processed). The Order is created like any other — customer found or created, products, all header fields — carrying Cancelled At and Cancel Reason from its first save, and then set to **Cancelled**. It never earns, even when it arrives as `paid`: the trigger does not earn on an Order that carries Cancelled At. The customer's history is complete, and no points are given only to be taken back.

### What the batch does with a refund (not cancelled)

Nothing special: it updates the Order like any other push, so Payment Status becomes `refunded` or `partially_refunded` and Total Refunded Amount is filled. The Order keeps its Status.

### The cancellation period — points are held first

Points earned on a paid order are not usable at once. This removes the case where a customer spends points from an order that is then cancelled.

| Step | What happens |
|---|---|
| Order becomes paid | The Earn row is saved with Status **Pending**. It is not in Points Balance and cannot be redeemed. The Loyalty Record shows it under **Pending Points**. Its Credit Date is the day the period ends |
| Points the bill redeemed | Deducted at once, as before |
| Last 12 Month Spend, CLV, tier | Move at once, as before |
| 7 days after the row was created | The flow **Loyalty Transaction: Release Pending Points** has `LoyaltyEngine` release the row: Status **Active**, Credit Date = the release date, Expiry Date = release date + 365, and the points join Points Balance and Total Points Earned |
| The row is no longer Pending by then | Nothing is released |

The period applies to every channel (Shopify and store bills), and counts from the day the Order became paid in Salesforce.

**Two places hold the 7 days and must be changed together, by hand:** Cancellation Period Days on Loyalty General Setting "Default" (custom metadata), and the offset of the scheduled path in the flow. The setting decides that points are held and the date shown on the Pending row; the flow decides when they are released. A setting of 0 means points are Active at once.

### What the trigger does when an Order is cancelled or fully refunded

This runs when an Order that was processed as paid (Loyalty Processed At is set):

- becomes **Cancelled** — by the Shopify sync, or set by hand on the Order page; or
- gets Payment Status **refunded** — the whole payment returned.

It does **not** run for `partially_refunded`: that order keeps its points.

It happens once: Loyalty Reversed At is stamped, so an order refunded first and cancelled later is handled on the refund only.

| Area | Inside the cancellation period | After the period (points already released) |
|---|---|---|
| Points the order **earned** | The Pending row becomes **Cancelled**; the reason on it says the points were never released. The balance was never touched | **Left with the customer.** Nothing is taken back and nothing is written off |
| Staging record (Shopify) | Processed; Processing Error blank | Processed; **Processing Error says** the order was cancelled or refunded after the period and how many points were not rolled back |
| Points the order **redeemed** | Given back as a new **Restored** lot, usable for 365 days. Total Points Redeemed goes down | Same |
| Gift voucher it redeemed | **Active** again, or **Expired** when its Expiry Date has passed. A voucher redeemed again by another standing bill is left Redeemed | Same |
| Last 12 Month Spend, CLV, tier | The order leaves them at once | Same |

A cancelled Order is **final**: setting it back to any other status is refused, later Shopify records of it are Skipped, and it never earns again.

## 9. Unpaid orders

An order that is not paid (`pending`, `authorized`, `unpaid`, `expired`, `voided`, `partially_paid`) is an Order in **Draft** on its customer, with its products and its Payment Status. The customer is found or created exactly as for a paid order (section 5). It earns nothing and does not count in Last 12 Month Spend or CLV.

When Shopify later sends the order as `paid`, the same Order is updated and **Activated**, and its points are earned on that save.

No Lead and no enquiry Case is raised from an order. The Lead and Case fields on the staging record are no longer filled. (The abandoned checkout API is separate and unchanged.)

---

## 10. How a staging record ends

| Processing Status | Meaning | Filled in |
|---|---|---|
| **Processed** | The record did its work | Order (created, updated or cancelled); Processed At |
| **Skipped** | Nothing to do: superseded by a newer record, older than the Order, or the Order is already Cancelled | Processed At only; Processing Error stays blank |
| **Failed** | Something stopped it; nothing was saved for it | Processing Error with the reason; Processed At |

**To retry a Failed record:** correct the cause (load the product, merge the Accounts, …), then set its Processing Status back to **New**. The next run picks it up.

### Failure messages you can see

| Message starts with | Cause |
|---|---|
| The product of line_items[n] … was not found | No Product with that variant id or SKU |
| The SKU "…" of line_items[n] is on N Products | Ambiguous Product Code |
| The product "…" has no price in the Standard Price Book | No active Standard Price Book entry |
| line_items[n] … has no id | Shopify sent a line without an id |
| The order has no line with a quantity above zero | Nothing sold on the order |
| More than one Account matches this customer | Phone and email on different Accounts |
| The phone and the email belong to different Contacts that have no Account | Phone and email on two loose Contacts |
| No phone and no email | Customer cannot be matched |
| The order has no payment status | Shopify sent no `financial_status` |
| The Order could not be saved: … / The Order Product could not be saved: … | Salesforce refused the save; its own reason follows |
| Unexpected error: … | Anything else, with the technical detail |

---

## 11. Not handled yet

| Case | Today |
|---|---|
| A partial refund (`partially_refunded`) | Only the Payment Status and Total Refunded Amount change; the points stay. Because the order is no longer `paid`, it also leaves Last 12 Month Spend and CLV. To be agreed with the client |
| Gift cards and gift vouchers sold on Shopify | Held back at product level (see section 6); their orders fail until the handling is agreed with the client |
| POS orders | A later phase. They will use the same Order trigger, so earning and cancellation behave the same |

---

## 12. Where to look in the code

| Topic | Where |
|---|---|
| Decision per record (section 3) | `ShopifyOrderSyncBatch.execute` |
| Cancellation by the batch | `ShopifyOrderSyncBatch.cancelOrder` (existing Order), `createOrder` (order that arrives cancelled) |
| New Order / existing Order | `createOrder` / `applyToExisting` |
| Customer resolution | `Prep.buyerFor` → `ShopifyCustomerSyncBatch.customerForOrder` |
| Field mapping | `Source.applyHeader`, `Line.toRecord`, `Line.changesFor` |
| Holding points, releasing them | `LoyaltyEngine.processEarn` (Pending), flow `Loyalty_Transaction_Release_Pending_Points` → Allot Loyalty Points action → `LoyaltyEngine.releasePending`; setting `Loyalty_General_Setting__mdt` |
| Earning on paid, handling a cancellation or refund | `OrderTriggerHandler` → `LoyaltyEngine.processEarn` / `LoyaltyEngine.reverseCancelled`, `GiftVoucherRedemption.reopenVouchers` |
| Spend and CLV | `OrderTriggerHandler.recalculate`; nightly window `ShreeHariTrailingSpendBatch` |
| Tests | `ShopifyOrderSyncBatchTest`, `OrderCancellationTest`, `OrderTriggerHandlerTest` |
