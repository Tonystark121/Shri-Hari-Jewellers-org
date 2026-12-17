# Shopify Order → Order and Order Products

This is how a Shopify order in Staging Order becomes an Order with its Order Products, and what happens to loyalty points, the gift voucher, Last 12 Month Spend, CLV and tier. It describes the code **as deployed to UAT on 2026-12-14**. Section 6 is the test plan to run before production.

| | |
|---|---|
| Source | Staging Order (`Staging_Order__c`), filled by the order API `POST /shreehari/v1/orders` |
| Result | Order + Order Product (`OrderItem`) |
| Processed by | Apex batch `ShopifyOrderSyncBatch` (10 records per execution), started **in real time** by `StagingOrderTrigger` when a record arrives (deployed to UAT 2026-12-15), with the 15-minute schedule as a safety net |
| Loyalty by | `OrderTrigger` → `OrderTriggerHandler` → `LoyaltyEngine`, `GiftVoucherRedemption`; flow **Loyalty Transaction: Release Pending Points** |
| Last updated | 2026-12-15 |
| State in UAT | Deployed (0Afh2000000HNY6CAO). **The batch has never run and is not scheduled.** No Shopify Order exists yet. Real-time trigger and Order Status ↔ Payment Status rule **deployed to UAT 2026-12-15** (0Afh2000000HXNmCAO, section 2.5). |

Related: [Customer](Shopify_Customer_To_Account_Contact.md), [Product](Shopify_Product_To_Product2_PriceBook.md), [technical processing reference](ShopifyOrderSyncBatch_Processing.md).

---

## 1. The rules in one page

1. **Every Shopify order becomes an Order**, whatever its payment status. No Lead and no Case is created from an order.
2. The Shopify `financial_status` is kept in **Payment Status**. The **Order Status** is only one of:
   - **Draft**: not paid (yet).
   - **Activated**: paid; a completed sale.
   - **Cancelled**: cancelled in Shopify, or by hand. A Cancelled Order is final.
3. The **customer** (Account + Contact) is found, or created when missing, for every order.
4. **Every product** on the order must exist in Salesforce, or the whole order fails and nothing is saved.
5. **Loyalty points are earned only when Payment Status becomes `paid`**, once per order. They are **held as Pending for 7 days** (the cancellation period) and then released into the balance.
6. **Cancelled, or fully refunded** (`refunded`):
   - **Inside the 7 days:** the Pending points are dropped.
   - **After the 7 days:** the points stay with the customer, and the staging record says so.
   - **Either way:** points and a gift voucher redeemed on the order are given back.
7. **Part refund** (`partially_refunded`): the points stay.
8. Last 12 Month Spend and CLV count only Orders whose Payment Status is `paid` and that are not Cancelled. Tier follows Last 12 Month Spend.
9. **Order Status and Payment Status stay in step, by hand as in the sync** *(built, not deployed)*:
   - An Order can be **Activated only when Payment Status is `paid`** (validation rule `Activate_Only_When_Paid`).
   - A Draft Order whose Payment Status is set to `paid` is **Activated in the same save** and earns, if it has products.
   - A Cancellation by hand behaves exactly like a Shopify cancellation (section 3.4).
10. **Real time** *(built, not deployed)*: a staging record is processed as soon as it arrives, by the same batch and the same rules (section 2.5).

```
 Shopify ── POST /shreehari/v1/orders ──► Staging Order (New)
                                              │
                                              ▼  ShopifyOrderSyncBatch
                       newest record of each Shopify order wins
                                              │
          ┌───────────────────────────────────┼───────────────────────────┐
          ▼                                   ▼                           ▼
   no Order yet: CREATE              Order exists: UPDATE          Order exists: CANCEL
   customer found/created            payment status, amounts,      Status = Cancelled
   lines added                       addresses, lines
   paid → Activated                  Draft + paid → Activated
   cancelled → Cancelled
   else → Draft
                                              │
                                              ▼  OrderTrigger
          Payment Status becomes paid  → points earned, saved as PENDING
          Cancelled / refunded         → Pending dropped, redeemed points + voucher given back
                                              │
                                              ▼  Flow, 7 days after the Pending row was created
                                     Pending → Active, points join the balance
                                     (or Cancelled, if the order was cancelled/refunded meanwhile)
```

---

## 2. What the batch does with a staging record

### 2.1 Which record counts

Shopify sends the full order again on every change, so one Shopify order (`Id__c`) usually has several staging records.

| Situation | Result on the staging record |
|---|---|
| Several records of the same order are in the same execution of 10 | The newest wins: latest `updated_at` (read from `Additional_Properties__c`), then latest received (CreatedDate). A record without `updated_at` loses to one that has it. The others are **Skipped**. |
| The Order already exists and the record's `updated_at` is the same as or older than the Order's Shopify Updated At | **Skipped** |
| The record or the Order has no `updated_at` | Applied; there is nothing to compare |
| The Order already exists and is **Cancelled** | **Skipped**, whatever the record says |

Records are picked up oldest first (CreatedDate), 10 per execution. Two records of one order that fall into different executions are applied one after the other, oldest first. The end result is the same.

### 2.2 Payment status → Order

Allowed `Financial_Status__c` values: `authorized`, `expired`, `paid`, `partially_paid`, `partially_refunded`, `pending`, `refunded`, `unpaid`, `voided`. Anything else, or blank, makes the record **Failed**.

**No Order yet (first time the order is seen):**

