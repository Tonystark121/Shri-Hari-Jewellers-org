# Shopify Product → Product and Price Book Entry

How a Shopify product received by Salesforce becomes Products and Standard Price Book entries, scenario by scenario.

| | |
|---|---|
| Source | Staging Product (`Staging_Product__c`) and Staging Product Variant (`Staging_Product_Variant__c`), filled by the product API `POST /shreehari/v1/products` |
| Result | Product (`Product2`) + Price Book Entry in the Standard Price Book |
| Processed by | Apex batch `ShopifyProductSyncBatch` |
| Last updated | 2026-12-04 |
| State | Product batch deployed to UAT on 2026-11-25 (0Afh2000000ER1xCAG); not scheduled. The gift-card skip (A12) **deployed to UAT on 2026-12-04** (0Afh2000000Ftc5CAC). Product Family and Type (A13) **deployed to UAT on 2026-12-04** (0Afh2000000FuwLCAS; 30/30 tests). No job scheduled. |

Related documents: [Customer](Shopify_Customer_To_Account_Contact.md), [Order](Shopify_Order_To_Order_OrderItem.md).

**How to read the Status column:** *Built* means the rule is in the code and has an automated test. *Not handled* means nothing is done for that case today.

---

## 1. The process in short

1. Shopify sends a product with its variants. Salesforce saves it as one Staging Product record with one Staging Product Variant record per variant, with Processing Status **New**. Every call creates new staging records, so staging is a full history of what was sent.
2. A scheduled job picks up the Staging Products that are **New**, oldest first.
3. **Each variant becomes one Product.** A variant has its own SKU, price and stock, and a Shopify order line names a variant. All variants of one Shopify product share the same Shopify Product Id and Shopify Product Title.
4. Each Product gets one entry in the **Standard Price Book** holding the variant's current price.
5. A Staging Product is handled as a whole. It ends as **Processed**, or as **Failed** with the reason in **Processing Error** and nothing created or changed for any of its variants. A **gift card** is not processed for now: it ends as **Skipped** (decision A12).
6. To retry a Failed record, correct the cause and set Processing Status back to **New**.

Loading order agreed: customers first, then products, then orders.

### Example

Shopify product "22K Gold Kundan Necklace" with two variants:

| Shopify variant | Product in Salesforce | Standard price |
|---|---|---|
| `22K / 16 inch`, price 12500000 | 22K Gold Kundan Necklace - 22K / 16 inch | ₹1,25,000.00 |
| `22K / 18 inch`, price 13800000 | 22K Gold Kundan Necklace - 22K / 18 inch | ₹1,38,000.00 |

---

## 2. Why a Price Book Entry is needed

- A Product has no price field. In Salesforce a product's price exists only as a Price Book Entry.
- An Order line cannot be saved without one. Shopify orders will be stored as standard Orders, and every Order line must point at a Price Book Entry.
- The Standard Price Book entry is the base that any other price book would build on.

The entry holds the **current** Shopify price. Each order line keeps the price it was sold at, so a later price change never alters past orders.

---

## 3. Decisions and assumptions

### 3.1 Decisions taken

| # | Decision | Date |
|---|---|---|
| A1 | One Product per Shopify variant, not one per Shopify product. Products on the store have several variants (purity, size, length) with mostly different prices. | 2026-11-25 |
| A2 | Standard Price Book only. No separate Shopify price book. | 2026-11-25 |
| A3 | Standard Order and Order Product will be used for Shopify orders (not custom objects). | 2026-11-25 |
| A4 | The variant's price is the Product's price. The product-level price is used only when a product is sent without variants. | 2026-11-25 |
| A5 | Prices always arrive in paise and are divided by 100. | 2026-11-25 |
| A6 | Variant options are read by the names `Purity`, `Size` and `Length`. | 2026-11-25 |
| A7 | Shopify's stock (`inventory_quantity`) is written to the existing field Available Quantity. No new stock field. | 2026-11-25 |
| A8 | Weight, weight unit and net weight are saved on the Product. | 2026-11-25 |
| A9 | One image, the tags and other useful values are saved on the Product (section 6). | 2026-11-25 |
| A10 | A standard field is used wherever one exists; a new field is created only when there is none. | 2026-11-25 |
| A11 | The managed package `HIC_ShopifySync` is not used. | 2026-11-17 |
| A13 | The standard Product Family is set from the Shopify product type, grouped into 14 families (section 6a); a blank or unlisted type gives Other. The grouping is kept in the Apex class (no custom metadata). The standard Product Type is Base (a single sellable item). Existing Products are not backfilled. | 2026-12-04 |
| A12 | Gift cards are not processed for now, until their handling is agreed with the client. A Staging Product is a gift card when Shopify's `gift_card?` flag is true, **or** its Product Type contains "gift" in any letter case (today: "Gift Voucher" and "Gift"). It ends as **Skipped**: no Product, no price, its variants left unlinked, and a Product already in Salesforce is left exactly as it is. | 2026-12-04 |

