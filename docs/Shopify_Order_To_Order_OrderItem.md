# Shopify Order → Order and Order Products

How a Shopify order received by Salesforce becomes an Order with its Order Products, and how loyalty moves from Purchase Record to Order.

| | |
|---|---|
| Source | Staging Order (`Staging_Order__c`), filled by the order API `POST /shreehari/v1/orders` |
| Result | Order + Order Product (`OrderItem`). Loyalty points, Last 12 Month Spend, tier and CLV are calculated from Orders. |
| Processed by | Apex batch `ShopifyOrderSyncBatch` |
| Last updated | 2026-12-02 |
| State | **Phases 1, 2 and 3 deployed to UAT** (phases 1+2: 0Afh2000000FW61CAG; phase 3: 0Afh2000000FbGzCAK, 61 tests; admin field grants 0Afh2000000FWArCAO and 0Afh2000000FbIbCAK). SO-0 to SO-9 skipped by name; ~4,250 real staging orders wait as New. **No job is scheduled yet** - the batches run only when started by hand. Phases 4 and 5 not built. |

Related documents: [Customer](Shopify_Customer_To_Account_Contact.md), [Product](Shopify_Product_To_Product2_PriceBook.md).

**How to read the Status column:** *Agreed* is a decision taken. *Assumed* is how it will be built unless changed. *Later* is out of this phase.

---

## 1. The design in short

1. Order and Order Product are the only record of a purchase. Purchase Record and Purchase Line Item are retired.
2. A Shopify order is created in Salesforce only when it is **paid** or **partially paid**. Such an order always has a customer and its products.
3. Payment is kept in its own field, **Payment Status**. Order Status stays Draft / Activated.
4. Loyalty points are earned **once, when the order is fully paid**, on the order's **total price**.
5. Existing Purchase Records are not migrated. Orders start fresh.

```
   Shopify
      │  POST /shreehari/v1/orders   (JSON array, 1 to 100 orders)
      ▼
  Staging Order (New)
      │  ShopifyOrderSyncBatch
      │   • skip unless paid / partially_paid
      │   • find customer → Account + Contact
      │   • find each product by variant id, then SKU
      ▼
  ORDER (Activated) + ORDER PRODUCTS
      │  OrderTrigger → OrderTriggerHandler
      │  when Payment Status becomes "paid" and Loyalty Processed At is empty
      ▼
  Gift voucher redemption · Loyalty points · Last 12 Month Spend, tier, CLV
```

---

## 2. Decisions and assumptions

### 2.1 Decisions taken

| # | Decision | Date |
|---|---|---|
| A1 | Shopify orders are stored as standard Order and Order Product. | 2026-11-25 |
| A2 | Loading order is customers, then products, then orders. | 2026-11-24 |
| A3 | Every change to an order sends the full order again (confirmed by the Shopify team). The same order arrives several times with different statuses. | 2026-11-27 |
| A4 | Products and variants are always sent with a SKU; a paid order always has a customer (confirmed by the Shopify team). | 2026-11-27 |
| A5 | The staging orders already in UAT are skipped: their products have no SKU. | 2026-11-27 |
| A6 | Order and Order Product are the single source of truth for purchases. Purchase Record and Purchase Line Item are no longer used. | 2026-11-30 |
| A7 | Only orders with payment status `paid` or `partially_paid` are processed. | 2026-11-30 |
| A8 | Payment status is a field on the Order, not an Order Status value. | 2026-11-30 |
| A9 | The loyalty logic moves from Purchase Record to Order. | 2026-11-30 |
| A10 | Existing Purchase Records and Purchase Line Items are not migrated. Fresh start. | 2026-11-30 |
| A11 | Loyalty points are earned only when the order is fully paid. A partly paid order earns nothing until then. | 2026-11-30 |
| A12 | Points are earned on the order's total price. | 2026-11-30 |
| A13 | Refunds and cancellations are not handled in this phase. | 2026-11-30 |
| A14 | An order line whose product is not found in Salesforce fails the whole order. | 2026-11-30 |
| A15 | POS orders are not part of this phase. POS will later send a similar order structure. | 2026-11-30 |
| A16 | The managed package `HIC_ShopifySync` and its fields on Order are not used. | 2026-11-17 |

### 2.1a Decisions taken during the phase 1 build (2026-12-01)

| # | Decision | Date |
|---|---|---|
| A17 | Lead conversion saves the bill as an Activated Order with one Order Product per product picked, instead of a Purchase Record with Purchase Line Items. Deployed together with phase 2, so conversions never lose loyalty. | 2026-12-01 |
| A18 | At least one product is required to convert a Lead (an Order cannot be activated without a product). | 2026-12-01 |
| A19 | The Unit Price of a converted line comes from the product's Standard Price Book entry. The SKU Searcher offers only products that came from Shopify (they carry a Shopify Product Id and always have a price); a product without a price fails the conversion with a clear message. | 2026-12-01 |
| A20 | Order Settings are left as they are. No negative quantity. | 2026-12-01 |
| A21 | Payment status is kept in the new Payment Status field; Order Status keeps only Draft and Activated. No partially_paid Order Status value. | 2026-11-30 |

