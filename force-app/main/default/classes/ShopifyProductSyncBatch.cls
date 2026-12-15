/**
 * Turns Shopify products held in Staging_Product__c (and their variants in
 * Staging_Product_Variant__c) into Products and Standard Price Book entries.
 * Every rule is listed, with its scenario number, in
 * docs/Shopify_Product_To_Product2_PriceBook.md.
 *
 * One Product is one Shopify variant: a variant has its own SKU, price and
 * stock, and a Shopify order line names a variant. The variants of one
 * Shopify product share Shopify Product Id and Shopify Product Title.
 *
 * Picks up staging records with Processing Status "New", oldest first, and
 * for each one:
 *
 *   - finds each variant's Product by Shopify Variant Id; failing that, the
 *     Product with the variant's SKU that is not linked to Shopify yet;
 *     otherwise creates the Product;
 *   - sets the Standard Price Book entry to the variant's price (sent in
 *     paise, stored in rupees);
 *   - a product sent without variants becomes one Product at product level,
 *     which takes the variant's id when the variant arrives later;
 *   - a variant left out of a complete variant list is made inactive;
 *   - Product Family is the family of the Shopify product type
 *     (TYPES_BY_FAMILY; Other when the type is blank or not listed) and
 *     follows every push; Product Type is Base on a new
 *     Product (Salesforce does not allow it to be changed afterwards, so an
 *     existing Product keeps the type it has).
 *
 * A gift card is not processed for now: a staging product whose gift_card?
 * flag is true, or whose Product Type contains "gift" in any case (Gift
 * Voucher, Gift), ends as Skipped and nothing is created or changed for it -
 * no Product, no price, its variants left unlinked. How gift cards are
 * handled is still to be agreed with the client; a Skipped record is
 * processed once its Processing Status is set back to New (after this rule
 * is changed).
 *
 * A staging record is handled as a whole: it ends as Processed, or as Failed
 * with the reason in Processing Error and nothing created or changed. A
 * Failed record is processed again once its Processing Status is set back to
 * New.
 *
 * Schedulable: each run starts one batch, unless one is still running. Runs
 * in system mode.
 */
