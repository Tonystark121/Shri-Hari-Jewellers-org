# Shopify → Salesforce: Pending Items and Open Questions

| | |
|---|---|
| Scope | Shopify customers, products and orders into Salesforce |
| Date | 2026-11-27 |
| Environment | UAT. Nothing of this integration is in production yet. |

Detailed rules per object: [Customer](Shopify_Customer_To_Account_Contact.md), [Product](Shopify_Product_To_Product2_PriceBook.md), [Order](Shopify_Order_To_Order_OrderItem.md).

**How this document is organised**

1. Where we are today
2. What is pending from the Salesforce team
3. Decision needed: Purchase Record or standard Order
4. Information needed from the Shopify team
5. Order questions: payment status, customer, partial payment, cancellation, refund
6. Other questions needed for development

---

## 1. Where we are today

| Object | Receiving API (Shopify → staging) | Processing (staging → Salesforce) |
|---|---|---|
| Customer | Live in UAT | Built and in UAT. Creates Account + Contact. Not yet scheduled. |
| Product | Live in UAT | Built and in UAT. Creates one Product per variant + Standard Price Book entry. Not yet scheduled. |
| Order | Live in UAT | **Not built.** Design is waiting for the decision in section 3 and the answers in section 5. |

**Confirmed by the Shopify team so far**

| # | Confirmed |
|---|---|
| 1 | Every change to an order (create, edit, update) sends the full order again. The same order number can therefore arrive several times with different payment and fulfilment statuses. |
| 2 | Products and their variants will always be sent with a SKU. |
| 3 | A paid order always has a customer. |

**Agreed on our side so far**

| # | Agreed |
|---|---|
| 1 | Loading order is customers, then products, then orders. |
| 2 | Shopify orders are stored as standard Order and Order Product. |
| 3 | Only orders with payment status `paid` are processed (the other statuses are the subject of section 5). |
| 4 | The test records already in UAT staging are skipped, because their products have no SKU. |

---

## 2. Pending from the Salesforce team

### 2.1 Customer

| # | Pending item | Depends on |
|---|---|---|
| SF-C1 | End-to-end test in UAT with real customer data from the live store | Shopify: real samples (SH-1) |
| SF-C2 | Schedule the customer job (every 15 minutes) | SF-C1 |
| SF-C3 | Add the new Shopify fields to the Account and Contact page layouts and to a permission set | – |
| SF-C4 | Confirm the metafield keys for date of birth, anniversary and preferred store, and match the preferred store names with Salesforce Store Locations | Shopify: SH-6, SH-7 |
| SF-C5 | Decide what to do with a customer that has no name and no phone (today the record fails) | Business |
| SF-C6 | Decide what to do with a foreign phone number (today matched on email only) | Business |
| SF-C7 | Rule to stop customers with zero orders (planned for later, not built) | Business |

### 2.2 Product

| # | Pending item | Depends on |
|---|---|---|
| SF-P1 | End-to-end test in UAT with real jewellery products (the records received so far are from a test store) | Shopify: real samples (SH-1) |
| SF-P2 | Schedule the product job (every 15 minutes) | SF-P1 |
| SF-P3 | Add the new Shopify fields to the Product page layout and to a permission set | – |
| SF-P4 | Confirm variant option names (we read Purity, Size, Length) and the metafield keys for net weight and other jewellery details | Shopify: SH-4, SH-5 |
| SF-P5 | Link the Products already in Salesforce to Shopify by SKU | Shopify: SH-3 |

### 2.3 Order

| # | Pending item | Depends on |
|---|---|---|
| SF-O1 | Decide Purchase Record or standard Order (section 3) | Business |
| SF-O2 | Finalise the handling of each payment status (section 5) | Shopify + Business |
| SF-O3 | Build the order job: Order + Order Products, customer and product lookup, new fields, page layouts | SF-O1, SF-O2 |
| SF-O4 | Automated tests and end-to-end test in UAT with real orders | SF-O3, Shopify: SH-1 |
| SF-O5 | Mark the existing test records in staging as skipped | SF-O3 |
| SF-O6 | Update the order document with the agreed rules | SF-O2 |

### 2.4 Common

| # | Pending item | Depends on |
|---|---|---|
| SF-G1 | First bulk load of existing customers, products and orders | Shopify: SH-11 |
| SF-G2 | Production deployment of the three APIs and the three jobs, and access for the integration user in production | UAT sign-off |
| SF-G3 | Monitoring of failed staging records: who checks them and how often | Business |

---

## 3. Decision needed: Purchase Record or standard Order