### 3.2 Assumptions

These were not decided explicitly. They are how the process behaves today; each can be changed.

| # | Assumption |
|---|---|
| S1 | A product sent without variants becomes one Product at product level, priced from the product. |
| S2 | Active follows Shopify's `status`: `active` (or no status sent) is active; `draft` and `archived` are inactive. Out of stock does not make a Product inactive. |
| S3 | `updated_at` is used to ignore an older push that arrives after a newer one. `status` and `updated_at` are not in Shopify's documented product properties; the real records carry them as extra values. If they are not sent, the product is active and pushes are applied in the order received. |
| S4 | Salesforce allows a SKU on only one Product. When a second variant has the same SKU, the first Product keeps it in Product SKU and the other holds it in Product Code only. |
| S5 | When an existing Product is linked by SKU, Shopify's values replace its name, description, stock and the other mapped values. |
| S6 | A blank SKU or blank stock from Shopify does not clear the value in Salesforce. Every other mapped value mirrors Shopify, including blanks. |
| S7 | Weight is taken from `weight_in_unit` together with `weight_unit`, so it reads as "42.35 g" or "10 kg". (`weight` alone is always grams.) |
| S8 | Net weight is read from the variant metafield `custom.net_weight`. None of the real records received so far carry it; the key comes from the sample. |
| S9 | The image is saved as a link in the standard field Display URL. No picture is stored in Salesforce. |
| S10 | A variant missing from a later push is made inactive only when that push carried the complete list (the number of variants sent equals `variants_count`). |
| S11 | Products are never deleted by this process, only made inactive, because orders, purchases and assets may point at them. |
| S12 | When an older push is ignored, or a value is left out, nothing is written on the staging record. It is still marked Processed. |
| S13 | Replaced by decision A12: gift card products are Skipped for now. |
| S14 | No price history is kept on the Product. The staging records are the history. |
| S15 | A Staging Product has no link to a Product, because one staging product can become many Products. The link is on each Staging Product Variant. A product sent without variants therefore has no link from staging; its Product is found by Shopify Product Id. |

---

## 4. Scenarios: products with variants

| ID | Scenario | What happens | Status |
|---|---|---|---|
| P-01 | Product with several variants | One Product per variant, named `<product title> - <variant title>`. Each gets its own Standard Price Book entry. | Built | - Tested working fine
| P-02 | Product with only the default variant (`Default Title`) | One Product, named with the product title alone. | Built | - Tested working fine
| P-03 | Variant without a title | Named with the product title alone. | Built |  - Tested working fine
| P-04 | Product title blank | Name is the handle. If that is blank too, `Shopify product <id>`. | Built | -  - Tested working fine
| P-05 | Variant price differs from the product price | The variant price is used. | Built | - Tested working fine
| P-06 | Variant price blank | Standard price is 0, so the Product can still be put on an order. | Built | - [currently there is no variant with price null and that obvious too.]
| P-07 | Variant has no SKU | Product SKU and Product Code are left as they are (blank on a new Product). The Product is identified by its Shopify Variant Id. | Built | - Tested working fine
| P-08 | Two variants have the same SKU | Both become Products. The first holds the SKU in Product SKU; the other holds it in Product Code only (assumption S4). | Built | -> tested working
| P-09 | Options named Purity, Size, Length | Saved in the fields Purity, Size and Length, whatever their order and letter case. | Built | -> tested
| P-10 | Options with other names (for example Color, Finish) | Kept in Variant Options, for example `Purity: 22K, Finish: Matte`. | Built |
| P-11 | Variant carries option values but no names | Names are taken from the product's option list by position. | Built |
| P-12 | Variant has its own image | That image's link is saved. | Built | -> tested
| P-13 | Variant has no image | The product's featured image; if that carries only an id, the image with that id in the image list; otherwise the first image. | Built | -> tested
| P-14 | Image link starts with `//` | `https:` is put in front. | Built |
| P-15 | Shopify status is draft or archived | The Product is inactive. Its price is still saved. | Built | -> tested
| P-16 | Out of stock | The Product stays active. Available Quantity shows 0. | Built | -> irreleant
| P-17 | Id sent as `gid://shopify/Product/123` | Treated as `123`. Both forms are the same product or variant. | Built | -> tested irrelevant