public without sharing class ShopifyProductSyncBatch implements Database.Batchable<SObject>, Schedulable {

    public static final String STATUS_NEW = 'New';
    public static final String STATUS_PROCESSED = 'Processed';
    public static final String STATUS_SKIPPED = 'Skipped';
    public static final String STATUS_FAILED = 'Failed';

    /** A Product Type containing this, in any case, marks a gift card (Gift Voucher, Gift). */
    @TestVisible
    private static final String GIFT_TYPE_MARK = 'gift';

    /**
     * Salesforce's standard Product Type: Base is a single sellable item.
     * Every Shopify variant is one (Bundle and Set mean products made of
     * other products in Salesforce, which a "Necklace Set" is not).
     */
    @TestVisible
    private static final String PRODUCT_TYPE_BASE = 'Base';

    /** The Product Family of a Shopify product type with no Product Family Mapping, or none at all. */
    @TestVisible
    private static final String FAMILY_OTHER = 'Other';

    /**
     * The Product Family of each Shopify product type, as agreed on
     * 2026-12-04. Every value must be a value of the standard Product Family
     * picklist. A type Shopify starts sending later goes to Other until it
     * is added here.
     */
    @TestVisible
    private static final Map<String, List<String>> TYPES_BY_FAMILY = new Map<String, List<String>>{
        'Earrings' => new List<String>{ 'Drop Earrings', 'Jhumka Earrings', 'Stud Earrings', 'Dangler Earrings', 'Hoop Earrings', 'J-Hoop Earrings', 'Chandbali Earrings', 'Sui Dhaga Earrings', 'Earrings', 'Ear Chain', 'Ear Cuff' },
        'Necklaces' => new List<String>{ 'Necklace', 'Necklace Set', 'Long Necklace', 'Layered Necklace', 'Lariat Necklace', 'Choker', 'Choker Set', 'Multi Strand Pearl', 'Single Strand Pearl' },
        'Pendants' => new List<String>{ 'Pendant', 'Pendant Set', 'Chain Pendant', 'Chain Pendant Set', 'Chain & Pendant' },
        'Chains' => new List<String>{ 'Chain' },
        'Mangalsutra' => new List<String>{ 'Mangalsutra', 'Mangalsutra Set' },
        'Bangles & Kadas' => new List<String>{ 'Bangle', 'Bangle Set', 'Single Bangle', 'Kada', 'Mantasha' },
        'Bracelets' => new List<String>{ 'Bracelet', 'Bracelets', 'Chain Bracelet', 'Bolo Bracelet', 'Flexible Bracelet', 'Charm Bracelet', 'Hand Harness' },
        'Rings' => new List<String>{ 'Finger Ring' },
        'Nose' => new List<String>{ 'Nose Ring', 'Nose Pin' },
        'Hair & Head' => new List<String>{ 'Maang Tika', 'Damini', 'Passa', 'Crown', 'Hair Brooch' },
        'Waist, Arm & Anklet' => new List<String>{ 'Waist Belt', 'Flexible Waist Belt', 'Chain Waist Band', 'Armlet', 'Armlets', 'Anklet' },
        'Accessories' => new List<String>{ 'Brooch', 'Kurta Buttons', 'Key Ring', 'Silverware' },
        'Gift Voucher' => new List<String>{ 'Gift Voucher', 'Gift' }
    };

    private static Map<String, String> familiesByType;

    /**
     * The Product Family of a Shopify product type (matched ignoring letter
     * case and surrounding spaces). Other when the type is blank or not in
     * TYPES_BY_FAMILY.
     */
    @TestVisible
    private static String familyFor(String shopifyProductType) {
        if (familiesByType == null) {
            familiesByType = new Map<String, String>();
            for (String family : TYPES_BY_FAMILY.keySet()) {
                for (String shopifyType : TYPES_BY_FAMILY.get(family)) {
                    familiesByType.put(shopifyType.toLowerCase(), family);
                }
            }
        }
        String family = String.isBlank(shopifyProductType)
            ? null
            : familiesByType.get(shopifyProductType.trim().toLowerCase());
        return family == null ? FAMILY_OTHER : family;
    }

    /** Records per batch execution; each one needs several queries and saves. */
    public static final Integer SCOPE_SIZE = 10;

    private static final String DEFAULT_VARIANT_TITLE = 'Default Title';
    private static final String SHOPIFY_STATUS_ACTIVE = 'active';
    private static final String HOW_TO_RETRY = ' After correcting it, set Processing Status back to New to process this record again.';

    // =====================================================================
    // Scheduling
    // =====================================================================

    public void execute(SchedulableContext context) {
        run();
    }

    /** Starts a batch, unless one is already queued or running. Returns the job id, or null. */
    public static Id run() {
        Integer active = [
            SELECT COUNT()
            FROM AsyncApexJob
            WHERE JobType = 'BatchApex'
              AND ApexClass.Name = 'ShopifyProductSyncBatch'
              AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
            WITH SYSTEM_MODE
        ];
        return active > 0 ? null : Database.executeBatch(new ShopifyProductSyncBatch(), SCOPE_SIZE);
    }

    /**
     * Schedules a run every 15 minutes (four hourly jobs, at :05, :20, :35
     * and :50, after the customer sync). Run once from Anonymous Apex:
     *   ShopifyProductSyncBatch.scheduleEvery15Minutes();
     */
    public static void scheduleEvery15Minutes() {
        for (String minute : new List<String>{ '5', '20', '35', '50' }) {
            System.schedule(
                'Shopify Product Sync :' + minute.leftPad(2, '0'),
                '0 ' + minute + ' * * * ?',
                new ShopifyProductSyncBatch()
            );
        }
    }

    // =====================================================================
    // Batch
    // =====================================================================

    public Database.QueryLocator start(Database.BatchableContext context) {
        return Database.getQueryLocator(pendingQuery(), AccessLevel.SYSTEM_MODE);
    }

    /** The staging records waiting to be processed, oldest first. */
    @TestVisible
    private static String pendingQuery() {
        return 'SELECT Id, Name, Shopify_Id__c, Title__c, Handle__c, Product_Type__c, Vendor__c, Price__c, '
            + 'Compare_At_Price__c, Description__c, Tags__c, Collections__c, Featured_Image__c, Images__c, '
            + 'Options__c, Options_With_Values__c, Variants_Count__c, Has_Only_Default_Variant__c, '
            + 'Gift_Card__c, Additional_Properties__c '
            + 'FROM Staging_Product__c '
            + 'WHERE Processing_Status__c = \'' + STATUS_NEW + '\' '
            + 'ORDER BY CreatedDate, Id';
    }

    public void execute(Database.BatchableContext context, List<Staging_Product__c> rows) {
        Map<Id, List<Staging_Product_Variant__c>> variantsByRow = new Map<Id, List<Staging_Product_Variant__c>>();
        for (Staging_Product_Variant__c variant : [
            SELECT Id, Name, Staging_Product__c, Id__c, SKU__c, Title__c, Price__c, Compare_At_Price__c,
                   Inventory_Quantity__c, Barcode__c, Option1__c, Option2__c, Option3__c, Options_With_Values__c,
                   Weight_In_Unit__c, Weight_Unit__c, Metafields__c, Image__c, Featured_Image__c
            FROM Staging_Product_Variant__c
            WHERE Staging_Product__c IN :rows
            WITH SYSTEM_MODE
            ORDER BY CreatedDate, Id
        ]) {
            if (!variantsByRow.containsKey(variant.Staging_Product__c)) {
                variantsByRow.put(variant.Staging_Product__c, new List<Staging_Product_Variant__c>());
            }
            variantsByRow.get(variant.Staging_Product__c).add(variant);
        }

        List<Staging_Product__c> results = new List<Staging_Product__c>();
        List<Staging_Product_Variant__c> variantResults = new List<Staging_Product_Variant__c>();

        for (Staging_Product__c row : rows) {
            Staging_Product__c result = new Staging_Product__c(Id = row.Id, Processed_At__c = System.now());

            // Gift cards are held back until their handling is agreed.
            if (isGiftCard(row)) {
                result.Processing_Status__c = STATUS_SKIPPED;
                result.Processing_Error__c = null;
                results.add(result);
                continue;
            }

            List<Staging_Product_Variant__c> variants = variantsByRow.containsKey(row.Id)
                ? variantsByRow.get(row.Id)
                : new List<Staging_Product_Variant__c>();
            Savepoint beforeRow = Database.setSavepoint();
            try {
                Outcome outcome = process(row, variants);
                result.Processing_Status__c = STATUS_PROCESSED;
                result.Processing_Error__c = null;
                for (Staging_Product_Variant__c variant : variants) {
                    Id productId = outcome.productIdByVariantId.get(shopifyIdOf(variant.Id__c));
                    if (productId != null) {
                        variantResults.add(new Staging_Product_Variant__c(Id = variant.Id, Salesforce_Product__c = productId));
                    }
                }
            } catch (SyncException e) {
                Database.rollback(beforeRow);
                markFailed(result, e.getMessage());
            } catch (Exception e) {
                Database.rollback(beforeRow);
                markFailed(result, 'Unexpected error: ' + e.getTypeName() + ': ' + e.getMessage() + '\n' + e.getStackTraceString());
            }
            results.add(result);
        }

        Database.update(results, false, AccessLevel.SYSTEM_MODE);
        Database.update(variantResults, false, AccessLevel.SYSTEM_MODE);
    }

    public void finish(Database.BatchableContext context) {
        System.debug('ShopifyProductSyncBatch processed successfully.');
    }

    /** True for a gift card: Shopify's gift_card? flag, or a Product Type containing "gift" in any case. */
    @TestVisible
    private static Boolean isGiftCard(Staging_Product__c row) {
        return row.Gift_Card__c == true
            || (String.isNotBlank(row.Product_Type__c) && row.Product_Type__c.containsIgnoreCase(GIFT_TYPE_MARK));
    }

    private static void markFailed(Staging_Product__c result, String reason) {
        result.Processing_Status__c = STATUS_FAILED;
        result.Processing_Error__c = reason.left(32768);
    }

    // =====================================================================
    // One staging record
    // =====================================================================

    private static Outcome process(Staging_Product__c row, List<Staging_Product_Variant__c> stagedVariants) {
        Outcome outcome = new Outcome();
        Source source = new Source(row);

        if (String.isBlank(source.productId)) {
            throw new SyncException('The Shopify product id is blank, so the product cannot be identified.');
        }

        // The variants sent, by Shopify variant id; the same id twice keeps the later one.
        Map<String, Staging_Product_Variant__c> variants = new Map<String, Staging_Product_Variant__c>();
        for (Staging_Product_Variant__c variant : stagedVariants) {
            String variantId = shopifyIdOf(variant.Id__c);
            if (String.isBlank(variantId)) {
                throw new SyncException(
                    'Variant ' + variant.Name + ' has no Shopify variant id, so it cannot be identified. Nothing was created or changed for this product.'
                    + HOW_TO_RETRY
                );
            }
            variants.put(variantId, variant);
        }

        // What Salesforce already holds for this Shopify product
        Map<String, Product2> knownByVariantId = new Map<String, Product2>();
        List<Product2> knownOfProduct = new List<Product2>();
        Product2 productLevel = null;
        for (Product2 known : [
            SELECT Id, Shopify_Variant_Id__c, Shopify_Product_Id__c, Shopify_Updated_At__c
            FROM Product2
            WHERE Shopify_Product_Id__c = :source.productId OR Shopify_Variant_Id__c IN :variants.keySet()
            WITH SYSTEM_MODE
            ORDER BY CreatedDate, Id
        ]) {
            // An older push that arrives after a newer one is not applied.
            if (source.updatedAt != null && known.Shopify_Updated_At__c != null && known.Shopify_Updated_At__c > source.updatedAt) {
                return outcome;
            }
            if (String.isNotBlank(known.Shopify_Variant_Id__c)) {
                knownByVariantId.put(known.Shopify_Variant_Id__c, known);
            } else if (productLevel == null) {
                productLevel = known;
            }
            if (known.Shopify_Product_Id__c == source.productId) {
                knownOfProduct.add(known);
            }
        }

        if (variants.isEmpty()) {
            syncWithoutVariants(source, row, knownOfProduct, productLevel, outcome);
        } else {
            syncVariants(source, row, variants, knownByVariantId, knownOfProduct, productLevel, outcome);
        }
        return outcome;
    }

    // ---------------------------------------------------------------------
    // A product sent with its variants: one Product per variant
    // ---------------------------------------------------------------------

    private static void syncVariants(
        Source source,
        Staging_Product__c row,
        Map<String, Staging_Product_Variant__c> variants,
        Map<String, Product2> knownByVariantId,
        List<Product2> knownOfProduct,
        Product2 productLevel,
        Outcome outcome
    ) {
        Map<String, Product2> productBySku = productsBySku(variants.values());
        Set<Id> used = new Set<Id>();
        Set<String> skusTaken = new Set<String>();

        List<String> variantIds = new List<String>(variants.keySet());
        List<Product2> records = new List<Product2>();
        List<Decimal> prices = new List<Decimal>();

        for (String variantId : variantIds) {
            Staging_Product_Variant__c variant = variants.get(variantId);

            Product2 existing = knownByVariantId.get(variantId);
            if (existing == null && productLevel != null && variants.size() == 1 && !used.contains(productLevel.Id)) {
                // The product was first sent without variants; its only variant has now arrived.
                existing = productLevel;
            }
            String sku = clean(variant.SKU__c);
            Product2 skuHolder = sku == null ? null : productBySku.get(sku.toLowerCase());
            if (existing == null && skuHolder != null && !used.contains(skuHolder.Id)
                && String.isBlank(skuHolder.Shopify_Variant_Id__c) && String.isBlank(skuHolder.Shopify_Product_Id__c)) {
                // A Product that is not from Shopify yet has this SKU: it is this variant.
                existing = skuHolder;
            }

            Product2 record = existing == null ? new Product2() : new Product2(Id = existing.Id);
            if (existing != null) {
                used.add(existing.Id);
            }
            source.applyTo(record);
            applyVariant(record, source, row, variant, variantId);
            // Product SKU is unique in Salesforce: a SKU another Product holds stays in Product Code only.
            if (sku != null) {
                Boolean heldByAnother = skuHolder != null && skuHolder.Id != record.Id;
                if (!heldByAnother && !skusTaken.contains(sku.toLowerCase())) {
                    record.StockKeepingUnit = sku.left(180);
                    skusTaken.add(sku.toLowerCase());
                }
            }
            records.add(record);
            prices.add(rupees(variant.Price__c));
        }

        saveProducts(records, source);
        for (Integer i = 0; i < records.size(); i++) {
            outcome.productIdByVariantId.put(variantIds[i], records[i].Id);
        }
        savePrices(records, prices, source);

        // Products of this Shopify product that are no longer current
        List<Product2> retired = new List<Product2>();
        Boolean completeList = row.Variants_Count__c != null && row.Variants_Count__c == variants.size();
        for (Product2 known : knownOfProduct) {
            if (used.contains(known.Id)) {
                continue;
            }
            Boolean isProductLevel = String.isBlank(known.Shopify_Variant_Id__c);
            if (isProductLevel || completeList) {
                retired.add(new Product2(Id = known.Id, IsActive = false));
            }
        }
        if (!retired.isEmpty()) {
            save(retired, false, 'Product', source);
        }
    }

    /** The Product holding each of the variants' SKUs, by SKU in lower case (a SKU is on one Product at most). */
    private static Map<String, Product2> productsBySku(List<Staging_Product_Variant__c> variants) {
        Set<String> skus = new Set<String>();
        for (Staging_Product_Variant__c variant : variants) {
            if (String.isNotBlank(variant.SKU__c)) {
                skus.add(variant.SKU__c.trim());
            }
        }
        Map<String, Product2> bySku = new Map<String, Product2>();
        if (skus.isEmpty()) {
            return bySku;
        }
        for (Product2 holder : [
            SELECT Id, StockKeepingUnit, Shopify_Variant_Id__c, Shopify_Product_Id__c
            FROM Product2
            WHERE StockKeepingUnit IN :skus
            WITH SYSTEM_MODE
        ]) {
            bySku.put(holder.StockKeepingUnit.trim().toLowerCase(), holder);
        }
        return bySku;
    }

    private static void applyVariant(
        Product2 record, Source source, Staging_Product__c row, Staging_Product_Variant__c variant, String variantId
    ) {
        record.Shopify_Variant_Id__c = variantId;

        String variantTitle = clean(variant.Title__c);
        Boolean isDefault = row.Has_Only_Default_Variant__c == true
            || variantTitle == null
            || variantTitle.equalsIgnoreCase(DEFAULT_VARIANT_TITLE);
        record.Name = (isDefault ? source.name : source.name + ' - ' + variantTitle).left(255);

        String sku = clean(variant.SKU__c);
        if (sku != null) {
            record.ProductCode = sku.left(255);
        }
        if (variant.Inventory_Quantity__c != null) {
            record.Available_Quantity__c = variant.Inventory_Quantity__c;
        }
        record.Compare_At_Price__c = variant.Compare_At_Price__c == null ? null : rupees(variant.Compare_At_Price__c);
        record.Barcode__c = clean(variant.Barcode__c);
        record.Weight__c = variant.Weight_In_Unit__c;
        record.Weight_Unit__c = variant.Weight_Unit__c == null ? null : variant.Weight_Unit__c.left(20);
        record.Net_Weight__c = netWeightOf(variant.Metafields__c);

        String image = imageUrl(parse(variant.Image__c));
        if (image == null) {
            image = imageUrl(parse(variant.Featured_Image__c));
        }
        record.DisplayUrl = image != null ? image : source.imageUrl;

        // Options: Purity, Size and Length by name; every option in Variant Options
        record.Purity__c = null;
        record.Size__c = null;
        record.Length__c = null;
        List<String> summary = new List<String>();
        for (Option option : optionsOf(source, variant)) {
            if (option.name != null && option.name.equalsIgnoreCase('Title') && option.value.equalsIgnoreCase(DEFAULT_VARIANT_TITLE)) {
                continue;
            }
            summary.add(option.name == null ? option.value : option.name + ': ' + option.value);
            if (option.name == null) {
                continue;
            }
            if (option.name.equalsIgnoreCase('Purity')) {
                record.Purity__c = option.value.left(255);
            } else if (option.name.equalsIgnoreCase('Size')) {
                record.Size__c = option.value.left(255);
            } else if (option.name.equalsIgnoreCase('Length')) {
                record.Length__c = option.value.left(255);
            }
        }
        record.Variant_Options__c = summary.isEmpty() ? null : String.join(summary, ', ').left(255);
    }

    /**
     * The variant's options with their names: from the variant's own
     * options_with_values; otherwise option1-3 with the product's option
     * names by position (the value alone when the name is not known).
     */
    private static List<Option> optionsOf(Source source, Staging_Product_Variant__c variant) {
        List<Option> options = new List<Option>();
        Object sent = parse(variant.Options_With_Values__c);
        if (sent instanceof List<Object>) {
            for (Object entry : (List<Object>) sent) {
                if (entry instanceof Map<String, Object>) {
                    Map<String, Object> pair = (Map<String, Object>) entry;
                    String value = text(pair.get('value'));
                    if (value != null) {
                        options.add(new Option(text(pair.get('name')), value));
                    }
                }
            }
        }
        if (!options.isEmpty()) {
            return options;
        }
        List<String> values = new List<String>{ variant.Option1__c, variant.Option2__c, variant.Option3__c };
        for (Integer i = 0; i < values.size(); i++) {
            String value = clean(values[i]);
            if (value != null) {
                options.add(new Option(i < source.optionNames.size() ? source.optionNames[i] : null, value));
            }
        }
        return options;
    }

    /** metafields.custom.net_weight, sent as the number itself or as {"value": number}. */
    private static Decimal netWeightOf(String metafields) {
        Object parsed = parse(metafields);
        if (!(parsed instanceof Map<String, Object>)) {
            return null;
        }
        Object custom = ((Map<String, Object>) parsed).get('custom');
        if (!(custom instanceof Map<String, Object>)) {
            return null;
        }
        Object weight = ((Map<String, Object>) custom).get('net_weight');
        if (weight instanceof Map<String, Object>) {
            weight = ((Map<String, Object>) weight).get('value');
        }
        String value = text(weight);
        try {
            return value == null ? null : Decimal.valueOf(value);
        } catch (Exception e) {
            return null;
        }
    }

    // ---------------------------------------------------------------------
    // A product sent without variants
    // ---------------------------------------------------------------------

    private static void syncWithoutVariants(
        Source source, Staging_Product__c row, List<Product2> knownOfProduct, Product2 productLevel, Outcome outcome
    ) {
        // Its variants are already Products: only what belongs to the whole product is refreshed.
        List<Product2> variantProducts = new List<Product2>();
        for (Product2 known : knownOfProduct) {
            if (String.isNotBlank(known.Shopify_Variant_Id__c)) {
                Product2 changes = new Product2(Id = known.Id);
                source.applyTo(changes);
                variantProducts.add(changes);
            }
        }
        if (!variantProducts.isEmpty()) {
            save(variantProducts, false, 'Product', source);
            return;
        }

        // One Product for the whole Shopify product, at the product's price
        Product2 record = productLevel == null ? new Product2() : new Product2(Id = productLevel.Id);
        source.applyTo(record);
        record.Name = source.name.left(255);
        record.DisplayUrl = source.imageUrl;
        record.Compare_At_Price__c = row.Compare_At_Price__c == null ? null : rupees(row.Compare_At_Price__c);

        List<Product2> records = new List<Product2>{ record };
        saveProducts(records, source);
        savePrices(records, new List<Decimal>{ rupees(row.Price__c) }, source);
    }

    // =====================================================================
    // Saves
    // =====================================================================

    private static void saveProducts(List<Product2> records, Source source) {
        List<Product2> toInsert = new List<Product2>();
        List<Product2> toUpdate = new List<Product2>();
        for (Product2 record : records) {
            if (record.Id == null) {
                // Salesforce sets Product Type only on a new Product: an
                // existing Product's type cannot be changed (except to Bundle).
                record.Type = PRODUCT_TYPE_BASE;
                toInsert.add(record);
            } else {
                toUpdate.add(record);
            }
        }
        save(toInsert, true, 'Product', source);
        save(toUpdate, false, 'Product', source);
    }

    /** Sets each Product's Standard Price Book entry to its price; the entry is created when missing. */
    private static void savePrices(List<Product2> products, List<Decimal> prices, Source source) {
        Id standardBook = standardPriceBookId();
        Map<Id, PricebookEntry> entryByProduct = new Map<Id, PricebookEntry>();
        for (PricebookEntry entry : [
            SELECT Id, Product2Id
            FROM PricebookEntry
            WHERE Pricebook2Id = :standardBook AND Product2Id IN :products
            WITH SYSTEM_MODE
        ]) {
            entryByProduct.put(entry.Product2Id, entry);
        }

        List<PricebookEntry> toInsert = new List<PricebookEntry>();
        List<PricebookEntry> toUpdate = new List<PricebookEntry>();
        for (Integer i = 0; i < products.size(); i++) {
            PricebookEntry existing = entryByProduct.get(products[i].Id);
            if (existing == null) {
                toInsert.add(new PricebookEntry(
                    Pricebook2Id = standardBook, Product2Id = products[i].Id, UnitPrice = prices[i], IsActive = true
                ));
            } else {
                toUpdate.add(new PricebookEntry(Id = existing.Id, UnitPrice = prices[i], IsActive = true));
            }
        }
        save(toInsert, true, 'Price Book Entry', source);
        save(toUpdate, false, 'Price Book Entry', source);
    }

    private static Id standardBook;

    private static Id standardPriceBookId() {
        if (standardBook == null) {
            standardBook = Test.isRunningTest()
                ? Test.getStandardPricebookId()
                : [SELECT Id FROM Pricebook2 WHERE IsStandard = TRUE WITH SYSTEM_MODE LIMIT 1].Id;
        }
        return standardBook;
    }

    /** Saves the records; any refusal fails the whole staging record with the reason. */
    private static void save(List<SObject> records, Boolean isNew, String label, Source source) {
        if (records.isEmpty()) {
            return;
        }
        List<Database.SaveResult> results = isNew
            ? Database.insert(records, false, AccessLevel.SYSTEM_MODE)
            : Database.update(records, false, AccessLevel.SYSTEM_MODE);

        List<String> reasons = new List<String>();
        for (Integer i = 0; i < results.size(); i++) {
            if (results[i].isSuccess()) {
                continue;
            }
            for (Database.Error problem : results[i].getErrors()) {
                String fields = problem.getFields() == null || problem.getFields().isEmpty()
                    ? ''
                    : ' (' + String.join(problem.getFields(), ', ') + ')';
                String which = records[i] instanceof Product2 && ((Product2) records[i]).Name != null
                    ? ' "' + ((Product2) records[i]).Name + '"'
                    : '';
                reasons.add(label + which + ': ' + problem.getMessage() + fields);
            }
        }
        if (!reasons.isEmpty()) {
            throw new SyncException(
                'Shopify product ' + source.productId + ' could not be saved. ' + String.join(reasons, '; ')
                + '. Nothing was created or changed for this product.' + HOW_TO_RETRY
            );
        }
    }

    // =====================================================================
    // The product as sent by Shopify
    // =====================================================================

    /** What belongs to the whole Shopify product, shared by all its variants. */
    private class Source {
        public String productId;
        public String title;
        /** Product Name without a variant: the title, else the handle, else "Shopify product <id>". */
        public String name;
        public String handle;
        public String productType;
        public String vendor;
        public String description;
        public String tags;
        public String collections;
        public String imageUrl;
        public Boolean isActive = true;
        public Datetime updatedAt;
        public List<String> optionNames = new List<String>();

        public Source(Staging_Product__c row) {
            productId = shopifyIdOf(row.Shopify_Id__c);
            title = clean(row.Title__c);
            handle = clean(row.Handle__c);
            name = title != null ? title : (handle != null ? handle : 'Shopify product ' + productId);
            productType = clean(row.Product_Type__c);
            vendor = clean(row.Vendor__c);
            description = plainText(row.Description__c);
            tags = joined(row.Tags__c);
            collections = joined(row.Collections__c);
            imageUrl = productImage(row);
            readOptionNames(row);

            Object additional = parse(row.Additional_Properties__c);
            if (additional instanceof Map<String, Object>) {
                Map<String, Object> extra = (Map<String, Object>) additional;
                String status = text(extra.get('status'));
                isActive = status == null || status.equalsIgnoreCase(SHOPIFY_STATUS_ACTIVE);
                updatedAt = dateTimeOf(text(extra.get('updated_at')));
            }
        }

        /** Writes the values every Product of this Shopify product shares. */
        public void applyTo(Product2 record) {
            record.Shopify_Product_Id__c = productId;
            record.Shopify_Product_Title__c = title;
            record.Handle__c = handle;
            record.Shopify_Product_Type__c = productType;
            record.Family = familyFor(productType);
            record.Vendor__c = vendor;
            record.Description = description;
            record.Shopify_Tags__c = tags;
            record.Collections__c = collections;
            record.IsActive = isActive;
            if (updatedAt != null) {
                record.Shopify_Updated_At__c = updatedAt;
            }
        }

        /** Option names by position, from options (["Purity","Length"]) or options_with_values. */
        private void readOptionNames(Staging_Product__c row) {
            Object names = parse(row.Options__c);
            if (!(names instanceof List<Object>)) {
                names = parse(row.Options_With_Values__c);
            }
            if (!(names instanceof List<Object>)) {
                return;
            }
            for (Object entry : (List<Object>) names) {
                optionNames.add(entry instanceof Map<String, Object>
                    ? text(((Map<String, Object>) entry).get('name'))
                    : text(entry));
            }
        }
    }

    /**
     * The product's main picture: the featured image when it carries a link;
     * otherwise the image in the images list with the featured image's id;
     * otherwise the first image.
     */
    private static String productImage(Staging_Product__c row) {
        Object featured = parse(row.Featured_Image__c);
        String url = imageUrl(featured);
        if (url != null) {
            return url;
        }
        Object images = parse(row.Images__c);
        if (!(images instanceof List<Object>)) {
            return null;
        }
        String featuredId = featured instanceof Map<String, Object> ? text(((Map<String, Object>) featured).get('id')) : null;
        String first = null;
        for (Object image : (List<Object>) images) {
            String candidate = imageUrl(image);
            if (candidate == null) {
                continue;
            }
            if (first == null) {
                first = candidate;
            }
            if (featuredId != null && image instanceof Map<String, Object>
                && text(((Map<String, Object>) image).get('id')) == featuredId) {
                return candidate;
            }
        }
        return first;
    }

    /** The link of an image sent as {"src": ...} or as the link itself; "//host/..." gets https. */
    private static String imageUrl(Object image) {
        String url = image instanceof Map<String, Object>
            ? text(((Map<String, Object>) image).get('src'))
            : (image instanceof String ? clean((String) image) : null);
        if (url == null) {
            return null;
        }
        if (url.startsWith('//')) {
            url = 'https:' + url;
        }
        return url.length() > 1000 || !url.startsWithIgnoreCase('http') ? null : url;
    }

    /** ["a","b"] or [{"title":"a"},{"title":"b"}] becomes "a, b"; plain text is kept; at most 255 characters. */
    private static String joined(String sent) {
        Object parsed = parse(sent);
        if (parsed instanceof List<Object>) {
            List<String> values = new List<String>();
            for (Object entry : (List<Object>) parsed) {
                String value = entry instanceof Map<String, Object>
                    ? text(((Map<String, Object>) entry).get('title'))
                    : text(entry);
                if (value != null) {
                    values.add(value);
                }
            }
            return values.isEmpty() ? null : String.join(values, ', ').left(255);
        }
        String plain = parsed instanceof String ? clean((String) parsed) : null;
        return plain == null ? null : plain.left(255);
    }

    /** HTML as plain text, at most 4,000 characters. */
    private static String plainText(String html) {
        if (String.isBlank(html)) {
            return null;
        }
        String textOnly = html.replaceAll('(?i)<br\\s*/?>|</p>|</li>|</div>|</h[1-6]>', '\n')
            .replaceAll('<[^>]+>', ' ')
            .unescapeHtml4()
            .replaceAll('[ \\t\\x0B\\f\\r\\u00A0]+', ' ')
            .replaceAll(' ?\\n ?', '\n')
            .replaceAll('\\n{2,}', '\n')
            .trim();
        return String.isBlank(textOnly) ? null : textOnly.left(4000);
    }

    /** Paise to rupees; no price is 0. */
    private static Decimal rupees(Decimal paise) {
        return paise == null ? 0 : (paise / 100).setScale(2, RoundingMode.HALF_UP);
    }

    private static Datetime dateTimeOf(String value) {
        if (value == null) {
            return null;
        }
        try {
            return (Datetime) JSON.deserialize('"' + value + '"', Datetime.class);
        } catch (Exception e) {
            return null;
        }
    }

    /** "gid://shopify/ProductVariant/123" and "123" are the same variant. */
    @TestVisible
    private static String shopifyIdOf(String sent) {
        String id = clean(sent);
        return id != null && id.contains('/') ? clean(id.substringAfterLast('/')) : id;
    }

    /** JSON text as a Map, List or value; text that is not JSON comes back as it is. */
    private static Object parse(String stored) {
        if (String.isBlank(stored)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(stored);
        } catch (Exception e) {
            return stored;
        }
    }

    private static String text(Object value) {
        return value == null || value instanceof Map<String, Object> || value instanceof List<Object>
            ? null
            : clean(String.valueOf(value));
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    // =====================================================================
    // Inner types
    // =====================================================================

    private class Option {
        public String name;
        public String value;

        public Option(String name, String value) {
            this.name = name;
            this.value = value;
        }
    }

    private class Outcome {
        /** The Product each variant became, by Shopify variant id. */
        public Map<String, Id> productIdByVariantId = new Map<String, Id>();
    }

    public class SyncException extends Exception {
    }
}