**The question.** Today a purchase is stored in the custom objects Purchase Record and Purchase Line Item. Shopify orders will be stored in the standard objects Order and Order Product. Should we keep using Purchase Record, or move entirely to Order and Order Product?

**Why it matters.** Loyalty points, gift voucher redemption, Last 12 Month Spend, customer tier and CLV are all calculated from Purchase Records today. Nothing reads Orders.

| | Option A: move entirely to Order and Order Product | Option B: keep Purchase Record, add Order beside it |
|---|---|---|
| Where a purchase is stored | One place for every channel (Shopify, POS, store screen) | Shopify order in Order **and** in a Purchase Record; store bills in Purchase Record |
| Loyalty, vouchers, spend, tier, CLV | Moved to read Orders | No change |
| POS bill push, New Purchase screen, lead conversion | Changed to create Orders | No change |
| Existing bills | Migrated to Orders, or kept as history | No change |
| Effort | Larger, one time | Smaller now |
| Long term | One purchase model, standard objects only | Every online sale stored twice; two objects to maintain |

**Our recommendation:** Option A, done for all channels together, so that there is never a period with two purchase objects.

**Needed to decide**

| # | Question | From |
|---|---|---|
| D-1 | Option A or Option B? | Business |
| D-2 | If A: do POS bills, the New Purchase screen and lead conversion move to Order as well? | Business |
| D-3 | If A: how does POS send bills to Salesforce today, and is it live in production? The POS side must change what it sends. | Business / POS team |
| D-4 | If A: are existing bills migrated to Orders, or kept as history with Orders starting from a cut-off date? | Business |
| D-5 | If A: will every item sold in store exist as a Product in Salesforce? An Order line cannot be saved without a Product. | Business |
| D-6 | Should a paid Shopify order earn loyalty points and count in spend and tier? | Business |

---

## 4. Information needed from the Shopify team

| # | Needed | Why |
|---|---|---|
| SH-1 | Real sample data from the live store: at least 5 products with variants, 5 customers and 5 orders (including one of each case in section 5) | Everything received so far is from a test store with non-jewellery products |
| SH-2 | Confirmation that all amounts are in paise (rupees × 100): prices, tax, discount, shipping, refund | Every amount is divided by 100 |
| SH-3 | Confirmation that the SKU is unique across the store and is the same SKU used in the store POS | Products and order lines are matched by SKU |
| SH-4 | Variant option names used on the live store | We read `Purity`, `Size`, `Length` |
| SH-5 | Product and variant metafield keys: net weight, gross weight, stone weight, metal type, making charges, HUID | To map jewellery details to the Product |
| SH-6 | Customer metafield keys for date of birth, anniversary date, preferred store, and the date format | We read `custom.date_of_birth`, `custom.anniversary_date`, `custom.preferred_store` |
| SH-7 | Full list of preferred store values | They must match Salesforce store names exactly |
| SH-8 | Confirmation that `updated_at` is always sent for customer, product and order | To ignore an older update that arrives late |
| SH-9 | Confirmation that every order line carries `variant_id` and `sku` | The orders received so far had `variant_id` and `product_id` blank |
| SH-10 | What happens when our API returns an error: is the call retried, how often, and who is informed | To agree how failures are followed up |
| SH-11 | Volumes for the first load (number of customers, products, orders, and how far back orders go) and how the load will be sent | To plan the bulk load |
| SH-12 | What is sent when a customer, product or variant is deleted or archived | No delete call exists today |
| SH-13 | How often products are re-sent when the gold rate changes prices | To size the product job |

---

## 5. Order questions

### 5.1 Payment status (`financial_status`)

Shopify sends one of nine values. We process `paid` today. For each of the others we need to agree what Salesforce should do.

| Status | Meaning (our understanding) | Proposed handling | Question |
|---|---|---|---|
| `pending` | Payment not yet received | Not created. Staging record is skipped. | Correct? |
| `unpaid` | Nothing paid | Not created. Skipped. | Correct? |
| `authorized` | Payment authorised, not captured | Not created. Skipped. | Is this status used on the live store? |
| `paid` | Fully paid | Order + Order Products created | – |
| `partially_paid` | Part of the amount paid | **Open** | See 5.3 |
| `partially_refunded` | Part of a paid order refunded | Existing Order updated with the refunded amount | See 5.5 |
| `refunded` | Fully refunded | Existing Order updated as refunded | See 5.5 |
| `voided` | Authorisation cancelled before payment | Not created. Skipped. | Can an order that was `paid` ever become `voided`? |
| `expired` | Authorisation expired | Not created. Skipped. | Can an order that was `paid` ever become `expired`? |

