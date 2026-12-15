# Shopify Customer and Product sync: UAT test report (2026-12-15)

This report tests every scenario in [Shopify_Customer_To_Account_Contact.md](Shopify_Customer_To_Account_Contact.md) (C-01 to C-54) and [Shopify_Product_To_Product2_PriceBook.md](Shopify_Product_To_Product2_PriceBook.md) (P-01 to P-64) against UAT (`agility-efficiency-7306--uat`). Its purpose is to decide whether `ShopifyCustomerSyncBatch` and `ShopifyProductSyncBatch` can be scheduled.

**How it was tested.** Each staging record was processed **on its own**, oldest first, by calling `new ShopifyCustomerSyncBatch().execute(null, rows)` or `new ShopifyProductSyncBatch().execute(null, rows)` from Anonymous Apex. That is the code the batch runs, applied only to the rows given. For a product, every staging record of that Shopify product was processed in date order, which is the batch's own order (`ORDER BY CreatedDate, Id`). After each record, the Account, Contacts and Loyalty Record were checked, or the Products and their Standard Price Book entries.

**Code tested.** The classes as deployed in UAT. `ShopifyCustomerSyncBatch`, `ShopifyProductSyncBatch` and `LeadConversionTransactionService` are identical to the repo. `LeadTriggerHandler` differs only in a masked-phone query for the Convert Lead screen, which customer matching does not use.

## 1. Summary

| | Customers | Products |
|---|---|---|
| Scenarios in the document | 40 built (C-01 to C-42, with C-09a and C-10a), 5 out of scope (C-50 to C-54) | 36 built (P-01 to P-53, P-61, P-62), 3 out of scope (P-60, P-63, P-64) |
| Pass | 39 | 36 |
| Fail | 0 | 0 |
| Partly checked | 1: C-38 (inactive owner cannot be set up in UAT) | 0 |
| Real staging records processed | 31 records of 14 Shopify customers | 659 records of 19 Shopify products |
| Hand-made QA records | 26 staging customers and 5 Contacts without an Account | 27 staging products and 1 non-Shopify Product |
| Findings | 3 to fix or decide (F1, F2, F3), 1 decision (F4) | 1 decision (F6), 2 low (F7, F8) |

**Both batches work as their documents describe.** No scenario failed. The findings are about cases the documents do not cover (F1, F2, F7), real-data volumes that need a decision before go-live (F3, F4, F6), and one problem caused elsewhere today that must be cleaned up before scheduling (F5).

**Can the batches be scheduled?** Yes, in the order customers, then products, then orders, after the decisions in section 5.1. The product backlog alone needs several hours on its first run (section 5.2).

## 2. Findings

