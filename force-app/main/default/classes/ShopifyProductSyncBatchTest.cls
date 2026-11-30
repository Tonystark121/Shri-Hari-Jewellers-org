/**
 * Tests for ShopifyProductSyncBatch: one test per scenario in
 * docs/Shopify_Product_To_Product2_PriceBook.md.
 *
 * Staging records are created the way the product API stores them, the
 * batch's work is run on the records waiting, and the Products, Standard
 * Price Book entries and staging results are checked.
 */
@IsTest
private class ShopifyProductSyncBatchTest {

    // =====================================================================
    // Helpers
    // =====================================================================

    private static Staging_Product__c product(String shopifyId, String title, Decimal pricePaise) {
        return new Staging_Product__c(
            Shopify_Id__c = shopifyId, Title__c = title, Price__c = pricePaise, Processing_Status__c = 'New'
        );
    }

    private static Staging_Product_Variant__c variant(Id stagingProductId, String variantId, String title, String sku, Decimal pricePaise) {
        return new Staging_Product_Variant__c(
            Staging_Product__c = stagingProductId, Id__c = variantId, Title__c = title, SKU__c = sku, Price__c = pricePaise
        );
    }

    private static Staging_Product__c send(Staging_Product__c row, Integer variantsCount) {
        row.Variants_Count__c = variantsCount;
        insert as system row;
        return row;
    }

    private static void send(List<Staging_Product_Variant__c> variants) {
        insert as system variants;
    }

    /** Processes every staging record that is waiting, as one batch execution does. */
    private static void process() {
        List<Staging_Product__c> waiting = (List<Staging_Product__c>) Database.query(
            ShopifyProductSyncBatch.pendingQuery(), AccessLevel.SYSTEM_MODE
        );
        new ShopifyProductSyncBatch().execute((Database.BatchableContext) null, waiting);
    }

    private static Staging_Product__c result(Id rowId) {
        return [
            SELECT Processing_Status__c, Processing_Error__c, Processed_At__c
            FROM Staging_Product__c WHERE Id = :rowId WITH SYSTEM_MODE
        ];
    }