| Record says | Order created as | Loyalty |
|---|---|---|
| `paid`, not cancelled | **Activated**, Payment Status `paid` | Points earned and held as Pending |
| `Cancelled__c` = true (any status, `paid` included) | **Cancelled**, with Cancelled At and Cancel Reason | Never earns |
| any other status, not cancelled (`pending`, `authorized`, `partially_paid`, `unpaid`, `voided`, `expired`, `refunded`, `partially_refunded`) | **Draft**, Payment Status as sent | Nothing |

In every case the customer is found or created and all lines are added.

**Order already exists (not Cancelled):**

| Order is | Record says | Order becomes | Loyalty |
|---|---|---|---|
| Draft | `paid` | **Activated**, Payment Status `paid` | Points earned now and held as Pending |
| Draft | any other status, not cancelled | Stays **Draft**, Payment Status updated | Nothing |
| Draft | cancelled | **Cancelled** | Nothing to reverse (never earned) |
| Activated | `paid` again (fulfilment change, edit) | Stays **Activated**, details updated | Nothing; already earned once |
| Activated | `refunded`, not cancelled | Stays **Activated**, Payment Status `refunded` | Reversed (section 3.4) |
| Activated | `partially_refunded` | Stays **Activated**, Payment Status `partially_refunded` | Points kept |
| Activated | any other non-paid status (e.g. `pending`) | Stays **Activated**, Payment Status updated | Points kept (see K3) |
| Activated | cancelled | **Cancelled** | Reversed (section 3.4) |

**By hand on the Order** *(built, not deployed)*: setting Payment Status to `paid` on a Draft Order with products Activates it in the same save (and it earns). Setting Status to Activated while Payment Status is not `paid` is refused: *"An Order can be Activated only when its Payment Status is paid. Set Payment Status to paid to activate it."* An Order already processed as paid (Loyalty Processed At set) can be re-activated whatever its payment status, because the sync steps an Activated Order back to Draft to change its products.

The customer (Account, Bill To Contact) and Purchase Date are set when the Order is created and are **not changed** by later records.

### 2.3 Customer

Customer details come from `Customer__c` (id, first_name, last_name, phone, email, accepts_marketing, tags, default_address). When the JSON has no phone or email, `Phone__c` / `Email__c` are used.

| Step | What happens |
|---|---|
| 1 | A Contact carries the order's Shopify customer id and has an Account → that Account and Contact are used. |
| 2 | Otherwise the customer rules are applied (`ShopifyCustomerSyncBatch.customerForOrder`):<ul><li>A Contact with the Shopify id but no Account gets an Account.</li><li>A phone or email that belongs to exactly one Account links the matching Contact, or a new Contact is added to that Account.</li><li>A Contact without an Account gets an Account.</li><li>If nothing matches, a new Account and Contact are created.</li></ul> |
| — | An order never renames an existing Account and never overwrites an existing Contact; it only fills in what is missing. |
| Fails | No phone and no email: *"No phone and no email: the customer has neither, so it cannot be matched or contacted…"* |
| Fails | No name to use: *"No first name, no last name and no phone: the customer has nothing to be named by…"* |
| Fails | The phone and the email match different Accounts: *"More than one Account matches this customer…"* |

### 2.4 Products and lines

One Order Product per entry of `Line_Items__c` with **quantity above 0**. Lines with quantity 0 are ignored.

| Check | Fails with |
|---|---|
| Every line has an `id` | *"line_items[n] has no id, so it cannot be matched when the order is sent again."* |
| The product is found by `variant_id` (Product Shopify Variant Id), then `sku` (Product SKU), then `sku` as Product Code when exactly one Product has it | *"The product of line_items[n] ("title") was not found: no Product has the Shopify variant id … or the SKU …"* |
| The SKU is the Product Code of more than one Product | *"The SKU "…" of line_items[n] is on 2 Products, so the right one cannot be chosen."* |
| The product has an active Standard Price Book entry | *"The product "…" has no price in the Standard Price Book…"* |
| At least one line has quantity above 0 | *"The order has no line with a quantity above zero, and an Order cannot be saved without a product."* |

**When an existing order is sent again**, lines are matched by Shopify line id:
- A changed line is updated.
- A new line is added.
- A line missing from the record is deleted.
- A line whose product changed is deleted and created again.
- If lines are added or removed on an Activated Order, it goes back to Draft for a moment and is Activated again. This does not earn twice.

### 2.5 Real time (`StagingOrderTrigger`, built, not deployed)

| When | What happens |
|---|---|
| A staging record is inserted as New **with a Shopify order id** (`Id__c`) | A sync run starts at once: the same `ShopifyOrderSyncBatch`, so every rule in this document applies unchanged. |
| A record is set back to **New** (retry), or gets its Shopify order id while New | A run starts at once. |
| A run is already queued or going | No second run. Records that arrive during a run are picked up by a new run started when it finishes. |
| A record **without** a Shopify order id (a shopping session the ShreeHari agent opens before checkout) | Nothing starts for it (see K10). |
| Two runs overlap anyway (the trigger and the schedule at the same moment) | Each run re-reads its records under a lock and leaves any record the other has already handled, so no record is processed twice. |
| A run cannot be started (platform limit) | The staging record is still saved; the failure goes to the **Integration Log**, and the schedule picks the record up. |

Records are still processed one run at a time, oldest first, so two records of the same order are applied in the order they arrived. The trigger also keeps the ShreeHari agent's existing note stamp (`ShreeHariOrderService.stampOrderNotes`), unchanged.