### 2.1b Choices made during the phase 3 build (2026-12-02, reported, not yet confirmed)

| # | Choice |
|---|---|
| B1 | A Skipped row carries no text in Processing Error; the status and Processed At tell the story. |
| B2 | Product fallback by SKU: the unique Product SKU field first; then Product Code only when exactly one product carries it - two products sharing a code fail the order naming the SKU. |
| B3 | Line price: `final_price` ÷ 100; `price` when it is missing; an unpriced line is saved at ₹0. Line tax is the sum of the line's tax lines. |
| B4 | A line whose product changed on a later push is replaced (deleted and recreated), because a saved line's price book entry cannot change. |
| B5 | The Order's owner is the user the batch runs as. |
| B6 | Payment Gateway holds the distinct gateway names of `transactions`; Discount Codes holds only `discount_code` titles, not automatic discounts. |
| B7 | Against an existing Order, a row without `updated_at` is applied (nothing to compare); the Shopify team is asked to always send it (SH-8). |
| B8 | The schedule runs at :10, :25, :40 and :55, after the customer (:00) and product (:05) jobs. |

### 2.1c Decisions taken on 2026-12-02 (review of the batch)

| # | Decision | Date |
|---|---|---|
| A22 | A paid or partly paid order whose customer is not in Salesforce does not fail: the Account and Contact are created and the Order lands on them - a new customer may buy before ever being sent as a customer record. A partial match is completed the same way: an Account without the person gets a Contact; a Contact without an Account gets one. | 2026-12-02 |
| A23 | An order with payment status `pending`, `authorized`, `unpaid`, `expired` or `voided` is not ignored: an enquiry Case is raised for an existing customer, a Lead for a new person - exactly as the abandoned checkout API does. `refunded`, `partially_refunded` and cancelled orders stay Skipped (A13). | 2026-12-02 |
| A24 | A product that is not found still fails the whole order; nothing is saved for it (A14 confirmed). | 2026-12-02 |
| A25 | A partly paid order (an advance) is created in **Draft** with its products and earns nothing. The fully paid push **Activates** it, and that is when its loyalty is earned. Only a fully paid order is a completed, Activated sale. An Activated Order is never stepped back by a later record - only the refund phase will undo sales. | 2026-12-02 |

### 2.1e Cancellation (decided 2026-12-03)

| # | Decision | Date |
|---|---|---|
| A26 | A cancelled Shopify order is no longer skipped: the existing Order is set to **Cancelled** (new Order Status value, Activated category) with Cancelled At, Cancel Reason and the payment status sent. An order cancelled before it reached Salesforce is skipped. A cancelled Order is final: later records are skipped and it cannot be set back to another status. | 2026-12-03 |
| A27 | The reversal lives in `OrderTrigger`, so a Shopify cancellation, a cancellation by hand on the Order page and later POS behave the same. All or nothing, once (Loyalty Reversed At). | 2026-12-03 |
| A28 | Points earned on a cancelled order are taken back **in full**: its own lot first, then the part already spent from the household's other usable points, oldest first; the balance never goes below 0 and any shortfall is written off and stated on the ledger. The own lot becomes **Cancelled** (not Expired, so expiry reports stay true); an already Expired lot stays Expired. | 2026-12-03 |
| A29 | Points the cancelled order **redeemed** are given back as a new Restored lot valid 365 days; the **gift voucher** it redeemed goes back to Active (Expired when past its date). | 2026-12-03 |
| A30 | Last 12 Month Spend, CLV (real time and nightly) leave cancelled orders out; tier follows. Points of later bills are not recalculated (S11). | 2026-12-03 |

### 2.1f Every payment status is an Order (decided with the client, 2026-12-14)

| # | Decision | Date |
|---|---|---|
| A31 | Every Shopify order becomes an Order, whatever its payment status (`authorized`, `expired`, `paid`, `partially_paid`, `partially_refunded`, `pending`, `refunded`, `unpaid`, `voided`). The Shopify status is kept in **Payment Status** and follows every later push; Order Status stays Draft / Activated / Cancelled. The customer is found or created for every order. Only `paid` Activates the Order and earns loyalty. **No Lead and no enquiry Case is raised from an order.** Replaces A23, B10 and B11, and the Skipped part of A13 and S1. | 2026-12-14 |
| A32 | An order cancelled before it reached Salesforce is created as a **Cancelled** Order, so the customer's history is complete. It never earns. Replaces the "skipped" sentence of A26. | 2026-12-14 |
| A33 | Reversal is "roll back whatever we can": a cancellation, and a full refund (Payment Status `refunded`) without a cancellation, both reverse the loyalty as in A27 to A30. A shortfall is written off (A28). A part refund (`partially_refunded`) keeps its points; only the payment status changes. | 2026-12-14 |
| A34 | A product that is not found still fails the whole order, for every status (A24 confirmed again). | 2026-12-14 |