| # | Severity | Finding | What to do |
|---|---|---|---|
| F1 | **Medium** | **A no-name customer who matches an existing named Contact by both phone and email becomes a second Contact.** Real SC-23213 and SC-23261 (no name, phone +919198930887, email syedamanjafri@gmail.com) match Contact *Aftab Jafri* exactly on both values. The same-person rule needs the same full name, so a new Contact named `+919198930887` was created, and the Account was renamed **`Jafri Family (Aftab, +919198930887)`**. In production the existing Contacts come from POS and Lead conversion, so this will happen to returning store customers who check out on the website without a name. | Treat a no-name customer whose phone and email both match one Contact as that Contact (C-30). At the least, never add a phone number to an Account name. |
| F2 | **Low** | **An older no-name push renames an existing Contact to its phone number.** Tumpa Ghosh's Contact was created by the order sync. Processing her older no-name record SC-12780 changed the Contact to Last Name `+919836812423` and replaced the phone with the old number. Her next 4 named records restored *Tumpa Ghosh*. In the staging data a no-name push never comes **after** a named one, so a run in date order always ends with the right name. It only shows while the customer backlog is behind the order sync. | Run the customer batch before the order batch (section 5.3). Optionally, never let a blank name replace a name, as assumption S8 already says for other fields. |
| F3 | **Decision** | **6,905 of the 19,476 Shopify customers (35%) will become Accounts named after their phone number** (`+917003463876 Family`, Contact Last Name `+917003463876`). This is C-09 as designed. But 6,904 of them have **zero orders** and 6,876 carry the tag `magic-checkout-abandoner`: they are abandoned checkouts, not buyers. | Decide before the first run whether these should become Accounts (decision A1). The document lists "Stopping customers with zero orders" as C-51, planned for later. If it waits, 6,905 phone-named Accounts arrive on day one. |
| F4 | **Decision** | **About 3,600 staging customer records will fail and stay Failed:** 3,281 records (3,068 customers) have no name and no phone, only an email (C-09a), and 326 records have a blank Shopify id (mostly the test phone +917980828320). Each has a clear Processing Error. | Agree that these stay Failed and are not worked one by one. A list view on *Processing Status = Failed* shows them. |
| F5 | **High, already happened in UAT** | **The order backlog was processed before products existed, and 21,925 staging orders are now Failed or Skipped.** At 15:23 IST today, a `ShopifyOrderSyncBatch` job started by user *Shree Hari Website Integration* processed the whole order backlog in 2,191 chunks. The real-time `StagingOrderTrigger` was deployed active at that moment and was commented out about a minute later (UAT trigger last modified 15:24:48 IST). Result: **15,795 Failed**, almost all with *"The product of line_items[0] … was not found"*, and **6,130 Skipped**, with no error text. Failed orders are never retried automatically. | After the product backlog is processed, set the Failed staging orders back to New so the order batch processes them. Check why the 6,130 were Skipped before resetting them. Do not re-enable real-time order sync until products are synced. |
| F6 | **Decision** | **Gift card Products exist from before the gift-card rule.** *Gift Voucher - GV21001* (active) and *Surprise Gift* (inactive) were created on 2026-11-30. The batch now skips gift cards (P-61) and leaves them as they are. | Decide whether to deactivate or delete these 2 Products. |
| F7 | Low | **An address that holds only a country is saved as an address.** Shopify sends `{"summary":"India","country_code":"IN"}` for 2,732 staging records (2,625 customers). For 2,401 of them it is the default address. Example: Sumana Paul (SC-9) has Account Shipping = country *IN* only, and a Contact Other address with country only. The damage is limited: the "is the address blank?" check ignores country, so a real address in a later push still fills it. | Treat an address with no street, city or postal code as empty. Small change in `Address.isEmpty()`. |
| F8 | Low | **42 of 5,157 Shopify products get Product Family *Other*.** Their types are not in the mapping: blank (14), *Bridal Combo* (13), *Bangle Combo* (8), *Bracet & Chain Combo* (5), *Anklets* (1, the mapping has *Anklet*) and *bundle* (1). | Add the combo types and *Anklets* to the mapping, or accept Other. |

**Smaller observations** (no action needed unless you want it):

- **Duplicate addresses.** When Shopify sends the same address twice with different ids, the copy becomes the Contact's Other address (Tandra Bose, SC-218 "Shree hari").
- **C-22 leaves no trace.** When a new phone belongs to another Account, it is not applied, as designed. But nothing on the staging record says so: Processing Error stays blank.
- **C-24 can leave the two store fields disagreeing.** A later push with a valid store fills a blank Primary Store, but keeps the old Shopify Preferred Store text. QA SC-26645: text *QA Nowhere Store*, Primary Store *Rashbehari*.
- **C-10 matching keeps the old phone format.** A customer matched on a phone in another format (`0091 88997 00006`) keeps the stored format (`+918899700006`).
- **Loyalty metafields are ignored.** The 13 real metafields are `customer.casa_loyalty` (tier, points, past bill amount), never `custom.date_of_birth` / `anniversary_date` / `preferred_store`. So C-15, C-16 and C-24 can only fire from new Shopify data. The casa_loyalty values are not used anywhere.
- **Status *unlisted* makes a Product inactive.** The document mentions only draft and archived. 8 records (e.g. SP-111720 "Buy 3 at 5000").
- **Negative stock is saved as sent** (QA: −3). The document does not cover it.
- **Some deactivations also deactivate the price.** A Product made inactive by retirement (P-23, P-43) or by a push without variants (P-44) also has its Standard Price Book entry inactive. A draft Product sent with variants keeps an active entry. Not checked: whether the order batch can still add a line for a variant whose entry is inactive.
- **14 Shopify Products synced before the Family mapping existed have a blank Family.** Their next push fills it, as SP-111187 showed (blank → *Earrings*).