### 2.6 Result on the staging record

| Processing Status | Meaning | Order (lookup) | Processing Error |
|---|---|---|---|
| **Processed** | Order created, updated or cancelled | Filled | Empty. One exception: a cancellation or full refund **after** the 7 days carries a note starting *"Not an error: …"* (section 3.4) |
| **Skipped** | Superseded, older than the Order, or the Order is already Cancelled | Empty | Empty |
| **Failed** | Nothing was created or changed for this record | Empty | The reason, ending with *"After correcting it, set Processing Status back to New to process this record again."* |

All or nothing per record: if anything fails (customer, a line, the Order, the loyalty trigger), everything for that record is rolled back.

---

## 3. Loyalty, cancellation and refunds

### 3.1 When points are earned

`OrderTrigger` earns points when an Order is **saved with Payment Status `paid` for the first time**, and only if:
- it is not Cancelled;
- it has no Cancelled At;
- Loyalty Processed At is empty.

Loyalty Processed At is then stamped, so the same Order never earns again, however often it is saved.

| Item | Rule |
|---|---|
| Amount | Net Amount = Bill Amount − Total Discounts − Voucher Discount − Points Redeemed. A Shopify order carries no voucher or points, so **Net Amount = `total_price` ÷ 100**, what the customer paid. Shipping is included. |
| Rate | The tier the Account had **before** this order: Silver 2%, Gold 4%, Platinum 7%, Diamond 10% (custom metadata Loyalty Setting) |
| Points | Net Amount × rate, rounded **down** to a multiple of 10. Example: ₹2,145 × 2% = 42.9 → **40 points** |
| Loyalty Record | Created for the Account if it has none |

### 3.2 The 7-day hold (cancellation period)

| Item | Rule |
|---|---|
| Earn row | Loyalty Transaction, type **Earn**, Status **Pending**, Points Earned = Remaining Points = the points. Credit Date = today + 7 (the planned release date); Expiry Date = Credit Date + 365. |
| Loyalty Record | Balance and Total Points Earned do **not** change. **Pending Points** (roll-up) shows the held points. |
| Spending | Pending points cannot be redeemed. |
| Counted from | The moment the Order became paid **in Salesforce**, i.e. when the batch processed it, not Shopify's payment date (see K1). |
| Period setting | Custom metadata **Loyalty General Setting → Default → Cancellation Period Days = 7**. With **0**, points are Active immediately and no Pending row is made. |
| Release timing | The flow's scheduled path fixed at **7 days after the row's Created Date**. The flow does not read the metadata, so the two must be kept equal by hand (see K6). |

### 3.3 Release (after 7 days)

The flow calls `LoyaltyEngine` (Allot Loyalty Points action, input Release Ledger Id = the row). The row is read again under a lock:

| Order at release time | Earn row becomes | Loyalty Record |
|---|---|---|
| Not Cancelled and not `refunded` | **Active**, Credit Date = today, Expiry Date = today + 365 | Balance + points, Total Points Earned + points. Last Transaction Date = the order's date if later. |
| Cancelled, or Payment Status `refunded` | **Cancelled**, Remaining 0, Reason *"Order … was cancelled or refunded within the cancellation period…"* | No change |
| The row is no longer Pending | Nothing; a second call does nothing | — |

### 3.4 Cancellation and full refund

This runs when an Order's **Status becomes Cancelled** or its **Payment Status becomes `refunded`**. The source can be the batch or an edit by hand on the Order. It applies only to Orders that earned (Loyalty Processed At set) and have not been reversed yet (Loyalty Reversed At empty).

| What | Inside the 7 days (row still Pending) | After the 7 days (points released) |
|---|---|---|
| Points earned on the order | Earn row → **Cancelled**, Reason *"Order … cancelled/refunded within the cancellation period: its N points were never released."* | **Kept** by the customer. Nothing is taken back. |
| Points redeemed on the order | Given back as a new **Restored** lot, Active, valid 365 days from today; Total Points Redeemed goes down | Same |
| Gift voucher redeemed on the order | Back to **Active** (Expired if past its date), unless another standing bill has redeemed it since | Same |
| Loyalty Reversed At | Stamped, so it happens once | Stamped |
| Staging record | Processed, Processing Error empty | Processed, Processing Error = *"Not an error: the Order was cancelled/refunded after the cancellation period had passed. The N loyalty points it earned had already been released to the customer, so they were NOT rolled back. Points and a gift voucher redeemed on the order were given back."* |

Other rules:
- **Refunded, then cancelled:** reversed once, on the refund.
- **A full refund keeps Order Status Activated:** only Payment Status changes to `refunded`.
- **A Cancelled Order cannot be set back:** *"A cancelled Order cannot be set back to another status."* Cancelled At is stamped automatically when left blank.
- **Never earned** (Draft, never paid): it is only set to Cancelled; there is nothing to reverse.
- **Arrives paid and cancelled at once:** never earns, because Cancelled At is on the Order from its first save.

### 3.5 Last 12 Month Spend, CLV, tier

| Figure | Rule | When |
|---|---|---|
| Last 12 Month Spend | Sum of **Net Amount** (what the customer really paid) of the Account's Orders with Payment Status `paid`, not Cancelled, with Purchase Date inside the 365-day window | Right away on every relevant Order change; the nightly `ShreeHariTrailingSpendBatch` ages old orders out |
| CLV | Sum of **Net Amount** of the Account's Orders with Payment Status `paid`, not Cancelled, all time | Right away |
| Tier | Formula on Last 12 Month Spend | Follows the figure |