Choices made while building A31 to A33:

| # | Choice |
|---|---|
| B13 | An order that arrives paid and cancelled at once must not earn points only to lose them. The Order carries Cancelled At from its first save, and `OrderTrigger` never earns on an Order that carries Cancelled At. |
| B14 | A full refund keeps the Order's Status (Activated); the ledger row says "refunded" instead of "cancelled". An order refunded and later cancelled is reversed once, on the refund. |
| B15 | A gift voucher is reopened only when no other standing bill has redeemed it since (a voucher set back to Active by hand and used again stays Redeemed). |
| B16 | A record with no payment status is Failed with the reason (it was Skipped before). |
| B17 | Cancelling an existing Order also brings Total Refunded Amount up to date. |

### 2.1g Cancellation period (decided 2026-12-14)

Taking back points a customer has already spent is a business loss that cannot be recovered, so it must not arise. Replaces A28.

| # | Decision | Date |
|---|---|---|
| A35 | Points earned on a paid order are **held** for a cancellation period of 7 days: the Earn row is saved as **Pending**, outside the balance and not redeemable, and is released into the balance when the period has passed. All channels. The period counts from the day the Order became paid; the 365-day expiry runs from the release date. | 2026-12-14 |
| A36 | The period is the custom metadata Loyalty General Setting "Default", Cancellation Period Days = 7. The release is timed by a record-triggered flow on Loyalty Transaction with a scheduled path fixed at 7 days after Created Date. The two are kept equal by hand. | 2026-12-14 |
| A37 | An order cancelled or fully refunded **inside** the period only has its Pending row cancelled. One cancelled or refunded **after** the period keeps its released points: nothing is taken back, and the staging record's Processing Error says so (the record still ends Processed). Points and the gift voucher the order redeemed are given back in both cases. | 2026-12-14 |
| A38 | No new Apex class: the flow calls the existing Allot Loyalty Points action of `LoyaltyEngine` with the row to release. | 2026-12-14 |

Choices made while building A35 to A38:

| # | Choice |
|---|---|
| B18 | The release runs in Apex (`LoyaltyEngine.releasePending`) with the Loyalty Record locked, and checks again that the order is not Cancelled or refunded. A row no longer Pending is left alone, so a repeated call does nothing. |
| B19 | Pending Points on the Loyalty Record is a roll-up of the Pending rows, shown on the layout. |
| B20 | Points released today cannot pay for a bill dated earlier (Credit Date = release date), by the existing rule that a lot is usable from its Credit Date. |
| B21 | Last Transaction Date moves when the points are released, not when they are held. |
| B22 | Apex tests do not read the org's setting: they earn at once unless the test sets the period. The scheduled path itself cannot run in an Apex test; it is to be checked in UAT. |

The full processing reference, kept current with the code, is [ShopifyOrderSyncBatch_Processing.md](ShopifyOrderSyncBatch_Processing.md).

### 2.1d Choices made while building A22 and A23 (reported, not yet confirmed)

| # | Choice |
|---|---|
| B9 | Customer resolution for an order is one public entry into the customer rules (`ShopifyCustomerSyncBatch.customerForOrder`), so orders and customer records match and create by the same logic, naming and owner. The one difference: an order only adds what is missing - it never renames an Account, never overwrites a Contact, and never touches Email Opt In on an existing Account, because an order says less about the person than a customer record does. A phone and email on two different Accounts still fails the order, with the customer-rule message naming both. |
| B10 | The follow-up for an unpaid order is raised once per Shopify order: the Lead or Case is stored on the staging row (new Lead and Case lookups on Staging Order), and a later row of the same order is Skipped. It is also skipped when the Order already exists (the sale already happened) or when an open Lead already carries the person's phone or email. The Lead takes the customer's name (no name: the phone names it, as the abandoned checkout does), the billing address, and a description naming the order, its payment status and its product titles. |
| B11 | An unpaid order with no phone and no email is Failed - no one can be followed up - with the reason on the row. |
| B12 | Scope back to 10 records per execution: each record can now create a customer or a Lead/Case on top of the Order, its lines and the loyalty trigger work, and even 50 plain new Orders alone would breach the 150-DML limit of one execution. |

### 2.2 Assumptions

How it will be built unless changed.

