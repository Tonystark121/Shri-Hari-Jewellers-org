/**
 * Tests for ShopifyOrderSyncBatch: staging orders become Orders with their
 * Order Products, scenario by scenario as in
 * docs/Shopify_Order_To_Order_OrderItem.md.
 *
 * Amounts in the payloads are in paise, as Shopify sends them; the batch is
 * the one place that divides by 100. Loyalty itself is OrderTrigger's work
 * and is asserted here only as proof that the chain holds end to end.
 *
 * Everything runs in system mode: the Order and staging fields carry no
 * field-level security while they arrive by metadata deploy.
 */
@IsTest
private class ShopifyOrderSyncBatchTest {

    private static Integer counter = 0;

    // =====================================================================
    // Fixtures
    // =====================================================================

    /** The customer the orders belong to: Account + Contact carrying the Shopify customer id 7001. */
    private static Account customer;
    private static Contact person;

    private static void makeCustomer() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        customer = new Account(Name = 'Sharma Family (Ananya)', Phone = '+919830012345');
        insert customer;
        person = new Contact(
            AccountId = customer.Id, FirstName = 'Ananya', LastName = 'Sharma',
            Email = 'ananya.sharma@example.com', Phone = '+919830012345'
        );
        insert as system person;
        person.Shopify_Customer_Id__c = '7001';
        update as system person;
    }

    /** A Shopify product: Product2 with the variant id, its SKU and a Standard Price Book entry. */
    private static Product2 product(String variantId, String sku, Decimal listPrice) {
        Product2 record = new Product2(
            Name = 'Product ' + variantId,
            IsActive = true,
            Shopify_Product_Id__c = 'P-' + variantId,
            Shopify_Variant_Id__c = variantId,
            StockKeepingUnit = sku,
            ProductCode = sku
        );
        insert as system record;
        insert new PricebookEntry(
            Pricebook2Id = Test.getStandardPricebookId(),
            Product2Id = record.Id,
            UnitPrice = listPrice,
            IsActive = true
        );
        return record;
    }

    private static Map<String, Object> line(String id, String variantId, String sku, Decimal quantity, Decimal finalPricePaise) {
        return new Map<String, Object>{
            'id' => id,
            'variant_id' => variantId,
            'sku' => sku,
            'variant_title' => '22K / 20 inch',
            'title' => 'Gold Chain',
            'quantity' => quantity,
            'final_price' => finalPricePaise,
            'line_level_total_discount' => 50000,
            'tax_lines' => new List<Object>{ new Map<String, Object>{ 'title' => 'IGST', 'price' => 277380 } }
        };
    }

    /** A staging order of `totalPaise`, as the REST API stores it. */
    private static Staging_Order__c stage(String shopifyOrderId, String financialStatus, Decimal totalPaise, List<Map<String, Object>> lines, String updatedAt) {
        counter++;
        return new Staging_Order__c(
            Processing_Status__c = 'New',
            Id__c = shopifyOrderId,
            Name__c = '#10' + counter,
            Financial_Status__c = financialStatus,
            Cancelled__c = false,
            Created_At__c = Datetime.newInstanceGmt(2026, 11, 1, 5, 0, 0),
            Confirmation_Number__c = 'CONF-' + counter,
            Total_Price__c = totalPaise,
            Subtotal_Price__c = totalPaise,
            Tax_Price__c = 277380,
            Shipping_Price__c = 0,
            Total_Discounts__c = 1250000,
            Customer__c = JSON.serialize(new Map<String, Object>{
                'id' => 7001, 'email' => 'ananya.sharma@example.com', 'phone' => '+919830012345',
                'first_name' => 'Ananya', 'last_name' => 'Sharma'
            }),
            Billing_Address__c = JSON.serialize(new Map<String, Object>{
                'address1' => '12/1 Lake View Road', 'address2' => 'Flat 4B', 'city' => 'Kolkata',
                'province_code' => 'WB', 'country_code' => 'IN', 'zip' => '700029'
            }),
            Shipping_Address__c = JSON.serialize(new Map<String, Object>{
                'address1' => '93 T. Nagar', 'city' => 'Chennai', 'province_code' => 'TN', 'country_code' => 'IN', 'zip' => '600070'
            }),
            Line_Items__c = lines == null ? null : JSON.serialize(lines),
            Discount_Applications__c = JSON.serialize(new List<Object>{
                new Map<String, Object>{ 'type' => 'discount_code', 'title' => 'DIWALI10', 'value' => 10 },
                new Map<String, Object>{ 'type' => 'automatic', 'title' => 'Festive' }
            }),
            Transactions__c = JSON.serialize(new List<Object>{
                new Map<String, Object>{ 'gateway_display_name' => 'Razorpay', 'status' => 'success' }
            }),
            Additional_Properties__c = updatedAt == null ? null : JSON.serialize(new Map<String, Object>{ 'updated_at' => updatedAt })
        );
    }

    private static Staging_Order__c send(Staging_Order__c row) {
        insert as system row;
        return row;
    }

    /** Processes every staging record that is waiting, as one batch execution does. */
    private static void process() {
        List<Staging_Order__c> waiting = (List<Staging_Order__c>) Database.query(
            ShopifyOrderSyncBatch.pendingQuery(), AccessLevel.SYSTEM_MODE
        );
        new ShopifyOrderSyncBatch().execute((Database.BatchableContext) null, waiting);
    }

    private static Staging_Order__c result(Id rowId) {
        return [
            SELECT Processing_Status__c, Processing_Error__c, Order__c, Processed_At__c
            FROM Staging_Order__c WHERE Id = :rowId WITH SYSTEM_MODE
        ];
    }

    private static Order orderOf(Id rowId) {
        Id orderId = result(rowId).Order__c;
        return [
            SELECT Id, AccountId, BillToContactId, Status, Channel__c, Payment_Status__c, Fulfillment_Status__c,
                   OrderReferenceNumber, Confirmation_Number__c, EffectiveDate, Purchase_Date__c,
                   Shopify_Order_Id__c, Shopify_Updated_At__c, Bill_Amount__c, Net_Amount__c, Subtotal_Price__c,
                   Tax_Price__c, Shipping_Price__c, Total_Discounts__c, Discount_Codes__c, Payment_Gateway__c,
                   Loyalty_Processed_At__c, BillingCity, BillingPostalCode, ShippingCity, Pricebook2Id, TotalAmount
            FROM Order WHERE Id = :orderId WITH SYSTEM_MODE
        ];
    }

    private static List<OrderItem> itemsOf(Id orderId) {
        return [
            SELECT Product2Id, PricebookEntryId, Quantity, UnitPrice, Description,
                   Shopify_Line_Item_Id__c, SKU__c, Variant_Title__c, Line_Discount__c, Line_Tax__c
            FROM OrderItem WHERE OrderId = :orderId WITH SYSTEM_MODE
            ORDER BY Shopify_Line_Item_Id__c
        ];
    }

    private static Decimal balance() {
        return [
            SELECT Points_Balance__c FROM Loyalty_Record__c WHERE Account__c = :customer.Id WITH SYSTEM_MODE
        ].Points_Balance__c;
    }

    // =====================================================================
    // A paid order, first time
    // =====================================================================

    /** O-03: a paid order becomes an Activated Order with its Order Products, and earns its points. */
    @IsTest
    static void aPaidOrderBecomesAnActivatedOrder() {
        makeCustomer();
        Product2 chain = product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6001', 'paid', 11587500,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 11587500) },
            '2026-11-18T05:29:52Z'));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c, 'No error on success');
        Assert.isNotNull(done.Processed_At__c, 'Stamped');

        Order saved = orderOf(row.Id);
        Assert.areEqual(customer.Id, saved.AccountId, 'On the customer found by the Shopify customer id');
        Assert.areEqual(person.Id, saved.BillToContactId, 'The Contact is the bill-to');
        Assert.areEqual('Activated', saved.Status, 'A sale is Activated');
        Assert.areEqual('Shopify', saved.Channel__c, 'Sold on the website');
        Assert.areEqual('paid', saved.Payment_Status__c);
        Assert.areEqual('6001', saved.Shopify_Order_Id__c);
        Assert.areEqual('#101', saved.OrderReferenceNumber, 'The order name');
        Assert.areEqual('CONF-1', saved.Confirmation_Number__c);
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 1, 5, 0, 0), saved.Purchase_Date__c, 'created_at');
        Assert.areEqual(saved.Purchase_Date__c.date(), saved.EffectiveDate, 'Order Start Date is the purchase day');
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 18, 5, 29, 52), saved.Shopify_Updated_At__c, 'updated_at kept');

        // Paise -> rupees happens here, and only here
        Assert.areEqual(115875.00, saved.Bill_Amount__c, '11587500 paise');
        Assert.areEqual(115875.00, saved.Net_Amount__c, 'No voucher and no points on a Shopify order');
        Assert.areEqual(115875.00, saved.Subtotal_Price__c);
        Assert.areEqual(2773.80, saved.Tax_Price__c);
        Assert.areEqual(0.00, saved.Shipping_Price__c);
        Assert.areEqual(12500.00, saved.Total_Discounts__c);
        Assert.areEqual('DIWALI10', saved.Discount_Codes__c, 'Only the discount codes, not automatic discounts');
        Assert.areEqual('Razorpay', saved.Payment_Gateway__c);
        Assert.areEqual('Kolkata', saved.BillingCity);
        Assert.areEqual('700029', saved.BillingPostalCode);
        Assert.areEqual('Chennai', saved.ShippingCity);
        Assert.isNotNull(saved.Loyalty_Processed_At__c, 'Earned once, stamped');

        List<OrderItem> lines = itemsOf(saved.Id);
        Assert.areEqual(1, lines.size(), 'One Order Product per sold line');
        Assert.areEqual(chain.Id, lines[0].Product2Id, 'Found by the Shopify variant id');
        Assert.isNotNull(lines[0].PricebookEntryId, 'Through its Standard Price Book entry');
        Assert.areEqual(1, lines[0].Quantity);
        Assert.areEqual(115875.00, lines[0].UnitPrice, 'final_price, divided by 100 - not the catalogue price');
        Assert.areEqual('Gold Chain', lines[0].Description, 'The line title');
        Assert.areEqual('9001', lines[0].Shopify_Line_Item_Id__c);
        Assert.areEqual('OSB-SKU-1', lines[0].SKU__c);
        Assert.areEqual('22K / 20 inch', lines[0].Variant_Title__c);
        Assert.areEqual(500.00, lines[0].Line_Discount__c);
        Assert.areEqual(2773.80, lines[0].Line_Tax__c);
        Assert.areEqual(115875.00, saved.TotalAmount, 'The standard amount is the sum of the lines');

        Assert.areEqual(2310, balance(), '1,15,875 at Silver 2% is 2317.5, taken down to 2310 points');
    }

    /** O-02 and O-04: a partly paid order is created but earns only when it becomes paid. */
    @IsTest
    static void aPartlyPaidOrderEarnsOnlyWhenPaid() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c advance = send(stage('6002', 'partially_paid', 10000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 10000000) }, '2026-11-18T05:00:00Z'));
        process();

        Staging_Order__c done = result(advance.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Order saved = orderOf(advance.Id);
        Assert.areEqual('partially_paid', saved.Payment_Status__c);
        Assert.areEqual('Activated', saved.Status, 'A confirmed sale, waiting for its balance');
        Assert.isNull(saved.Loyalty_Processed_At__c, 'No points yet');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'Nothing earned');

        Test.startTest();
        Staging_Order__c settled = send(stage('6002', 'paid', 10000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 10000000) }, '2026-11-19T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(settled.Id).Processing_Status__c, 'Error: ' + result(settled.Id).Processing_Error__c);
        Assert.areEqual(saved.Id, result(settled.Id).Order__c, 'The same Order, updated');
        Order paid = orderOf(settled.Id);
        Assert.areEqual('paid', paid.Payment_Status__c);
        Assert.isNotNull(paid.Loyalty_Processed_At__c, 'Earned the moment it became paid');
        Assert.areEqual(2000, balance(), '1,00,000 at Silver 2%');
        Assert.areEqual(1, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'No second Order');
    }

    // =====================================================================
    // What is not a sale is Skipped
    // =====================================================================

    /** O-01 and O-06: not (partly) paid, refunded, or cancelled: Skipped, nothing created. */
    @IsTest
    static void recordsThatAreNotASaleAreSkipped() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) };
        Staging_Order__c pending = send(stage('6010', 'pending', 100000, lines, null));
        Staging_Order__c refunded = send(stage('6011', 'refunded', 100000, lines, null));
        Staging_Order__c cancelled = stage('6012', 'paid', 100000, lines, null);
        cancelled.Cancelled__c = true;
        send(cancelled);

        Test.startTest();
        process();
        Test.stopTest();

        for (Staging_Order__c row : new List<Staging_Order__c>{ pending, refunded, cancelled }) {
            Staging_Order__c done = result(row.Id);
            Assert.areEqual('Skipped', done.Processing_Status__c);
            Assert.isNull(done.Processing_Error__c, 'A skip is not an error');
            Assert.isNotNull(done.Processed_At__c, 'But it is stamped');
            Assert.isNull(done.Order__c);
        }
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Nothing created');
    }

    /** S8 refined: of several records of one order in a run, only the newest counts. */
    @IsTest
    static void onlyTheNewestRecordOfAnOrderCounts() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c oldest = send(stage('6020', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        Staging_Order__c newest = send(stage('6020', 'paid', 6000000, lines, '2026-11-18T07:00:00Z'));
        Staging_Order__c middle = send(stage('6020', 'paid', 5500000, lines, '2026-11-18T06:00:00Z'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(oldest.Id).Processing_Status__c, 'Superseded');
        Assert.areEqual('Skipped', result(middle.Id).Processing_Status__c, 'Superseded');
        Assert.areEqual('Processed', result(newest.Id).Processing_Status__c, 'Error: ' + result(newest.Id).Processing_Error__c);
        Assert.areEqual(1, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'One Order');
        Assert.areEqual(60000.00, orderOf(newest.Id).Bill_Amount__c, 'The newest figures');
        Assert.areEqual(1200, balance(), 'Points earned once, on the newest figures');
    }

    /** When the newest record of an order is not a sale, the older ones do not sneak in. */
    @IsTest
    static void anOrderWhoseNewestRecordIsNotASaleIsNotCreated() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c paid = send(stage('6021', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        Staging_Order__c refunded = send(stage('6021', 'refunded', 5000000, lines, '2026-11-18T09:00:00Z'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(paid.Id).Processing_Status__c, 'Superseded by the refund');
        Assert.areEqual('Skipped', result(refunded.Id).Processing_Status__c, 'Refunds are a later phase');
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'No Order for a refunded sale');
    }

    /** S9: a record older than what the Order already carries is Skipped; the same version too. */
    @IsTest
    static void anOlderRecordArrivingLateIsSkipped() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        send(stage('6022', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c late = send(stage('6022', 'paid', 1000000, lines, '2026-11-17T05:00:00Z'));
        Staging_Order__c same = send(stage('6022', 'paid', 1000000, lines, '2026-11-18T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(late.Id).Processing_Status__c, 'Older than the Order');
        Assert.areEqual('Skipped', result(same.Id).Processing_Status__c, 'Already applied');
        Assert.areEqual(50000.00, [SELECT Bill_Amount__c FROM Order WITH SYSTEM_MODE].Bill_Amount__c, 'Untouched');
    }

    // =====================================================================
    // Sent again: the Order is brought up to date
    // =====================================================================

    /** O-05 and S11: a later push updates the Order; the points stay as earned. */
    @IsTest
    static void theSameOrderSentAgainIsUpdatedButNeverEarnsTwice() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        send(stage('6030', 'paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();
        Assert.areEqual(1000, balance(), 'Earned on the first push');

        Test.startTest();
        Staging_Order__c update1 = stage('6030', 'paid', 6000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 6000000) }, '2026-11-18T08:00:00Z');
        update1.Fulfillment_Status__c = 'fulfilled';
        send(update1);
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(update1.Id).Processing_Status__c, 'Error: ' + result(update1.Id).Processing_Error__c);
        Order saved = orderOf(update1.Id);
        Assert.areEqual('fulfilled', saved.Fulfillment_Status__c, 'Fulfilment brought up to date');
        Assert.areEqual(60000.00, saved.Bill_Amount__c, 'Amounts brought up to date');
        Assert.areEqual(60000.00, itemsOf(saved.Id)[0].UnitPrice, 'The line too');
        Assert.areEqual('Activated', saved.Status, 'Still a completed sale');
        Assert.areEqual(1000, balance(), 'The points are never recalculated (S11)');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE], 'One earning');
    }

    /** S10: lines are matched by Shopify line id - changed, added and removed. */
    @IsTest
    static void linesAreUpdatedAddedAndRemovedByLineId() {
        makeCustomer();
        Product2 first = product('45001', 'OSB-SKU-1', 999);
        Product2 second = product('45002', 'OSB-SKU-2', 999);
        Product2 third = product('45003', 'OSB-SKU-3', 999);
        send(stage('6040', 'paid', 5000000, new List<Map<String, Object>>{
            line('9001', '45001', null, 1, 2000000),
            line('9002', '45002', null, 2, 1500000)
        }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        send(stage('6040', 'paid', 5000000, new List<Map<String, Object>>{
            line('9001', '45001', null, 3, 1800000),   // quantity and price changed
            line('9003', '45003', null, 1, 1000000)    // new line; 9002 is gone
        }, '2026-11-18T09:00:00Z'));
        process();
        Test.stopTest();

        Order saved = [SELECT Id, Status FROM Order WITH SYSTEM_MODE];
        Assert.areEqual('Activated', saved.Status, 'Back to Activated after the line change');
        List<OrderItem> lines = itemsOf(saved.Id);
        Assert.areEqual(2, lines.size(), 'One updated, one removed, one added');
        Assert.areEqual('9001', lines[0].Shopify_Line_Item_Id__c);
        Assert.areEqual(first.Id, lines[0].Product2Id);
        Assert.areEqual(3, lines[0].Quantity, 'Quantity brought up to date');
        Assert.areEqual(18000.00, lines[0].UnitPrice, 'Price brought up to date');
        Assert.areEqual('9003', lines[1].Shopify_Line_Item_Id__c, 'The new line');
        Assert.areEqual(third.Id, lines[1].Product2Id);
        Assert.areEqual(0, [SELECT COUNT() FROM OrderItem WHERE Product2Id = :second.Id WITH SYSTEM_MODE], 'The removed line is gone');
    }

    // =====================================================================
    // The buyer
    // =====================================================================

    /** O-31: no Contact carries the customer id - the phone and email find the customer. */
    @IsTest
    static void theCustomerIsFoundByPhoneOrEmail() {
        makeCustomer();
        person.Shopify_Customer_Id__c = null;
        update as system person;
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6050', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(customer.Id, orderOf(row.Id).AccountId, 'Matched by phone/email, the customer rules');
    }

    /** O-36: the phone and the email on different customers fails the order, naming both. */
    @IsTest
    static void conflictingCustomersFailTheOrder() {
        makeCustomer();
        person.Shopify_Customer_Id__c = null;
        update as system person;
        Account other = new Account(Name = 'Verma Family (Arpita)', Email__c = 'ananya.sharma@example.com');
        insert other;
        // The order's phone stays on the Sharma family; its email now also lives on the Verma family.
        customer.Email__c = null;
        update customer;
        person.Email = null;
        update as system person;
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6051', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('belong to different customers'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Sharma Family (Ananya)'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Verma Family (Arpita)'), done.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Nothing created');
    }

    /** O-07/O-34: no customer in Salesforce - Failed with everything that was looked for; retried once the customer is loaded. */
    @IsTest
    static void aMissingCustomerFailsTheOrderUntilTheCustomerIsLoaded() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6052', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));
        process();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('7001'), 'Names the customer id: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('+919830012345'), 'Names the phone: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('ananya.sharma@example.com'), 'Names the email: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Load the customer first'), done.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Nothing created');

        // The customer arrives, the record is set back to New: it goes through.
        makeCustomer();
        Test.startTest();
        update as system new Staging_Order__c(Id = row.Id, Processing_Status__c = 'New');
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(row.Id).Processing_Status__c, 'Error: ' + result(row.Id).Processing_Error__c);
        Assert.areEqual(customer.Id, orderOf(row.Id).AccountId);
    }

    // =====================================================================
    // The products
    // =====================================================================

    /** O-40/O-41 and S4: by variant id first, then by its unique SKU, then by a lone Product Code. */
    @IsTest
    static void theProductIsFoundByVariantIdThenBySku() {
        makeCustomer();
        Product2 byVariant = product('45001', 'OSB-SKU-1', 999);
        Product2 bySku = product('45002', 'OSB-SKU-2', 999);
        Product2 byCode = product('45003', null, 999);
        byCode.StockKeepingUnit = null;
        byCode.ProductCode = 'OSB-CODE-3';
        byCode.Shopify_Variant_Id__c = null;
        update as system byCode;

        Staging_Order__c row = send(stage('6060', 'paid', 300000, new List<Map<String, Object>>{
            line('9001', '45001', 'WRONG-SKU', 1, 100000),
            line('9002', '99999', 'OSB-SKU-2', 1, 100000),
            line('9003', null, 'OSB-CODE-3', 1, 100000)
        }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        List<OrderItem> lines = itemsOf(done.Order__c);
        Assert.areEqual(byVariant.Id, lines[0].Product2Id, 'The variant id wins over the SKU');
        Assert.areEqual(bySku.Id, lines[1].Product2Id, 'Unknown variant id: the SKU');
        Assert.areEqual(byCode.Id, lines[2].Product2Id, 'No SKU holder: the one Product Code');
    }

    /** A14 and O-42: a product nowhere in Salesforce, or a SKU on two Products, fails the whole order. */
    @IsTest
    static void aMissingOrAmbiguousProductFailsTheOrder() {
        makeCustomer();
        Product2 one = product('45001', 'OSB-SKU-1', 999);
        Product2 copy = product('45002', 'OSB-SKU-2', 999);
        copy.StockKeepingUnit = null;
        copy.ProductCode = 'OSB-SKU-9';
        update as system copy;
        Product2 copy2 = product('45003', 'OSB-SKU-3', 999);
        copy2.StockKeepingUnit = null;
        copy2.ProductCode = 'OSB-SKU-9';
        update as system copy2;

        Staging_Order__c missing = send(stage('6061', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '77777', 'NO-SUCH-SKU', 1, 100000) }, null));
        Staging_Order__c ambiguous = send(stage('6062', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', null, 'OSB-SKU-9', 1, 100000) }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c first = result(missing.Id);
        Assert.areEqual('Failed', first.Processing_Status__c);
        Assert.isTrue(first.Processing_Error__c.contains('line_items[0]'), first.Processing_Error__c);
        Assert.isTrue(first.Processing_Error__c.contains('77777'), first.Processing_Error__c);
        Assert.isTrue(first.Processing_Error__c.contains('Load the product first'), first.Processing_Error__c);

        Staging_Order__c second = result(ambiguous.Id);
        Assert.areEqual('Failed', second.Processing_Status__c);
        Assert.isTrue(second.Processing_Error__c.contains('2 Products'), second.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Nothing created');
    }

    /** O-44 and O-09: a zero-quantity line is not sold; an order with nothing sold fails. */
    @IsTest
    static void zeroQuantityLinesAreNotSold() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c mixed = send(stage('6070', 'paid', 100000, new List<Map<String, Object>>{
            line('9001', '45001', null, 0, 100000),
            line('9002', '45001', null, 1, 100000)
        }, null));
        Staging_Order__c empty = send(stage('6071', 'paid', 100000, new List<Map<String, Object>>{
            line('9001', '45001', null, 0, 100000)
        }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(mixed.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(1, itemsOf(done.Order__c).size(), 'Only the sold line');

        Staging_Order__c refused = result(empty.Id);
        Assert.areEqual('Failed', refused.Processing_Status__c);
        Assert.isTrue(refused.Processing_Error__c.contains('cannot be activated without a product'), refused.Processing_Error__c);
    }

    /** A line without an id cannot be matched on the next push: the order fails. */
    @IsTest
    static void aLineWithoutAnIdFailsTheOrder() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6072', 'paid', 100000,
            new List<Map<String, Object>>{ new Map<String, Object>{ 'variant_id' => '45001', 'quantity' => 1, 'final_price' => 100000, 'title' => 'Gold Chain' } }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('has no id'), done.Processing_Error__c);
    }

    /** S13: a line that cannot be saved leaves nothing behind - no Order, no points. */
    @IsTest
    static void aFailureRollsTheWholeOrderBack() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        ShopifyOrderSyncBatch.failLineForTest = '9002';
        Staging_Order__c row = send(stage('6080', 'paid', 5000000, new List<Map<String, Object>>{
            line('9001', '45001', null, 1, 2500000),
            line('9002', '45001', null, 1, 2500000)
        }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('Order Product could not be saved'), done.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'The Order is rolled back');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'And the points with it');
        Assert.isNull([SELECT Last_12M_Spend__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE].Last_12M_Spend__c, 'And the spend');
    }

    // =====================================================================
    // Plumbing
    // =====================================================================

    /** O-17 pattern: gid://shopify/... ids are the same ids. */
    @IsTest
    static void gidIdsAreNormalized() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        send(stage('gid://shopify/Order/6090', 'paid', 100000,
            new List<Map<String, Object>>{ line('gid://shopify/LineItem/9001', 'gid://shopify/ProductVariant/45001', null, 1, 100000) },
            '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c plain = send(stage('6090', 'paid', 200000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 200000) }, '2026-11-18T07:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Both forms are the same order');
        Order saved = orderOf(plain.Id);
        Assert.areEqual('6090', saved.Shopify_Order_Id__c, 'Stored without the gid prefix');
        Assert.areEqual(2000.00, saved.Bill_Amount__c, 'The plain-id push updated it');
        Assert.areEqual(1, itemsOf(saved.Id).size(), 'The gid line and the plain line are the same line');
    }

    /** O-05: no created_at - the purchase date is when Salesforce received the record. */
    @IsTest
    static void aMissingOrderDateFallsBackToTheReceivedTime() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = stage('6091', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null);
        row.Created_At__c = null;
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Order saved = orderOf(row.Id);
        Assert.areEqual(Date.today(), saved.EffectiveDate, 'Received today');
        Assert.isNotNull(saved.Purchase_Date__c, 'Date and time kept');
    }

    @IsTest
    static void batchProcessesWaitingRecords() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6092', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));

        Test.startTest();
        Assert.isNotNull(ShopifyOrderSyncBatch.run(), 'A batch starts');
        Assert.isNull(ShopifyOrderSyncBatch.run(), 'Not twice at once');
        Test.stopTest();

        Assert.areEqual('Processed', result(row.Id).Processing_Status__c, 'Error: ' + result(row.Id).Processing_Error__c);
    }

    @IsTest
    static void scheduleEvery15MinutesCreatesFourJobs() {
        Test.startTest();
        ShopifyOrderSyncBatch.scheduleEvery15Minutes();
        Test.stopTest();

        List<CronTrigger> jobs = [
            SELECT CronJobDetail.Name FROM CronTrigger
            WHERE CronJobDetail.Name LIKE 'Shopify Order Sync%'
        ];
        Assert.areEqual(4, jobs.size(), 'At :10, :25, :40 and :55, after the customer and product jobs');
    }

    @IsTest
    static void helperForms() {
        Assert.areEqual(1158.75, ShopifyOrderSyncBatch.rupees(115875), 'Paise to rupees');
        Assert.isNull(ShopifyOrderSyncBatch.rupees(null), 'No amount, no figure');
        Assert.areEqual('6001', ShopifyOrderSyncBatch.shopifyIdOf('gid://shopify/Order/6001'));
        Assert.areEqual('6001', ShopifyOrderSyncBatch.shopifyIdOf(' 6001 '));
        Assert.isNull(ShopifyOrderSyncBatch.shopifyIdOf('  '));
        Assert.areEqual(
            Datetime.newInstanceGmt(2026, 11, 18, 5, 29, 52),
            ShopifyOrderSyncBatch.updatedAtOf('{"updated_at":"2026-11-18T05:29:52Z","test":false}')
        );
        Assert.isNull(ShopifyOrderSyncBatch.updatedAtOf('{"test":false}'), 'No updated_at sent');
        Assert.isNull(ShopifyOrderSyncBatch.updatedAtOf(null));
        Assert.isNull(ShopifyOrderSyncBatch.updatedAtOf('{"updated_at":"not a time"}'), 'Unreadable, so not compared');
    }
}