**When a paid order's amount changes** *(deployed to UAT 2026-12-16)* - sent again by Shopify, edited by hand, or updated by POS:

| Figure | What happens |
|---|---|
| Net Amount | Calculated again on every save: Bill Amount − Total Discounts − Voucher Discount − Points Redeemed. A value typed in by hand is put right. |
| Last 12 Month Spend, CLV, tier | Follow at once |
| Points still **Pending** | Calculated again on the new Net Amount, at the rate they were earned under. The release day does not change. |
| Points already **released** | Not changed |
| Points Redeemed and the voucher fields | **Locked** once paid: *"Points Redeemed and the gift voucher cannot be changed once the Order is paid. Cancel the Order to give them back, then enter it again."* |
| Bill Amount below what was redeemed on it | Refused |

So Draft orders, Cancelled orders, and orders whose Payment Status is no longer `paid` (refunded, partially refunded, …) do not count.

---

## 4. Field mapping

All amounts arrive in **paise** and are divided by 100 in the batch only.

### Order

| Order field | From staging | Set |
|---|---|---|
| Account, Bill To Contact | Customer (section 2.3) | On create |
| Status | Section 2.2 | Create / update / cancel |
| Order Start Date | date of `Created_At__c` (else received date) | On create |
| Purchase Date | `Created_At__c` (date and time; else received date) | On create |
| Price Book | Standard Price Book | On create |
| Record Type | `Order_Record` (if active) | On create |
| Channel | `Shopify` | On create |
| Shopify Order Id (unique) | `Id__c` | On create |
| Payment Status | `Financial_Status__c` | Every record |
| Fulfillment Status | `Fulfillment_Status__c` | Every record |
| Order Reference Number | `Name__c` (e.g. `#11286`) | Every record |
| Bill Number | `Order_Number__c` (e.g. `11286`). Left empty when another Order, such as a store bill, already has that number | Every record |
| Description | `Note__c` | Every record |
| Confirmation Number, Pickup In Store | `Confirmation_Number__c`, `Pickup_In_Store__c` | Every record |
| Shopify Updated At | `updated_at` in `Additional_Properties__c` | Every record |
| **Bill Amount** | (`Total_Price__c` + `Total_Discounts__c`) ÷ 100: the price before discounts | Every record |
| **Line Items Price** | `Line_Items_Subtotal_Price__c` ÷ 100 | Every record |
| Subtotal Price | `Subtotal_Price__c` ÷ 100 | Every record |
| **Total Discounts** | `Total_Discounts__c` ÷ 100 | Every record |
| **Tax Price** | `Tax_Price__c` ÷ 100 | Every record |
| **Shipping Price** | `Shipping_Price__c` ÷ 100 | Every record |
| **Total Duties** | `Total_Duties__c` ÷ 100 (empty on all staging rows today) | Every record |
| Total Refunded Amount | `Total_Refunded_Amount__c` ÷ 100 | Every record, cancel included |
| Discount Codes | titles of `discount_code` and `manual` entries in `Discount_Applications__c` (the website sends codes such as WELCOME500 as `manual`); `automatic` discounts are left out | Every record |
| Payment Gateway | gateway names in `Transactions__c` | Every record |
| Payment Mode | `payment_method` in `Attributes__c`: cod → Cash on Delivery, upi → UPI, card → Card, netbanking → Net Banking, wallet → Wallet. Without it, a cash on delivery gateway → Cash on Delivery. Otherwise not touched. | When known |
| Billing / Shipping Address | `Billing_Address__c`, `Shipping_Address__c` | Every record |
| Cancelled At | `Cancelled_At__c` (else the time of processing) | When cancelled |
| Cancel Reason | `Cancel_Reason__c` | When cancelled |
| Net Amount | Bill Amount − Total Discounts − Voucher Discount − Points Redeemed (= `total_price` ÷ 100 for Shopify) | By the trigger when paid |
| Loyalty Processed At / Loyalty Reversed At | Stamps | By the trigger |

**How the Bill Amount is made up:** Bill Amount = Line Items Price + Shipping Price (+ Total Duties). Net Amount = Bill Amount − Total Discounts. Tax is **included** in the prices and is shown separately. Example #11286: 2,600 + 45 = **2,645** bill, less 500 = **2,145** net, tax 61.17.

When an existing Order is cancelled, only Status, Cancelled At, Cancel Reason, Payment Status, Total Refunded Amount and Shopify Updated At change. Lines and other amounts stay as they were.

### Order Product

| Field | From the line in `Line_Items__c` |
|---|---|
| Product, Price Book Entry | found by `variant_id`, then `sku` |
| Quantity | `quantity` |
| Unit Price | `final_price` ÷ 100; `price` ÷ 100 if missing; 0 if neither |
| Line Description | `title` |
| Shopify Line Item Id (unique across all Orders) | `id` |
| SKU, Variant Title | `sku`, `variant_title` |
| Line Discount | `line_level_total_discount` (else `total_discount`) ÷ 100 |
| Line Tax | sum of `tax_lines[].price` ÷ 100 |

---

## 5. Before the first run in UAT