| # | Assumption |
|---|---|
| S1 | Replaced by A31 and A33 (2026-12-14): a `refunded` or `partially_refunded` order is created or updated like any other; a full refund reverses the loyalty. A cancelled order is handled by A26-A30 and A32. |
| S2 | The Order is saved as Draft, its lines are added, then it is Activated when fully paid; a partly paid order stays in Draft (A25). Record type is "Order". |
| S3 | The customer is looked up by Shopify customer id on the Contact, then by the order's phone and email with the customer matching rules. One that is not found, or only found in part, is created or completed by the same rules (A22, B9). Only a phone and email on two different Accounts still fails the order. |
| S4 | A product is looked up by Shopify variant id, then by SKU. |
| S5 | Unit Price of a line is the line's `final_price` ÷ 100 (the price after line discounts). Quantity is the line's `quantity`. |
| S6 | Bill Amount and Net Amount are `total_price` ÷ 100. No voucher and no points redeemed are read from a Shopify order. |
| S7 | Order Start Date is the date of `created_at` in India time. Purchase Date keeps the date and time. |
| S8 | When several staging rows for one order wait in the same run, the newest row decides (by `updated_at`, then by when it was received); the others are Skipped as superseded. The Order is created at the status of that newest row - an older paid row never earns for a sale Shopify has already undone. A row without `updated_at` loses to one that carries it. |
| S9 | A row older than what is already on the Order (by `updated_at`) is Skipped. |
| S10 | When a later payload changes the lines, the Order Products are updated, added or removed by Shopify line id. |
| S11 | When the total of an order changes after its points were earned, the points are not recalculated. |
| S12 | Staging holds amounts in paise exactly as Shopify sent them. The division by 100 happens in one place only: inside `ShopifyOrderSyncBatch`, when a staging order becomes an Order with its Order Products. Every amount on the Order itself is in rupees, and the loyalty, voucher, spend and CLV logic reads those rupee fields without converting anything. |
| S13 | A failure writes the reason to Processing Error on the staging row; nothing is left half created. Setting the row back to New retries it. |

---

## 3. What happens to each payload

| ID | Payload arrives as | Order in Salesforce | Loyalty | Status |
|---|---|---|---|---|
| O-01 | `pending`, `unpaid`, `authorized`, `voided`, `expired`, order not yet in Salesforce | Created in **Draft** on its customer (found or created) with its products. Payment Status as sent. No Lead, no Case. | Nothing | Agreed (A31) |
| O-02 | `partially_paid`, order not yet in Salesforce | Created in **Draft** with its products. Payment Status = partially_paid. A later partly paid push updates it; it stays Draft. | Nothing yet | Agreed (A25) |
| O-03 | `paid`, order not yet in Salesforce | Created and Activated. Payment Status = paid. | Points earned once | Agreed |
| O-04 | `paid`, order already in Salesforce as partially_paid | Updated and **Activated**. Payment Status = paid. | Points earned once | Agreed (A25) |
| O-05 | Same order again, still `paid` (fulfilment change, edit) | Updated: statuses, addresses, amounts, lines. | Nothing; already earned | Assumed |
| O-06 | `refunded` (not cancelled), Order in Salesforce | Updated; Payment Status = refunded; Status unchanged. | Reversed as for a cancellation, once | Agreed (A33) |
| O-06c | `partially_refunded` (not cancelled), Order in Salesforce | Updated; Payment Status = partially_refunded. | Points kept | Agreed (A33) |
| O-06d | `refunded` or `partially_refunded`, order not yet in Salesforce | Created in **Draft**. | Nothing | Agreed (A31) |
| O-06a | `cancelled` true, Order in Salesforce | Order set to Cancelled (Cancelled At, Cancel Reason, payment status). Final. | Earned points taken back in full, redeemed points and voucher given back, spend and CLV leave it out | Agreed (A26-A30) |
| O-06b | `cancelled` true, Order not in Salesforce | Created as a **Cancelled** Order on its customer, with its products. | Never earns | Agreed (A32) |
| O-06e | Any status other than `paid`, Order already in Salesforce | Updated; Payment Status as sent. Draft stays Draft, Activated stays Activated. | Nothing new | Agreed (A31) |
| O-07 | Customer not found, or found in part | The Account and Contact are created or completed by the customer rules, and the Order lands on them. Failed only when the phone and email sit on two different Accounts, or the order has neither a name nor contact details. | Points earned as usual | Agreed (A22) |
| O-08 | A line's product not found | Failed: the reason names the line, its variant id and SKU. | – | Agreed |
| O-09 | Order has no lines | Failed: an Order cannot be activated without products. | – | Assumed |
| O-10 | Salesforce refuses a value | Failed with Salesforce's reason. Nothing is left half created. | – | Assumed |
| O-11 | Existing test rows SO-0 to SO-9 | Skipped once, before the first run. | – | Agreed |

---

## 4. Loyalty on Order

| Today (Purchase Record) | After (Order) |
|---|---|
| `TransactionRecordTrigger`, on insert | `OrderTrigger`, when Payment Status becomes `paid` and Loyalty Processed At is empty |
| `LoyaltyEngine` reads Account, Net Amount, Points Redeemed, Purchase Date from the bill | Reads the same values from the Order |
| `GiftVoucherRedemption` reads the voucher fields of the bill | Reads the same fields on the Order |
| Last 12 Month Spend = sum of bill Amount in the last 365 days | Sum of Order Bill Amount, for Orders with Payment Status `paid`, by Purchase Date |
| Nightly `ShreeHariTrailingSpendBatch` over bills | Over Orders |
| CLV = roll-up of bill Net Amount on the Account | Maintained by the same code as Last 12 Month Spend (a roll-up over Orders is not expected to be available) |
| Loyalty Transaction → Purchase Record | Loyalty Transaction → Order |

