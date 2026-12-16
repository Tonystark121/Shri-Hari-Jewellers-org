# Loyalty Transactions – UAT Test Report (16-Dec-2026)

**Scope:** the whole loyalty ledger on Orders: earning, the 7-day Pending hold, release, redemption (FIFO), gift voucher, repricing, cancellation and full refund rollback, expiry, Bonus allotment, bulk.
**Org:** UAT (00Dh20000003aVBEAY). The UAT classes (LoyaltyEngine, OrderTriggerHandler, GiftVoucherRedemption, LoyaltyPointsExpiryBatch, ShopifyOrderSyncBatch) were compared with the repo: **identical**.
**Method:**
- **UI (Playwright):** Allot Loyalty Points flow, New Order flow, cancelling an Order on the record page, and the Time-Based Automations queue.
- **API:** edits to fields that are not on the admin's Order layout (Bill Amount, Points Redeemed, Payment Status). These run the same trigger.
- **Anonymous Apex, rolled back:** time-travel and odd-state cases. Nothing from these runs was kept.

The Shopify path was tested on 15-Dec (see `Shopify_Order_UAT_Test_Report_2026-12-15.md`), so this run does not repeat it.

## 1. Verdict

The core loyalty logic works correctly: earning, Pending hold, release, FIFO redemption, cancellation and refund rollback, the voucher, and the repricing and locks added on 16-Dec. Every figure matched the expected value to the point.

**4 issues need action:** 1 setup gap and 3 logic gaps, listed in section 2. A further 6 are cosmetic or minor.

## 2. Issues found

| # | Severity | Issue | Evidence | Suggested fix |
|---|---|---|---|---|
| L1 | **High (go-live)** | **LoyaltyPointsExpiryBatch and ShreeHariTrailingSpendBatch are not scheduled in UAT** (CronTrigger has neither). 6 Active lots, **4,200 points**, are past their Expiry Date and still counted in balances: Riya Test 1,600; Halsa Global 1,800; test user & hulk 400; PWT Audit Neg Family 400. Redemption already refuses expired lots, so the risk is wrong **displayed** balances and Last 12 Month Spend never ageing out. | LTX-00000034/35/36/37/40/214. Expiry logic itself passes (test E). | Schedule both daily jobs in UAT and add them to the prod go-live checklist. |
| L2 | **Medium (client decision)** | **partially_refunded:** the order keeps its full points, but Last 12 Month Spend and CLV drop the **whole** order (they count only `paid`). Test: ₹5,000 order with 100 Pending points → partially_refunded → points still 100, Spend and CLV 5,000 → **0**. The tier can fall although the customer kept the goods. | Test C (rolled back). | Decide with the client: count partially_refunded orders in Spend/CLV (at Net Amount minus refunded amount?), and whether points are reduced. This was already marked "not yet confirmed". |
| L3 | **Medium-Low** | **A paid Draft order deleted while its points are Pending still releases them.** The lookup is set to blank on delete, the row stays Pending, and the release credits it (balance 690 → **790** for a sale that no longer exists). Only **Draft** orders can be deleted (Salesforce refuses to delete Activated ones, checked), so this hits paid orders without products. | Test B (rolled back). | In `releasePending`, treat an Earn row with no Order as undone (Cancel it). Or cancel Pending rows in `OrderTriggerHandler.afterDelete`. |
| L4 | **Low** | **An order that earned 0 points never earns, even when its amount is later raised.** ₹300 bill (0 points, so no Pending row) → amount changed to ₹10,000 → still 0 points. Spend moved correctly. | Test D (rolled back). | `recalculatePending` only updates existing rows. Create a Pending row when there is none and the order is still inside the period. |
| L5 | Low | **Cancel after the 7 days in Salesforce gives no notice that points were kept.** Behaviour is as agreed (released points stay), but the store user sees only "Order saved". Only the Shopify path writes the "points were NOT rolled back" note. | Order 00000159 cancelled in UI. | Optional: a field or toast on the Order, e.g. "190 points already released were kept". |
| L6 | Low | **Source is blank on Earn and Redeemed rows** created from orders. Only Bonus (Manual) and Restored (Salesforce) rows carry a Source, so the ledger cannot be reported by channel. | LTX-00000236 to 239. | Set Source from the order's channel (POS / Shopify / Salesforce). |
| L7 | Low (UX) | The New Order flow's error screen shows the raw text *"FIELD_CUSTOM_VALIDATION_EXCEPTION: … You can look up ExceptionCode values in the SOAP API Developer Guide."* around the useful message. | Screenshot `loy-03-over-redeem-refused.png`. | Strip the prefix and suffix in the flow's error formula. |
| L8 | Low (UX) | The System Administrator's Order layout for the "Order Record" record type has no Bill Amount, Points Redeemed, Payment Status or loyalty fields (known since 02-Dec, still open). The "Draft Order" layout does show Payment Status. | Order 00000161 edit screen. | Add the bill and loyalty section to that layout. |
| L9 | Low (UX) | Cancelling an Order in the UI shows *"Another user also made changes to this record"*. This comes from the trigger's own Loyalty Reversed At stamp and is harmless. | Cancel of 00000161. | None needed, or stamp in the before-update trigger instead. |
| L10 | Info | 1 of 124 Loyalty Records does not reconcile: **Sample Account for Entitlements** shows balance 668 but its lots hold 1,548. These rows date from 28-Sep development, before the FIFO code. | Reconciliation, section 4. | Correct or delete that test record. |