| # | Check | Where |
|---|---|---|
| 1 | **Default Workflow User** is set; without it the 7-day release never fires | Setup → Process Automation Settings |
| 2 | Products are synced and have Standard Price Book prices; otherwise orders fail with "product was not found" | Product sync batch |
| 3 | Customers are synced (optional: orders create missing customers themselves) | Customer sync batch |
| 4 | Loyalty General Setting → Default = 7, and the flow **Loyalty Transaction: Release Pending Points** is active with the same 7 days | Setup → Custom Metadata Types; Setup → Flows |

**Run once:** Developer Console → Anonymous Apex: `ShopifyOrderSyncBatch.run();` (once the trigger is deployed, new records start a run by themselves; this is for the backlog)
**Schedule** (every 15 minutes, at :10, :25, :40, :55): `ShopifyOrderSyncBatch.scheduleEvery15Minutes();`
**Retry a Failed record:** fix the cause, then set its Processing Status back to **New**.

**Testing tip: release held points without waiting 7 days.** Anonymous Apex: `LoyaltyEngine.releasePending(new Set<Id>{ 'LOYALTY_TRANSACTION_ID' });`. This applies the same checks as the flow. To see the scheduled release still queued for a row: Setup → Time-Based Workflow.

**Testing with a period of 0:** set the metadata to 0. Points are then Active immediately; there are no Pending rows and the flow never runs. Every cancellation then behaves as "after the period" (points kept, plus the note).

### UAT staging data on 2026-12-15

| Financial Status | Cancelled | Processing Status | Records | Distinct orders |
|---|---|---|---|---|
| paid | false | New | 6,962 | 1,125 |
| paid | true | New | 96 | 46 |
| pending | false | New | 13,421 | 2,419 |
| voided | true | New | 1,298 | 542 |
| refunded | true | New | 8 | 4 |
| paid / pending / blank | — | Skipped (old test rows SO-0 to SO-9) | 10 | — |

Many orders appear under more than one status: pending first, then paid, so the distinct counts overlap. Not received so far: `authorized`, `expired`, `partially_paid`, `partially_refunded`, `unpaid`, or `refunded` without a cancellation.

---

## 6. Test plan

For each case, check four things:
- the **Staging Order** (Processing Status, Processing Error, Order lookup);
- the **Order** (Status, Payment Status, amounts, Order Products);
- the **Loyalty Transactions** of the Order;
- the **Loyalty Record** of the Account (Balance, Pending Points, Total Points Earned, Total Points Redeemed).

Cases marked *Real data* can be checked on orders already in staging. The others need a staging record created by hand. For those, copy a real record and change `Id__c`, the line `id`s (they must be unique across all Orders), `Financial_Status__c`, `Cancelled__c`, and `updated_at` inside `Additional_Properties__c`.

### 6.1 Creating Orders

| # | Case | Expected |
|---|---|---|
| T01 | `paid`, not cancelled, new order *(Real data)* | Processed. Order **Activated**, Payment Status `paid`, Channel Shopify, amounts ÷ 100, one Order Product per line with quantity > 0. Earn row **Pending**, Credit Date = today + 7. Loyalty Record: Pending Points up, Balance unchanged. Loyalty Processed At set. |
| T02 | `pending`, new order *(Real data)* | Processed. Order **Draft**, Payment Status `pending`, with lines and customer. No Loyalty Transaction. Spend and CLV unchanged. |
| T03 | `voided` + cancelled, new order *(Real data)* | Processed. Order **Cancelled**, Cancelled At = `Cancelled_At__c`, Cancel Reason filled, lines added. No Loyalty Transaction. |
| T04 | `paid` + cancelled, new order *(Real data, 46 orders)* | Processed. Order **Cancelled**. **No** Earn row at all; Loyalty Processed At empty. |
| T05 | `refunded` + cancelled, new order *(Real data, 4 orders)* | Processed. Order **Cancelled**, Payment Status `refunded`, Total Refunded Amount filled. No Loyalty Transaction. |
| T06 | `authorized` / `expired` / `partially_paid` / `unpaid` / `partially_refunded` / `refunded` (not cancelled), new order | Processed. Order **Draft** with that Payment Status. No loyalty. |
| T07 | Blank or unknown Financial Status | **Failed**: *"The order has no payment status…"* / *"The payment status "x" is not one of…"*. No Order. |

### 6.2 Which record counts

| # | Case | Expected |
|---|---|---|
| T08 | Same order: `pending` and later `paid`, both New, processed in one run *(Real data)* | The newest (`paid`) is Processed → Order **Activated**, points Pending. The older record is Skipped. Exactly one Order per Shopify Order Id. |
| T09 | Same order: `paid` then a newer `pending` in one run | The newest decides: Order **Draft**, Payment Status `pending`, no points. |
| T10 | A record older than (or same `updated_at` as) the existing Order | **Skipped**; the Order is unchanged. |
| T11 | Any record for an Order that is already Cancelled | **Skipped**; the Order is unchanged. |
| T12 | Run the batch twice | The second run finds no New records. No duplicate Orders, lines or Earn rows. |

### 6.3 Updating an existing Order

| # | Case | Expected |
|---|---|---|
| T13 | Draft (`pending`) → newer `paid` record | Order **Activated**, Payment Status `paid`. Earn row Pending (one only). |
| T14 | Draft (`pending`) → newer `unpaid` / `authorized` | Stays **Draft**; Payment Status updated; no loyalty. |
| T15 | Activated → newer `paid` record (fulfilment change, new address) | Stays Activated; Fulfillment Status and address updated. **No** second Earn row. |
| T16 | Activated → newer record with a line's quantity or price changed | Line updated. Bill Amount, Net Amount, spend and CLV all show the new amount. Pending points are recalculated; released points are not. |
| T17 | Activated → newer record with a line added or removed | Line added or deleted; Order ends **Activated**; no second Earn row. |
| T18 | Activated → `partially_refunded` | Stays Activated; Payment Status `partially_refunded`; Earn row unchanged (points kept). Order leaves Last 12 Month Spend and CLV (see K2). |