Loyalty Processed At is stamped when points are earned, so an order sent again never earns twice.

---

## 5. Fields

### Order

| Field | Value | Standard or new |
|---|---|---|
| Account, Bill To Contact | The customer | Standard |
| Order Name, Order Reference Number | `name` (`#1003`) | Standard |
| Order Start Date | date of `created_at` | Standard |
| Billing Address, Shipping Address | `billing_address`, `shipping_address` | Standard |
| Description | `note` | Standard |
| Price Book | Standard Price Book | Standard |
| Status | Draft, then Activated | Standard |
| Shopify Order Id (unique) | `id` | New |
| Channel | Shopify (POS and Store later) | New |
| Payment Status | `financial_status` | New |
| Fulfillment Status | `fulfillment_status` | New |
| Purchase Date | `created_at`, date and time | New |
| Shopify Updated At | `updated_at` | New |
| Bill Amount | `total_price` ÷ 100 | New |
| Net Amount | Bill Amount − Voucher Discount − Points Redeemed | New |
| Subtotal, Total Discounts, Tax, Shipping | the matching amounts ÷ 100 | New |
| Discount Codes, Payment Gateway, Confirmation Number, Pickup In Store | from the payload | New |
| Loyalty Processed At | set when points are earned | New |
| Points Redeemed, Redeem Points | for store bills (phase 4) | New |
| Gift Voucher, Voucher Code, Voucher Discount, Offer Type, Face Value, Discount %, Redemption Channel, Redeem Gift Voucher | for store bills (phase 4) | New |
| Store, Payment Mode, Metal Type, Bill Number | for store and POS bills (phase 4) | New |

### Order Product

| Field | Value | Standard or new |
|---|---|---|
| Product, Price Book Entry | found by variant id, then SKU | Standard |
| Quantity, Unit Price | `quantity`, `final_price` ÷ 100 | Standard |
| Line Description | line `title` | Standard |
| Shopify Line Item Id (unique) | line `id` | New |
| SKU, Variant Title | line `sku`, `variant_title` | New |
| Line Discount, Line Tax | from the line ÷ 100 | New |

### Other

| Object | Field |
|---|---|
| Loyalty Transaction | Order (lookup) |
| Staging Order | Order (lookup), Processed At; Processing Status gets the value **Skipped** |

---

## 5a. Built in phase 1 (2026-12-01, not deployed)

| Type | Name |
|---|---|
| Order fields (33) | `Shopify_Order_Id__c` (unique), `Channel__c`, `Payment_Status__c`, `Fulfillment_Status__c`, `Purchase_Date__c`, `Shopify_Updated_At__c`, `Bill_Amount__c`, `Net_Amount__c`, `Subtotal_Price__c`, `Total_Discounts__c`, `Tax_Price__c`, `Shipping_Price__c`, `Total_Refunded_Amount__c`, `Discount_Codes__c`, `Payment_Gateway__c`, `Confirmation_Number__c`, `Pickup_In_Store__c`, `Loyalty_Processed_At__c`, `Bill_Number__c` (unique), `POS_Reference_ID__c`, `Points_Redeemed__c`, `Redeem_Points__c`, `Gift_Voucher__c`, `Voucher_Code__c`, `Voucher_Discount__c`, `Voucher_Offer_Type__c`, `Voucher_Face_Value__c`, `Voucher_Discount_Percentage__c`, `Voucher_Redemption_Channel__c`, `Redeem_Gift_Voucher__c`, `Store__c`, `Payment_Mode__c`, `Metal_Type__c` |
| Order validation rule | `No_Future_Purchase_Date` (same rule as the Purchase Record it replaces) |
| Order Product fields (5) | `Shopify_Line_Item_Id__c` (unique), `SKU__c`, `Variant_Title__c`, `Line_Discount__c`, `Line_Tax__c` |
| Staging Order | `Order__c`, `Processed_At__c`, Processing Status value **Skipped** |
| Layouts | Order Layout (Bill, Loyalty and Voucher, Shopify sections), Order Product Layout, Staging Order Layout |
| Lead conversion | `LeadConversionTransactionService` saves the bill as an Activated Order with Order Products priced from the Standard Price Book; Convert Lead flow builds Order Products and requires at least one; `SkuSearchController` offers only Shopify products |
| Tests | `LeadConversionTransactionServiceTest` rewritten against Order (+3 new tests), `SkuSearchControllerTest` (+1) |