## 3. Results per scenario: customers

✅ pass · ◐ partly checked. *Real* means a real Shopify staging record. *QA* means a hand-made record (section 6).

### 3.1 New customers

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| C-01 | New customer | Real SC-2971 (Tandra Bose) | ✅ | Account `Bose Family (Tandra)` 001h2000000zQPHAA2 and Contact created. Processed. Account Source and Lead Source *Shopify*. Owner = the user running the job. |
| C-02 | No phone, no email | QA SC-26634 | ✅ | Failed: *"No phone and no email…"*. Nothing created. |
| C-03 | Zero orders | Real SC-12780 (orders_count 0) | ✅ | Processed like any other customer. |
| C-04 | Open Lead with the same email | Real SC-218 "Shree hari" | ✅ | Account `hari Family (Shree)` and Contact created. Lead 00Qh2000000ATwoEAG still *New*, not converted, last modified 2026-12-11 (before the test). |
| C-05 | Account name, B2C | Real SC-2971 | ✅ | `Bose Family (Tandra)`, Business Type B2C. |
| C-06 | B2B with company | Real SC-137; QA SC-26636 | ✅ | Account `skncidsbc` / `QA Agarwal Jewels`, Business Type B2B. |
| C-07 | B2B without company | QA SC-26635 | ✅ | Account `QA Vikram Sen`, B2B. |
| C-08 | First name only | Real SC-137 | ✅ | Contact Last Name `ksbdoicbodsv` (the first name). |
| C-09 | No name, phone given | Real SC-11 | ✅ | Account `+917003463876 Family`, Contact Last Name `+917003463876`. See F3 for the volume. |
| C-09a | No name, email only | Real SC-215, SC-639 | ✅ | Failed: *"No first name, no last name and no phone…"*. |
| C-10 | Phone in another format | QA SC-26640, SC-26641 | ✅ | `0091 88997 00006` matched the existing customer on +918899700006. `088997-00008` saved as sent. |
| C-10a | Foreign phone | Real SC-4983 (+14244528049) | ✅ | Saved as sent. No email, so a new customer was created. |
| C-11 | One address | Real SC-139 (Mahua Bhaduri) | ✅ | Same address on Billing and Shipping. Contact Mailing address filled. |
| C-12 | Two or more addresses | Real SC-130 (Ankit Seth); QA SC-26658 (3 addresses) | ✅ | Default → Billing, first other → Shipping and Contact Other address. The third address is not used. |
| C-13 | Unknown state | QA SC-26642 (province ZZ) | ✅ | Saved without state, country IN. Processed. |
| C-14 | Unknown country | QA SC-26643 (country XX) | ✅ | Saved without state and country. Processed. |
| C-15 | Invalid date | QA SC-26644 (DOB 31-02-1990) | ✅ | Date of birth not saved. Valid anniversary 2015-02-14 saved. Processed. |
| C-16 | Store not found | QA SC-26644; SC-26646 | ✅ | *QA Nowhere Store*: text saved, Primary Store blank. *Rashbehari*: Primary Store = Rashbehari. |
| C-17 | Value Salesforce refuses | QA SC-26647 (email `not-an-email`) | ✅ | Failed: *"The Account could not be created: Email: invalid email address…"*. No Account or Contact with that phone. After correction and reset to New: Processed. |
| C-18 | Loyalty Record | Every new Account | ✅ | One Loyalty Record, balance 0, created by flow *Account: Create Loyalty Record*. |