### 6.4 Cancellation and refund

| # | Case | Expected |
|---|---|---|
| T19 | Draft → cancelled record | Order **Cancelled**; nothing else (never earned). |
| T20 | Activated, **inside 7 days** → cancelled | Order **Cancelled**, Cancelled At, Cancel Reason. Earn row **Cancelled**, Remaining 0, reason "…within the cancellation period…". Balance unchanged. Pending Points down. Loyalty Reversed At set. Spend and CLV leave the order. Staging: Processed, no error. |
| T21 | Activated, **inside 7 days** → `refunded` (not cancelled) | Order stays **Activated**, Payment Status `refunded`. Earn row **Cancelled** with reason "…refunded…". Loyalty Reversed At set. |
| T22 | Activated, **after release** → cancelled (release first with `LoyaltyEngine.releasePending`) | Order **Cancelled**. Earn row stays **Active**; Balance keeps the points. Staging: **Processed** with the "Not an error: … NOT rolled back" note. |
| T23 | Activated, after release → `refunded` | As T22, with "refunded" in the note. |
| T24 | `refunded`, then later cancelled | Reversed once, on the refund. On the cancellation, Status becomes Cancelled and nothing else changes on the ledger. |
| T25 | Paid order whose Earn row is still Pending → Order cancelled **by hand** on the Order page | As T20. |
| T26 | Cancelled Order → try to set Status back to Draft or Activated by hand | Refused: *"A cancelled Order cannot be set back to another status."* |
| T27 | Order with points redeemed and a gift voucher (store bill, or values set by hand) → cancelled | A **Restored** lot with the redeemed points, valid 365 days; Total Points Redeemed down. Voucher back to **Active**. |

### 6.5 Release after the period

| # | Case | Expected |
|---|---|---|
| T28 | Pending row, order still valid, 7 days pass (or the release is triggered) | Row **Active**, Credit Date = release day, Expiry = release day + 365. Balance and Total Points Earned up by the points. Pending Points down. |
| T29 | Pending row, Order cancelled or refunded before release | Row is already Cancelled; the release does nothing. |
| T30 | Release called twice | Second call does nothing. |
| T31 | Held points used for redemption before release | Refused: the points are not counted as available. |
| T32 | Check the queued release | Setup → Time-Based Workflow lists the flow's action for the row, due 7 days after it was created. |

### 6.6 Customer

| # | Case | Expected |
|---|---|---|
| T33 | Customer already synced (Contact has the Shopify customer id) | Order on that Account and Contact; nothing new created. |
| T34 | New person (no match by id, phone or email) | New Account and Contact are created; the Order is on them. |
| T35 | Phone or email matches one existing Account | Order on that Account; that Account's Contact is linked, or a new Contact is added. The Account name is unchanged. |
| T36 | Phone on one Account, email on another | **Failed**: *"More than one Account matches this customer…"* |
| T37 | No phone and no email | **Failed**: *"No phone and no email…"* |

### 6.7 Products and lines

| # | Case | Expected |
|---|---|---|
| T38 | A line's product is not in Salesforce *(Real data: 15 lines have no product or variant id)* | **Failed**, naming the line, variant id and SKU. No Order, no customer created. |
| T39 | Product found by SKU only (variant id not matching) | Processed; the line uses the SKU's product. |
| T40 | A product with no Standard Price Book price | **Failed**: *"…has no price in the Standard Price Book…"* |
| T41 | A line with quantity 0 | No Order Product for it; the other lines are saved. |
| T42 | All lines quantity 0, or no lines | **Failed**: *"…cannot be saved without a product."* |
| T43 | Fix the cause of a Failed record and set it back to **New** | Processed on the next run. |

### 6.8 Amounts and figures

| # | Case | Expected |
|---|---|---|
| T44 | Any paid order | Bill Amount = Line Items Price + Shipping Price. Net Amount = Bill Amount − Total Discounts. Tax Price shown separately. Every value = staging ÷ 100. |
| T45 | Points for a Silver customer, Bill ₹2,145 | 40 points (2% = 42.9, down to a multiple of 10). |
| T46 | Last 12 Month Spend and CLV after a paid order | Both increase by Net Amount immediately. Draft orders do not count. |
| T47 | Order cancelled or refunded | Spend and CLV decrease by that order; tier recalculates. |

### 6.9 Real time and Order status by hand *(after deploying `manifest/staging-order-trigger/`)*

| # | Case | Expected |
|---|---|---|
| T48 | Shopify sends a new order (or insert a test record with a Shopify order id) | Within about a minute the staging record is Processed and the Order exists, without running anything by hand. Setup → Apex Jobs shows a `ShopifyOrderSyncBatch` job. |
| T49 | Shopify sends several updates of one order within seconds | One run (or a run per finished run); every record ends Processed or Skipped; exactly one Order; the newest status wins. |
| T50 | Set a Failed record back to New after fixing it | Processed within about a minute. |
| T51 | The ShreeHari agent opens a shopping session (record without Shopify order id) | No job starts; the record stays New. |
| T52 | On a Draft Order with products, set Payment Status to `paid` by hand | Order becomes **Activated**; Earn row Pending; Loyalty Processed At set. |
| T53 | On a Draft Order with Payment Status `pending`, set Status to Activated by hand | Refused with *"An Order can be Activated only when its Payment Status is paid…"* |
| T54 | Activated Order with Payment Status `partially_refunded`; Shopify sends a record that adds a line | Processed; line added; Order ends Activated (re-activation is allowed for an Order already processed as paid). |
| T55 | Cancel an Activated Order by hand | As T20 / T22. |