---

## 5. Scenarios: updates, existing products and special cases

### 5.1 The same product sent again

| ID | Scenario | What happens | Status |
|---|---|---|---|
| P-20 | Variant id already on a Product | That Product is updated. No new Product. | Built | -> tested
| P-21 | Price changed | The Standard Price Book entry is set to the latest price. Existing orders are not affected. | Built | -> tested
| P-22 | An older push arrives after a newer one | Ignored: nothing changes. The staging record is marked Processed. | Built | -> tested this indicates always sort in order by created and then process the staging records
| P-23 | A variant is missing from a later, complete push | Its Product is made inactive. Nothing is deleted. | Built | -> not in uat data, simple terms first push 3 variant, again push 2 variant then 3rd variant is deactivated only when varaint count change only
| P-24 | A variant is missing from a partial push | Nothing is made inactive. | Built | -> not in uat data
| P-25 | Several staging records for one product in one run | Applied in the order received; the newest values remain. | Built | -> tested

### 5.2 Products already in Salesforce

| ID | Scenario | What happens | Status |
|---|---|---|---|
| P-30 | A Product that is not from Shopify has the variant's SKU | That Product is linked: it gets the Shopify ids and is updated from Shopify. A Standard Price Book entry is created if it has none. This is how the existing `SH-…` products join. | Built |
| P-31 | The SKU is on a Product already linked to a different Shopify variant | It is not taken over. A new Product is created with the SKU in Product Code only. | Built | -> tested

### 5.3 Product sent without variants

| ID | Scenario | What happens | Status |
|---|---|---|---|
| P-40 | First time, no variants sent | One Product at product level. Price and compare-at price come from the product. | Built | -> tested
| P-41 | Sent again without variants | The same Product is updated. | Built | -> tested
| P-42 | Its single variant arrives later | The same Product takes the variant id and the variant's values. No second Product. | Built | -> not possible case
| P-43 | Several variants arrive later | One Product per variant is created. The product-level Product is made inactive. | Built |
| P-44 | Variants are already Products, and a push comes without variants | Only what belongs to the whole product is refreshed on them (title, type, vendor, description, tags, collections, status). Names, prices and stock are kept. No product-level Product is added. | Built |

### 5.4 Failures

| ID | Scenario | What happens | Status |
|---|---|---|---|
| P-50 | Shopify product id blank | Failed: "The Shopify product id is blank". | Built |
| P-51 | A variant has no id | The whole Staging Product is Failed, naming the variant. No variant of that product is created. | Built |
| P-52 | Salesforce refuses a value (for example a stock figure too large for the field) | The whole Staging Product is Failed with Salesforce's reason and the Product's name. Nothing is left half created. | Built |
| P-53 | Failed record corrected and set back to New | Processed on the next run. | Built |

### 5.5 Not handled today

| ID | Case | Note |
|---|---|---|
| P-60 | Product deleted in Shopify | The API has no such call. Nothing happens in Salesforce. |
| P-61 | Gift card product: `gift_card?` true, or Product Type containing "gift" (any case) | **Skipped**. No Product or price created or changed; variants left unlinked; an existing Product left as it is. Set back to New once gift cards are decided and the rule is changed (decision A12). |
| P-62 | Collections, tags or image lists longer than the field | Cut to 255 characters (image: only one link is kept). The full values stay on staging. |
| P-63 | Price history | Not kept (assumption S14). |
| P-64 | Showing the picture on the Product page | Only the link is stored. A picture field can be added if wanted. |

---

## 6. Where each Shopify value goes

### On the Product

