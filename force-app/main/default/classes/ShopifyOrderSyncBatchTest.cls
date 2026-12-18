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
            Order_Number__c = Decimal.valueOf('10' + counter),
            Financial_Status__c = financialStatus,
            Cancelled__c = false,
            Created_At__c = Datetime.newInstanceGmt(2026, 11, 1, 5, 0, 0),
            Confirmation_Number__c = 'CONF-' + counter,
            Total_Price__c = totalPaise,
            Line_Items_Subtotal_Price__c = totalPaise + 1250000,
            Subtotal_Price__c = totalPaise,
            Tax_Price__c = 277380,
            Shipping_Price__c = 0,
            Total_Duties__c = 12550,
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
                new Map<String, Object>{ 'type' => 'manual', 'title' => 'WELCOME500', 'value' => 50000 },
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
                   OrderReferenceNumber, Bill_Number__c, Confirmation_Number__c, EffectiveDate, Purchase_Date__c,
                   Shopify_Order_Id__c, Shopify_Updated_At__c, Bill_Amount__c, Net_Amount__c, Subtotal_Price__c,
                   Tax_Price__c, Shipping_Price__c, Total_Discounts__c, Discount_Codes__c, Payment_Gateway__c,
                   Line_Items_Subtotal_Price__c, Total_Duties__c,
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
        Assert.areEqual('101', saved.Bill_Number__c, 'The order number');
        Assert.areEqual('CONF-1', saved.Confirmation_Number__c);
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 1, 5, 0, 0), saved.Purchase_Date__c, 'created_at');
        Assert.areEqual(saved.Purchase_Date__c.date(), saved.EffectiveDate, 'Order Start Date is the purchase day');
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 18, 5, 29, 52), saved.Shopify_Updated_At__c, 'updated_at kept');

        // Paise -> rupees happens here, and only here
        Assert.areEqual(128375.00, saved.Bill_Amount__c, 'Before the discount: 11587500 + 1250000 paise');
        Assert.areEqual(115875.00, saved.Net_Amount__c, 'What the customer paid: total_price');
        Assert.areEqual(115875.00, saved.Subtotal_Price__c);
        Assert.areEqual(2773.80, saved.Tax_Price__c);
        Assert.areEqual(0.00, saved.Shipping_Price__c);
        Assert.areEqual(128375.00, saved.Line_Items_Subtotal_Price__c, 'The products, before the order discount');
        Assert.areEqual(125.50, saved.Total_Duties__c, '12550 paise');
        Assert.areEqual(12500.00, saved.Total_Discounts__c);
        Assert.areEqual('DIWALI10, WELCOME500', saved.Discount_Codes__c, 'The codes, also those sent as manual; not automatic discounts');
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

    /** O-02 and O-04, A25: a partly paid order waits in Draft; the paid push activates it and earns the points. */
    @IsTest
    static void aPartlyPaidOrderWaitsInDraftAndEarnsWhenPaid() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c advance = send(stage('6002', 'partially_paid', 10000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 10000000) }, '2026-11-18T05:00:00Z'));
        process();

        Staging_Order__c done = result(advance.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Order saved = orderOf(advance.Id);
        Assert.areEqual('partially_paid', saved.Payment_Status__c);
        Assert.areEqual('Draft', saved.Status, 'An advance: the Order exists but is not a completed sale yet');
        Assert.areEqual(1, itemsOf(saved.Id).size(), 'Its products are already on it');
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
        Assert.areEqual('Activated', paid.Status, 'Fully paid: now it is a completed sale');
        Assert.isNotNull(paid.Loyalty_Processed_At__c, 'Earned the moment it became paid');
        Assert.areEqual(2000, balance(), '1,00,000 at Silver 2%');
        Assert.areEqual(1, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'No second Order');
    }

    /** A25: a second partly paid push changes the Draft order's lines and amounts, and it stays Draft - still no points. */
    @IsTest
    static void aPartlyPaidOrderTakesChangesInDraft() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Product2 second = product('45002', 'OSB-SKU-2', 999);
        send(stage('6003', 'partially_paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c changed = send(stage('6003', 'partially_paid', 8000000, new List<Map<String, Object>>{
            line('9001', '45001', null, 2, 5000000),
            line('9002', '45002', null, 1, 3000000)
        }, '2026-11-18T08:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(changed.Id).Processing_Status__c, 'Error: ' + result(changed.Id).Processing_Error__c);
        Order saved = orderOf(changed.Id);
        Assert.areEqual('Draft', saved.Status, 'Still an advance');
        Assert.areEqual(92500.00, saved.Bill_Amount__c, 'Amounts brought up to date');
        List<OrderItem> lines = itemsOf(saved.Id);
        Assert.areEqual(2, lines.size(), 'The new line is on it');
        Assert.areEqual(2, lines[0].Quantity, 'The first line brought up to date');
        Assert.areEqual(second.Id, lines[1].Product2Id);
        Assert.isNull(saved.Loyalty_Processed_At__c, 'Still nothing earned');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE]);
    }

    // =====================================================================
    // Every payment status is an Order (A31)
    // =====================================================================

    /**
     * A31: whatever payment status Shopify sends, the order becomes an
     * Order carrying that status, on its customer, with its products. Only
     * the paid one is Activated and earns; the others wait in Draft.
     */
    @IsTest
    static void everyPaymentStatusBecomesAnOrder() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<String> statuses = new List<String>(ShopifyOrderSyncBatch.PAYMENT_STATUSES);
        Assert.areEqual(9, statuses.size(), 'The nine statuses Shopify sends');
        Map<String, Staging_Order__c> rowByStatus = new Map<String, Staging_Order__c>();
        for (Integer i = 0; i < statuses.size(); i++) {
            rowByStatus.put(statuses[i], send(stage('60' + (10 + i), statuses[i], 100000,
                new List<Map<String, Object>>{ line('90' + (10 + i), '45001', null, 1, 100000) }, null)));
        }

        Test.startTest();
        process();
        Test.stopTest();

        for (String status : statuses) {
            Staging_Order__c done = result(rowByStatus.get(status).Id);
            Assert.areEqual('Processed', done.Processing_Status__c, status + ': ' + done.Processing_Error__c);
            Order saved = orderOf(rowByStatus.get(status).Id);
            Assert.areEqual(status, saved.Payment_Status__c, 'The status as it came');
            Assert.areEqual(customer.Id, saved.AccountId, status + ': on its customer');
            Assert.areEqual(person.Id, saved.BillToContactId);
            Assert.areEqual(1, itemsOf(saved.Id).size(), status + ': with its product');
            Assert.areEqual(status == 'paid' ? 'Activated' : 'Draft', saved.Status, status);
            Assert.areEqual(status == 'paid', saved.Loyalty_Processed_At__c != null, status + ': only paid earns');
        }
        Assert.areEqual(9, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'One Order per Shopify order');
        Assert.areEqual(20, balance(), 'Only the paid 1,000 earned, at Silver 2%');
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.areEqual(1000, figures.CLV__c, 'Only the paid order counts');
    }

    /** A31: an unpaid order from someone new creates the customer, Account and Contact, and the Order lands on them. */
    @IsTest
    static void anUnpaidOrderFromANewPersonCreatesTheCustomer() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = stage('6030', 'pending', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null);
        row.Customer__c = JSON.serialize(new Map<String, Object>{
            'id' => 7002, 'email' => 'rohan.mehta@example.com', 'phone' => '+919830098765',
            'first_name' => 'Rohan', 'last_name' => 'Mehta'
        });
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Order saved = orderOf(row.Id);
        Assert.areEqual('pending', saved.Payment_Status__c);
        Assert.areEqual('Draft', saved.Status);
        Contact created = [SELECT Id, AccountId, Shopify_Customer_Id__c FROM Contact WHERE Email = 'rohan.mehta@example.com' WITH SYSTEM_MODE];
        Assert.areEqual('7002', created.Shopify_Customer_Id__c, 'The customer was created from the order');
        Assert.areEqual(created.AccountId, saved.AccountId, 'And the Order is tagged to it');
        Assert.areEqual(created.Id, saved.BillToContactId);
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'Nothing earned');
    }

    /** A31: a pending order that becomes paid is the same Order, now Activated - and that is when it earns. */
    @IsTest
    static void aPendingOrderIsActivatedAndEarnsWhenPaid() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c pending = send(stage('6031', 'pending', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();
        Order waiting = orderOf(pending.Id);
        Assert.areEqual('Draft', waiting.Status);
        Assert.isNull(waiting.Loyalty_Processed_At__c);

        Test.startTest();
        Staging_Order__c paid = send(stage('6031', 'paid', 5000000, lines, '2026-11-19T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual(waiting.Id, result(paid.Id).Order__c, 'The same Order');
        Order settled = orderOf(paid.Id);
        Assert.areEqual('paid', settled.Payment_Status__c);
        Assert.areEqual('Activated', settled.Status);
        Assert.areEqual(1000, balance(), '50,000 at Silver 2%, earned on the paid push');
        Assert.areEqual(1, [SELECT COUNT() FROM Order WITH SYSTEM_MODE]);
    }

    /** A31: a status that changes without the order being paid or cancelled only moves the payment status; the Order stays in Draft. */
    @IsTest
    static void anUnpaidStatusChangeKeepsTheOrderInDraft() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c pending = send(stage('6032', 'pending', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c expired = send(stage('6032', 'expired', 5000000, lines, '2026-11-19T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(expired.Id).Processing_Status__c, 'Error: ' + result(expired.Id).Processing_Error__c);
        Order saved = orderOf(expired.Id);
        Assert.areEqual(result(pending.Id).Order__c, saved.Id, 'The same Order');
        Assert.areEqual('expired', saved.Payment_Status__c);
        Assert.areEqual('Draft', saved.Status);
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE]);
    }

    /** A record without a payment status cannot be an Order: Failed, with the reason. */
    @IsTest
    static void anOrderWithoutAPaymentStatusFails() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6033', null, 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('no payment status'), done.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE]);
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
        Assert.areEqual(72500.00, orderOf(newest.Id).Bill_Amount__c, 'The newest figures');
        Assert.areEqual(1200, balance(), 'Points earned once, on the newest figures');
    }

    /** The newest record of an order decides what the Order is: a paid record superseded by a refund never earns. */
    @IsTest
    static void theNewestRecordDecidesWhatTheOrderIs() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c paid = send(stage('6021', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        Staging_Order__c refunded = send(stage('6021', 'refunded', 5000000, lines, '2026-11-18T09:00:00Z'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(paid.Id).Processing_Status__c, 'Superseded by the refund');
        Assert.areEqual('Processed', result(refunded.Id).Processing_Status__c, 'Error: ' + result(refunded.Id).Processing_Error__c);
        Order saved = orderOf(refunded.Id);
        Assert.areEqual('refunded', saved.Payment_Status__c);
        Assert.areEqual('Draft', saved.Status, 'Never seen as paid, so never Activated');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'And it never earned');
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
        Assert.areEqual(62500.00, [SELECT Bill_Amount__c FROM Order WITH SYSTEM_MODE].Bill_Amount__c, 'Untouched');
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
        Assert.areEqual(72500.00, saved.Bill_Amount__c, 'Amounts brought up to date');
        Assert.areEqual(60000.00, itemsOf(saved.Id)[0].UnitPrice, 'The line too');
        Assert.areEqual('Activated', saved.Status, 'Still a completed sale');
        Assert.areEqual(60000.00, saved.Net_Amount__c, 'Net Amount follows the bill');
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.areEqual(60000.00, figures.CLV__c, 'CLV follows');
        Assert.areEqual(60000.00, figures.Last_12M_Spend__c, 'Spend follows');
        Assert.areEqual(1000, balance(), 'Points already released are never recalculated (S11)');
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

    /** O-31: no Contact carries the customer id - the phone and email find the customer, and the Contact is linked. */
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
        Order saved = orderOf(row.Id);
        Assert.areEqual(customer.Id, saved.AccountId, 'Matched by phone/email, the customer rules');
        Assert.areEqual(person.Id, saved.BillToContactId, 'The same person among the Account\'s Contacts');
        Assert.areEqual(
            '7001',
            [SELECT Shopify_Customer_Id__c FROM Contact WHERE Id = :person.Id WITH SYSTEM_MODE].Shopify_Customer_Id__c,
            'The Contact now carries the Shopify customer id'
        );
        Assert.areEqual(1, [SELECT COUNT() FROM Contact WITH SYSTEM_MODE], 'No second Contact');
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
        Assert.isTrue(done.Processing_Error__c.contains('More than one Account matches this customer'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Sharma Family (Ananya)'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Verma Family (Arpita)'), done.Processing_Error__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Order WITH SYSTEM_MODE], 'Nothing created');
    }

    /** B9/O-34: no customer anywhere in Salesforce - the Account and Contact are created and the Order lands on them. */
    @IsTest
    static void aPaidOrderFromANewCustomerCreatesTheCustomer() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = stage('6052', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null);
        row.Customer__c = JSON.serialize(new Map<String, Object>{
            'id' => 7002, 'email' => 'rohan.mehta@example.com', 'phone' => '+919830098765',
            'first_name' => 'Rohan', 'last_name' => 'Mehta',
            'default_address' => new Map<String, Object>{
                'address1' => '5 Park Street', 'city' => 'Kolkata', 'country_code' => 'IN', 'zip' => '700016'
            }
        });
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);

        Contact created = [
            SELECT Id, AccountId, FirstName, LastName, Email, Phone, LeadSource, MailingCity,
                   Account.Name, Account.Business_Type__c, Account.AccountSource, Account.Phone
            FROM Contact WHERE Shopify_Customer_Id__c = '7002' WITH SYSTEM_MODE
        ];
        Assert.areEqual('Rohan', created.FirstName);
        Assert.areEqual('Mehta', created.LastName);
        Assert.areEqual('rohan.mehta@example.com', created.Email);
        Assert.areEqual('+919830098765', created.Phone, 'The phone as Shopify sent it');
        Assert.areEqual('Shopify', created.LeadSource);
        Assert.areEqual('Kolkata', created.MailingCity, 'The customer\'s own address, not the order\'s');
        Assert.areEqual('Mehta Family (Rohan)', created.Account.Name, 'Named by the customer rules');
        Assert.areEqual('B2C', created.Account.Business_Type__c);
        Assert.areEqual('Shopify', created.Account.AccountSource);

        Order saved = orderOf(row.Id);
        Assert.areEqual(created.AccountId, saved.AccountId, 'The Order lands on the new customer');
        Assert.areEqual(created.Id, saved.BillToContactId);
        Assert.areEqual('Activated', saved.Status);
        Assert.isNotNull(saved.Loyalty_Processed_At__c, 'And earns its points');
        Assert.areEqual(
            20,
            [SELECT Points_Balance__c FROM Loyalty_Record__c WHERE Account__c = :created.AccountId WITH SYSTEM_MODE].Points_Balance__c,
            '1,000 rupees at Silver 2%'
        );
    }

    /** B9: the phone belongs to one Account with no matching person - a Contact is added; the Account is not renamed. */
    @IsTest
    static void aPaidOrderAddsAContactToTheMatchedAccount() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Account bare = new Account(Name = 'Mehta Household', Phone = '+919830098765');
        insert bare;
        Staging_Order__c row = stage('6053', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null);
        row.Customer__c = JSON.serialize(new Map<String, Object>{
            'id' => 7002, 'email' => 'rohan.mehta@example.com', 'phone' => '+919830098765',
            'first_name' => 'Rohan', 'last_name' => 'Mehta'
        });
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Contact added = [
            SELECT Id, AccountId, FirstName, LastName FROM Contact WHERE Shopify_Customer_Id__c = '7002' WITH SYSTEM_MODE
        ];
        Assert.areEqual(bare.Id, added.AccountId, 'Added to the matched Account');
        Assert.areEqual('Rohan', added.FirstName);
        Assert.areEqual(1, [SELECT COUNT() FROM Account WITH SYSTEM_MODE], 'No second Account');
        Assert.areEqual('Mehta Household', [SELECT Name FROM Account WHERE Id = :bare.Id WITH SYSTEM_MODE].Name,
            'An order never renames an Account');
        Order saved = orderOf(row.Id);
        Assert.areEqual(bare.Id, saved.AccountId);
        Assert.areEqual(added.Id, saved.BillToContactId);
    }

    /** B9: the phone belongs to a Contact that has no Account - the Account is created around it. */
    @IsTest
    static void aPaidOrderGivesALooseContactAnAccount() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Contact loose = new Contact(
            FirstName = 'Rohan', LastName = 'Mehta', Phone = '+919830098765', Email = 'rohan.mehta@example.com'
        );
        insert as system loose;
        Staging_Order__c row = stage('6054', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null);
        row.Customer__c = JSON.serialize(new Map<String, Object>{
            'id' => 7002, 'email' => 'rohan.mehta@example.com', 'phone' => '+919830098765',
            'first_name' => 'Rohan', 'last_name' => 'Mehta'
        });
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Contact adopted = [
            SELECT Id, AccountId, Shopify_Customer_Id__c, Account.AccountSource FROM Contact WHERE Id = :loose.Id WITH SYSTEM_MODE
        ];
        Assert.isNotNull(adopted.AccountId, 'The Contact now has an Account');
        Assert.areEqual('7002', adopted.Shopify_Customer_Id__c, 'And carries the Shopify customer id');
        Assert.areEqual('Shopify', adopted.Account.AccountSource);
        Assert.areEqual(1, [SELECT COUNT() FROM Contact WITH SYSTEM_MODE], 'The same person, not a second Contact');
        Order saved = orderOf(row.Id);
        Assert.areEqual(adopted.AccountId, saved.AccountId);
        Assert.areEqual(loose.Id, saved.BillToContactId);
    }

    /** B9: the Contact carrying the Shopify customer id has no Account - it is given one, untouched otherwise. */
    @IsTest
    static void aLinkedContactWithoutAnAccountGetsOne() {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        product('45001', 'OSB-SKU-1', 999);
        Contact linked = new Contact(
            FirstName = 'Ananya', LastName = 'Sharma', Phone = '+919830012345', Email = 'ananya.sharma@example.com'
        );
        insert as system linked;
        linked.Shopify_Customer_Id__c = '7001';
        update as system linked;
        Staging_Order__c row = send(stage('6055', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 100000) }, null));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Contact housed = [
            SELECT Id, AccountId, FirstName, LastName FROM Contact WHERE Id = :linked.Id WITH SYSTEM_MODE
        ];
        Assert.isNotNull(housed.AccountId, 'The linked Contact now has an Account to carry the Order');
        Assert.areEqual('Ananya', housed.FirstName, 'The Contact itself is not rewritten');
        Order saved = orderOf(row.Id);
        Assert.areEqual(housed.AccountId, saved.AccountId);
        Assert.areEqual(linked.Id, saved.BillToContactId);
    }

    // =====================================================================
    // Cancelled in Shopify (A26)
    // =====================================================================

    /** The order as Shopify sends it once cancelled. */
    private static Staging_Order__c cancelledVersion(String shopifyOrderId, String financialStatus, String updatedAt) {
        Staging_Order__c row = stage(shopifyOrderId, financialStatus, 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, updatedAt);
        row.Cancelled__c = true;
        row.Cancelled_At__c = Datetime.newInstanceGmt(2026, 11, 20, 9, 30, 0);
        row.Cancel_Reason__c = 'customer';
        return row;
    }

    private static Order cancellationOf(Id orderId) {
        return [
            SELECT Status, Payment_Status__c, Cancelled_At__c, Cancel_Reason__c, Loyalty_Reversed_At__c, Bill_Amount__c
            FROM Order WHERE Id = :orderId WITH SYSTEM_MODE
        ];
    }

    /** The Pending Earn row of the order: the points it holds for the cancellation period. */
    private static Loyalty_Transaction__c earnRowOf(Id orderId) {
        return [
            SELECT Status__c, Points_Earned__c, Reason__c FROM Loyalty_Transaction__c
            WHERE Order__c = :orderId AND Transaction_Type__c = 'Earn' WITH SYSTEM_MODE
        ];
    }

    /**
     * A26, A35: a paid order cancelled in Shopify inside the cancellation
     * period is Cancelled; its points, still Pending, are never released,
     * and spend and CLV leave it out. Nothing was ever in the balance.
     */
    @IsTest
    static void aPaidOrderCancelledInsideThePeriodNeverReleasesItsPoints() {
        LoyaltyEngine.cancellationPeriodForTest = 7;
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c sale = send(stage('6200', 'paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();
        Id orderId = result(sale.Id).Order__c;
        Assert.areEqual('Pending', earnRowOf(orderId).Status__c, '50,000 at Silver 2%: 1,000 points held');
        Assert.areEqual(0, balance(), 'Not in the balance during the period');

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6200', 'refunded', '2026-11-20T09:30:00Z'));
        process();
        Test.stopTest();

        Staging_Order__c done = result(cancelled.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c, 'Nothing to report: no points were kept');
        Assert.areEqual(orderId, done.Order__c, 'The same Order');

        Order saved = cancellationOf(orderId);
        Assert.areEqual('Cancelled', saved.Status);
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 20, 9, 30, 0), saved.Cancelled_At__c, 'Shopify\'s cancelled_at');
        Assert.areEqual('customer', saved.Cancel_Reason__c, 'Shopify\'s cancel_reason');
        Assert.areEqual('refunded', saved.Payment_Status__c, 'The payment status sent');
        Assert.areEqual(62500.00, saved.Bill_Amount__c, 'The bill itself is kept as it was');
        Assert.isNotNull(saved.Loyalty_Reversed_At__c, 'Handled by the trigger');
        Loyalty_Transaction__c row = earnRowOf(orderId);
        Assert.areEqual('Cancelled', row.Status__c, 'Never released');
        Assert.isTrue(row.Reason__c.contains('its 1000 points were never released'), row.Reason__c);
        Assert.areEqual(0, balance());
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.areEqual(0, figures.Last_12M_Spend__c, 'Spend leaves it out');
        Assert.areEqual(0, figures.CLV__c, 'CLV leaves it out');
    }

    /**
     * A35: a cancellation that arrives after the cancellation period finds
     * the points already released. The Order is Cancelled, the points stay
     * with the customer, and the staging record - still Processed - says so
     * in Processing Error.
     */
    @IsTest
    static void aCancellationAfterThePeriodKeepsThePointsAndSaysSo() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c sale = send(stage('6208', 'paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();
        Id orderId = result(sale.Id).Order__c;
        Assert.areEqual(1000, balance(), 'Released: in the balance');
        Assert.isNull(result(sale.Id).Processing_Error__c);

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6208', 'refunded', '2026-11-30T09:30:00Z'));
        process();
        Test.stopTest();

        Staging_Order__c done = result(cancelled.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Not a failure');
        Assert.isTrue(done.Processing_Error__c.contains('cancelled after the cancellation period had passed'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('The 1000 loyalty points'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('NOT rolled back'), done.Processing_Error__c);
        Assert.areEqual('Cancelled', cancellationOf(orderId).Status);
        Assert.areEqual('Active', earnRowOf(orderId).Status__c, 'Left as it was');
        Assert.areEqual(1000, balance(), 'The points stay with the customer');
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.areEqual(0, figures.Last_12M_Spend__c, 'Spend still leaves it out');
    }

    /** A26: a cancelled advance (Draft, never earned) is Cancelled; nothing to reverse. */
    @IsTest
    static void aCancelledAdvanceIsCancelled() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c advance = send(stage('6201', 'partially_paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6201', 'partially_refunded', '2026-11-20T09:30:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(cancelled.Id).Processing_Status__c, 'Error: ' + result(cancelled.Id).Processing_Error__c);
        Order saved = cancellationOf(result(advance.Id).Order__c);
        Assert.areEqual('Cancelled', saved.Status, 'From Draft straight to Cancelled');
        Assert.isNull(saved.Loyalty_Reversed_At__c, 'It never earned, nothing to reverse');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE]);
    }

    /** A26: a cancellation is final - later records of the order are Skipped, whatever they say. */
    @IsTest
    static void aCancelledOrderIsFinal() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c sale = send(stage('6202', 'paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();
        send(cancelledVersion('6202', 'refunded', '2026-11-20T09:30:00Z'));
        process();

        Test.startTest();
        Staging_Order__c paidAgain = send(stage('6202', 'paid', 9000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 9000000) }, '2026-11-21T05:00:00Z'));
        process();
        Staging_Order__c cancelledAgain = send(cancelledVersion('6202', 'refunded', '2026-11-22T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(paidAgain.Id).Processing_Status__c, 'A cancelled order is not revived');
        Assert.areEqual('Skipped', result(cancelledAgain.Id).Processing_Status__c, 'Cancelled once only');
        Order saved = cancellationOf(result(sale.Id).Order__c);
        Assert.areEqual('Cancelled', saved.Status);
        Assert.areEqual(62500.00, saved.Bill_Amount__c, 'Untouched by the later record');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'No ledger row added by the later records');
    }

    /** S9: a cancellation older than what the Order already carries is Skipped. */
    @IsTest
    static void anOlderCancellationIsSkipped() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c sale = send(stage('6203', 'paid', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c late = send(cancelledVersion('6203', 'refunded', '2026-11-17T05:00:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Skipped', result(late.Id).Processing_Status__c);
        Assert.areEqual('Activated', cancellationOf(result(sale.Id).Order__c).Status, 'Not cancelled by an older version');
    }

    /**
     * A32: an order cancelled before it ever reached Salesforce is kept as
     * a Cancelled Order on its customer, with its products. Paid and
     * cancelled at once, it does not earn points only to lose them again.
     */
    @IsTest
    static void anOrderThatArrivesCancelledIsCreatedCancelled() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c paidCancelled = send(cancelledVersion('6204', 'paid', '2026-11-20T09:30:00Z'));
        // A second order: its own line id, as every Shopify line has.
        Staging_Order__c voided = cancelledVersion('6205', 'voided', '2026-11-20T09:30:00Z');
        voided.Line_Items__c = JSON.serialize(new List<Map<String, Object>>{ line('9002', '45001', null, 1, 5000000) });
        send(voided);

        Test.startTest();
        process();
        Test.stopTest();

        for (Staging_Order__c row : new List<Staging_Order__c>{ paidCancelled, voided }) {
            Staging_Order__c done = result(row.Id);
            Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
            Order saved = cancellationOf(done.Order__c);
            Assert.areEqual('Cancelled', saved.Status);
            Assert.areEqual(row.Financial_Status__c, saved.Payment_Status__c, 'The payment status as it came');
            Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 20, 9, 30, 0), saved.Cancelled_At__c, 'Shopify\'s cancelled_at');
            Assert.areEqual('customer', saved.Cancel_Reason__c);
            Assert.isNull(saved.Loyalty_Reversed_At__c, 'It never earned, nothing to reverse');
            Assert.areEqual(customer.Id, orderOf(row.Id).AccountId, 'On its customer, for the history');
            Assert.areEqual(1, itemsOf(done.Order__c).size(), 'With its product');
        }
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'No points earned, none taken back');
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.isTrue(figures.Last_12M_Spend__c == null || figures.Last_12M_Spend__c == 0, 'Never counted as spend');
        Assert.isTrue(figures.CLV__c == null || figures.CLV__c == 0, 'Nor as CLV');
    }

    /** A26: a pending order (Draft, never paid) that is voided and cancelled is Cancelled; nothing to reverse. */
    @IsTest
    static void aPendingOrderCancelledIsCancelled() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c pending = send(stage('6206', 'pending', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6206', 'voided', '2026-11-20T09:30:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(cancelled.Id).Processing_Status__c, 'Error: ' + result(cancelled.Id).Processing_Error__c);
        Order saved = cancellationOf(result(pending.Id).Order__c);
        Assert.areEqual('Cancelled', saved.Status);
        Assert.areEqual('voided', saved.Payment_Status__c);
        Assert.isNull(saved.Loyalty_Reversed_At__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE]);
    }

    /** A26: a Draft order whose next record says paid and cancelled at once is Cancelled and never earns. */
    @IsTest
    static void aDraftOrderPaidAndCancelledAtOnceNeverEarns() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c pending = send(stage('6207', 'pending', 5000000,
            new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) }, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6207', 'paid', '2026-11-20T09:30:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(cancelled.Id).Processing_Status__c, 'Error: ' + result(cancelled.Id).Processing_Error__c);
        Order saved = cancellationOf(result(pending.Id).Order__c);
        Assert.areEqual('Cancelled', saved.Status);
        Assert.areEqual('paid', saved.Payment_Status__c);
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'Never earned');
    }

    // =====================================================================
    // Refunded in Shopify, not cancelled (A33)
    // =====================================================================

    /**
     * A33: the whole payment of a paid order is returned, inside the
     * cancellation period, without the order being cancelled. The Order
     * stays Activated with payment status refunded, and its Pending points
     * are never released; spend and CLV leave it out because it is no
     * longer paid.
     */
    @IsTest
    static void aFullRefundInsideThePeriodNeverReleasesThePoints() {
        LoyaltyEngine.cancellationPeriodForTest = 7;
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c sale = send(stage('6210', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();
        Id orderId = result(sale.Id).Order__c;

        Test.startTest();
        Staging_Order__c refund = stage('6210', 'refunded', 5000000, lines, '2026-11-20T09:30:00Z');
        refund.Total_Refunded_Amount__c = 5000000;
        send(refund);
        process();
        Test.stopTest();

        Staging_Order__c done = result(refund.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c);
        Order saved = cancellationOf(orderId);
        Assert.areEqual('Activated', saved.Status, 'Refunded, not cancelled');
        Assert.areEqual('refunded', saved.Payment_Status__c);
        Assert.isNull(saved.Cancelled_At__c);
        Assert.isNotNull(saved.Loyalty_Reversed_At__c, 'Handled by the trigger');
        Loyalty_Transaction__c row = earnRowOf(orderId);
        Assert.areEqual('Cancelled', row.Status__c);
        Assert.isTrue(row.Reason__c.contains('refunded within the cancellation period'), row.Reason__c);
        Assert.areEqual(0, balance());
        Account figures = [SELECT Last_12M_Spend__c, CLV__c FROM Account WHERE Id = :customer.Id WITH SYSTEM_MODE];
        Assert.areEqual(0, figures.Last_12M_Spend__c, 'Spend leaves it out');
        Assert.areEqual(0, figures.CLV__c, 'CLV leaves it out');
    }

    /** A33, A35: a full refund after the period keeps the released points and says so; the cancellation that follows changes nothing more. */
    @IsTest
    static void aRefundAfterThePeriodKeepsThePointsAndSaysSo() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c sale = send(stage('6211', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();
        Staging_Order__c refund = send(stage('6211', 'refunded', 5000000, lines, '2026-11-30T09:30:00Z'));
        process();
        Assert.areEqual('Processed', result(refund.Id).Processing_Status__c);
        Assert.isTrue(result(refund.Id).Processing_Error__c.contains('refunded after the cancellation period had passed'),
            result(refund.Id).Processing_Error__c);

        Test.startTest();
        Staging_Order__c cancelled = send(cancelledVersion('6211', 'refunded', '2026-12-01T09:30:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(cancelled.Id).Processing_Status__c, 'Error: ' + result(cancelled.Id).Processing_Error__c);
        Assert.areEqual('Cancelled', cancellationOf(result(sale.Id).Order__c).Status);
        Assert.areEqual(1000, balance(), 'The released points stay');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'Only the Earn row');
    }

    /** A33: a partly refunded order keeps its points - only its payment status changes. */
    @IsTest
    static void aPartRefundKeepsThePoints() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', null, 1, 5000000) };
        Staging_Order__c sale = send(stage('6212', 'paid', 5000000, lines, '2026-11-18T05:00:00Z'));
        process();

        Test.startTest();
        Staging_Order__c partRefund = send(stage('6212', 'partially_refunded', 5000000, lines, '2026-11-20T09:30:00Z'));
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(partRefund.Id).Processing_Status__c, 'Error: ' + result(partRefund.Id).Processing_Error__c);
        Order saved = cancellationOf(result(sale.Id).Order__c);
        Assert.areEqual('Activated', saved.Status);
        Assert.areEqual('partially_refunded', saved.Payment_Status__c);
        Assert.isNull(saved.Loyalty_Reversed_At__c, 'Not reversed');
        Assert.areEqual(1000, balance(), 'The points are kept');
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
        Assert.isTrue(refused.Processing_Error__c.contains('cannot be saved without a product'), refused.Processing_Error__c);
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

    /** Payment Mode: the checkout's payment_method, else the cash on delivery gateway, else left as it is. */
    @IsTest
    static void paymentModeComesFromTheCheckout() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Map<String, String> expected = new Map<String, String>{
            'cod' => 'Cash on Delivery', 'upi' => 'UPI', 'card' => 'Card', 'netbanking' => 'Net Banking', 'wallet' => 'Wallet',
            'paylater' => null
        };
        Map<String, Id> rows = new Map<String, Id>();
        Integer orderNumber = 6300;
        for (String method : expected.keySet()) {
            orderNumber++;
            Staging_Order__c row = stage(String.valueOf(orderNumber), 'pending', 100000, oneLine('9' + orderNumber), '2026-11-18T05:00:00Z');
            row.Attributes__c = JSON.serialize(new Map<String, Object>{ 'payment_method' => method });
            rows.put(method, send(row).Id);
        }
        Staging_Order__c codGateway = stage('6390', 'pending', 100000, oneLine('96390'), '2026-11-18T05:00:00Z');
        codGateway.Transactions__c = '[{"gateway_display_name":"Cash On Delivery (Cod)","gateway":"Cash on Delivery (COD)"}]';
        send(codGateway);
        Staging_Order__c unknown = send(stage('6391', 'pending', 100000, oneLine('96391'), '2026-11-18T05:00:00Z'));

        Test.startTest();
        process();
        for (Id rowId : rows.values()) {
            Assert.areEqual('Processed', result(rowId).Processing_Status__c, 'Error: ' + result(rowId).Processing_Error__c);
        }
        for (String method : expected.keySet()) {
            Assert.areEqual(expected.get(method), modeOf(rows.get(method)), method);
        }
        Assert.areEqual('Cash on Delivery', modeOf(codGateway.Id), 'From the gateway');
        Assert.isNull(modeOf(unknown.Id), 'Razorpay alone does not say how it was paid');

        update as system new Order(Id = result(unknown.Id).Order__c, Payment_Mode__c = 'Card');
        Staging_Order__c again = send(stage('6391', 'pending', 100000, oneLine('96391'), '2026-11-18T07:00:00Z'));
        process();
        Test.stopTest();
        Assert.areEqual('Processed', result(again.Id).Processing_Status__c, 'Error: ' + result(again.Id).Processing_Error__c);
        Assert.areEqual('Card', modeOf(again.Id), 'A mode entered by hand is kept');
    }

    /** One sold line; a line id belongs to one order only. */
    private static List<Map<String, Object>> oneLine(String lineId) {
        return new List<Map<String, Object>>{ line(lineId, '45001', null, 1, 100000) };
    }

    private static String modeOf(Id rowId) {
        Id orderId = result(rowId).Order__c;
        return [SELECT Payment_Mode__c FROM Order WHERE Id = :orderId WITH SYSTEM_MODE].Payment_Mode__c;
    }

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
        Assert.areEqual(14500.00, saved.Bill_Amount__c, 'The plain-id push updated it');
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

    // =====================================================================
    // Real time: StagingOrderTrigger starts a run
    //
    // These tests call startForSavedRecords with what StagingOrderTrigger
    // passes it, so they give the same result whether the trigger's call is
    // switched on or commented out in the org. Records are saved before the
    // switch below is turned on, so the trigger starts nothing itself.
    // =====================================================================

    private static Integer syncJobs() {
        return [SELECT COUNT() FROM AsyncApexJob WHERE JobType = 'BatchApex' AND ApexClass.Name = 'ShopifyOrderSyncBatch'];
    }

    /** A Shopify order is processed as soon as it arrives, by the same batch. */
    @IsTest
    static void aShopifyOrderIsProcessedAsSoonAsItArrives() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6101', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 100000) }, '2026-11-18T05:29:52Z'));
        ShopifyOrderSyncBatch.startInTests = true;

        Test.startTest();
        // As the trigger does after insert
        ShopifyOrderSyncBatch.startForSavedRecords(new List<Staging_Order__c>{ row }, null);
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Processed without waiting for the schedule. Error: ' + done.Processing_Error__c);
        Assert.areEqual('Activated', orderOf(row.Id).Status, 'Exactly as the batch does it');
        Assert.areEqual(1, syncJobs(), 'One run');
    }

    /** A shopping session of the ShreeHari agent has no Shopify order yet: nothing starts, the record waits. */
    @IsTest
    static void aRecordWithoutAShopifyOrderIdStartsNothing() {
        Staging_Order__c session = send(stage(null, 'pending', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 100000) }, null));
        ShopifyOrderSyncBatch.startInTests = true;

        Test.startTest();
        // As the trigger does after insert
        ShopifyOrderSyncBatch.startForSavedRecords(new List<Staging_Order__c>{ session }, null);
        Test.stopTest();

        Assert.areEqual(0, syncJobs(), 'No run for a record without a Shopify order id');
        Assert.areEqual('New', result(session.Id).Processing_Status__c, 'Left as it is');
    }

    /** A Failed record set back to New is processed again at once. */
    @IsTest
    static void aRecordSetBackToNewIsProcessedAgain() {
        makeCustomer();
        Staging_Order__c row = send(stage('6102', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 100000) }, null));
        process();
        Assert.areEqual('Failed', result(row.Id).Processing_Status__c, 'The product is not loaded yet');

        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c failed = [SELECT Id, Id__c, Processing_Status__c FROM Staging_Order__c WHERE Id = :row.Id WITH SYSTEM_MODE];
        Staging_Order__c setBack = new Staging_Order__c(Id = row.Id, Id__c = failed.Id__c, Processing_Status__c = 'New');
        update as system setBack;
        ShopifyOrderSyncBatch.startInTests = true;

        Test.startTest();
        // As the trigger does after update
        ShopifyOrderSyncBatch.startForSavedRecords(
            new List<Staging_Order__c>{ setBack }, new Map<Id, Staging_Order__c>{ row.Id => failed }
        );
        Test.stopTest();

        Staging_Order__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Retried as soon as it was set back to New. Error: ' + done.Processing_Error__c);
        Assert.isNotNull(done.Order__c, 'The Order is created');
    }

    /** Two runs overlapping: a record the other run has already handled is left alone. */
    @IsTest
    static void aRecordAnotherRunHandledIsLeftAlone() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        Staging_Order__c row = send(stage('6103', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 100000) }, null));
        List<Staging_Order__c> sameScope = (List<Staging_Order__c>) Database.query(
            ShopifyOrderSyncBatch.pendingQuery(), AccessLevel.SYSTEM_MODE
        );

        Test.startTest();
        process();
        Id orderId = result(row.Id).Order__c;
        new ShopifyOrderSyncBatch().execute((Database.BatchableContext) null, sameScope);
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Order WHERE Shopify_Order_Id__c = '6103'], 'Never a second Order');
        Assert.areEqual('Processed', result(row.Id).Processing_Status__c, 'Not touched again');
        Assert.areEqual(orderId, result(row.Id).Order__c, 'Still on the first Order');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Order__c = :orderId AND Transaction_Type__c = 'Earn'],
            'Earned once');
    }

    /** A record that arrives while a run is going gets a run of its own when that one finishes. */
    @IsTest
    static void aRecordArrivingDuringARunIsPickedUpWhenItFinishes() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 999);
        ShopifyOrderSyncBatch running = new ShopifyOrderSyncBatch();
        Staging_Order__c row = send(stage('6104', 'paid', 100000,
            new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 100000) }, null));
        Assert.areEqual(0, syncJobs(), 'In a test the trigger starts nothing unless asked');

        ShopifyOrderSyncBatch.startInTests = true;
        Test.startTest();
        running.finish(null);
        Test.stopTest();

        Assert.areEqual(1, syncJobs(), 'The finishing run started the next');
        Assert.areEqual('Processed', result(row.Id).Processing_Status__c, 'Error: ' + result(row.Id).Processing_Error__c);
    }

    /** Nothing new since the run was queued: no further run. */
    @IsTest
    static void aRunWithNothingLeftStartsNoOther() {
        ShopifyOrderSyncBatch.startInTests = true;

        Test.startTest();
        new ShopifyOrderSyncBatch().finish(null);
        Test.stopTest();

        Assert.areEqual(0, syncJobs(), 'Nothing waiting, nothing started');
    }

    @IsTest
    static void aBillNumberAStoreBillAlreadyHasIsLeftOut() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 5000);
        insert as system new Order(
            AccountId = customer.Id, EffectiveDate = Date.today(), Status = 'Draft', Bill_Number__c = '101'
        );
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 500000) };
        Staging_Order__c clash = stage('6911', 'pending', 500000, lines, '2026-11-18T05:00:00Z');
        Staging_Order__c noNumber = stage('6912', 'pending', 500000, new List<Map<String, Object>>{
            line('9002', '45001', 'OSB-SKU-1', 1, 500000)
        }, '2026-11-18T05:00:00Z');
        noNumber.Order_Number__c = null;
        send(clash);
        send(noNumber);

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(clash.Id).Processing_Status__c, 'Error: ' + result(clash.Id).Processing_Error__c);
        Assert.isNull(orderOf(clash.Id).Bill_Number__c, 'Held by the store bill');
        Assert.areEqual('#101', orderOf(clash.Id).OrderReferenceNumber);
        Assert.areEqual('Processed', result(noNumber.Id).Processing_Status__c, 'Error: ' + result(noNumber.Id).Processing_Error__c);
        Assert.isNull(orderOf(noNumber.Id).Bill_Number__c);
    }

    /**
     * In real time the batch runs as the user who saved the staging record,
     * the website integration user, who has no access to the loyalty
     * settings, the Orders or the Accounts of its own.
     */
    @IsTest
    static void paidOrderIsProcessedForAUserWithoutAccess() {
        makeCustomer();
        product('45001', 'OSB-SKU-1', 5000);
        User integration = new User(
            LastName = 'OSB Integration', Alias = 'osbint', Email = 'osb.integration@example.com',
            Username = 'osb.integration.' + System.currentTimeMillis() + '@example.com',
            ProfileId = [SELECT Id FROM Profile WHERE Name = 'Minimum Access - Salesforce'].Id,
            TimeZoneSidKey = 'Asia/Kolkata', LocaleSidKey = 'en_IN', EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US'
        );
        insert as system integration;
        LoyaltyEngine.cancellationPeriodForTest = 7;
        List<Map<String, Object>> lines = new List<Map<String, Object>>{ line('9001', '45001', 'OSB-SKU-1', 1, 500000) };
        Id paidId;
        Id cancelledId;

        Test.startTest();
        System.runAs(integration) {
            paidId = send(stage('6901', 'paid', 500000, lines, '2026-11-18T05:00:00Z')).Id;
            process();
        }
        Assert.areEqual('Processed', result(paidId).Processing_Status__c, 'Error: ' + result(paidId).Processing_Error__c);
        Id orderId = result(paidId).Order__c;
        Assert.areEqual('Activated', [SELECT Status FROM Order WHERE Id = :orderId WITH SYSTEM_MODE].Status);
        Loyalty_Transaction__c earned = [
            SELECT Status__c, Points_Earned__c FROM Loyalty_Transaction__c WHERE Order__c = :orderId WITH SYSTEM_MODE
        ];
        Assert.areEqual('Pending', earned.Status__c);
        Assert.areEqual(100, earned.Points_Earned__c, '2% of 5,000');

        System.runAs(integration) {
            Staging_Order__c cancelled = stage('6901', 'voided', 500000, lines, '2026-11-18T06:00:00Z');
            cancelled.Cancelled__c = true;
            cancelledId = send(cancelled).Id;
            process();
        }
        Test.stopTest();

        Assert.areEqual('Processed', result(cancelledId).Processing_Status__c, 'Error: ' + result(cancelledId).Processing_Error__c);
        Assert.areEqual('Cancelled', [SELECT Status__c FROM Loyalty_Transaction__c WHERE Id = :earned.Id WITH SYSTEM_MODE].Status__c);
    }

    @IsTest
    static void scheduleEvery15MinutesCreatesFourJobs() {
        // The org may already have these jobs; the test's own transaction is never saved.
        for (CronTrigger scheduled : [
            SELECT Id FROM CronTrigger WHERE CronJobDetail.Name LIKE 'Shopify Order Sync :%' WITH SYSTEM_MODE
        ]) {
            System.abortJob(scheduled.Id);
        }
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