### Useful queries

```sql
-- Batch results
SELECT Processing_Status__c, COUNT(Id) FROM Staging_Order__c GROUP BY Processing_Status__c

-- Why records failed
SELECT Name, Id__c, Financial_Status__c, Processing_Error__c FROM Staging_Order__c
WHERE Processing_Status__c = 'Failed' ORDER BY Processed_At__c DESC

-- Shopify Orders by status
SELECT Status, Payment_Status__c, COUNT(Id) FROM Order WHERE Channel__c = 'Shopify'
GROUP BY Status, Payment_Status__c

-- Ledger of one order
SELECT Name, Transaction_Type__c, Status__c, Points_Earned__c, Remaining_Points__c,
       Credit_Date__c, Expiry_Date__c, Reason__c
FROM Loyalty_Transaction__c WHERE Order__c = 'ORDER_ID' ORDER BY CreatedDate

-- Pending points waiting for release
SELECT Name, Order__r.OrderReferenceNumber, Points_Earned__c, CreatedDate, Credit_Date__c
FROM Loyalty_Transaction__c WHERE Status__c = 'Pending' ORDER BY CreatedDate

-- Every paid order has exactly one Earn row (should return nothing)
SELECT Order__c, COUNT(Id) FROM Loyalty_Transaction__c
WHERE Transaction_Type__c = 'Earn' GROUP BY Order__c HAVING COUNT(Id) > 1

-- Cancellations after the period
SELECT Name, Order__c, Processing_Error__c FROM Staging_Order__c
WHERE Processing_Error__c LIKE 'Not an error%'
```

---

## 7. Known behaviours to be aware of

| # | Behaviour | Why it matters |
|---|---|---|
| K1 | The 7 days start when the batch processes the paid record, not at Shopify's payment time. | On the first run, all ~1,100 paid backlog orders are held for 7 days from that day, even if they were paid weeks ago. |
| K2 | `partially_refunded` keeps the points, but the whole order leaves Last 12 Month Spend and CLV, because only `paid` counts. | Tier may drop after a small part refund. Business decision needed if that is not wanted. |
| K3 | An Activated Order that later receives a non-paid status other than `refunded` (e.g. `pending`) stays Activated, keeps its points, and leaves spend and CLV. | Not seen in data so far. |
| K4 | A full refund leaves the Order **Activated** with Payment Status `refunded`; only a cancellation makes it Cancelled. | Reports on refunds must filter by Payment Status. |
| K5 | When an order's amount changes after it earned, only points still Pending are recalculated; released points stay. An order too small to earn any points when it was paid has no Earn row, so it earns none if its amount is raised later. | Rare; give the points by hand with Allot Loyalty Points if needed. |
| K6 | The period is set in two places: the metadata (decides whether points are held, and the Credit Date shown on the Pending row) and the flow's fixed 7-day offset (decides when the release really happens). | If the period changes, change both. Proposed fix (not built): make the flow run on the row's Credit Date + 0 days, so the metadata alone decides. |
| K7 | The release needs a Default Workflow User in Process Automation Settings. | Without it, Pending rows are never released. |
| K8 | The customer and Purchase Date are fixed when the Order is created. | A later record with a different customer does not move the Order. |
| K9 | Shopify Line Item Id is unique across all Orders. | Hand-made test records must use new line ids. |
| K10 | The ShreeHari agent writes shopping sessions to Staging Order as New records **without** a Shopify order id or line ids (53 in UAT today, created by the Guest User and ShreeHari Admin). The trigger starts nothing for them, but any batch run picks them up and marks them **Failed** (*"line_items[0] has no id…"*). The real paid order arrives separately from Shopify with its own id. | Decide whether the sync should skip these records (P6). |
| K11 | If two runs overlap and each holds a different record of the same **new** Shopify order, the second Order insert is refused (Shopify Order Id is unique) and that record is Failed. | Rare; set it back to New and it is applied as an update. |
| K12 | A Draft Order without products marked paid stays Draft (the platform cannot activate it) but still earns. | Only possible by hand; Shopify and store orders always have products. |

## 8. Open points

| # | Point | Owner |
|---|---|---|
| P1 | K2: should a part refund remove the order from spend and CLV? | Client |
| P2 | K6: make the flow use Credit Date so the period lives only in the metadata. | Decision pending |
| P3 | 15 staging lines have no product id and no variant id (products probably deleted in Shopify, e.g. SKU DBC1-1460). Their orders will fail. | Client / Shopify team |
| P4 | POS orders and store returns (phase 4). | Later |
| P5 | Are there Purchase Records or loyalty points in production today? (fresh start on Orders) | Client |
| P6 | K10: should the order sync skip the ShreeHari agent's shopping-session records (no Shopify order id) instead of marking them Failed? | Decision pending |
| P7 | `StagingOrderTrigger` and `ShreeHariOrderService` (agent work) exist in UAT but were not in this repo; the trigger is now in the repo with both calls. Production needs `ShreeHariOrderService` before the trigger can deploy. | Before production |

