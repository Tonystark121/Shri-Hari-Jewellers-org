# Shopify Order → Order and Order Products

How a Shopify order received by Salesforce becomes an Order with its Order Products, scenario by scenario.

| | |
|---|---|
| Source | Staging Order (`Staging_Order__c`), filled by the order API `POST /shreehari/v1/orders` |
| Result | Order + Order Product (`OrderItem`) |
| Last updated | 2026-11-25 |
| State | **Draft proposal. Not yet discussed or decided. Nothing is built.** |

Related documents: [Customer](Shopify_Customer_To_Account_Contact.md), [Product](Shopify_Product_To_Product2_PriceBook.md).

**How to read the Status column:** *Proposed* is a recommendation waiting for a decision. *Open (D-n)* depends on decision D-n in section 2.

Agreed so far:

- Customers are loaded first, then products, then orders, so that each order can be attached to its customer.
- Shopify orders are stored as standard Order and Order Product, not custom objects (decided 2026-11-25). An Order needs an Account, and an Order Product needs a Product with a Standard Price Book entry.
- One Product is one Shopify variant, priced in the Standard Price Book (see the product document).

---

## 1. Facts found in the data

| # | Fact | Why it matters |
|---|---|---|
| F1 | Every API call creates a new staging record. The same Shopify order id is on several records. | The newest record for an order must win. |
| F2 | Amounts arrive in paise: `11587500` means ₹1,15,875.00. | Every amount must be divided by 100. |
| F3 | Only `id` is required by the API. Staging holds orders with no customer, no email, no phone, no date and no line items. | Each needs a defined outcome. |
| F4 | Salesforce Order Status has two values, Draft and Activated. | Shopify's payment and delivery statuses need their own fields. |
| F5 | Order has two record types, Draft Order (default) and Order. | One must be chosen. |
| F6 | Loyalty points, Last 12 Month Spend and tier are calculated from bills (Transaction Records), not from Orders. | A Shopify order earns nothing unless a bill is also created. |
| F7 | A discount code reduces the order total, not the line prices. In the sample the lines add up to ₹1,25,000.00 and the customer paid ₹1,15,875.00. | The standard Order Amount will not equal what the customer paid. |

---

## 2. Decisions needed

| ID | Decision | Options (recommended first) |
|---|---|---|
| D-1 | Does a paid Shopify order count for loyalty points, Last 12 Month Spend and tier? | **A. Not in this phase; add the bill in the next phase.** B. Yes now: one bill per paid order. |
| D-2 | The buyer matches an open Lead. | **A. Convert the Lead into the order's Account.** B. Leave the Lead as it is. |
| D-3 | The order's customer is not in Salesforce (customer not loaded yet, or guest checkout). | **A. Create the Account and Contact from the order's own details.** B. Fail the order until the customer is loaded. |
| D-4 | An order line's product is not in Salesforce. | **A. Create the product from the line's own details.** B. Fail the order until the product is loaded. |
| D-5 | Order record type. | **A. Order.** B. Draft Order. |
| D-6 | Confirmation that all amounts are always sent in paise. | To confirm with the sender. |
| D-7 | Discount codes and gift card lines: any link to Gift Vouchers? | **A. No link in this phase.** B. Redeem the matching Gift Voucher. |

---

## 3. Proposed handling

### 3.1 The order

| ID | Scenario | Proposed handling | Status |
|---|---|---|---|
| O-01 | New order | One Order under the buyer's Account, with the buyer's Contact as Bill To Contact. | Proposed |
| O-02 | Same order sent again | The existing Order is updated: statuses, totals, addresses and lines. | Proposed |
| O-03 | Order name (`#1042`), order number, confirmation number | Name → Order Name and Order Reference Number. The other two → new fields. | Proposed |
| O-04 | Order date | Order Start Date = the date in India time. A new field keeps date and time. | Proposed |
| O-05 | Order date missing | Order Start Date = the date Salesforce received it. | Proposed |
| O-06 | Order Status | Saved as Draft, lines added, then Activated. | Proposed |
| O-07 | Payment status, delivery status, cancellation | New fields on the Order holding Shopify's own values. | Proposed |
| O-08 | Order not yet paid | Created like any other order. | Proposed |
| O-09 | Order cancelled | The Order is kept and marked cancelled, with date and reason. It is not deleted. | Proposed |
| O-10 | Refund | Payment status and Total Refunded are updated. Lines are not changed. | Proposed |
| O-11 | Billing and shipping address | Order Billing Address and Shipping Address. | Proposed |
| O-12 | Record type | See D-5. | Open (D-5) |
| O-13 | Note, pick-up in store, payment gateway | Note → Description. Pick-up → checkbox. Gateway names → one text field. | Proposed |

### 3.2 Amounts

All values ÷ 100.

| ID | Shopify value | Proposed handling | Status |
|---|---|---|---|
| O-20 | Discounts, subtotal, tax, shipping, duties, total, refunded | New currency fields on the Order with the same names. | Open (D-6) |
| O-21 | Order Amount (standard) and what the customer paid | Order Amount is the sum of the lines. **Total Price is what the customer paid.** | Proposed |
| O-22 | Discount codes | Code names in one text field. No voucher is redeemed. | Open (D-7) |

### 3.3 The buyer

| ID | Scenario | Proposed handling | Status |
|---|---|---|---|
| O-30 | The order's customer id is on a Contact | That Contact and its Account. | Proposed |
| O-31 | Customer id not found | Matched by the order's email and phone, using the customer rules. | Proposed |
| O-32 | No match at all | Account and Contact created from the order's details. | Open (D-3) |
| O-33 | Guest checkout (no customer on the order) | Same as O-31 and O-32, without a Shopify customer id. | Open (D-3) |
| O-34 | No customer, no email and no phone | The order is Failed: "no customer details". | Proposed |
| O-35 | Buyer matches an open Lead | See D-2. | Open (D-2) |
| O-36 | Buyer matches more than one Account | The order is Failed, naming the Accounts (same rule as customers). | Proposed |

### 3.4 Order lines

| ID | Scenario | Proposed handling | Status |
|---|---|---|---|
| O-40 | Normal line | One Order Product. Product found by variant id. Quantity and unit price (÷ 100) from the line. | Proposed |
| O-41 | Variant id not found | Found by SKU. | Proposed |
| O-42 | Product not in Salesforce | See D-4. | Open (D-4) |
| O-43 | Line with no product (custom item, or product deleted in Shopify) | Linked to one fixed product, "Shopify Custom Item", with the line title in the description. | Proposed |
| O-44 | Quantity 0 | No Order Product. | Proposed |
| O-45 | Line discount, tax, title, SKU, variant | New fields on the Order Product, kept as sold. | Proposed |
| O-46 | Line options such as engraving | Written into the line description. | Proposed |
| O-47 | Order with no lines | Order created and left as Draft. | Proposed |
| O-48 | Lines changed on a later call | Lines are matched by Shopify line id: updated, added or removed. | Proposed |
| O-49 | Too many lines for one call | The API already rejects the call, so staging never holds a cut-off list. | Existing |
| O-50 | Delivery tracking | Not copied in this phase. | Proposed |

### 3.5 Loyalty

| ID | Scenario | Proposed handling | Status |
|---|---|---|---|
| O-60 | Paid order and loyalty points, spend, tier | No effect in this phase. | Open (D-1) |

---

## 4. Change log

| Date | Change |
|---|---|
| 2026-11-24 | First draft. Nothing decided. |
| 2026-11-25 | Standard Order and Order Product confirmed. Everything else is still a proposal. |