    private static void assertProcessed(Id rowId) {
        Staging_Product__c done = result(rowId);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c);
        Assert.isNotNull(done.Processed_At__c);
    }

    private static List<Product2> products() {
        return [
            SELECT Id, Name, ProductCode, StockKeepingUnit, Description, IsActive, DisplayUrl, Available_Quantity__c,
                   Shopify_Variant_Id__c, Shopify_Product_Id__c, Shopify_Product_Title__c, Purity__c, Size__c,
                   Length__c, Variant_Options__c, Weight__c, Weight_Unit__c, Net_Weight__c, Compare_At_Price__c,
                   Shopify_Tags__c, Shopify_Product_Type__c, Vendor__c, Collections__c, Barcode__c, Handle__c,
                   Shopify_Updated_At__c
            FROM Product2 WITH SYSTEM_MODE ORDER BY CreatedDate, Id
        ];
    }

    private static Product2 productOfVariant(String variantId) {
        for (Product2 record : products()) {
            if (record.Shopify_Variant_Id__c == variantId) {
                return record;
            }
        }
        return null;
    }

    private static PricebookEntry standardPrice(Id productId) {
        List<PricebookEntry> entries = [
            SELECT UnitPrice, IsActive FROM PricebookEntry
            WHERE Product2Id = :productId AND Pricebook2Id = :Test.getStandardPricebookId() WITH SYSTEM_MODE
        ];
        Assert.areEqual(1, entries.size(), 'One Standard Price Book entry per Product');
        return entries[0];
    }

    // =====================================================================
    // Product with variants
    // =====================================================================

    @IsTest
    static void eachVariantBecomesAProductWithItsPrice() {
        Staging_Product__c row = product('8412036579457', '22K Gold Kundan Necklace', 12500000);
        row.Handle__c = '22k-gold-kundan-necklace';
        row.Product_Type__c = 'Necklace';
        row.Vendor__c = 'Shree Hari Jewellers';
        row.Description__c = '<p>Handcrafted 22K gold &amp; ruby drops.</p><ul><li>Gross weight: 42.35 g</li></ul>';
        row.Tags__c = '["bridal","hallmarked","kundan"]';
        row.Collections__c = '[{"title":"Bridal Collection","handle":"bridal"},{"title":"Kundan"}]';
        row.Featured_Image__c = '{"id":1,"src":"//shreehari.example.com/cdn/front.jpg"}';
        row.Additional_Properties__c = '{"updated_at":"2026-07-08T20:21:06Z","status":"active","total_inventory":5}';
        send(row, 2);

        Staging_Product_Variant__c first = variant(row.Id, '45120398417025', '22K / 16 inch', 'NK-KUN-22K-16', 12500000);
        first.Compare_At_Price__c = 13200000;
        first.Inventory_Quantity__c = 3;
        first.Barcode__c = '8901234567890';
        first.Options_With_Values__c = '[{"name":"Purity","value":"22K"},{"name":"Length","value":"16 inch"}]';
        first.Weight_In_Unit__c = 42.35;
        first.Weight_Unit__c = 'g';
        first.Metafields__c = '{"custom":{"net_weight":38.85}}';
        first.Image__c = '{"id":2,"src":"https://cdn.shopify.com/files/variant-16.jpg"}';
        Staging_Product_Variant__c second = variant(row.Id, '45120398449793', '22K / 18 inch', 'NK-KUN-22K-18', 13800000);
        second.Inventory_Quantity__c = 2;
        second.Options_With_Values__c = '[{"name":"purity","value":"22K"},{"name":"LENGTH","value":"18 inch"},{"name":"Size","value":"M"},{"name":"Finish","value":"Matte"}]';
        second.Metafields__c = '{"custom":{"net_weight":{"type":"number_decimal","value":"41.1"}}}';
        send(new List<Staging_Product_Variant__c>{ first, second });

        Test.startTest();
        process();
        Test.stopTest();

        assertProcessed(row.Id);
        Assert.areEqual(2, products().size());

        Product2 sixteen = productOfVariant('45120398417025');
        Assert.areEqual('22K Gold Kundan Necklace - 22K / 16 inch', sixteen.Name);
        Assert.areEqual('NK-KUN-22K-16', sixteen.StockKeepingUnit);
        Assert.areEqual('NK-KUN-22K-16', sixteen.ProductCode);
        Assert.isTrue(sixteen.IsActive);
        Assert.areEqual('8412036579457', sixteen.Shopify_Product_Id__c);
        Assert.areEqual('22K Gold Kundan Necklace', sixteen.Shopify_Product_Title__c);
        Assert.areEqual('22K', sixteen.Purity__c);
        Assert.areEqual('16 inch', sixteen.Length__c);
        Assert.isNull(sixteen.Size__c);
        Assert.areEqual('Purity: 22K, Length: 16 inch', sixteen.Variant_Options__c);
        Assert.areEqual(3, sixteen.Available_Quantity__c);
        Assert.areEqual(42.35, sixteen.Weight__c);
        Assert.areEqual('g', sixteen.Weight_Unit__c);
        Assert.areEqual(38.85, sixteen.Net_Weight__c);
        Assert.areEqual(132000, sixteen.Compare_At_Price__c);
        Assert.areEqual('8901234567890', sixteen.Barcode__c);
        Assert.areEqual('https://cdn.shopify.com/files/variant-16.jpg', sixteen.DisplayUrl, 'The variant has its own image');
        Assert.areEqual('bridal, hallmarked, kundan', sixteen.Shopify_Tags__c);
        Assert.areEqual('Bridal Collection, Kundan', sixteen.Collections__c);
        Assert.areEqual('Necklace', sixteen.Shopify_Product_Type__c);
        Assert.areEqual('Shree Hari Jewellers', sixteen.Vendor__c);
        Assert.areEqual('22k-gold-kundan-necklace', sixteen.Handle__c);
        Assert.areEqual('Handcrafted 22K gold & ruby drops.\nGross weight: 42.35 g', sixteen.Description);
        Assert.areEqual(Datetime.newInstanceGmt(2026, 7, 8, 20, 21, 6), sixteen.Shopify_Updated_At__c);
        Assert.areEqual(125000, standardPrice(sixteen.Id).UnitPrice, 'Paise become rupees');
        Assert.isTrue(standardPrice(sixteen.Id).IsActive);

        Product2 eighteen = productOfVariant('45120398449793');
        Assert.areEqual('22K Gold Kundan Necklace - 22K / 18 inch', eighteen.Name);
        Assert.areEqual('22K', eighteen.Purity__c, 'Option names are matched ignoring case');
        Assert.areEqual('18 inch', eighteen.Length__c);
        Assert.areEqual('M', eighteen.Size__c);
        Assert.areEqual('purity: 22K, LENGTH: 18 inch, Size: M, Finish: Matte', eighteen.Variant_Options__c);
        Assert.areEqual(41.1, eighteen.Net_Weight__c);
        Assert.isNull(eighteen.Compare_At_Price__c);
        Assert.areEqual('https://shreehari.example.com/cdn/front.jpg', eighteen.DisplayUrl, 'The product image, with https');
        Assert.areEqual(138000, standardPrice(eighteen.Id).UnitPrice);

        for (Staging_Product_Variant__c staged : [
            SELECT Id__c, Salesforce_Product__c FROM Staging_Product_Variant__c WITH SYSTEM_MODE
        ]) {
            Assert.areEqual(productOfVariant(staged.Id__c).Id, staged.Salesforce_Product__c, 'Each staging variant shows its Product');
        }
    }

    @IsTest
    static void defaultVariantIsNamedAfterTheProduct() {
        Staging_Product__c row = product('9049611305267', 'Office Chair', 250000);
        row.Has_Only_Default_Variant__c = true;
        row.Featured_Image__c = '{"id":36646744523059}';
        row.Images__c = '[{"id":1,"src":"https://cdn.shopify.com/files/other.jpg"},{"id":36646744523059,"src":"https://cdn.shopify.com/files/880.jpg"}]';
        send(row, 1);
        Staging_Product_Variant__c only = variant(row.Id, '48512569147699', 'Default Title', null, 250000);
        only.Options_With_Values__c = '[{"value":"Default Title","name":"Title"}]';
        only.Inventory_Quantity__c = 0;
        only.Weight_In_Unit__c = 10;
        only.Weight_Unit__c = 'kg';
        send(new List<Staging_Product_Variant__c>{ only });

        process();

        assertProcessed(row.Id);
        Product2 chair = productOfVariant('48512569147699');
        Assert.areEqual('Office Chair', chair.Name);
        Assert.isNull(chair.StockKeepingUnit, 'Shopify sent no SKU');
        Assert.isNull(chair.Variant_Options__c, 'The default option is not an option');
        Assert.areEqual(0, chair.Available_Quantity__c);
        Assert.areEqual(10, chair.Weight__c);
        Assert.areEqual('kg', chair.Weight_Unit__c);
        Assert.areEqual('https://cdn.shopify.com/files/880.jpg', chair.DisplayUrl, 'The image with the featured image id');
        Assert.isTrue(chair.IsActive, 'Out of stock is still active');
        Assert.areEqual(2500, standardPrice(chair.Id).UnitPrice);
    }

    @IsTest
    static void optionNamesComeFromTheProductWhenTheVariantHasOnlyValues() {
        Staging_Product__c row = product('601', 'Gold Chain', 5000000);
        row.Options__c = '["Purity","Length"]';
        row.Images__c = '["https://cdn.shopify.com/files/first.jpg","https://cdn.shopify.com/files/second.jpg"]';
        send(row, 1);
        Staging_Product_Variant__c only = variant(row.Id, '6011', '18K / 20 inch', null, 5000000);
        only.Option1__c = '18K';
        only.Option2__c = '20 inch';
        send(new List<Staging_Product_Variant__c>{ only });

        process();

        Product2 chain = productOfVariant('6011');
        Assert.areEqual('18K', chain.Purity__c);
        Assert.areEqual('20 inch', chain.Length__c);
        Assert.areEqual('Purity: 18K, Length: 20 inch', chain.Variant_Options__c);
        Assert.areEqual('https://cdn.shopify.com/files/first.jpg', chain.DisplayUrl, 'The first image');
    }

    @IsTest
    static void variantPriceWinsOverProductPrice() {
        Staging_Product__c row = send(product('602', '18K Diamond Stud Earrings', 3000000), 1);
        send(new List<Staging_Product_Variant__c>{ variant(row.Id, '6021', null, 'ER-18K-01', 12500000) });

        process();

        Product2 earrings = productOfVariant('6021');
        Assert.areEqual('18K Diamond Stud Earrings', earrings.Name, 'A variant without a title uses the product title');
        Assert.areEqual(125000, standardPrice(earrings.Id).UnitPrice);
    }

    @IsTest
    static void variantsSharingOneSkuAreSeparateProducts() {
        Staging_Product__c row = send(product('603', 'Silver Ring', 150000), 2);
        send(new List<Staging_Product_Variant__c>{
            variant(row.Id, '6031', 'Size 6', 'RG-SLV', 150000),
            variant(row.Id, '6032', 'Size 7', 'RG-SLV', 150000)
        });

        process();

        assertProcessed(row.Id);
        Assert.areEqual(2, products().size());
        Assert.areEqual('RG-SLV', productOfVariant('6031').StockKeepingUnit, 'The first variant holds the SKU');
        Assert.isNull(productOfVariant('6032').StockKeepingUnit, 'Product SKU is unique in Salesforce');
        Assert.areEqual('RG-SLV', productOfVariant('6032').ProductCode, 'The SKU is still in Product Code');
    }

    // =====================================================================
    // The same product again
    // =====================================================================

    @IsTest
    static void sameProductAgainUpdatesTheSameProducts() {
        Staging_Product__c first = send(product('701', 'Nesting Cubes', 79900), 2);
        Staging_Product_Variant__c black = variant(first.Id, '7011', 'Black', null, 79900);
        black.Inventory_Quantity__c = 9;
        send(new List<Staging_Product_Variant__c>{ black, variant(first.Id, '7012', 'Blue', null, 79900) });
        process();
        Id blackId = productOfVariant('7011').Id;

        Staging_Product__c second = product('gid://shopify/Product/701', 'TW Nesting Cubes', 99900);
        second.Tags__c = 'toys, kids';
        send(second, 2);
        Staging_Product_Variant__c blackAgain = variant(second.Id, 'gid://shopify/ProductVariant/7011', 'Black', 'CUBE-BLK', 99900);
        blackAgain.Inventory_Quantity__c = 4;
        send(new List<Staging_Product_Variant__c>{ blackAgain, variant(second.Id, '7012', 'Blue', null, 89900) });

        Test.startTest();
        process();
        Test.stopTest();

        assertProcessed(second.Id);
        Assert.areEqual(2, products().size(), 'No new Products');
        Product2 after = productOfVariant('7011');
        Assert.areEqual(blackId, after.Id);
        Assert.areEqual('TW Nesting Cubes - Black', after.Name);
        Assert.areEqual('CUBE-BLK', after.StockKeepingUnit);
        Assert.areEqual(4, after.Available_Quantity__c);
        Assert.areEqual('toys, kids', after.Shopify_Tags__c);
        Assert.areEqual(999, standardPrice(after.Id).UnitPrice, 'The price is replaced with the latest');
        Assert.areEqual(899, standardPrice(productOfVariant('7012').Id).UnitPrice);
    }

    @IsTest
    static void olderPushIsNotApplied() {
        Staging_Product__c newer = product('702', 'Gold Bangle', 9000000);
        newer.Additional_Properties__c = '{"updated_at":"2026-08-01T10:00:00Z","status":"active"}';
        send(newer, 1);
        send(new List<Staging_Product_Variant__c>{ variant(newer.Id, '7021', 'Default Title', null, 9000000) });
        process();

        Staging_Product__c older = product('702', 'Old Bangle Name', 100);
        older.Additional_Properties__c = '{"updated_at":"2026-07-01T10:00:00Z","status":"draft"}';
        send(older, 1);
        send(new List<Staging_Product_Variant__c>{ variant(older.Id, '7021', 'Default Title', null, 100) });
        process();

        assertProcessed(older.Id);
        Product2 bangle = productOfVariant('7021');
        Assert.areEqual('Gold Bangle', bangle.Name, 'The older push changes nothing');
        Assert.isTrue(bangle.IsActive);
        Assert.areEqual(90000, standardPrice(bangle.Id).UnitPrice);
    }

    @IsTest
    static void draftOrArchivedProductIsInactive() {
        Staging_Product__c row = product('703', 'Archived Pendant', 400000);
        row.Additional_Properties__c = '{"status":"archived"}';
        send(row, 1);
        send(new List<Staging_Product_Variant__c>{ variant(row.Id, '7031', 'Default Title', null, 400000) });

        process();

        assertProcessed(row.Id);
        Product2 pendant = productOfVariant('7031');
        Assert.isFalse(pendant.IsActive);
        Assert.areEqual(4000, standardPrice(pendant.Id).UnitPrice, 'The price is still kept');
    }

    @IsTest
    static void variantLeftOutOfACompleteListIsMadeInactive() {
        Staging_Product__c first = send(product('704', 'Swing Car', 299900), 3);
        send(new List<Staging_Product_Variant__c>{
            variant(first.Id, '7041', 'Violet', null, 299900),
            variant(first.Id, '7042', 'Yellow', null, 299900),
            variant(first.Id, '7043', 'Green', null, 299900)
        });
        process();

        // A partial list (count says 3, two sent) retires nothing
        Staging_Product__c partial = send(product('704', 'Swing Car', 299900), 3);
        send(new List<Staging_Product_Variant__c>{
            variant(partial.Id, '7041', 'Violet', null, 299900),
            variant(partial.Id, '7042', 'Yellow', null, 299900)
        });
        process();
        Assert.isTrue(productOfVariant('7043').IsActive, 'Not every variant was sent');

        // A complete list without Green retires Green
        Staging_Product__c complete = send(product('704', 'Swing Car', 299900), 2);
        send(new List<Staging_Product_Variant__c>{
            variant(complete.Id, '7041', 'Violet', null, 299900),
            variant(complete.Id, '7042', 'Yellow', null, 299900)
        });
        process();

        assertProcessed(complete.Id);
        Assert.areEqual(3, products().size(), 'Nothing is deleted');
        Assert.isFalse(productOfVariant('7043').IsActive);
        Assert.isTrue(productOfVariant('7041').IsActive);
    }

    // =====================================================================
    // Existing Products found by SKU
    // =====================================================================

    @IsTest
    static void existingProductWithTheSkuIsLinked() {
        Product2 existing = new Product2(
            Name = 'Temple Gold Plated Necklace Set', StockKeepingUnit = 'TEST-NK-001', ProductCode = 'TEST-NK-001',
            IsActive = true, Available_Quantity__c = 25
        );
        insert as system existing;

        Staging_Product__c row = send(product('801', 'Temple Necklace Set', 450000), 1);
        Staging_Product_Variant__c only = variant(row.Id, '8011', 'Default Title', 'test-nk-001', 450000);
        only.Inventory_Quantity__c = 7;
        send(new List<Staging_Product_Variant__c>{ only });

        process();

        assertProcessed(row.Id);
        List<Product2> all = products();
        Assert.areEqual(1, all.size(), 'The existing Product is used');
        Assert.areEqual(existing.Id, all[0].Id);
        Assert.areEqual('8011', all[0].Shopify_Variant_Id__c);
        Assert.areEqual('801', all[0].Shopify_Product_Id__c);
        Assert.areEqual('Temple Necklace Set', all[0].Name, 'Shopify values replace the old ones');
        Assert.areEqual(7, all[0].Available_Quantity__c);
        Assert.areEqual(4500, standardPrice(existing.Id).UnitPrice, 'A price book entry is created for it');
    }

    @IsTest
    static void skuOfAnotherShopifyVariantIsNotTakenOver() {
        Staging_Product__c first = send(product('802', 'Stone Kada', 200000), 1);
        send(new List<Staging_Product_Variant__c>{ variant(first.Id, '8021', 'Default Title', 'TEST-BG-002', 200000) });
        process();

        Staging_Product__c other = send(product('803', 'Plain Kada', 180000), 1);
        send(new List<Staging_Product_Variant__c>{ variant(other.Id, '8031', 'Default Title', 'TEST-BG-002', 180000) });
        process();

        assertProcessed(other.Id);
        Assert.areEqual(2, products().size(), 'A new Product is created');
        Assert.areEqual('Stone Kada', productOfVariant('8021').Name, 'The first Product is untouched');
        Assert.areEqual('TEST-BG-002', productOfVariant('8021').StockKeepingUnit);
        Assert.isNull(productOfVariant('8031').StockKeepingUnit);
        Assert.areEqual('TEST-BG-002', productOfVariant('8031').ProductCode);
    }

    // =====================================================================
    // Product sent without variants
    // =====================================================================

    @IsTest
    static void productWithoutVariantsBecomesOneProduct() {
        Staging_Product__c row = product('901', '18K Diamond Stud Pendent', 3000000);
        row.Compare_At_Price__c = 3300000;
        row.Tags__c = '["diamond"]';
        send(row, 1);

        process();

        assertProcessed(row.Id);
        List<Product2> all = products();
        Assert.areEqual(1, all.size());
        Assert.areEqual('18K Diamond Stud Pendent', all[0].Name);
        Assert.areEqual('901', all[0].Shopify_Product_Id__c);
        Assert.isNull(all[0].Shopify_Variant_Id__c);
        Assert.areEqual(33000, all[0].Compare_At_Price__c);
        Assert.areEqual('diamond', all[0].Shopify_Tags__c);
        Assert.areEqual(30000, standardPrice(all[0].Id).UnitPrice, 'The product price');

        // Sent again without variants: the same Product
        Staging_Product__c again = send(product('901', '18K Diamond Stud Pendant', 3100000), 1);
        process();
        Assert.areEqual(1, products().size());
        Assert.areEqual('18K Diamond Stud Pendant', products()[0].Name);
        Assert.areEqual(31000, standardPrice(all[0].Id).UnitPrice);
        assertProcessed(again.Id);
    }

    @IsTest
    static void singleVariantArrivingLaterTakesOverTheProduct() {
        send(product('902', 'Pearl Drop Earrings', 500000), 1);
        process();
        Id productLevelId = products()[0].Id;

        Staging_Product__c withVariant = send(product('902', 'Pearl Drop Earrings', 500000), 1);
        send(new List<Staging_Product_Variant__c>{ variant(withVariant.Id, '9021', 'Default Title', 'ER-PRL', 520000) });
        process();

        assertProcessed(withVariant.Id);
        List<Product2> all = products();
        Assert.areEqual(1, all.size(), 'The same Product, now with its variant id');
        Assert.areEqual(productLevelId, all[0].Id);
        Assert.areEqual('9021', all[0].Shopify_Variant_Id__c);
        Assert.areEqual(5200, standardPrice(all[0].Id).UnitPrice);
    }

    @IsTest
    static void severalVariantsArrivingLaterReplaceTheProductLevelProduct() {
        send(product('903', 'Gold Chain', 500000), 2);
        process();
        Id productLevelId = products()[0].Id;

        Staging_Product__c withVariants = send(product('903', 'Gold Chain', 500000), 2);
        send(new List<Staging_Product_Variant__c>{
            variant(withVariants.Id, '9031', '18 inch', null, 500000),
            variant(withVariants.Id, '9032', '20 inch', null, 560000)
        });
        process();

        assertProcessed(withVariants.Id);
        Assert.areEqual(3, products().size());
        Product2 old = [SELECT IsActive, Shopify_Variant_Id__c FROM Product2 WHERE Id = :productLevelId WITH SYSTEM_MODE];
        Assert.isFalse(old.IsActive, 'The product-level Product is made inactive, not deleted');
        Assert.isTrue(productOfVariant('9031').IsActive);
        Assert.isTrue(productOfVariant('9032').IsActive);
    }

    @IsTest
    static void pushWithoutVariantsRefreshesExistingVariantProducts() {
        Staging_Product__c first = send(product('904', 'Ruby Ring', 800000), 2);
        send(new List<Staging_Product_Variant__c>{
            variant(first.Id, '9041', 'Size 6', null, 800000), variant(first.Id, '9042', 'Size 7', null, 820000)
        });
        process();

        Staging_Product__c bare = product('904', 'Ruby Ring', 100);
        bare.Tags__c = '["ruby"]';
        bare.Vendor__c = 'Shree Hari Jewellers';
        send(bare, 2);
        process();

        assertProcessed(bare.Id);
        Assert.areEqual(2, products().size(), 'No product-level Product is added');
        Product2 six = productOfVariant('9041');
        Assert.areEqual('ruby', six.Shopify_Tags__c);
        Assert.areEqual('Shree Hari Jewellers', six.Vendor__c);
        Assert.areEqual('Ruby Ring - Size 6', six.Name, 'The name is kept');
        Assert.areEqual(8000, standardPrice(six.Id).UnitPrice, 'The price is kept');
    }

    @IsTest
    static void missingTitleFallsBackToHandleThenId() {
        Staging_Product__c byHandle = product('905', null, 100000);
        byHandle.Handle__c = 'silver-anklet';
        send(byHandle, 1);
        send(product('906', null, 100000), 1);

        process();

        Set<String> names = new Set<String>();
        for (Product2 record : products()) {
            names.add(record.Name);
        }
        Assert.isTrue(names.contains('silver-anklet'), String.valueOf(names));
        Assert.isTrue(names.contains('Shopify product 906'), String.valueOf(names));
    }

    // =====================================================================
    // Failures
    // =====================================================================

    @IsTest
    static void variantWithoutIdFailsTheWholeProduct() {
        Staging_Product__c row = send(product('1001', 'Gold Coin', 700000), 2);
        send(new List<Staging_Product_Variant__c>{
            variant(row.Id, '10011', '5 g', null, 700000), variant(row.Id, null, '10 g', null, 1400000)
        });

        process();

        Staging_Product__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('has no Shopify variant id'), done.Processing_Error__c);
        Assert.areEqual(0, products().size(), 'Nothing is created');
    }

    @IsTest
    static void valueSalesforceRefusesFailsTheWholeProduct() {
        Staging_Product__c row = send(product('1002', 'Gold Coin', 700000), 2);
        Staging_Product_Variant__c tooMany = variant(row.Id, '10022', '10 g', null, 1400000);
        tooMany.Inventory_Quantity__c = 123456789012L;
        send(new List<Staging_Product_Variant__c>{ variant(row.Id, '10021', '5 g', null, 700000), tooMany });

        process();

        Staging_Product__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('could not be saved'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Gold Coin - 10 g'), done.Processing_Error__c);
        Assert.areEqual(0, products().size(), 'The other variant is not left behind');
        Assert.areEqual(0, [SELECT COUNT() FROM Staging_Product_Variant__c WHERE Salesforce_Product__c != NULL WITH SYSTEM_MODE]);

        // Corrected and set back to New
        update as system new Staging_Product_Variant__c(Id = tooMany.Id, Inventory_Quantity__c = 5);
        update as system new Staging_Product__c(Id = row.Id, Processing_Status__c = 'New');
        process();
        assertProcessed(row.Id);
        Assert.areEqual(2, products().size());
    }

    @IsTest
    static void blankProductIdFails() {
        Staging_Product__c row = send(product(' ', 'No Id', 100), 1);

        process();

        Staging_Product__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('product id is blank'), done.Processing_Error__c);
    }

    // =====================================================================
    // Batch and schedule
    // =====================================================================

    @IsTest
    static void batchProcessesWaitingRecords() {
        Staging_Product__c waiting = send(product('1101', 'Gold Coin', 700000), 1);
        Staging_Product__c alreadyDone = product('1102', 'Old Record', 100);
        alreadyDone.Processing_Status__c = 'Processed';
        send(alreadyDone, 1);

        Test.startTest();
        Id jobId = ShopifyProductSyncBatch.run();
        Test.stopTest();

        Assert.isNotNull(jobId);
        assertProcessed(waiting.Id);
        Assert.areEqual(1, products().size(), 'Only the record that was New is processed');
    }

    @IsTest
    static void scheduledRunStartsTheBatch() {
        Staging_Product__c waiting = send(product('1103', 'Gold Coin', 700000), 1);

        Test.startTest();
        new ShopifyProductSyncBatch().execute((SchedulableContext) null);
        Test.stopTest();

        assertProcessed(waiting.Id);
    }

    @IsTest
    static void scheduleEvery15MinutesCreatesFourJobs() {
        Test.startTest();
        ShopifyProductSyncBatch.scheduleEvery15Minutes();
        Test.stopTest();

        Assert.areEqual(4, [
            SELECT COUNT() FROM CronTrigger WHERE CronJobDetail.Name LIKE 'Shopify Product Sync :%' WITH SYSTEM_MODE
        ]);
    }
}