---

## 9. Decisions

| # | Decision | Date |
|---|---|---|
| D1 | Shopify orders are stored as standard Order and Order Product; Purchase Record and Purchase Line Item are retired, with no migration. | 2026-11-30 |
| D2 | Loading order: customers, then products, then orders. Every change in Shopify sends the full order again. | 2026-11-27 |
| D3 | Payment Status is a field; Order Status is Draft / Activated / Cancelled. | 2026-11-30, 2026-12-14 |
| D4 | Every payment status creates an Order at that status; the customer is found or created for every order; no Lead or Case from orders. | 2026-12-14 |
| D5 | Only `paid` activates the Order and earns points, once. | 2026-12-02, 2026-12-14 |
| D6 | A product not found fails the whole order. | 2026-11-30, confirmed 2026-12-14 |
| D7 | An order that arrives already cancelled is created as a Cancelled Order, for the customer's history. A Cancelled Order is final. | 2026-12-14 |
| D8 | A cancellation or a full refund rolls back whatever can be rolled back: Pending points, redeemed points, redeemed gift voucher. A part refund keeps the points. | 2026-12-14 |
| D9 | Earned points are held as Pending for a cancellation period of 7 days (custom metadata), from the paid date, for all channels. Expiry runs from the release date. | 2026-12-14 |
| D10 | A cancellation after the period keeps the released points, and Processing Error says so clearly. | 2026-12-14 |
| D11 | The release is done by a record-triggered flow on Loyalty Transaction with a scheduled path, calling the existing `LoyaltyEngine` action. No new Apex class. | 2026-12-14 |
| D12 | The amount breakdown is stored on the Order: Line Items Price, Total Discounts, Tax, Shipping, Total Duties. | 2026-12-14 |

## 10. Change log

| Date | Change |
|---|---|
| 2026-11-24 to 2026-11-30 | Design drafted and agreed: Order as the single record of a purchase. |
| 2026-12-02 | Phases 1 to 3 deployed to UAT: Order fields, loyalty moved to Order (`OrderTrigger`), `ShopifyOrderSyncBatch`. At that time only paid and partly paid orders became Orders, and others raised a Lead or Case. |
| 2026-12-03 | Cancellation built (not deployed): earned points taken back in full. Replaced on 2026-12-14. |
| 2026-12-14 | Client decision: every status is an Order; no Lead or Case. Cancellation period of 7 days; cancellation and full refund roll back what can be rolled back. Line Items Price and Total Duties added. **Deployed to UAT** (0Afh2000000HNY6CAO, 23 components, 169 tests, 0 failures) together with the New Order flow (0Afh2000000HNjOCAW). |
| 2026-12-15 | Document rewritten to describe only the current behaviour, with the test plan, known behaviours and the UAT staging snapshot. |
| 2026-12-15 | Built, not deployed (`manifest/staging-order-trigger/`): real-time processing through the existing `StagingOrderTrigger` (section 2.5); Order Status kept in step with Payment Status - validation rule `Activate_Only_When_Paid`, and a Draft Order marked paid is Activated (user's decision). |
| 2026-12-15 | **Deployed to UAT** (quick deploy 0Afh2000000HXNmCAO of validation 0Afh2000000HV4ECAW: 6 components, 229 tests, 0 failures). Live: `StagingOrderTrigger` starts the sync on every new Shopify staging record; rule `Activate_Only_When_Paid` active. |
| 2026-12-16 | **Deployed to UAT** (0Afh2000000HivtCAC, `manifest/order-net-amount-sync/`): finding F3 fixed. Net Amount follows the bill after payment, Spend is a total of Net Amount in the trigger as in the nightly batch, Pending points follow, and the redemption is locked once paid (user's decisions). |

### Components for production (`manifest/order-cancellation/package.xml`)

| Type | Name |
|---|---|
| Apex | `ShopifyOrderSyncBatch`, `OrderTriggerHandler`, `LoyaltyEngine`, `GiftVoucherRedemption`, `ShreeHariTrailingSpendBatch` |
| Apex tests | `ShopifyOrderSyncBatchTest`, `OrderCancellationTest` |
| Order fields | `Cancel_Reason__c`, `Cancelled_At__c`, `Loyalty_Reversed_At__c`, `Line_Items_Subtotal_Price__c`, `Total_Duties__c` |
| Loyalty fields | `Loyalty_Record__c.Pending_Points__c`; `Loyalty_Transaction__c.Status__c` (+ Pending, Cancelled), `Transaction_Type__c` (+ Restored) |
| Order Status | value **Cancelled** (StandardValueSet OrderStatus) |
| Custom metadata | `Loyalty_General_Setting__mdt` with field `Cancellation_Period_Days__c`, record `Default` = 7 |
| Flow | `Loyalty_Transaction_Release_Pending_Points` (and `New_Order` from `manifest/new-order-flow/`) |
| Layouts | Order Layout, Loyalty Record Layout |
| Permission set | `ShreeHari_CRM_User` |

Deploy with `RunSpecifiedTests`: ShopifyOrderSyncBatchTest, OrderCancellationTest, OrderTriggerHandlerTest, LoyaltyEngineTest, GiftVoucherRedemptionTest, ShreeHariTrailingSpendBatchTest, LoyaltyPointsExpiryBatchTest, LeadConversionTransactionServiceTest.

After deploying:
- Set the Default Workflow User.
- Grant field access where needed.
- Sync products.
- Run the order batch once, check it, then schedule it.