**Deployment note.** The fields, layouts and Skipped status can go to UAT at any time. The conversion change (`LeadConversionTransactionService`, `Convert_Lead` flow, `SkuSearchController`) must go together with phase 2: until the Order trigger exists, a converted bill would earn no points and redeem no voucher. The record type on converted Orders is found by developer name `Order_Record` at run time; in UAT it comes from the HIC_ShopifySync package, and nothing breaks where none exists.

## 5b. Built in phase 2 (2026-12-02, not deployed)

The Purchase Record logic, moved to Order. Rules, figures and error messages are byte-identical to what runs in UAT today; only the source object changed.

| Type | Name |
|---|---|
| New | `OrderTrigger`, `OrderTriggerHandler`: when an Order becomes **paid** (inserted paid, or updated to paid) and Loyalty Processed At is empty, it gets exactly what a bill got - figure checks and Net Amount, voucher check and redemption, loyalty points, Last 12 Month Spend and CLV - and is then stamped so it can never earn twice. The two spend figures then behave like the roll-up they replace: an edit that moves a sale's sums (amounts, date, household, payment status), a delete or an undelete recalculates Last 12 Month Spend and CLV in the same transaction. Points are never recalculated (S11). Every other save passes through untouched. |
| Moved | `LoyaltyEngine` (ledger rows now link `Loyalty_Transaction__c.Order__c`), `GiftVoucherRedemption`, `ShreeHariTrailingSpendBatch` (paid Orders; Last 12 Month Spend only - its one nightly duty is ageing bills out of the 365-day window, which no record change announces; CLV never ages, so the trigger owns it entirely in real time) |
| Replaced | `Account.CLV__c`: the roll-up over Purchase Records is deleted and recreated as a plain Currency field with the same name and place, rebuilt from paid Orders (one deploy, pre-destructive step in `manifest/orders-phase-1-2/`) |
| Retired | `TransactionTriggerHandler` now refuses any new Purchase Record: "Purchase Records are retired: record the sale as an Order with its Order Products." The New Purchase screen will show this until phase 4 moves it. |
| Fields | `Loyalty_Transaction__c.Order__c` |
| Layouts | Account (resynced), Loyalty Transaction (+ Order) |
| Permission set | `ShreeHari_CRM_User`: Order and Order Product access, the new fields, the Orders tab |
| Tests | `OrderTriggerHandlerTest` (new); `LoyaltyEngineTest`, `GiftVoucherRedemptionTest`, `ShreeHariTrailingSpendBatchTest`, `TransactionTriggerHandlerTest` rewritten against Orders; the conversion test's loyalty assertions switched back on. 114 tests in all. |

**Known behaviour kept on purpose** (same as today): the trigger-time spend recalc sums Bill Amount while the nightly batch sums Net Amount, so a bill with voucher or points shifts the figure slightly overnight. **Small cosmetic change:** a customer with no purchases shows a blank CLV instead of 0.

## 5c. Built in phase 3 (deployed to UAT 2026-12-02, deploy 0Afh2000000FbGzCAK)

| Type | Name |
|---|---|
| Apex class | `ShopifyOrderSyncBatch` (batch and schedulable) |
| Apex test | `ShopifyOrderSyncBatchTest` (27 tests) |
| Changed | `ShopifyCustomerSyncBatch`: its phone-matching form and address writer are public, and a new public `customerForOrder` finds, completes or creates an order's customer by the customer rules (A22, B9). The customer-record path itself is unchanged. |
| Field | `Staging_Order__c.Lead__c` - the follow-up Lead of an unpaid order (B10) |
| Field | `Staging_Order__c.Case__c` - the enquiry Case of an unpaid order from an existing customer (B10) |
| Layout | Staging Order Layout: Lead and Case shown next to Order |
| Manifest | `manifest/shopify-order-sync/` (phase 3 alone, once phases 1+2 are in UAT) |

At deploy time, the two new staging fields need the same one-off admin field grant the other staging fields got (they carry no field-level security when they arrive by metadata deploy).

**Running it**

- Once, by hand: `ShopifyOrderSyncBatch.run();`
- Every 15 minutes: `ShopifyOrderSyncBatch.scheduleEvery15Minutes();` (four jobs named "Shopify Order Sync", at :10, :25, :40 and :55).

**Before the first run:** set the pre-launch test rows SO-0 to SO-9 to Skipped (decision A5, their products have no SKU). By name only - staging already holds thousands of real orders pushed since 2026-11-30, and they must stay New:

```apex
List<String> names = new List<String>{ 'SO-0','SO-1','SO-2','SO-3','SO-4','SO-5','SO-6','SO-7','SO-8','SO-9' };
List<Staging_Order__c> old = [SELECT Id FROM Staging_Order__c WHERE Name IN :names AND Processing_Status__c = 'New'];
for (Staging_Order__c row : old) { row.Processing_Status__c = 'Skipped'; row.Processed_At__c = System.now(); }
update old;
```

Done on 2026-12-02, right after the deploy: exactly 10 rows skipped.

## 5d. Built for cancellation (2026-12-03, not deployed)