### 3.2 Same customer again

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| C-20 | Sent again | Real Tandra Bose ×5, Mahua Bhaduri ×2, Tumpa Ghosh ×5 | ✅ | No new records. Name, phone, email, address and tags follow the latest push. See F2 for the older no-name push. |
| C-21 | Account not overwritten | Real SC-18531 (Tandra), SC-25516 (Tumpa) | ✅ | Blank Account Phone filled; existing Shipping and Account name kept. |
| C-22 | New phone belongs to another Account | QA SC-26648 → SC-26649 | ✅ | Phone not applied (stayed +918899700015). First name changed to *QA Swapped*. |
| C-23 | Email consent changed | Real SC-18504 (Tandra), SC-13471 (Sumana) | ✅ | Email Opt In true → false. |
| C-24 | Dates and store only when blank | QA SC-26645 | ✅ | Blank date of birth filled (1990-05-17). Anniversary and Preferred Store text kept. |
| C-25 | Several records in one run | QA SC-26650 + SC-26651 in one execute | ✅ | One Contact, holding the newer value (*QA Multi Two*). |
| C-26 | `gid://shopify/Customer/…` id | QA SC-26652 | ✅ | Same Contact as the plain id. Stored as the plain id. |
| C-27 | Contact with the id has no Account | QA SC-26653 | ✅ | Account `Contact Family (QA Orphan)` created. The existing Contact was moved under it. |

### 3.3 Matching an existing Account

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| C-30 | Same person on the matched Account | QA SC-26640 | ✅ | Matched Contact got the new Shopify id. Nothing overwritten. |
| C-31 | Different person, same phone | Real SC-127 (Meera Das), SC-128 (Suresh Iyer) | ✅ | New Contact under `Das Family (Meera)` / `Iyer Family (Suresh)`. The emails differ, so the matching rule treats them as different people. |
| C-32 | New family member | QA SC-26659 | ✅ | `Sharma Family (QA Ananya)` → `Sharma Family (QA Ananya, QA Rohit)`. Real SC-127 has the same first name, so the name was left unchanged. See F1 for the no-name case. |
| C-33 | New person on a business Account | QA SC-26637 | ✅ | `QA Agarwal Jewels` → `QA Agarwal Jewels & QA Sunil Mehta`. |
| C-34 | B2C customer on a B2B Account | QA SC-26638 | ✅ | Contact created. Account name unchanged. |
| C-35 | Phone and email on different Accounts | QA SC-26654 | ✅ | Failed. The error names both Accounts with their ids. Nothing changed. |
| C-36 | Same person with another Shopify id | QA SC-26640 | ✅ | Id 9900000000006 → 9900000000007. |
| C-37 | Email consent on a matched Account | Real SC-127 | ✅ | Email Opt In true → false. |
| C-38 | Owner of the new Contact | Real SC-127 | ◐ | Active owner: the new Contact is owned by the Account owner (*ShreeHari Admin*), not the running user. **Not tested:** the inactive-owner fallback. Salesforce does not allow giving a record to an inactive user, so it cannot be set up. The code (`activeOwnerOf`, line 633) falls back to the running user, but no unit test covers it. |

### 3.4 Matching a Contact without an Account

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| C-40 | Same person | QA SC-26655 | ✅ | Account created. The Contact was moved under it and got the Shopify id. |
| C-41 | Different person | QA SC-26656 | ✅ | Account `Other Family (QA Newperson, QA Loose)`. The existing Contact was moved under it, and a new Contact was created. |
| C-42 | Phone and email on different Contacts | QA SC-26657 | ✅ | Failed, naming both Contacts. |

### 3.5 Outside the document's list