| # | Question | From |
|---|---|---|
| O-1 | Are the meanings above correct for the live store? Which of the nine statuses are actually used? | Shopify |
| O-2 | In what sequence can an order move between statuses (for example `pending` → `paid` → `partially_refunded` → `refunded`)? | Shopify |
| O-3 | Should orders that are not paid be visible in Salesforce at all (for follow-up by the store team), or only paid orders? | Business |

### 5.2 Orders with or without a customer

A paid order always has a customer. For other statuses the customer may or may not be present.

| # | Question | From |
|---|---|---|
| O-4 | In which statuses can an order arrive without a customer? Is it guest checkout, staff-created orders, or something else? | Shopify |
| O-5 | When the customer is missing, are email and phone still sent on the order? | Shopify |
| O-6 | Proposed: an order without a customer is skipped until it arrives as `paid` with a customer. Correct? | Business |
| O-7 | If a non-paid order without a customer must be stored (see O-3): create the customer from the order's email and phone, or leave the order unprocessed? | Business |
| O-8 | Will the customer always be sent through the customer API before the paid order is sent? If the order arrives first, we propose to hold it and retry, not to fail it. | Shopify |

### 5.3 Partial payment

| # | Question | From |
|---|---|---|
| O-9 | Is partial payment offered on the live store (advance booking, pay-later, cash on delivery with advance)? | Shopify / Business |
| O-10 | Should a `partially_paid` order be created in Salesforce now, or only once it becomes `paid`? | Business |
| O-11 | If created now: is the amount paid so far sent in the payload, and in which field? | Shopify |
| O-12 | Loyalty points: earned only when the order is fully paid, or on each part payment? | Business |
| O-13 | If a `partially_paid` order is never completed, what is sent (cancellation, refund of the advance)? | Shopify |

### 5.4 Cancelled orders

| # | Question | From |
|---|---|---|
| O-14 | When an order is cancelled, is the full order sent again with `cancelled`, `cancelled_at` and `cancel_reason` filled? | Shopify |
| O-15 | What is the payment status of a cancelled order that was already paid: does it stay `paid` until refunded, or change at once? | Shopify |
| O-16 | Proposed: an order cancelled before payment is never created. An order cancelled after it was created in Salesforce is kept and marked cancelled, not deleted. Correct? | Business |
| O-17 | Should loyalty points earned on an order be taken back when it is cancelled? | Business |

### 5.5 Refunds, returns and exchanges

| # | Question | From |
|---|---|---|
| O-18 | The payload has only a total refunded amount. Can the refunded lines and quantities be sent as well? | Shopify |
| O-19 | Should loyalty points be reversed on a full refund, and in proportion on a part refund? | Business |
| O-20 | An order is first received by Salesforce already `refunded` (for example in the first bulk load). Create it as refunded, or skip it? | Business |
| O-21 | How does an exchange appear: an edit of the same order, or a new order? | Shopify |

### 5.6 Edited orders and repeated calls

| # | Question | From |
|---|---|---|
| O-22 | When lines are added or removed after payment, is the full order sent again, and do the line ids stay the same? | Shopify |
| O-23 | If the total of a paid order changes after an edit, should the loyalty points be recalculated? | Business |
| O-24 | Can two calls for the same order arrive out of order? Is `updated_at` reliable to decide which is newer? | Shopify |

---

## 6. Other questions needed for development

| # | Question | From |
|---|---|---|
| Q-1 | Tax: the orders received show IGST 18%. What tax lines will the live store send (CGST + SGST / IGST at 3%)? Are prices inclusive of tax? | Shopify |
| Q-2 | Which amount counts as the purchase value for loyalty and spend: total paid (with tax and shipping) or the subtotal? | Business |
| Q-3 | Payment: which gateways are used on the live store, and is the payment reference sent in `transactions`? | Shopify |
| Q-4 | Discount codes and gift cards: can Shree Hari gift vouchers or loyalty points be used on the website? How do they appear on the order? | Shopify / Business |
| Q-5 | Do store (POS) sales also appear as Shopify orders? They must not be counted twice. | Shopify / Business |
| Q-6 | Shipping: is a shipping charge ever applied? Are courier and tracking number sent? | Shopify |
| Q-7 | Pick-up in store: is it offered, and which field names the store? | Shopify |
| Q-8 | Line item properties (engraving, ring size, notes): are they sent in `properties`? | Shopify |
| Q-9 | Is the order name (`#1003`) unique and never reused? Will the live store use a prefix? | Shopify |
| Q-10 | Are test orders, draft orders and staff-created orders sent? How are they recognised? | Shopify |
| Q-11 | First bulk load: should old paid orders earn loyalty points? | Business |
| Q-12 | Largest number of lines expected on one order | Shopify |