| Type | Name | Change |
|---|---|---|
| Order Status value | Cancelled | New, Activated category |
| Field | `Order.Cancelled_At__c` | New, date/time |
| Field | `Order.Cancel_Reason__c` | New picklist, Shopify's six values (customer, declined, fraud, inventory, staff, other) |
| Field | `Order.Loyalty_Reversed_At__c` | New, date/time stamp |
| Picklist value | `Loyalty_Transaction__c.Transaction_Type__c` | + Restored, + Cancelled |
| Picklist value | `Loyalty_Transaction__c.Status__c` | + Cancelled |
| Apex | `LoyaltyEngine` | New `reverseCancelled`; Restored joins the lot types (spendable, expires through the existing expiry job) |
| Apex | `GiftVoucherRedemption` | New `reopenVouchers` |
| Apex | `OrderTriggerHandler` | Reversal on becoming Cancelled, Cancelled At stamped, reopen refused, cancelled orders never earn, spend and CLV leave them out |
| Apex | `ShreeHariTrailingSpendBatch` | Nightly window leaves cancelled orders out |
| Apex | `ShopifyOrderSyncBatch` | Cancelled branch (`cancelOrder`); a Cancelled Order is final |
| Apex test | `OrderCancellationTest` | New, 12 tests |
| Apex test | `ShopifyOrderSyncBatchTest` | + 4 cancellation tests (31 in all) |
| Layout | Order Layout | Cancel Reason and Cancelled At beside Status; Loyalty Reversed At beside Loyalty Processed At |
| Permission set | `ShreeHari_CRM_User` | Read on the three new fields; edit on Cancel Reason |
| Manifest | `manifest/order-cancellation/package.xml` | All of the above |

Validated check-only against UAT: 15 components, 189 tests across 9 suites, 0 failures (`0Afh2000000FhXhCAK`). At deploy: the one-off admin field grant for the three new Order fields, and the tests listed in the manifest's change-log entry.

## 6. Build sequence

| Phase | What | Done when |
|---|---|---|
| 1. Foundation | Order and Order Product fields, page layouts, "Skipped" staging status | Fields are on the layouts in UAT |
| 2. Loyalty on Order | `OrderTrigger`, `OrderTriggerHandler`; `LoyaltyEngine`, `GiftVoucherRedemption`, spend and CLV read Order; Loyalty Transaction linked to Order | All loyalty tests pass against Orders |
| 3. Shopify orders | `ShopifyOrderSyncBatch` with the rules of section 3 | Paid and partly paid orders become Orders and earn points in UAT |
| 4. Store entry points | New Purchase screen and lead conversion create Orders; POS through the order API | A store sale and an online sale look the same on the Account |
| 5. Retire | Purchase Record and Purchase Line Item removed from the app; old trigger and classes removed | Nothing references the old objects |

---

## 7. Open points

| # | Point | Needed for |
|---|---|---|
| P1 | Are there Purchase Records or loyalty points in production today? A fresh start leaves such points without a visible source. | Phase 5 |
| P2 | Refunds and cancellations: what happens to the Order and to the points. | Later phase |
| P3 | POS: how a POS order is told apart from a Shopify order, and which fields carry the store and bill number. | Phase 4 |
| P4 | Returns from the store: negative order or refund on the original order. Negative quantities are switched off in UAT Order Settings. | Phase 4 |

---

## 8. Change log