| Case | Record | Result |
|---|---|---|
| Blank Shopify customer id | Real SC-16664 | Failed: *"The Shopify customer id is blank…"*. 326 real records (F4). |
| C-50 to C-54 | — | Not built or not applicable, as the document says. |

## 4. Results per scenario: products

### 4.1 One Product per variant

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-01 | Several variants | Real SP-259 (4 variants), SP-271 (6) | ✅ | One Product per variant, named `<title> - <variant>`, each with its own Standard Price Book entry. |
| P-02 | Default variant only | Real SP-111720 "Buy 3 at 5000" | ✅ | One Product named with the title alone. |
| P-03 | Variant without a title | QA SP-126899 | ✅ | Named `QA P03 Ring`. |
| P-04 | Title blank | QA SP-126900, SP-126901 | ✅ | Named with the handle `qa-p04-handle`. With no handle either: `Shopify product 99100000000005`. |
| P-05 | Variant price differs | Real SP-271 | ✅ | Sizes 2-10 and 2.12 cost ₹656; the others ₹632. |
| P-06 | Variant price blank | QA SP-126902 | ✅ | Standard price 0. |
| P-07 | Variant without SKU | Real SP-2189, SP-111740 | ✅ | Product created and identified by its variant id. The SKU was filled when a later push sent it. No duplicate Product. |
| P-08 | Same SKU twice in one product | Real SP-87889 (processed up to that push, then checked) | ✅ | *Gold Ring 1* holds DFR1-4560 as Product SKU. *Gold Ring 2* has it in Product Code only; its Product SKU is blank. |
| P-09 | Purity, Size, Length | Real SP-259; QA SP-126903 | ✅ | Size 2.2 to 2.8. `purity` and `LENGTH`, in any letter case, went to Purity and Length. |
| P-10 | Other option names | Real SP-259, SP-87889; QA SP-126903 | ✅ | `Color: Yellow, Size: 2.2`, `Category: Combo Set`, `Finish: Matte` in Variant Options. |
| P-11 | Option values without names | QA SP-126903 | ✅ | Names taken from the product's option list by position. |
| P-12 | Variant has its own image | Real product of SP-87412 (DCO10) | ✅ | Each variant got its own picture (DST10879, DST10015, DCC1093 …). |
| P-13 | Variant without image | Real SP-271; SP-0 | ✅ | The product's featured image. SP-0's featured image carries only an id, and the image with that id in the list was used. |
| P-14 | Link starts with `//` | Real SP-0; QA SP-126904 | ✅ | `https:` added. |
| P-15 | Draft or archived | Real SP-2189, SP-126550 (draft); QA SP-126921 (archived) | ✅ | Product inactive, price kept. |
| P-16 | Out of stock | Real SP-271 (size 2.12, qty 0) | ✅ | Product active, Available Quantity 0. |
| P-17 | `gid://` ids | QA SP-126905 then SP-126906 | ✅ | The gid push and the plain-id push updated one Product. |

### 4.2 Sent again

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-20 | Variant already a Product | Real SP-271 (37 pushes) | ✅ | Still 6 Products, updated in place. |
| P-21 | Price changed | Real SP-126550 | ✅ | Variant 22" price ₹1,592 → ₹1,512 in the last push. Standard price ₹1,512. |
| P-22 | Older push after a newer one | Real SP-309 | ✅ | Its updated_at is 08:48, after the 10:24 push (SP-281) had been applied. Ignored and marked Processed, with no change. Its variants are not linked to the Products. |
| P-23 | Variant missing from a complete push | Real SP-120557; QA SP-126908 | ✅ | Mangalsutra 24" made inactive when the count went from 3 to 2. QA variant C made inactive. Nothing deleted. |
| P-24 | Variant missing from a partial push | QA SP-126910 (1 of 2 sent) | ✅ | Variant B stays active. Variant A got the new price. |
| P-25 | Several records in one run | Real product of SP-111187: 29 records in chunks of 10 | ✅ | Final Product holds the newest values: active, updated 2026-12-13 01:17. |