| Product field | Shopify value | Standard or new |
|---|---|---|
| Product Name | `title` + " - " + variant `title` | Standard |
| Product SKU | variant `sku` (unique in Salesforce) | Standard |
| Product Code | variant `sku` | Standard |
| Product Description | `description` as plain text, first 4,000 characters | Standard |
| Active | `status` | Standard |
| Display URL | image link (section 4, P-12 to P-14) | Standard |
| Available Quantity | variant `inventory_quantity` | Existing |
| Shopify Variant Id (unique) | variant `id` | New |
| Shopify Product Id | product `id` | New |
| Shopify Product Title | `title` | New |
| Purity, Size, Length | variant option values, by option name | New |
| Variant Options | all variant options as text | New |
| Weight, Weight Unit | variant `weight_in_unit`, `weight_unit` | New |
| Net Weight | variant `metafields.custom.net_weight` | New |
| Compare At Price | variant `compare_at_price` ÷ 100 | New |
| Shopify Tags | `tags`, comma separated | New |
| Collections | collection names, comma separated | New |
| Shopify Product Type | `type` | New |
| Product Family (standard) | `type`, grouped as in section 6a. Other when no type or not listed. Follows every push | Standard |
| Product Type (standard) | Always **Base**, set only when the Product is created. Salesforce does not allow it to be changed on an existing Product | Standard |
| Vendor | `vendor` | New |
| Barcode | variant `barcode` | New |
| Handle | `handle` | New |
| Shopify Updated At | `updated_at` | New |

Standard fields that could not be used: Product Family has only the value `None`, so the product type has its own field; the standard weight fields are not available in this org.

### 6a. Product Family by Shopify product type

Kept in `ShopifyProductSyncBatch` (`TYPES_BY_FAMILY`), matched ignoring letter case and surrounding spaces. A type Shopify sends that is not listed gets **Other**; mapping it needs a change to the class and a deploy. Product counts are the distinct Shopify products in UAT staging on 2026-12-04.

| Product Family | Shopify product types | Products |
|---|---|---|
| Earrings | Drop, Jhumka, Stud, Dangler, Hoop, J-Hoop, Chandbali, Sui Dhaga Earrings, Earrings, Ear Chain, Ear Cuff | 1,059 |
| Necklaces | Necklace, Necklace Set, Long Necklace, Layered Necklace, Lariat Necklace, Choker, Choker Set, Multi Strand Pearl, Single Strand Pearl | 789 |
| Pendants | Pendant, Pendant Set, Chain Pendant, Chain Pendant Set, Chain & Pendant | 538 |
| Chains | Chain | 249 |
| Mangalsutra | Mangalsutra, Mangalsutra Set | 82 |
| Bangles & Kadas | Bangle, Bangle Set, Single Bangle, Kada, Mantasha | 828 |
| Bracelets | Bracelet, Bracelets, Chain Bracelet, Bolo Bracelet, Flexible Bracelet, Charm Bracelet, Hand Harness | 309 |
| Rings | Finger Ring | 400 |
| Nose | Nose Ring, Nose Pin | 88 |
| Hair & Head | Maang Tika, Damini, Passa, Crown, Hair Brooch | 186 |
| Waist, Arm & Anklet | Waist Belt, Flexible Waist Belt, Chain Waist Band, Armlet, Armlets, Anklet | 42 |
| Accessories | Brooch, Kurta Buttons, Key Ring, Silverware | 99 |
| Gift Voucher | Gift Voucher, Gift (skipped by decision A12 for now) | 9 |
| Other | No type sent, or a type not yet mapped | 14 |

### On the Standard Price Book Entry

| Field | Value |
|---|---|
| List Price | variant `price` ÷ 100 (product `price` ÷ 100 when no variants were sent) |
| Active | Always ticked |

### Not copied

These stay readable on the staging records: all images after the chosen one, media, category, product metafields, variant metafields other than net weight, selling plans, `price_min`, `price_max`, `price_varies`, `available`, `taxable`, `requires_shipping`, `inventory_policy`, `published_at`, `created_at`, `url`, `total_inventory`.

---

## 7. Components

| Type | Name |
|---|---|
| Apex class | `ShopifyProductSyncBatch` (batch and schedulable) |
| Apex test | `ShopifyProductSyncBatchTest` (30 tests) |
| Product fields (18) | `Shopify_Variant_Id__c`, `Shopify_Product_Id__c`, `Shopify_Product_Title__c`, `Purity__c`, `Size__c`, `Length__c`, `Variant_Options__c`, `Weight__c`, `Weight_Unit__c`, `Net_Weight__c`, `Compare_At_Price__c`, `Shopify_Tags__c`, `Shopify_Product_Type__c`, `Vendor__c`, `Collections__c`, `Barcode__c`, `Handle__c`, `Shopify_Updated_At__c` |
| Staging Product field | `Processed_At__c`; Processing Status value **Skipped** (gift cards, A12) |
| Staging Product Variant field | `Salesforce_Product__c` (the Product that variant became) |
| Layouts | Staging Product Layout and Staging Product Variant Layout: the staging fields above added |
| Picklist | Product Family: 14 families added (Earrings … Other) to the existing value None |