| Date | Change |
|---|---|
| 2026-11-24 | First draft. Nothing decided. |
| 2026-11-25 | Standard Order and Order Product confirmed. |
| 2026-11-30 | Design agreed: Order as the single source of truth, paid and partly paid orders only, Payment Status as a field, loyalty moved to Order, fresh start, points once on full payment on the total price, refunds and cancellations later, missing product fails the order, POS later. Document rewritten. |
| 2026-12-01 | Phase 1 built: Order and Order Product fields, layouts, Skipped status, and lead conversion moved from Purchase Record / Purchase Line Item to Order / Order Product (A17 to A21). Not deployed. |
| 2026-12-02 | Phase 2 built: loyalty, voucher, spend and CLV moved from Purchase Record to Order; new Purchase Records refused; CLV recreated as a currency field. Validated with 114 tests. Not deployed. |
| 2026-12-02 | Phase 3 built: `ShopifyOrderSyncBatch` turns paid and partly paid staging orders into Activated Orders with Order Products (the one place that divides paise by 100); S8 refined to newest-row-decides; choices B1 to B8 recorded. Validated with 164 tests across phases 1 to 3. Not deployed. |
| 2026-12-02 | Real-time figures completed (user decision): `OrderTrigger` also handles edits, deletes and undeletes of paid orders - Last 12 Month Spend and CLV move in the same transaction, like the old roll-up; CLV removed from the nightly batch, which keeps only the 365-day window ageing. Points stay as earned (S11). |
| 2026-12-02 | Phases 1 and 2 deployed to UAT (66 components, 119 tests, CLV swapped to a currency field in the same deploy). Purchase Records are now refused in UAT; lead conversion creates Activated Orders that earn loyalty in real time. |
| 2026-12-02 | Batch review (A22 to A24): a paid order's missing customer is created, a partial match completed (`ShopifyCustomerSyncBatch.customerForOrder`, B9); unpaid orders (`pending`, `authorized`, `unpaid`, `expired`, `voided`) raise an enquiry Case or a Lead once per order, like the abandoned checkout (B10, new Lead and Case lookups on Staging Order); a missing product still fails the order; scope back to 10 (B12). Validated check-only against UAT: 7 components, 60 tests, 0 failures. Not deployed. |
| 2026-12-02 | A25: a partly paid order is created in Draft with its products and earns nothing; the fully paid push Activates it and earns the points in the same save. An Activated Order is never stepped back by a later record. Not deployed. |
| 2026-12-02 | **Phase 3 deployed to UAT** (0Afh2000000FbGzCAK, 7 components, 61 tests; admin grant 0Afh2000000FbIbCAK for the two staging lookups). SO-0 to SO-9 set to Skipped **by name** - the doc's earlier skip-everything script was corrected, because staging already held ~4,250 real orders pushed since 2026-11-30, and they stay New. No job scheduled; first run awaits the word. |
| 2026-12-03 | Cancellation built (A26 to A30, user's decisions): a cancelled Shopify order sets the Order to Cancelled; `OrderTrigger` reverses its loyalty once (earned points taken back in full with written-off shortfall, redeemed points restored as a 365-day lot, voucher reopened) and spend and CLV leave it out. Processing reference [ShopifyOrderSyncBatch_Processing.md](ShopifyOrderSyncBatch_Processing.md) added. Validated check-only: 15 components, 189 tests, 0 failures (0Afh2000000FhXhCAK). **Not deployed.** Deploy with `-l RunSpecifiedTests` and the tests OrderCancellationTest, ShopifyOrderSyncBatchTest, OrderTriggerHandlerTest, LoyaltyEngineTest, GiftVoucherRedemptionTest, ShreeHariTrailingSpendBatchTest, LoyaltyPointsExpiryBatchTest, LeadConversionTransactionServiceTest, ShopifyCustomerSyncBatchTest. |
| 2026-12-14 | Client decision (A31 to A34): every payment status creates an Order at that status, with the customer found or created; only `paid` Activates and earns; no Lead or Case from orders; an order that arrives cancelled is created Cancelled; a full refund reverses loyalty like a cancellation, a part refund keeps its points. Lead/Case code removed from `ShopifyOrderSyncBatch`; `OrderTriggerHandler`, `LoyaltyEngine`, `GiftVoucherRedemption` and the tests updated (B13 to B17). Validated check-only against UAT: 13 components, 167 tests, 0 failures (0Afh2000000HJKoCAO). **Not deployed.** Deploy with `manifest/order-cancellation/package.xml`, `-l RunSpecifiedTests` and the tests ShopifyOrderSyncBatchTest, OrderCancellationTest, OrderTriggerHandlerTest, LoyaltyEngineTest, GiftVoucherRedemptionTest, ShreeHariTrailingSpendBatchTest, LoyaltyPointsExpiryBatchTest, LeadConversionTransactionServiceTest. |
| 2026-12-14 | Cancellation period built (A35 to A38): points held as Pending for 7 days, released by the flow `Loyalty_Transaction_Release_Pending_Points` through `LoyaltyEngine`; cancellation inside the period drops the Pending row, after it the points stay and Processing Error says so. The take-back from other points and the write-off (A28) are removed. New: `Loyalty_General_Setting__mdt` + record Default, `Loyalty_Record__c.Pending_Points__c`, Status value Pending, the flow. Validated check-only against UAT: 19 components, 169 tests, 0 failures (0Afh2000000HOh3CAG). **Not deployed.** |
| 2026-12-14 | Order amounts completed: new Order fields **Line Items Price** (`line_items_subtotal_price`) and **Total Duties** (`total_duties`), mapped by the batch, on the Order layout and in the permission set. Tax Price, Shipping Price, Total Discounts, Subtotal Price and Total Refunded Amount were already mapped. New Order flow: descriptions brought in line with the cancellation period (no logic change needed). Validated check-only against UAT with the New Order flow included: 23 components, 169 tests, 0 failures (0Afh2000000HO2kCAG). **Not deployed.** |
| 2026-12-14 | **Deployed to UAT**: `manifest/order-cancellation/package.xml` (0Afh2000000HNY6CAO, 23 components, 169 tests, 0 failures) and the New Order flow (0Afh2000000HNjOCAW). Live in UAT: every payment status creates an Order, Cancelled order status, cancellation period of 7 days (Loyalty General Setting "Default" and the flow Loyalty Transaction: Release Pending Points, both active), Line Items Price and Total Duties. The order batch is still not scheduled and has not been run. |
