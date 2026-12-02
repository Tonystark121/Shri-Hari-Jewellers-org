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
| S1 | An order that arrives as `refunded`, `partially_refunded`, or with `cancelled` true, is Skipped: no Order is created and an existing Order is not changed (decision A13). |
| S2 | The Order is saved as Draft, its lines are added, then it is Activated when fully paid; a partly paid order stays in Draft (A25). Record type is "Order". |
| S3 | The customer is looked up by Shopify customer id on the Contact, then by the order's phone and email with the customer matching rules. One that is not found, or only found in part, is created or completed by the same rules (A22, B9). Only a phone and email on two different Accounts still fails the order. |
| S4 | A product is looked up by Shopify variant id, then by SKU. |
| S5 | Unit Price of a line is the line's `final_price` ÷ 100 (the price after line discounts). Quantity is the line's `quantity`. |
| S6 | Bill Amount and Net Amount are `total_price` ÷ 100. No voucher and no points redeemed are read from a Shopify order. |
| S7 | Order Start Date is the date of `created_at` in India time. Purchase Date keeps the date and time. |
| S8 | When several staging rows for one order wait in the same run, the newest row decides (by `updated_at`, then by when it was received); the others are Skipped as superseded. When that newest row is not a sale (refunded, cancelled, pending), nothing is created - an older paid row never resurrects a sale Shopify has already undone. A row without `updated_at` loses to one that carries it. |
| S9 | A row older than what is already on the Order (by `updated_at`) is Skipped. |
| S10 | When a later payload changes the lines, the Order Products are updated, added or removed by Shopify line id. |
| S11 | When the total of an order changes after its points were earned, the points are not recalculated. |
| S12 | Staging holds amounts in paise exactly as Shopify sent them. The division by 100 happens in one place only: inside `ShopifyOrderSyncBatch`, when a staging order becomes an Order with its Order Products. Every amount on the Order itself is in rupees, and the loyalty, voucher, spend and CLV logic reads those rupee fields without converting anything. |
| S13 | A failure writes the reason to Processing Error on the staging row; nothing is left half created. Setting the row back to New retries it. |

---

## 3. What happens to each payload

| ID | Payload arrives as | Order in Salesforce | Loyalty | Status |
|---|---|---|---|---|
| O-01 | `pending`, `unpaid`, `authorized`, `voided`, `expired` | No Order. An enquiry Case for an existing customer, a Lead for a new person, once per Shopify order; nothing when an open Lead already carries the phone or email, or the Order already exists. Row Processed with the Lead or Case on it, else Skipped. | – | Agreed (A23) |
| O-02 | `partially_paid`, order not yet in Salesforce | Created in **Draft** with its products. Payment Status = partially_paid. A later partly paid push updates it; it stays Draft. | Nothing yet | Agreed (A25) |
| O-03 | `paid`, order not yet in Salesforce | Created and Activated. Payment Status = paid. | Points earned once | Agreed |
| O-04 | `paid`, order already in Salesforce as partially_paid | Updated and **Activated**. Payment Status = paid. | Points earned once | Agreed (A25) |
| O-05 | Same order again, still `paid` (fulfilment change, edit) | Updated: statuses, addresses, amounts, lines. | Nothing; already earned | Assumed |
| O-06 | `refunded`, `partially_refunded`, or `cancelled` true | Skipped. Existing Order not changed. | Nothing | Later |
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