### 4.3 Existing products and SKUs

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-30 | Non-Shopify Product has the SKU | QA SP-126911 + QA Product 01th2000000ALRNAA4 | ✅ | The existing Product was linked: it got the Shopify ids and was renamed. A Standard Price Book entry was created (₹2,500). |
| P-31 | SKU already on another Shopify product | Real SP-278, then SP-801 | ✅ | SP-801's 4 variants got new Products, with DCC1-504MBL … in Product Code only. 118 SKUs are shared like this. |

### 4.4 Products without variants

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-40 | First time, no variants | Real SP-0; QA SP-126912 | ✅ | One Product at product level: price ₹1,25,000, compare-at ₹1,32,000. |
| P-41 | Again, no variants | Real SP-1; QA SP-126913 | ✅ | Same Product updated (price ₹500 → ₹550). |
| P-42 | Its single variant arrives | QA SP-126914 | ✅ | The same Product took the variant id, SKU and price ₹560. No second Product. |
| P-43 | Several variants arrive | QA SP-126916 | ✅ | 2 variant Products created. The product-level Product made inactive. |
| P-44 | Push without variants after variants | QA SP-126917 | ✅ | Type, family and status refreshed on the variant Products. Names and prices kept. No product-level Product added. |

### 4.5 Errors

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-50 | Product id blank | QA SP-126918 | ✅ | Failed: *"The Shopify product id is blank…"*. |
| P-51 | Variant without id | QA SP-126919 | ✅ | Failed, naming variant SPV-267780. No Product created. |
| P-52 | Value Salesforce refuses | QA SP-126920 (stock 99,999,999,999) | ✅ | Failed with the reason and the Product name. Nothing created. |
| P-53 | Corrected and set back to New | QA SP-126920 (stock → 5) | ✅ | Processed on the next run. |

### 4.6 Other rules

| # | Scenario | Record(s) | Result | Evidence |
|---|---|---|---|---|
| P-61 | Gift card | Real SP-2322 (10 pushes); QA SP-126925 (`gift_card?` true) | ✅ | Skipped. No Product or price created. See F6 for the 2 older gift Products. |
| P-62 | Lists longer than the field | QA SP-126923 | ✅ | Tags and Collections cut to 255 characters. |
| Family | Type in another case | QA SP-126924 (`  finger RING `) | ✅ | Family *Rings*. |
| P-60, P-63, P-64 | — | — | n/a | Not built, as the document says. |

## 5. Scheduling

### 5.1 Before the first scheduled run

1. **Decide F3** (the 6,905 abandoned-checkout customers). This is the only point that changes what the first run creates.
2. **Decide F4** (about 3,600 records that will stay Failed). No code change needed.
3. **Optional fixes before go-live:** F1 (no-name duplicate Contact) and F7 (country-only address). F1 matters most in production, where POS customers already exist.
4. **Clean up F5:** do not reset the 15,795 Failed staging orders until products are synced. Keep the real-time order trigger disabled until then.
5. Set the UAT release flow back to 7 days (finding F2 of the order report).

### 5.2 Backlog and run time

Measured in UAT with real data:

| | Customers | Products |
|---|---|---|
| New staging records now | 26,496 | 126,064 |
| Chunks of 10 (`SCOPE_SIZE`) | ~2,650 | ~12,600 |
| One chunk of 10 | 474 ms CPU, 37 queries, 31 saves, ~1.1 s | Worst case (13 variants each): 699 ms CPU, 33 queries, 32 saves, ~2.4 s |
| Governor limits used | well under 1% CPU, 19% of queries, 21% of saves | well under 2% CPU, 17% of queries, 21% of saves |
| First run, estimate | **about 1 hour** | **about 4 to 8 hours** (most products have 1 to 4 variants) |

The load checks were rolled back on purpose, so they changed nothing. The limits leave room for a larger scope, but 10 is safe and there is no need to change it.

