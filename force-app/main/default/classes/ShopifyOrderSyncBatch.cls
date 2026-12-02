/**
 * Turns Shopify orders held in Staging_Order__c into Orders with their Order
 * Products. Every rule is listed, with its scenario number, in
 * docs/Shopify_Order_To_Order_OrderItem.md.
 *
 * Picks up staging records with Processing Status "New", oldest first. Every
 * change to an order in Shopify sends the full order again, so one Shopify
 * order usually lies on several staging records. For each Shopify order,
 * only the newest record counts (by updated_at, then by when it was
 * received); the older ones are Skipped as superseded. The newest record is
 * then handled:
 *
 *   - cancelled, refunded or partly refunded: Skipped. Refunds and
 *     cancellations are a later phase; an Order that already exists is not
 *     changed by such a record.
 *   - started but not paid (pending, authorized, unpaid, expired, voided):
 *     not a sale, but someone to follow up. An enquiry Case is raised for
 *     an existing customer, a Lead for a new one - once per Shopify order
 *     (the Lead or Case lands on the staging record), and nothing when an
 *     open Lead already carries the person's phone or email or the Order
 *     already exists. The same way the abandoned checkout API works.
 *   - older than what is already on the Order (by updated_at): Skipped.
 *   - paid or partially_paid, first time: the customer is found by the
 *     Shopify customer id on the Contact, else by the customer rules - and
 *     created, Account and Contact, when the order is the person's first
 *     contact with the shop (ShopifyCustomerSyncBatch.customerForOrder).
 *     Each line's product is found (by Shopify variant id, else by SKU; a
 *     product nowhere in Salesforce fails the whole order and nothing is
 *     saved), and one Order is created: Draft, lines added, then Activated
 *     - but only a fully paid order is Activated. A partly paid order (an
 *     advance) waits in Draft and earns nothing; the paid push activates
 *     it, and that is the moment its points are earned.
 *     Amounts arrive in paise and are divided by 100 here - the only place
 *     in the whole flow that converts.
 *   - sent again: the existing Order is updated - statuses, amounts,
 *     addresses and lines (matched by Shopify line id; to add or remove a
 *     line the Order steps back to Draft and is activated again).
 *
 * Loyalty is not this batch's business: OrderTrigger earns the points once,
 * the moment the Order's Payment Status is paid, and its stamp makes every
 * later save of the same Order earn nothing.
 *
 * The record ends as Processed (Order filled in), Skipped, or Failed
 * (Processing Error says why; nothing is created or changed for it). A
 * Failed record is processed again once its Processing Status is set back
 * to New.
 *
 * Schedulable: each run starts one batch, unless one is still running.
 * Runs in system mode, so it does not depend on the access of the user who
 * scheduled it.
 */