**Running it**

- Once, by hand: `ShopifyProductSyncBatch.run();`
- Every 15 minutes: `ShopifyProductSyncBatch.scheduleEvery15Minutes();` (four scheduled jobs named "Shopify Product Sync", at 5, 20, 35 and 50 minutes past the hour, after the customer jobs).

---

## 8. What the five real UAT records will become

Staging records SP-5 to SP-9, as received on 18–19 Nov 2026.

| Staging | Products created | Standard price |
|---|---|---|
| SP-5, 18K Diamond Stud Earrings, 1 variant without a title, SKU `NK-KUN-22K-16` | 18K Diamond Stud Earrings | ₹1,25,000.00 (variant price; the product price says ₹30,000) |
| SP-6, 18K Diamond Stud Pendent, no variants | 18K Diamond Stud Pendent (product level) | ₹30,000.00 |
| SP-7, TW Swing Cars for Kids, 3 variants | … - Violet, … - Yellow, … - Green | ₹2,999.00 each |
| SP-8, TW Nesting Cubes, 2 variants | … - Black (stock 9), … - Blue (stock 4) | ₹799.00 each, compare-at ₹899.00 |
| SP-9, Office Chair, default variant | Office Chair | ₹2,500.00 |

SP-0 to SP-4 are earlier test records. They are also New and are processed first in the same run. They have no variant records, so they become product-level Products:

- SP-0 and SP-1 share one Shopify product id: one Product, "22K Gold Kundan Necklace", ₹1,25,000.00.
- SP-2 and SP-4 share the product id of SP-5: one Product, "18K Diamond Stud Earrings", ₹30,000.00. When SP-5 follows with its single variant, that same Product takes the variant id and the price becomes ₹1,25,000.00 (scenario P-42). SP-5 therefore adds no new Product.
- SP-3 (`gid://shopify/Product/999`, no title, price 1250.5): one Product, "Shopify product 999", ₹12.51.

Processing all ten records gives 10 Products and 10 Standard Price Book entries.

---

## 9. Change log

| Date | Change |
|---|---|
| 2026-11-24 | First draft. Nothing decided. |
| 2026-11-25 | Salesforce Product lookup removed from Staging Product (one staging product can become many Products); kept on Staging Product Variant. |
| 2026-11-25 | Decisions A1 to A10 taken. Product process built and validated. Document rewritten to match the code. Found during build: Salesforce allows a SKU on only one Product (assumption S4). |
| 2026-12-04 | Decision A12: gift cards are Skipped until handled with the client - Shopify's `gift_card?` flag, or a Product Type containing "gift" in any case. New Processing Status value Skipped on Staging Product. Found in UAT data: no product carries the gift-card flag (27,317 staging products; 9,108 order lines with `gift_card` all false); ShreeHari's "Gift Voucher - GV…" products are ordinary Shopify products (Product Type "Gift Voucher", SKU GV…, stock tracked), so the Product Type rule is what holds them back. Two test SKUs renamed because UAT now holds real Products with the sample necklace's SKUs. Validated check-only: 3 components, 25 tests, 0 failures (0Afh2000000FtDtCAK). **Deployed to UAT** the same day (0Afh2000000Ftc5CAC). Deploying the classes without the Skipped value was tried check-only first and fails: the picklist is restricted. |
| 2026-12-04 | Decision A13: standard Product Family from the Shopify product type (60 types into 14 families, Other for blank or unlisted; grouping kept in the class, no custom metadata, on the user's direction); standard Product Type Base. Found while validating: Salesforce refuses to change Product Type on an existing Product ("You can only update a product from Type simple to bundle"), so Base is set only on a new Product and an existing or linked Product keeps its type. Existing UAT Products are not backfilled (user). Validated check-only: 3 components, 30 tests, 0 failures (0Afh2000000Fut7CAC). **Deployed to UAT** the same day (0Afh2000000FuwLCAS). |