Each batch's `run()` skips starting when the same batch is already running. A first product run lasting hours will not be started twice by the 15-minute schedule.

### 5.3 Order and schedule

Run in this order, so that every order finds its customer and products:

1. **Customers** at :00, :15, :30, :45: `ShopifyCustomerSyncBatch.scheduleEvery15Minutes()`.
2. **Products** at :05, :20, :35, :50: `ShopifyProductSyncBatch.scheduleEvery15Minutes()`.
3. **Orders** at :10, :25, :40, :55: only after the first product run has finished. Then set the Failed staging orders (F5) back to New.

Suggested first day:

1. Run the customer batch once by hand (`ShopifyCustomerSyncBatch.run()`) and wait for it to finish (about 1 hour).
2. Run the product batch once by hand (`ShopifyProductSyncBatch.run()`) and wait for it to finish (several hours).
3. Schedule all three. Then reset the Failed staging orders to New.
4. Check the Failed counts against the expected volumes:

| Object | Expected Failed after the first run |
|---|---|
| Staging Customer | about 3,600 (F4), plus a few C-35 and C-42 conflicts |
| Staging Product | close to 0 (none in real data) |
| Staging Product: Skipped | about 109 gift-card records |

### 5.4 Ongoing

- Failed records are never retried automatically. After correcting one, set it back to New.
- Shopify keeps sending: during this test 33 new staging customers and 124 new staging products arrived.

## 6. Test data left in UAT

All records below were created or changed by this test. QA records use phone numbers starting `+9188997`, emails `qacust.…@example.com`, names starting `QA`, Shopify customer ids `99000000000NN`, product ids `991000000000NN` and variant ids `9920000000NNNN`. All are tagged `QA-TEST-2026-12-15` (staging tags, or Contact Description).

**Customers**

- **QA staging customers SC-26634 to SC-26659**, with the Accounts and Contacts they created, for example `QA Vikram Sen`, `QA Agarwal Jewels & QA Sunil Mehta`, `Sharma Family (QA Ananya, QA Rohit)` and `Other Family (QA Newperson, QA Loose)`.
- **5 QA Contacts created without an Account:** QA Orphan Contact, QA Loose Same, QA Loose Other, QA Split A, QA Split B. The last two still have no Account.
- **Real staging customers processed:**
  - SC-2971, SC-18337, SC-18495, SC-18504, SC-18531 (Tandra Bose)
  - SC-9, SC-13, SC-13471 (Sumana Paul)
  - SC-11, SC-12, SC-15570
  - SC-215 (Failed)
  - SC-218
  - SC-137, SC-206
  - SC-4983
  - SC-139, SC-14392
  - SC-12780, SC-25516, SC-25517, SC-25520, SC-25522
  - SC-127, SC-128
  - SC-23213, SC-23261
  - SC-16664 (Failed)
  - SC-130, SC-199
  - SC-639 (Failed)
- **Real Accounts created or changed:**
  - `Jafri Family (Aftab, +919198930887)`: renamed by F1, with a second Contact `+919198930887`. Rename it back and delete that Contact if wanted.
  - `Das Family (Meera)` and `Iyer Family (Suresh)`: each got a second Contact.

**Products**

- **QA staging products SP-126899 to SP-126925**, with their Products, for example `QA P23 Drop - A`. Also QA Product `QA P30 Link` (01th2000000ALRNAA4), created as *QA P30 Legacy Product*.
- **Real staging products processed:** all New records of 19 Shopify products (659 records). They include the products of SP-11, SP-259, SP-271, SP-250, SP-87400, SP-2189, SP-87889, SP-126550, SP-125664, SP-120557, SP-111739, SP-111720, SP-2322, SP-278, SP-801, SP-0, SP-1, SP-111187. Their Products are real and correct, and the batch would have created the same.

**Not caused by this test:** the 21,925 Failed or Skipped staging orders (F5).
