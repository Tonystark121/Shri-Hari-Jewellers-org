# Shopify Order → Order: UAT test report (2026-12-15)

This report tests every point in [Shopify_Order_To_Order_OrderItem.md](Shopify_Order_To_Order_OrderItem.md) against UAT (`agility-efficiency-7306--uat`). Each staging record was processed **on its own** by calling `new ShopifyOrderSyncBatch().execute(null, rows)` from Anonymous Apex. That is the same code the batch runs, applied to only the rows given. Then the Order, Order Products, Loyalty Transactions, Loyalty Record and Account were checked.

**Code tested:** `ShopifyOrderSyncBatch`, `OrderTriggerHandler`, `LoyaltyEngine` and `GiftVoucherRedemption` as deployed on 2026-12-14. They are identical to the repo's committed versions and did not change during testing. Flow **Loyalty Transaction: Release Pending Points**: version 2 (active).

## 1. Summary

| | |
|---|---|
| Test cases in the plan | 47 (T01–T47), plus 5 extra rules from sections 2.1–2.4 |
| Pass | 44 |
| Fail | 1 on 2026-12-15: T16, CLV not recalculated (finding F3). **Fixed on 2026-12-16** |
| Not checked | 2: T32 (only visible in Setup), and the "SKU on 2 Products" error (no such data in UAT) |
| Real staging records processed | 49 records of 5 Shopify orders, plus 1 real record failed on purpose (T38) |
| Hand-made QA records | 47, all with Shopify ids starting `QA-` and fictitious customers "OrderTest N Family (QA)" |

The batch logic works as the document describes. The open problems are in the UAT setup and data (F1, F2, F4). The one defect found (F3) was fixed on 2026-12-16.

## 2. Findings

| # | Severity | Finding | What to do |
|---|---|---|---|
| F1 | **Blocker for real data** | **Products are not synced.** Only 26 Products have a Shopify variant id. Staging Product has 126,516 New records and 18 Processed. Only **41 of 21,851** staging order records (**5 of 3,746** Shopify orders) have all their products in Salesforce. Every other order will fail with *"The product of line_items[0] … was not found"*. | Run the product sync before the order batch (section 5, check 2). |
| F2 | ✅ **Fixed** (UAT, 2026-12-17) | The active release flow waited 2 minutes, not 7 days. Version 3 (active) waits **7 days**, the same as the custom metadata. Points already waiting under the old version were released after 2 minutes. | Deploy the repo version to production. |
| F3 | ✅ **Fixed** (deployed to UAT 2026-12-16, 0Afh2000000HivtCAC) | **Net Amount, CLV and Last 12 Month Spend now follow the bill when a paid order's amount changes**, whether the change comes from Shopify, a manual edit or POS. Checked in UAT after the fix: T16's order has Bill 9,940 and Net 9,940; T17's order has Bill 3,060, Net 3,060 and CLV 3,060. Net Amount agrees with the bill on all 27 processed orders. *Found on 2026-12-15:* Net Amount was only set when the order earned, so it and CLV stayed at 5,000 on both orders. | Nothing. The current rules are in section 3.5 of the order document. |
| F4 | **Medium** | **System Administrator cannot see 5 new Order fields:** Cancelled At, Cancel Reason, Loyalty Reversed At, Line Items Price and Total Duties. Only the `ShreeHari_CRM_User` permission set grants them, so admins do not see them on the Order page. For the same reason this test could not read them (see section 4). | Grant read access on the System Administrator profile, or assign the permission set to admins. |
| F5 | Low | **A record without `updated_at` clears the Order's Shopify Updated At.** The record is applied, as documented. But after that, the Order has nothing to compare, so any *older* record is applied as well, when it should have been Skipped. 48 real New `pending` records have no `updated_at`. | Keep the stored Shopify Updated At when the record has none. Or document this behaviour. |
| F6 | Low | 5 real New records have an empty `line_items` (e.g. SO-128 to SO-131). They will fail with *"no line with a quantity above zero"*. | Ask the Shopify team (similar to P3). |
| F7 | Info | The real-time calls in `StagingOrderTrigger` are live in UAT since 2026-12-17 04:38 UTC. This report was run before that, with the batch code called by hand. | None. |
| F8 | Doc nit | The "product not found" error ends *"Load the product first, then set this record back to New."*, not the general sentence that section 2.5 says every Failed error ends with. | Adjust section 2.5. |
| F9 | ✅ **Fixed** (UAT, 2026-12-17, 0Afh2000000HnabCAC) | **Every paid order failed when processed in real time** (441 records on 2026-12-17). The trigger runs as the website integration user, who has no access to the loyalty earning rates. The tests below ran as a System Administrator, so they did not show it. `LoyaltyEngine.earningRates` now reads the rates in system mode. | Deploy `LoyaltyEngine` to production. New test: `paidOrderIsProcessedForAUserWithoutAccess`. |