## 3. Test results (all passed)

Test customer: **PWT Loyalty Test Family (Dec16)**, Silver at the start (Silver 2% / Gold 4% / Platinum 7% / Diamond 10%, cancellation period 7 days).

| # | Scenario | How | Expected | Result |
|---|---|---|---|---|
| 1 | Bonus allotment, 500 points | UI: Allot Points flow | Bonus lot 500, Active, expiry 31-Dec-2027; balance 500 | ✅ LTX-00000235 |
| 2 | Bill ₹10,000, 200 points redeemed | UI: New Order | Net ₹9,800 (preview correct). Redeemed row 200 taken from the Bonus lot (500 → 300). Earn **Pending** 190 (2% of 9,800 = 196, rounded down to 190) at **Silver**, the tier before the bill. Credit 23-Dec, expiry 23-Dec-2027. Balance 300, Pending 190. Spend and CLV 9,800; tier → Gold. Loyalty Processed At stamped; Order Activated. | ✅ Order 00000159 |
| 3 | Release job queued | UI: Time-Based Automations | Scheduled path for LTX-00000237 at created time + 7 days | ✅ 23/12/2026 5:10 pm |
| 4 | Redeem 400 with 300 Active + 190 Pending | UI: New Order | Refused, nothing saved | ✅ "Points Redeemed (400) is more than the points this customer can use on 16/12/2026 (300)" |
| 5 | Bill ₹6,000 + voucher ₹1,000 + 100 points | UI: New Order | Net ₹4,900. Pending 190 at **Gold** 4% (196 → 190). Bonus lot 300 → 200. Voucher Redeemed, channel POS. | ✅ Order 00000161 |
| 6 | Change Points Redeemed or Voucher Discount on a paid order | API | Refused | ✅ "Points Redeemed and the gift voucher cannot be changed once the Order is paid…" |
| 7 | Bill Amount below the amount redeemed (₹1,000 < ₹1,100) | API | Refused | ✅ |
| 8 | Bill Amount ₹6,000 → ₹8,000 while Pending | API | Net 6,900. Pending 190 → **270** at the original 4% rate. Release day unchanged. Spend 16,700. | ✅ |
| 9 | Release job after a reprice | UI: queue | Still queued, same time | ✅ LTX-00000450 (order 00000269, 5,000 → 7,000): still 23/12 5:19 pm |
| 10 | **Cancel inside the period** | **UI: Status → Cancelled** | Pending 270 → **Cancelled** (reason written). The 100 redeemed come back as a **Restored** lot (Active, expiry +365). Balance 200 → 300; Total Redeemed 300 → 200. Voucher → **Active** with redemption date and channel cleared. Cancelled At and Loyalty Reversed At stamped. Spend and CLV back to 9,800. | ✅ |
| 11 | Set a cancelled order back to Activated | API | Refused | ✅ "A cancelled Order cannot be set back to another status." |
| 12 | Reuse the reopened voucher, spend all 300 points | UI: New Order | Voucher accepted again. FIFO takes the Bonus lot (200) first, then the Restored lot (100). Balance 0. Pending 80. | ✅ Order 00000162 |
| 13 | **Full refund inside the period** (Payment Status → refunded) | API | Pending 80 Cancelled (*"refunded within the cancellation period"*). Restored lot 300. Voucher Active. Spend 9,800. Order stays Activated. | ✅ |
| 14 | Cancel the already-refunded order | API | No second reversal: still one Restored lot | ✅ |
| 15 | **Release** | Apex: the flow's own action (Allot Loyalty Points with Pending Loyalty Transaction To Release) | Row → Active, credit today, expiry +365. Balance 300 → 490. Total Earned 500 → 690. Last Transaction Date set. | ✅ LTX-00000237 |
| 16 | Release called a second time | Apex | No change | ✅ |
| 17 | Bill Amount changed **after** release (₹10,000 → ₹12,000) | API | Released 190 untouched. Net and Spend move to 11,800. | ✅ |
| 18 | **Cancel after release** | **UI: Status → Cancelled** | Released 190 **kept** (as agreed). 200 redeemed come back as a Restored lot. Balance 690. Spend and CLV 0. Tier → Silver. | ✅ |
| 19 | Release when the order is cancelled but the row is still Pending (second check) | Apex, rolled back | Row Cancelled, nothing credited | ✅ Test A |
| 20 | Expiry batch on a lot past its expiry | Apex, rolled back | Lot → Expired. Balance −100. Total Points Expired +100. | ✅ Test E |
| 21 | Back-dated bill (1-Dec) redeeming points credited 16-Dec | Apex, rolled back | Refused (0 usable on 01/12) | ✅ Test F |
| 22 | pending → paid → pending → paid | Apex, rolled back | Earns once only | ✅ Test G |
| 23 | Bulk: 100 paid bills in one save, 5 points each | Apex, rolled back | 100 Redeemed (500) + 100 Pending (10 each). Balance 690 → 190. Used 6 SOQL, 6 DML, 367 ms CPU. | ✅ |
| 24 | Scheduled release removed when a row leaves Pending | UI: queue | Queue entries for cancelled or released rows are gone, so nothing fires for them later | ✅ |