public without sharing class ShopifyOrderSyncBatch implements Database.Batchable<SObject>, Schedulable {

    public static final String STATUS_NEW = 'New';
    public static final String STATUS_PROCESSED = 'Processed';
    public static final String STATUS_SKIPPED = 'Skipped';
    public static final String STATUS_FAILED = 'Failed';

    /**
     * Records per batch execution. Each record can take several queries and
     * saves of its own (customer resolution or creation, the Order and its
     * lines, and the loyalty work OrderTrigger does on every paid save), so
     * a larger scope would break the 150-DML / 200-query limits of one
     * execution: even 50 plain new Orders alone are 151 DML statements.
     */
    public static final Integer SCOPE_SIZE = 10;

    private static final String CHANNEL_SHOPIFY = 'Shopify';
    private static final String ORDER_STATUS_DRAFT = 'Draft';
    private static final String ORDER_STATUS_ACTIVATED = 'Activated';
    /** Only a fully paid order is Activated and earns its points; a partly paid one waits in Draft. */
    private static final String PAYMENT_PAID = 'paid';
    /** The payment statuses that make a Shopify order a sale worth recording. */
    @TestVisible
    private static final Set<String> ELIGIBLE_STATUSES = new Set<String>{ 'paid', 'partially_paid' };
    /** The payment statuses of an order that was started but not paid: interest to follow up, as a Lead or an enquiry Case. */
    @TestVisible
    private static final Set<String> INTEREST_STATUSES = new Set<String>{ 'pending', 'authorized', 'unpaid', 'expired', 'voided' };
    private static final String HOW_TO_RETRY = ' After correcting it, set Processing Status back to New to process this record again.';

    /** Test only: the line with this Shopify line id cannot be saved. */
    @TestVisible
    private static String failLineForTest;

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
              AND ApexClass.Name = 'ShopifyOrderSyncBatch'
              AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
            WITH SYSTEM_MODE
        ];
        return active > 0 ? null : Database.executeBatch(new ShopifyOrderSyncBatch(), SCOPE_SIZE);
    }

    /**
     * Schedules a run every 15 minutes (four hourly jobs, at :10, :25, :40
     * and :55 - after the customer jobs at :00 and the product jobs at :05,
     * so each order finds its customer and products). Run once from
     * Anonymous Apex:
     *   ShopifyOrderSyncBatch.scheduleEvery15Minutes();
     */
    public static void scheduleEvery15Minutes() {
        for (String minute : new List<String>{ '10', '25', '40', '55' }) {
            System.schedule(
                'Shopify Order Sync :' + minute.leftPad(2, '0'),
                '0 ' + minute + ' * * * ?',
                new ShopifyOrderSyncBatch()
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
        return 'SELECT Id, Name, CreatedDate, Id__c, Name__c, Financial_Status__c, Fulfillment_Status__c, '
            + 'Cancelled__c, Created_At__c, Confirmation_Number__c, Note__c, Pickup_In_Store__c, '
            + 'Total_Price__c, Subtotal_Price__c, Total_Discounts__c, Tax_Price__c, Shipping_Price__c, '
            + 'Total_Refunded_Amount__c, Customer__c, Email__c, Phone__c, Billing_Address__c, '
            + 'Shipping_Address__c, Line_Items__c, Discount_Applications__c, Transactions__c, '
            + 'Additional_Properties__c '
            + 'FROM Staging_Order__c '
            + 'WHERE Processing_Status__c = \'' + STATUS_NEW + '\' '
            + 'ORDER BY CreatedDate, Id';
    }

    public void execute(Database.BatchableContext context, List<Staging_Order__c> rows) {

        // One Shopify order, one winner: the newest record of each order in
        // this chunk is handled; the others are superseded.
        Map<Id, Source> sources = new Map<Id, Source>();
        Map<String, Source> winners = new Map<String, Source>();
        for (Staging_Order__c row : rows) {
            Source source = new Source(row);
            sources.put(row.Id, source);
            Source current = winners.get(source.shopifyId);
            if (current == null || source.isNewerThan(current)) {
                winners.put(source.shopifyId, source);
            }
        }

        Prep prep = new Prep(winners.values());

        List<Staging_Order__c> results = new List<Staging_Order__c>();
        for (Staging_Order__c row : rows) {
            Source source = sources.get(row.Id);
            Staging_Order__c result = new Staging_Order__c(Id = row.Id, Processed_At__c = System.now());

            Boolean sale = ELIGIBLE_STATUSES.contains(source.financialStatus);
            Boolean interest = INTEREST_STATUSES.contains(source.financialStatus)
                && !prep.existingOrders.containsKey(source.shopifyId)
                && !prep.interestRecorded.contains(source.shopifyId);

            if (winners.get(source.shopifyId) != source) {
                // A newer record of the same order is in this run.
                markSkipped(result);
            } else if (source.cancelled == true) {
                markSkipped(result); // cancellations are a later phase (A13)
            } else if (!sale && !interest) {
                // Refunds are a later phase (A13); interest already followed
                // up, or the order is already a sale.
                markSkipped(result);
            } else {
                Savepoint beforeRow = Database.setSavepoint();
                try {
                    if (sale) {
                        Id orderId = apply(source, prep);
                        if (orderId == null) {
                            markSkipped(result); // older than what the Order already carries (S9)
                        } else {
                            result.Processing_Status__c = STATUS_PROCESSED;
                            result.Processing_Error__c = null;
                            result.Order__c = orderId;
                        }
                    } else {
                        recordInterest(source, result);
                    }
                } catch (SyncException e) {
                    Database.rollback(beforeRow);
                    markFailed(result, e.getMessage());
                } catch (Exception e) {
                    Database.rollback(beforeRow);
                    markFailed(result, 'Unexpected error: ' + e.getTypeName() + ': ' + e.getMessage() + '\n' + e.getStackTraceString());
                }
            }
            results.add(result);
        }

        Database.update(results, false, AccessLevel.SYSTEM_MODE);
    }

    public void finish(Database.BatchableContext context) {
        System.debug('ShopifyOrderSyncBatch completed.');
    }

    private static void markSkipped(Staging_Order__c result) {
        result.Processing_Status__c = STATUS_SKIPPED;
        result.Processing_Error__c = null;
        result.Order__c = null;
    }

    private static void markFailed(Staging_Order__c result, String reason) {
        result.Processing_Status__c = STATUS_FAILED;
        result.Processing_Error__c = reason.left(32768);
        result.Order__c = null;
    }

    // =====================================================================
    // One staging order
    // =====================================================================

    /** Creates or updates the Order. Null means the record is older than what is already applied. */
    private static Id apply(Source source, Prep prep) {
        Order existing = prep.existingOrders.get(source.shopifyId);

        if (existing != null) {
            if (source.updatedAt != null && existing.Shopify_Updated_At__c != null
                && source.updatedAt <= existing.Shopify_Updated_At__c) {
                return null; // an older (or the same) version of what the Order already carries
            }
            return applyToExisting(source, existing, prep);
        }
        return createOrder(source, prep);
    }

    // ---------------------------------------------------------------------
    // First time: a new Order
    // ---------------------------------------------------------------------

    private static Id createOrder(Source source, Prep prep) {
        Buyer buyer = prep.buyerFor(source);
        List<Line> lines = source.lines(prep);
        if (lines.isEmpty()) {
            throw new SyncException('The order has no line with a quantity above zero, and an Order cannot be activated without a product.' + HOW_TO_RETRY);
        }

        Order orderRecord = new Order(
            AccountId = buyer.accountId,
            BillToContactId = buyer.contactId,
            Status = ORDER_STATUS_DRAFT,
            EffectiveDate = source.purchaseDate().date(),
            Pricebook2Id = prep.standardPriceBookId,
            Channel__c = CHANNEL_SHOPIFY,
            Shopify_Order_Id__c = source.shopifyId,
            Purchase_Date__c = source.purchaseDate()
        );
        if (prep.orderRecordTypeId != null) {
            orderRecord.RecordTypeId = prep.orderRecordTypeId;
        }
        source.applyHeader(orderRecord);

        save(orderRecord, true, 'Order');

        List<OrderItem> records = new List<OrderItem>();
        for (Line line : lines) {
            records.add(line.toRecord(orderRecord.Id, prep));
        }
        save(records, true, 'Order Product');

        // Only a fully paid order is a completed sale (A25). A partly paid
        // one - an advance - stays in Draft and earns nothing until the
        // paid push activates it.
        if (source.financialStatus == PAYMENT_PAID) {
            save(new Order(Id = orderRecord.Id, Status = ORDER_STATUS_ACTIVATED), false, 'Order');
        }
        return orderRecord.Id;
    }

    // ---------------------------------------------------------------------
    // Sent again: the existing Order is brought up to date
    // ---------------------------------------------------------------------

    private static Id applyToExisting(Source source, Order existing, Prep prep) {
        List<Line> lines = source.lines(prep);
        if (lines.isEmpty()) {
            throw new SyncException('The order has no line with a quantity above zero left, and an Order cannot keep zero products.' + HOW_TO_RETRY);
        }

        // Lines are matched by Shopify line id: changed ones are updated,
        // new ones added, missing ones removed (S10).
        Map<String, OrderItem> currentByLineId = new Map<String, OrderItem>();
        for (OrderItem item : prep.itemsOf(existing.Id)) {
            currentByLineId.put(item.Shopify_Line_Item_Id__c, item);
        }

        List<OrderItem> toInsert = new List<OrderItem>();
        List<OrderItem> toUpdate = new List<OrderItem>();
        List<OrderItem> toDelete = new List<OrderItem>();
        for (Line line : lines) {
            OrderItem current = currentByLineId.remove(line.lineId);
            if (current == null) {
                toInsert.add(line.toRecord(existing.Id, prep));
            } else if (current.Product2Id != line.productId(prep)) {
                // A line that now sells another product: replaced, because the
                // price book entry of a saved line cannot change.
                toDelete.add(current);
                toInsert.add(line.toRecord(existing.Id, prep));
            } else {
                toUpdate.add(line.changesFor(current));
            }
        }
        toDelete.addAll(currentByLineId.values());

        // Adding or removing a product needs the Order back in Draft for a
        // moment; quantity and price changes do not, and a Draft order (a
        // partly paid advance, A25) takes every line change as it is.
        Boolean stepsBack = existing.Status == ORDER_STATUS_ACTIVATED
            && (!toInsert.isEmpty() || !toDelete.isEmpty());
        if (stepsBack) {
            save(new Order(Id = existing.Id, Status = ORDER_STATUS_DRAFT), false, 'Order');
        }
        if (!toDelete.isEmpty()) {
            Database.delete(toDelete, true, AccessLevel.SYSTEM_MODE);
        }
        save(toUpdate, false, 'Order Product');
        save(toInsert, true, 'Order Product');

        // The header, brought up to date in one save. The Order ends
        // Activated when this push says paid, or when it was Activated
        // already - an Activated sale is never stepped back by a later
        // record (only the refund phase will undo sales). A partly paid
        // order staying partly paid stays in Draft. A partly paid order
        // becoming paid is Activated and earns its loyalty points on this
        // save, through OrderTrigger.
        Boolean endsActivated = source.financialStatus == PAYMENT_PAID
            || existing.Status == ORDER_STATUS_ACTIVATED;
        Order changes = new Order(Id = existing.Id);
        source.applyHeader(changes);
        if (endsActivated && (stepsBack || existing.Status != ORDER_STATUS_ACTIVATED)) {
            changes.Status = ORDER_STATUS_ACTIVATED;
        }
        save(changes, false, 'Order');
        return existing.Id;
    }

    // =====================================================================
    // Started but not paid (B10): a Lead or an enquiry Case to follow up
    // =====================================================================

    /**
     * An order that was started but never paid is not a sale, but it is
     * someone to follow up. For an existing customer an enquiry Case is
     * raised; for a new one a Lead - and when an open Lead already carries
     * the person's phone or email, that Lead already asks for the follow-up
     * and nothing more is created. The same choices the abandoned checkout
     * API makes (ShreeHariCheckoutRestResource).
     */
    private static void recordInterest(Source source, Staging_Order__c result) {
        Lead record = source.interestLead();

        Set<String> phones = new Set<String>(LeadTriggerHandler.phonesOf(record));
        Set<String> emails = String.isBlank(record.Email) ? new Set<String>() : new Set<String>{ record.Email };
        Map<String, LeadTriggerHandler.Customer> customers = LeadTriggerHandler.findCustomers(phones, emails);
        Map<String, Lead> openLeads = LeadTriggerHandler.findOpenLeads(phones, emails);

        LeadTriggerHandler.Customer match = bestMatch(record, customers);
        if (match != null) {
            result.Case__c = raiseEnquiry(source, record, match);
            result.Processing_Status__c = STATUS_PROCESSED;
            result.Processing_Error__c = null;
            return;
        }
        for (String key : LeadTriggerHandler.matchKeysOf(record)) {
            if (openLeads.containsKey(key)) {
                markSkipped(result); // an open Lead already asks for the follow-up
                return;
            }
        }
        insertInterestLead(record);
        result.Lead__c = record.Id;
        result.Processing_Status__c = STATUS_PROCESSED;
        result.Processing_Error__c = null;
    }

    /**
     * The best customer match among the person's details, as the abandoned
     * checkout API chooses it: an Account with its Contact, then an Account
     * alone (it is given a Contact), then a Contact without an Account (it
     * is given an Account). Null for a new person.
     */
    private static LeadTriggerHandler.Customer bestMatch(Lead record, Map<String, LeadTriggerHandler.Customer> customers) {
        LeadTriggerHandler.Customer accountOnly;
        LeadTriggerHandler.Customer contactOnly;
        for (String key : LeadTriggerHandler.matchKeysOf(record)) {
            LeadTriggerHandler.Customer match = customers.get(key);
            if (match == null) {
                continue;
            }
            if (match.accountId != null && match.contactId != null) {
                return match;
            }
            if (match.accountId != null && accountOnly == null) {
                accountOnly = match;
            }
            if (match.accountId == null && contactOnly == null) {
                contactOnly = match;
            }
        }
        return accountOnly != null ? accountOnly : contactOnly;
    }

    /**
     * The enquiry Case for an existing customer, filled as on the New Lead
     * screen (LeadUploadService.enquiryFor). A customer that is only a
     * Contact is given an Account first; one that is only an Account is
     * given a Contact, carrying the order's Shopify customer id.
     */
    private static Id raiseEnquiry(Source source, Lead record, LeadTriggerHandler.Customer customer) {
        if (customer.accountId == null) {
            Map<Integer, String> failures = LeadTriggerHandler.createCustomerAccounts(
                new List<Lead>{ record },
                new List<LeadTriggerHandler.Customer>{ customer }
            );
            if (!failures.isEmpty()) {
                throw new SyncException('The customer\'s Account could not be created: ' + failures.get(0) + HOW_TO_RETRY);
            }
        }
        if (customer.contactId == null) {
            Contact person = new Contact(
                AccountId = customer.accountId,
                FirstName = record.FirstName,
                LastName = record.LastName,
                Phone = record.Phone,
                Email = record.Email,
                LeadSource = CHANNEL_SHOPIFY,
                Shopify_Customer_Id__c = source.customerId
            );
            if (customer.ownerId != null) {
                person.OwnerId = customer.ownerId;
            }
            Database.DMLOptions options = new Database.DMLOptions();
            options.optAllOrNone = true;
            // The customer is already known: the platform's duplicate alerts must not stop it.
            options.DuplicateRuleHeader.allowSave = true;
            try {
                Database.insert(person, options, AccessLevel.SYSTEM_MODE);
            } catch (DmlException e) {
                throw new SyncException('The customer\'s Contact could not be created: ' + e.getDmlMessage(0) + HOW_TO_RETRY);
            }
            customer.contactId = person.Id;
        }
        Case enquiry = LeadUploadService.enquiryFor(record, customer);
        save(enquiry, true, 'enquiry Case');
        return enquiry.Id;
    }

    /** Inserts the Lead, letting the active assignment rule route it, as the website APIs do. */
    private static void insertInterestLead(Lead record) {
        Database.DMLOptions options = new Database.DMLOptions();
        options.optAllOrNone = true;
        if (ShreeHariLeadRestResource.hasActiveLeadAssignmentRule()) {
            options.assignmentRuleHeader.useDefaultRule = true;
        }
        try {
            Database.insert(record, options, AccessLevel.SYSTEM_MODE);
        } catch (DmlException e) {
            throw new SyncException('The Lead could not be saved: ' + e.getDmlMessage(0) + HOW_TO_RETRY);
        }
    }

    // =====================================================================
    // The buyer (S3): the customer the Order belongs to
    // =====================================================================

    private class Buyer {
        public Id accountId;
        public Id contactId;
    }

    // =====================================================================
    // Saving
    // =====================================================================

    private static void save(SObject record, Boolean isNew, String label) {
        save(new List<SObject>{ record }, isNew, label);
    }

    /** Saves the records; any refusal fails the whole staging record with the reason. */
    private static void save(List<SObject> records, Boolean isNew, String label) {
        if (records.isEmpty()) {
            return;
        }
        List<Database.SaveResult> saves = isNew
            ? Database.insert(records, false, AccessLevel.SYSTEM_MODE)
            : Database.update(records, false, AccessLevel.SYSTEM_MODE);
        for (Database.SaveResult result : saves) {
            if (!result.isSuccess()) {
                throw new SyncException(
                    'The ' + label + ' could not be saved: ' + result.getErrors()[0].getMessage() + HOW_TO_RETRY
                );
            }
        }
    }

    // =====================================================================
    // Everything the chunk needs, read in one set of queries
    // =====================================================================

    private class Prep {
        public Map<String, Order> existingOrders = new Map<String, Order>();
        /** The Shopify order ids whose interest is already a Lead or a Case, on an earlier staging record. */
        public Set<String> interestRecorded = new Set<String>();
        private Map<Id, List<OrderItem>> itemsByOrder = new Map<Id, List<OrderItem>>();
        private Map<String, Contact> contactsByShopifyId = new Map<String, Contact>();
        public Map<String, Product2> productsByVariantId = new Map<String, Product2>();
        private Map<String, Product2> productsBySku = new Map<String, Product2>();
        private Map<String, List<Product2>> productsByCode = new Map<String, List<Product2>>();
        public Map<Id, Id> priceBookEntryByProduct = new Map<Id, Id>();
        public Id standardPriceBookId;
        public Id orderRecordTypeId;

        public Prep(List<Source> winners) {
            Set<String> orderIds = new Set<String>();
            Set<String> customerIds = new Set<String>();
            Set<String> interestIds = new Set<String>();
            Set<String> variantIds = new Set<String>();
            Set<String> skus = new Set<String>();

            for (Source source : winners) {
                orderIds.add(source.shopifyId);
                if (source.customerId != null) {
                    customerIds.add(source.customerId);
                }
                if (source.cancelled != true && INTEREST_STATUSES.contains(source.financialStatus)) {
                    // Every form the same id may have been stored under.
                    interestIds.add(source.row.Id__c);
                    interestIds.add(source.shopifyId);
                    interestIds.add('gid://shopify/Order/' + source.shopifyId);
                }
                for (Line line : source.parsedLines) {
                    if (line.variantId != null) {
                        variantIds.add(line.variantId);
                    }
                    if (line.sku != null) {
                        skus.add(line.sku);
                    }
                }
            }

            if (!interestIds.isEmpty()) {
                for (Staging_Order__c earlier : [
                    SELECT Id__c FROM Staging_Order__c
                    WHERE Id__c IN :interestIds AND (Lead__c != null OR Case__c != null)
                    WITH SYSTEM_MODE
                ]) {
                    interestRecorded.add(shopifyIdOf(earlier.Id__c));
                }
            }

            Set<Id> orderRecordIds = new Set<Id>();
            for (Order existing : [
                SELECT Id, Status, Payment_Status__c, Shopify_Order_Id__c, Shopify_Updated_At__c, AccountId, BillToContactId
                FROM Order
                WHERE Shopify_Order_Id__c IN :orderIds
                WITH SYSTEM_MODE
            ]) {
                existingOrders.put(existing.Shopify_Order_Id__c, existing);
                orderRecordIds.add(existing.Id);
                itemsByOrder.put(existing.Id, new List<OrderItem>());
            }
            for (OrderItem item : [
                SELECT Id, OrderId, Shopify_Line_Item_Id__c, Product2Id, Quantity, UnitPrice,
                       SKU__c, Variant_Title__c, Description, Line_Discount__c, Line_Tax__c
                FROM OrderItem
                WHERE OrderId IN :orderRecordIds
                WITH SYSTEM_MODE
            ]) {
                itemsByOrder.get(item.OrderId).add(item);
            }

            for (Contact person : [
                SELECT Id, Name, AccountId, Shopify_Customer_Id__c
                FROM Contact
                WHERE Shopify_Customer_Id__c IN :customerIds
                WITH SYSTEM_MODE
            ]) {
                contactsByShopifyId.put(person.Shopify_Customer_Id__c, person);
            }

            for (Product2 product : [
                SELECT Id, Name, Shopify_Variant_Id__c, StockKeepingUnit, ProductCode
                FROM Product2
                WHERE Shopify_Variant_Id__c IN :variantIds
                   OR StockKeepingUnit IN :skus
                   OR ProductCode IN :skus
                WITH SYSTEM_MODE
            ]) {
                if (product.Shopify_Variant_Id__c != null) {
                    productsByVariantId.put(product.Shopify_Variant_Id__c, product);
                }
                if (product.StockKeepingUnit != null) {
                    productsBySku.put(product.StockKeepingUnit.toLowerCase(), product);
                }
                if (product.ProductCode != null) {
                    String code = product.ProductCode.toLowerCase();
                    if (!productsByCode.containsKey(code)) {
                        productsByCode.put(code, new List<Product2>());
                    }
                    productsByCode.get(code).add(product);
                }
            }

            standardPriceBookId = Test.isRunningTest()
                ? Test.getStandardPricebookId()
                : [SELECT Id FROM Pricebook2 WHERE IsStandard = TRUE WITH SYSTEM_MODE LIMIT 1].Id;

            Set<Id> productIds = new Set<Id>();
            for (Product2 product : productsByVariantId.values()) {
                productIds.add(product.Id);
            }
            for (Product2 product : productsBySku.values()) {
                productIds.add(product.Id);
            }
            for (List<Product2> products : productsByCode.values()) {
                for (Product2 product : products) {
                    productIds.add(product.Id);
                }
            }
            for (PricebookEntry price : [
                SELECT Id, Product2Id
                FROM PricebookEntry
                WHERE Pricebook2Id = :standardPriceBookId AND Product2Id IN :productIds AND IsActive = true
                WITH SYSTEM_MODE
            ]) {
                priceBookEntryByProduct.put(price.Product2Id, price.Id);
            }

            List<RecordType> types = [
                SELECT Id FROM RecordType
                WHERE SobjectType = 'Order' AND DeveloperName = 'Order_Record' AND IsActive = true
                WITH SYSTEM_MODE
                LIMIT 1
            ];
            orderRecordTypeId = types.isEmpty() ? null : types[0].Id;
        }

        public List<OrderItem> itemsOf(Id orderId) {
            return itemsByOrder.containsKey(orderId) ? itemsByOrder.get(orderId) : new List<OrderItem>();
        }

        /**
         * The customer of the order (S3, B9): the Contact carrying its
         * Shopify customer id, else whatever the customer rules find - and
         * when nothing or only a part is found, the customer is completed
         * or created (ShopifyCustomerSyncBatch.customerForOrder), because a
         * new customer may well make a purchase before ever being sent as a
         * customer record. Only an ambiguous match - the phone and the
         * email on different Accounts - still fails the order.
         */
        public Buyer buyerFor(Source source) {
            Buyer buyer = new Buyer();

            if (source.customerId != null) {
                Contact person = contactsByShopifyId.get(source.customerId);
                if (person != null && person.AccountId != null) {
                    buyer.accountId = person.AccountId;
                    buyer.contactId = person.Id;
                    return buyer;
                }
            }

            try {
                ShopifyCustomerSyncBatch.Outcome customer = ShopifyCustomerSyncBatch.customerForOrder(source.customerForm());
                buyer.accountId = customer.accountId;
                buyer.contactId = customer.contactId;
                return buyer;
            } catch (ShopifyCustomerSyncBatch.SyncException e) {
                throw new SyncException(e.getMessage());
            }
        }

        /** The product of a line: by Shopify variant id, else by its SKU (S4). */
        public Product2 productFor(Line line) {
            if (line.variantId != null && productsByVariantId.containsKey(line.variantId)) {
                return productsByVariantId.get(line.variantId);
            }
            if (line.sku != null) {
                Product2 bySku = productsBySku.get(line.sku.toLowerCase());
                if (bySku != null) {
                    return bySku;
                }
                List<Product2> byCode = productsByCode.get(line.sku.toLowerCase());
                if (byCode != null && byCode.size() == 1) {
                    return byCode[0];
                }
                if (byCode != null && byCode.size() > 1) {
                    throw new SyncException(
                        'The SKU "' + line.sku + '" of ' + line.label() + ' is on ' + byCode.size()
                        + ' Products, so the right one cannot be chosen.' + HOW_TO_RETRY
                    );
                }
            }
            throw new SyncException(
                'The product of ' + line.label() + ' was not found: no Product has the Shopify variant id '
                + (line.variantId == null ? '(none sent)' : line.variantId)
                + ' or the SKU ' + (line.sku == null ? '(none sent)' : '"' + line.sku + '"')
                + '. Load the product first, then set this record back to New.'
            );
        }

        /** The Standard Price Book entry an Order Product cannot be saved without. */
        public Id priceEntryFor(Product2 product) {
            Id entryId = priceBookEntryByProduct.get(product.Id);
            if (entryId == null) {
                throw new SyncException(
                    'The product "' + product.Name + '" has no price in the Standard Price Book, so it cannot be put on the Order.' + HOW_TO_RETRY
                );
            }
            return entryId;
        }
    }

    // =====================================================================
    // One staging record, read once
    // =====================================================================

    @TestVisible
    private class Source {
        public Staging_Order__c row;
        public String shopifyId;
        public String financialStatus;
        public Boolean cancelled;
        public Datetime updatedAt;
        public String customerId;
        public String firstName;
        public String lastName;
        public String phone;
        public String email;
        private Boolean acceptsMarketing = false;
        private String customerTags;
        private String defaultAddress;
        public List<Line> parsedLines = new List<Line>();
        private List<Line> soldLines;

        public Source(Staging_Order__c row) {
            this.row = row;
            shopifyId = shopifyIdOf(row.Id__c);
            financialStatus = row.Financial_Status__c;
            cancelled = row.Cancelled__c;
            updatedAt = updatedAtOf(row.Additional_Properties__c);

            Object parsed = parse(row.Customer__c);
            if (parsed instanceof Map<String, Object>) {
                Map<String, Object> customer = (Map<String, Object>) parsed;
                customerId = shopifyIdOf(text(customer.get('id')));
                firstName = text(customer.get('first_name'));
                lastName = text(customer.get('last_name'));
                phone = text(customer.get('phone'));
                email = text(customer.get('email'));
                acceptsMarketing = customer.get('accepts_marketing') instanceof Boolean
                    && (Boolean) customer.get('accepts_marketing');
                customerTags = text(customer.get('tags'));
                Object sentAddress = customer.get('default_address');
                if (sentAddress instanceof Map<String, Object>) {
                    defaultAddress = JSON.serialize(sentAddress);
                }
            }
            if (phone == null) {
                phone = clean(row.Phone__c);
            }
            if (email == null) {
                email = clean(row.Email__c);
            }

            Object sent = parse(row.Line_Items__c);
            if (sent instanceof List<Object>) {
                List<Object> entries = (List<Object>) sent;
                for (Integer i = 0; i < entries.size(); i++) {
                    if (entries[i] instanceof Map<String, Object>) {
                        parsedLines.add(new Line((Map<String, Object>) entries[i], i));
                    }
                }
            }
        }

        /** True when this record is newer than the other record of the same order. */
        public Boolean isNewerThan(Source other) {
            if (updatedAt != other.updatedAt) {
                // A record without updated_at loses to one that carries it.
                if (updatedAt == null) {
                    return false;
                }
                if (other.updatedAt == null) {
                    return true;
                }
                return updatedAt > other.updatedAt;
            }
            if (row.CreatedDate != other.row.CreatedDate) {
                return row.CreatedDate > other.row.CreatedDate;
            }
            return String.valueOf(row.Id).compareTo(String.valueOf(other.row.Id)) > 0;
        }

        /** When the customer bought: created_at, else when Salesforce received the record (O-04, O-05). */
        public Datetime purchaseDate() {
            return row.Created_At__c != null ? row.Created_At__c : row.CreatedDate;
        }

        /**
         * The order's customer details in the form the customer rules read
         * (B9). Never saved: ShopifyCustomerSyncBatch.customerForOrder only
         * reads it, exactly as it reads a staged customer record.
         */
        public Staging_Customer__c customerForm() {
            return new Staging_Customer__c(
                Id__c = customerId,
                First_Name__c = firstName,
                Last_Name__c = lastName,
                Email__c = email,
                Phone__c = phone,
                Accepts_Marketing__c = acceptsMarketing,
                Default_Address__c = defaultAddress,
                Tags__c = customerTags
            );
        }

        /**
         * The Lead raised for an order that was started but not paid (B10),
         * named like the abandoned checkout: the first name alone becomes
         * the Last Name, and with no name at all the phone number does.
         */
        public Lead interestLead() {
            if (phone == null && email == null) {
                throw new SyncException(
                    'The order was not paid and has no phone and no email, so no one can be followed up for it.' + HOW_TO_RETRY
                );
            }
            String first = firstName;
            String last = lastName;
            if (last == null) {
                last = first != null ? first : phone;
                first = null;
            }
            if (last == null) {
                throw new SyncException(
                    'The order was not paid and has no customer name and no phone, so the follow-up Lead cannot be named.' + HOW_TO_RETRY
                );
            }

            Lead record = new Lead(
                FirstName = first == null ? null : first.left(40),
                LastName = last.left(80),
                Phone = phone,
                Email = email,
                LeadSource = CHANNEL_SHOPIFY,
                Status = 'New',
                Description = interestDescription()
            );
            Object billing = parse(row.Billing_Address__c);
            if (billing instanceof Map<String, Object>) {
                new ShopifyCustomerSyncBatch.Address((Map<String, Object>) billing).applyTo(record, '');
            }
            return record;
        }

        /** What the order was about: its name, its payment status and the product titles. */
        private String interestDescription() {
            List<String> titles = new List<String>();
            for (Line line : parsedLines) {
                if (line.title != null && !titles.contains(line.title)) {
                    titles.add(line.title);
                }
            }
            String name = row.Name__c != null ? row.Name__c : shopifyId;
            String about = 'Shopify order ' + name + ', payment ' + financialStatus + '.';
            if (!titles.isEmpty()) {
                about += ' Products: ' + String.join(titles, ', ') + '.';
            }
            return about.left(32000);
        }

        /** The lines that were sold: one per entry of line_items with a quantity above zero (O-44). */
        public List<Line> lines(Prep prep) {
            if (soldLines != null) {
                return soldLines;
            }
            soldLines = new List<Line>();
            for (Line line : parsedLines) {
                if (line.lineId == null) {
                    throw new SyncException(line.label() + ' has no id, so it cannot be matched when the order is sent again.' + HOW_TO_RETRY);
                }
                if (line.quantity > 0) {
                    prep.productFor(line); // a sold product must exist in Salesforce (A14)
                    soldLines.add(line);
                }
            }
            return soldLines;
        }

        /** Everything that is brought up to date on every push, on a new or an existing Order. */
        public void applyHeader(Order orderRecord) {
            orderRecord.Payment_Status__c = financialStatus;
            orderRecord.Fulfillment_Status__c = cut(row.Fulfillment_Status__c, 255);
            orderRecord.OrderReferenceNumber = cut(row.Name__c, 80);
            orderRecord.Description = cut(row.Note__c, 32000);
            orderRecord.Confirmation_Number__c = cut(row.Confirmation_Number__c, 255);
            orderRecord.Pickup_In_Store__c = row.Pickup_In_Store__c == true;
            orderRecord.Shopify_Updated_At__c = updatedAt;
            orderRecord.Bill_Amount__c = rupees(row.Total_Price__c);
            orderRecord.Subtotal_Price__c = rupees(row.Subtotal_Price__c);
            orderRecord.Total_Discounts__c = rupees(row.Total_Discounts__c);
            orderRecord.Tax_Price__c = rupees(row.Tax_Price__c);
            orderRecord.Shipping_Price__c = rupees(row.Shipping_Price__c);
            orderRecord.Total_Refunded_Amount__c = rupees(row.Total_Refunded_Amount__c);
            orderRecord.Discount_Codes__c = discountCodes();
            orderRecord.Payment_Gateway__c = gateways();

            Object billing = parse(row.Billing_Address__c);
            if (billing instanceof Map<String, Object>) {
                new ShopifyCustomerSyncBatch.Address((Map<String, Object>) billing).applyTo(orderRecord, 'Billing');
            }
            Object shipping = parse(row.Shipping_Address__c);
            if (shipping instanceof Map<String, Object>) {
                new ShopifyCustomerSyncBatch.Address((Map<String, Object>) shipping).applyTo(orderRecord, 'Shipping');
            }
        }

        /** The discount code names on the order, comma separated (O-22). */
        private String discountCodes() {
            Object parsed = parse(row.Discount_Applications__c);
            if (!(parsed instanceof List<Object>)) {
                return null;
            }
            Set<String> seen = new Set<String>();
            List<String> codes = new List<String>();
            for (Object entry : (List<Object>) parsed) {
                if (!(entry instanceof Map<String, Object>)) {
                    continue;
                }
                Map<String, Object> application = (Map<String, Object>) entry;
                String title = text(application.get('title'));
                if (text(application.get('type')) == 'discount_code' && title != null && !seen.contains(title)) {
                    seen.add(title);
                    codes.add(title);
                }
            }
            return codes.isEmpty() ? null : cut(String.join(codes, ', '), 255);
        }

        /** The payment gateway names from the order's transactions. */
        private String gateways() {
            Object parsed = parse(row.Transactions__c);
            if (!(parsed instanceof List<Object>)) {
                return null;
            }
            Set<String> seen = new Set<String>();
            List<String> names = new List<String>();
            for (Object entry : (List<Object>) parsed) {
                if (!(entry instanceof Map<String, Object>)) {
                    continue;
                }
                Map<String, Object> payment = (Map<String, Object>) entry;
                String name = text(payment.get('gateway_display_name'));
                if (name == null) {
                    name = text(payment.get('gateway'));
                }
                if (name != null && !seen.contains(name)) {
                    seen.add(name);
                    names.add(name);
                }
            }
            return names.isEmpty() ? null : cut(String.join(names, ', '), 255);
        }
    }

    // =====================================================================
    // One line of the order
    // =====================================================================

    @TestVisible
    private class Line {
        public Integer index;
        public String lineId;
        public String variantId;
        public String sku;
        public String variantTitle;
        public String title;
        public Decimal quantity;
        public Decimal unitPrice;
        public Decimal lineDiscount;
        public Decimal lineTax;

        public Line(Map<String, Object> source, Integer index) {
            this.index = index;
            lineId = shopifyIdOf(text(source.get('id')));
            variantId = shopifyIdOf(text(source.get('variant_id')));
            sku = text(source.get('sku'));
            variantTitle = text(source.get('variant_title'));
            title = text(source.get('title'));
            quantity = numberOf(source.get('quantity'), 0);

            // The unit price after line discounts (S5); the plain price when
            // Shopify leaves it out; an unpriced line is saved at 0 so the
            // Order can still be activated.
            Decimal paise = numberOf(source.get('final_price'), null);
            if (paise == null) {
                paise = numberOf(source.get('price'), 0);
            }
            unitPrice = rupees(paise);

            Decimal discount = numberOf(source.get('line_level_total_discount'), null);
            if (discount == null) {
                discount = numberOf(source.get('total_discount'), null);
            }
            lineDiscount = rupees(discount);
            lineTax = rupees(taxOf(source.get('tax_lines')));
        }

        private Decimal taxOf(Object sent) {
            if (!(sent instanceof List<Object>)) {
                return null;
            }
            Decimal total = 0;
            for (Object entry : (List<Object>) sent) {
                if (entry instanceof Map<String, Object>) {
                    total += numberOf(((Map<String, Object>) entry).get('price'), 0);
                }
            }
            return total;
        }

        public String label() {
            return 'line_items[' + index + ']' + (title == null ? '' : ' ("' + title + '")');
        }

        public Id productId(Prep prep) {
            return prep.productFor(this).Id;
        }

        public OrderItem toRecord(Id orderId, Prep prep) {
            Product2 product = prep.productFor(this);
            return new OrderItem(
                OrderId = failLineForTest != null && failLineForTest == lineId ? null : orderId,
                PricebookEntryId = prep.priceEntryFor(product),
                Quantity = quantity,
                UnitPrice = unitPrice,
                Description = cut(title, 255),
                Shopify_Line_Item_Id__c = lineId,
                SKU__c = cut(sku, 255),
                Variant_Title__c = cut(variantTitle, 255),
                Line_Discount__c = lineDiscount,
                Line_Tax__c = lineTax
            );
        }

        /** What a later push may change on a saved line. */
        public OrderItem changesFor(OrderItem current) {
            return new OrderItem(
                Id = current.Id,
                Quantity = quantity,
                UnitPrice = unitPrice,
                Description = cut(title, 255),
                SKU__c = cut(sku, 255),
                Variant_Title__c = cut(variantTitle, 255),
                Line_Discount__c = lineDiscount,
                Line_Tax__c = lineTax
            );
        }
    }

    // =====================================================================
    // Small helpers
    // =====================================================================

    /** Paise, as Shopify sends every amount, to rupees: the one place that divides by 100. */
    @TestVisible
    private static Decimal rupees(Decimal paise) {
        return paise == null ? null : (paise / 100).setScale(2, System.RoundingMode.HALF_UP);
    }

    /** "gid://shopify/Order/123" and "123" are the same id. */
    @TestVisible
    private static String shopifyIdOf(String sent) {
        String cleaned = clean(sent);
        return cleaned != null && cleaned.startsWith('gid://') ? cleaned.substringAfterLast('/') : cleaned;
    }

    /** The order's updated_at, which the API keeps among the undocumented properties. */
    @TestVisible
    private static Datetime updatedAtOf(String additionalProperties) {
        Object parsed = parse(additionalProperties);
        if (!(parsed instanceof Map<String, Object>)) {
            return null;
        }
        String sent = text(((Map<String, Object>) parsed).get('updated_at'));
        if (sent == null) {
            return null;
        }
        try {
            return (Datetime) JSON.deserialize('"' + sent + '"', Datetime.class);
        } catch (Exception e) {
            return null;
        }
    }

    private static Decimal numberOf(Object value, Decimal fallback) {
        if (value instanceof Decimal || value instanceof Integer || value instanceof Long || value instanceof Double) {
            return Decimal.valueOf(String.valueOf(value));
        }
        if (value instanceof String) {
            try {
                return Decimal.valueOf(((String) value).trim());
            } catch (Exception e) {
                return fallback;
            }
        }
        return fallback;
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

    private static String cut(String value, Integer length) {
        String cleaned = clean(value);
        return cleaned == null ? null : cleaned.left(length);
    }

    public class SyncException extends Exception {}
}