## 3. Results per test case

✅ pass · ❌ fail · ⚪ not checked. *Real* means a real Shopify staging record. *QA* means a hand-made record.

### 6.1 Creating Orders

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T01 | Real SO-147 (order #9181, ₹1,092) | ✅ | Activated, `paid`, Shopify, standard price book, record type Order_Record. Earn row LTX-00000217 **Pending** 20 pts (1,092 × 2% = 21.84 → 20), Credit Date 2026-12-22, Expiry 2027-12-22. Pending Points 20, Balance 0. Loyalty Processed At set. Also real SO-14099 (₹450): Activated, but **no** Earn row, which is correct: 450 × 2% = 9 rounds down to 0. |
| T02 | Real SO-6553 (#7439, COD) | ✅ | Draft, `pending`, line and new customer. No ledger row. Spend and CLV empty. |
| T03 | QA SO-21983 | ✅ | Cancelled, `voided`, line added, no ledger row. (Cancelled At and Cancel Reason could not be read, see section 4.) |
| T04 | QA SO-21984 | ✅ | Cancelled, `paid`. **No** Earn row, Loyalty Processed At empty. The 46 real paid+cancelled orders cannot be processed because of F1. |
| T05 | QA SO-21985 | ✅ | Cancelled, `refunded`, Total Refunded 5,000. No ledger row. |
| T06 | QA SO-21976 to SO-21981 | ✅ | `authorized`, `expired`, `partially_paid`, `unpaid`, `partially_refunded`, `refunded`: each is a Draft with that Payment Status. No loyalty. |
| T07 | QA SO-21982 | ✅ | Failed: *"The order has no payment status (financial_status)…"*, no Order. An unknown status cannot reach the batch: Financial Status is a restricted picklist. |

### 6.2 Which record counts

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T08 | QA SO-21986 (`pending`) + SO-21987 (`paid`, newer), one run | ✅ | The `paid` record was Processed and the `pending` one Skipped. Activated, 100 pts Pending, one Order. |
| T09 | QA SO-21988 (`paid`) + SO-21989 (`pending`, newer), one run | ✅ | Draft, `pending`, no points. The `paid` record was Skipped. |
| T10 | Real SO-15578 reset to New (older); real SO-19856 and SO-8071 (same `updated_at`) | ✅ | All Skipped. The Order was unchanged (it stayed `fulfilled`, 2026-12-14). |
| T11 | Real SO-20531, SO-20532, SO-20533 | ✅ | All Skipped because the Order is Cancelled, including SO-20533, which is newer. |
| T12 | Re-run on all 88 records handled today | ✅ | No New records found. No duplicate Orders, Earn rows or line ids across the 32 Shopify Orders. |

### 6.3 Updating an existing Order

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T13 | QA SO-21997 → SO-21998 | ✅ | Draft `pending` → Activated `paid`. One Earn row, 100 pts Pending. |
| T14 | QA SO-21999 → SO-22000 → SO-22001 | ✅ | Stays Draft. Payment Status `pending` → `unpaid` → `authorized`. No loyalty. |
| T15 | Real SO-15578 to SO-20418 (8 records of #10582) | ✅ | Stays Activated. Fulfilment `unfulfilled` → `fulfilled`, Shopify Updated At advanced each time. No second Earn row. |
| T16 | QA SO-22002 → SO-22003 (quantity 2) | ❌ → ✅ fixed 2026-12-16 | Line quantity 2, Bill 9,940, Spend 9,940 (tier → Gold). On 2026-12-15 CLV stayed 5,000 because Net Amount was not updated (F3). After the fix the order was saved again and Net Amount is 9,940, counted in full in CLV. The staging record itself was not sent again; an automated test covers a re-sent order. |
| T17 | QA SO-22004 to SO-22007 | ✅ (CLV fixed 2026-12-16, F3) | Line added (2 lines), removed (1 line), product changed on the same line id (deleted and created again). Ends Activated every time. One Earn row. |
| T18 | QA SO-22008 → SO-22009 | ✅ | Activated, `partially_refunded`, refunded 1,000. Earn row unchanged. Order leaves Spend and CLV (both 0), as K2 describes. |

### 6.4 Cancellation and refund

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T19 | Real SO-19855 → SO-20529 (#11221, ₹495) | ✅ | Draft → Cancelled `voided`. Nothing to reverse. |
| T20 | QA SO-22010 → SO-22011, cancelled 4 seconds later | ✅ | Cancelled. Earn row **Cancelled**, Remaining 0: *"Order 00000134 cancelled within the cancellation period: its 100 points were never released."* Pending 0, Balance 0, Spend and CLV 0. Staging: Processed, no error. |
| T21 | QA SO-22012 → SO-22013 | ✅ | Stays Activated, `refunded`. Earn row Cancelled: *"…refunded within the cancellation period…"*. |
| T22 | QA SO-22014, released by the flow, then SO-22015 | ✅ | Cancelled. Earn row stays **Active**, Balance 100 kept. Staging: Processed with *"Not an error: the Order was cancelled after the cancellation period had passed. The 100 loyalty points … were NOT rolled back…"*. |
| T23 | QA SO-22016, released, then SO-22017 | ✅ | As T22, Order stays Activated `refunded`, and the note says "refunded". |
| T24 | QA SO-22018 → SO-22019 (`refunded`) → SO-22020 (cancelled) | ✅ | Reversed once, on the refund. The cancellation only changed Status. Still one ledger row. |
| T25 | QA SO-22021, then Status = Cancelled set by hand | ✅ | Same as T20. |
| T26 | Order from T25 | ✅ | Setting it back to Draft or Activated was refused: *"A cancelled Order cannot be set back to another status."* |
| T27 | Hand-made store bill QA-T27-BILL: ₹2,000, 50 pts redeemed, voucher QA-T27-GV (₹500), then cancelled | ✅ | After the bill: Balance 100 → 50, voucher Redeemed, 20 pts Pending. After cancelling: **Restored** lot of 50, Active, expiry 2027-12-15. Total Redeemed 50 → 0, Balance 100. The bill's 20 pts Cancelled. Voucher **Active** again, redemption date cleared. |

### 6.5 Release after the period

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T28 | LTX-00000217 (real), LTX-00000218, 223, 224 | ✅ | Released **by the live flow** (after about 2 minutes, see F2). Active, Credit Date = 2026-12-15, Expiry 2027-12-15. Balance and Total Earned up, Pending down. Last Transaction Date = the order date (2026-11-30 for the real order). This also shows the scheduled path runs. |
| T29 | LTX-00000219 (T20) | ✅ | Still Cancelled after its flow time had passed. |
| T30 | `LoyaltyEngine.releasePending` called 3 times on LTX-00000229, and once on a Cancelled row | ✅ | First call: released. Later calls: no change. The Cancelled row was untouched. |
| T31 | QA customer 31 with 100 Pending pts only; hand-made bill redeeming 50 | ✅ | Refused: *"Points Redeemed (50) is more than the points this customer can use on 15/12/2026 (0)."* |
| T32 | — | ⚪ | Queued scheduled-path items are only visible in Setup → Time-Based Workflow, not through SOQL. |

### 6.6 Customer

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T33 | QA orders 2 to 6 of customer QA-C-6, and the Gold order of QA-C-16 | ✅ | Same Account and Contact used. Nothing new created. |
| T34 | All 5 real orders (none of these customers existed) | ✅ | New Account and Contact each, with the Shopify customer id, phone and email, e.g. "Mondal Family (Rishita)", "Bhaduri Family (Mahua)". |
| T35 | QA SO-22025 (new id, phone of OrderTest 6) | ✅ | Order on "OrderTest 6 Family (QA)". New Contact added. Account name unchanged. |
| T36 | QA SO-22026 (phone of OrderTest 3, email of OrderTest 4) | ✅ | Failed: *"More than one Account matches this customer…"*, naming both Accounts. |
| T37 | QA SO-22027 | ✅ | Failed: *"No phone and no email…"*. |
| — | QA SO-22028 (no name, no phone) | ✅ | Failed: *"No first name, no last name and no phone…"*. |

### 6.7 Products and lines

| # | Record(s) | Result | Evidence |
|---|---|---|---|
| T38 | Real SO-133 (#8960) | ✅ | Failed: *"The product of line_items[0] ("Gold Plated Artistic Dangler Earrings…") was not found: no Product has the Shopify variant id 51653151916172 or the SKU "DER1-1215"…"*. No Order, no Contact. |
| T39 | QA SO-22029 (unknown variant, SKU DCN7-414) | ✅ | Processed, line on Figaro Chain 20". |
| T40 | QA SO-22030 (SKU SH-NK-001) | ✅ | Failed: *"…"Temple Gold Plated Necklace Set" has no price in the Standard Price Book…"*. The customer and Order already inserted were rolled back. |
| T41 | QA SO-22031 | ✅ | Only the line with quantity 1 was saved. |
| T42 | QA SO-22032 | ✅ | Failed: *"…cannot be saved without a product."* |
| T43 | QA SO-22027 (T37), phone and email added, set back to New | ✅ | Processed on the next run. |
| — | QA SO-22033 (line without id) | ✅ | Failed: *"line_items[0] ("QA line x") has no id…"*. |
| — | SKU that is the Product Code of 2 Products | ⚪ | No such data in UAT. |

### 6.8 Amounts and figures

| # | Result | Evidence |
|---|---|---|
| T44 | ✅ | #10582: 390 − 0 + 60 = 450, tax 11.36. #9181: 1,032 + 60 = 1,092, tax 30.06. #7439: 576 + 105 = 681. Every value = staging ÷ 100. Unit Price, Line Tax, SKU and Variant Title are correct. (The new Line Items Price field could not be read; Subtotal was checked instead.) |
| T45 | ✅ | Silver: 450 → 0, 1,092 → 20, 5,000 → 100. Gold (tier before the order): 5,000 → **200**. |
| T46 | ✅ | Spend and CLV go up at once on a paid order. Draft orders are not counted. |
| T47 | ✅ | Spend and CLV drop on cancel and refund (T20 to T25). Tier recalculated: Gold → Silver when T17's amount fell. |

## 4. Not verified, and why

- **Cancelled At, Cancel Reason, Loyalty Reversed At, Line Items Price, Total Duties** (F4): the test user (System Administrator) cannot read them. Assigning the permission set to the test user was not done. Their effects were checked instead: the reversal happened exactly once (T24), and cancellations were applied.
- **Discount Codes:** none of the processable orders carry a discount code.
- **T32:** see above.

## 5. Test data left in UAT

Nothing was deleted.

- **Real:** 5 Shopify Orders were created as the batch would create them: #10582, #9181, #7439, #11221 (cancelled) and #11218. Each has a new Account and Contact. SO-133 is Failed (missing product). These records are no longer New.
- **QA:** 47 staging records with `Id__c` starting `QA-` (SO-21976 to SO-22042); their Orders (`Shopify_Order_Id__c` starting `QA-`); Accounts "OrderTest N Family (QA)" (phones +9199999000NN, emails qa.ordertest.N@example.com); the store bill `QA-T27-BILL`; gift voucher `QA-T27-GV`; their Loyalty Records and Transactions.