## 4. Data reconciliation (all of UAT)

For each of the 124 Loyalty Records, three figures were compared with the ledger:
- Points Balance against the sum of Remaining on Active lots
- Total Earned against the Earn and Bonus rows that are not Pending or Cancelled
- Total Redeemed against Redeemed rows minus Restored rows

**123 of 124 match.** The exception is Sample Account for Entitlements (L10). The test customer reconciles at the end: balance 690 = 190 (Earn) + 200 + 300 (Restored).

## 5. UAT setup checked

- Release flow "Loyalty Transaction: Release Pending Points": **version 1 Active, 7 days** after Created Date. The 2-minute test version 2 is Obsolete. It agrees with Cancellation_Period_Days = 7.
- Earning rates: Silver 2, Gold 4, Platinum 7, Diamond 10.
- Scheduled jobs: expiry and nightly spend batch **missing** (L1).

## 6. Not covered in this run

- The flow firing on its own after 7 days could not be fast-forwarded without changing the flow. It was proven on 15-Dec with the 2-minute offset (T22). **Live check:** LTX-00000450 (order 00000269, 140 points) is queued for **23-Dec-2026 5:19 pm**. On that day it should turn Active and the balance should go 690 → 830.
- Concurrent saves for the same customer (the code locks the Loyalty Record; not load-tested).
- Shopify path: see the 15-Dec report.

## 7. Test data left in UAT

- Account **PWT Loyalty Test Family (Dec16)** `001h20000010K9iAAE`, phone 9000011199
- Orders 00000159 (Cancelled), 00000161 (Cancelled), 00000162 (Cancelled, refunded), 00000269 (Activated, 140 points Pending)
- Gift vouchers PWT-LOY-GV1 and PWT-LOYD16-GV1 (both Active)
- Ledger LTX-00000235 to 244 and LTX-00000450
- Screenshots: `.playwright-mcp/loy-*.png`
