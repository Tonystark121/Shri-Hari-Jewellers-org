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
 *   - the Order is already Cancelled: Skipped, whatever the record says. A
 *     cancellation is final.
 *   - older than what is already on the Order (by updated_at): Skipped.
 *   - first time, any payment status (authorized, expired, paid,
 *     partially_paid, partially_refunded, pending, refunded, unpaid,
 *     voided): one Order is created, carrying that payment status. The
 *     customer is found by the Shopify customer id on the Contact, else by
 *     the customer rules - and created, Account and Contact, when the order
 *     is the person's first contact with the shop
 *     (ShopifyCustomerSyncBatch.customerForOrder). Each line's product is
 *     found (by Shopify variant id, else by SKU; a product nowhere in
 *     Salesforce fails the whole order and nothing is saved). The Order is
 *     saved in Draft, its lines added, and then:
 *       paid                      -> Activated; its points are earned
 *       cancelled (cancelled_at)  -> Cancelled, with Cancelled At and Cancel
 *                                    Reason; it never earns
 *       anything else             -> stays in Draft and earns nothing
 *     Amounts arrive in paise and are divided by 100 here - the only place
 *     in the whole flow that converts.
 *   - sent again, not cancelled: the existing Order is updated - payment
 *     status, amounts, addresses and lines (matched by Shopify line id; to
 *     add or remove a line an Activated Order steps back to Draft and is
 *     activated again). A Draft Order whose payment status becomes paid is
 *     Activated, and that is the moment its points are earned. An Activated
 *     Order stays Activated whatever status follows.
 *   - sent again, cancelled: the existing Order is set to Cancelled, with
 *     Cancelled At, Cancel Reason and the payment status sent.
 *
 * No Lead and no enquiry Case is raised from an order any more: every order
 * is an Order.
 *
 * Loyalty is not this batch's business. OrderTrigger earns the points once,
 * the moment the Order's Payment Status is paid, and its stamp makes every
 * later save of the same Order earn nothing. The points are held as Pending
 * for the cancellation period (LoyaltyEngine) and released into the balance
 * afterwards. OrderTrigger also undoes the sale: when the Order becomes
 * Cancelled, or its Payment Status becomes refunded, the points still
 * Pending are dropped, the points it redeemed are given back, the gift
 * voucher it redeemed is reopened, and Last 12 Month Spend and CLV leave
 * the order out. Points already released (a cancellation after the period)
 * stay with the customer, and the staging record says so in Processing
 * Error while still ending as Processed.
 *
 * The record ends as Processed (Order filled in), Skipped, or Failed
 * (Processing Error says why; nothing is created or changed for it). A
 * Failed record is processed again once its Processing Status is set back
 * to New.
 *
 * Real time: StagingOrderTrigger calls startForSavedRecords when a staging
 * record with a Shopify order id arrives (or is set back to New), and a run
 * starts at once - the same batch, so the behaviour is exactly the same and
 * records are still handled one run at a time, in the order they arrived.
 * A record that arrives while a run is going is picked up by a new run when
 * that one finishes. Every run re-reads its records under a lock and leaves
 * one that another run has already handled, so a record is never processed
 * twice. The 15-minute schedule stays as the safety net.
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
    /** A cancelled Order is final: no later record changes it. */
    private static final String ORDER_STATUS_CANCELLED = 'Cancelled';
    /** Only a paid order is Activated and earns its points; every other status waits in Draft. */
    private static final String PAYMENT_PAID = 'paid';
    /** The whole payment returned: with a cancellation, what undoes a sale's loyalty. */
    private static final String PAYMENT_REFUNDED = 'refunded';
    /** Every payment status Shopify sends; each one is a value of Order.Payment_Status__c. */
    @TestVisible
    private static final Set<String> PAYMENT_STATUSES = new Set<String>{
        'authorized', 'expired', 'paid', 'partially_paid', 'partially_refunded', 'pending', 'refunded', 'unpaid', 'voided'
    };
    private static final String HOW_TO_RETRY = ' After correcting it, set Processing Status back to New to process this record again.';

    /** Test only: the line with this Shopify line id cannot be saved. */
    @TestVisible
    private static String failLineForTest;

    /**
     * Apex tests insert staging records all the time, and a test may start
     * only one batch: the trigger and the finish chain start runs in a test
     * only when the test asks for it.
     */
    @TestVisible
    private static Boolean startInTests = false;

    /**
     * When this run was queued. Records saved as New after it may have
     * missed its query, so finish starts another run for them.
     */
    private final Datetime queuedAt = System.now();

    // =====================================================================
    // Scheduling
    // =====================================================================

    public void execute(SchedulableContext context) {
        run();
    }

    /** Starts a batch, unless one is already queued or running. Returns the job id, or null. */
    public static Id run() {
        return run(null);
    }

    /** As run(), not counting the job that is calling it (a run starting the next from its finish). */
    private static Id run(Id callingJobId) {
        Integer active = [
            SELECT COUNT()
            FROM AsyncApexJob
            WHERE JobType = 'BatchApex'
              AND ApexClass.Name = 'ShopifyOrderSyncBatch'
              AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
              AND Id != :callingJobId
            WITH SYSTEM_MODE
        ];
        return active > 0 ? null : Database.executeBatch(new ShopifyOrderSyncBatch(), SCOPE_SIZE);
    }

    // =====================================================================
    // Real time: called by StagingOrderTrigger
    // =====================================================================

    /**
     * Starts a run when one of these staging records is waiting to be
     * processed: saved as New with a Shopify order id - a new record, one
     * set back to New to retry it, or one that has just been given its
     * Shopify order id. oldRows is null on insert.
     *
     * Nothing starts:
     *   - for a record without a Shopify order id (a shopping session the
     *     ShreeHari agent opened before checkout): there is no order yet;
     *   - while a run is already queued or going: it, or the run its finish
     *     starts, picks the record up;
     *   - inside a batch or a future method, where a batch cannot be
     *     started: the running batch's finish, or the schedule, picks it up.
     *
     * Never fails the save of the staging record: a run that cannot be
     * started is written to the Integration Log, and the schedule picks the
     * record up.
     */
    public static void startForSavedRecords(List<Staging_Order__c> rows, Map<Id, Staging_Order__c> oldRows) {
        if (!waitingAmong(rows, oldRows) || !canStartHere()) {
            return;
        }
        try {
            run();
        } catch (Exception e) {
            IntegrationLogService.logError(IntegrationLogService.API_ORDER, 'ShopifyOrderSyncBatch', 'startForSavedRecords', e);
        }
    }

    private static Boolean waitingAmong(List<Staging_Order__c> rows, Map<Id, Staging_Order__c> oldRows) {
        for (Staging_Order__c row : rows) {
            if (row.Processing_Status__c != STATUS_NEW || String.isBlank(row.Id__c)) {
                continue;
            }
            Staging_Order__c old = oldRows == null ? null : oldRows.get(row.Id);
            if (old == null || old.Processing_Status__c != STATUS_NEW || String.isBlank(old.Id__c)) {
                return true;
            }
        }
        return false;
    }

    private static Boolean canStartHere() {
        if (System.isBatch() || System.isFuture()) {
            return false;
        }
        return !Test.isRunningTest() || startInTests;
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

    private static final String MODE_COD = 'Cash on Delivery';

    /** payment_method of the website's checkout -> Payment Mode of the Order. */
    private static final Map<String, String> PAYMENT_MODES = new Map<String, String>{
        'cod' => MODE_COD,
        'upi' => 'UPI',
        'card' => 'Card',
        'netbanking' => 'Net Banking',
        'wallet' => 'Wallet'
    };

    /** The staging records waiting to be processed, oldest first. */
    @TestVisible
    private static String pendingQuery() {
        return selectFields()
            + 'WHERE Processing_Status__c = \'' + STATUS_NEW + '\' '
            + 'ORDER BY CreatedDate, Id';
    }

    private static String selectFields() {
        return 'SELECT Id, Name, CreatedDate, Id__c, Name__c, Order_Number__c, Financial_Status__c, Fulfillment_Status__c, '
            + 'Cancelled__c, Cancelled_At__c, Cancel_Reason__c, Created_At__c, Confirmation_Number__c, Note__c, Pickup_In_Store__c, '
            + 'Total_Price__c, Line_Items_Subtotal_Price__c, Subtotal_Price__c, Total_Discounts__c, Tax_Price__c, '
            + 'Shipping_Price__c, Total_Duties__c, '
            + 'Total_Refunded_Amount__c, Customer__c, Email__c, Phone__c, Billing_Address__c, '
            + 'Shipping_Address__c, Line_Items__c, Discount_Applications__c, Transactions__c, '
            + 'Attributes__c, Additional_Properties__c '
            + 'FROM Staging_Order__c ';
    }

    public void execute(Database.BatchableContext context, List<Staging_Order__c> scope) {

        // Read again under a lock, and only what is still New: two runs can
        // overlap (one started by the trigger while the schedule starts
        // another), and a record the other run has already handled is left
        // as it is.
        Set<Id> scopeIds = new Map<Id, Staging_Order__c>(scope).keySet();
        Map<Id, Staging_Order__c> locked = new Map<Id, Staging_Order__c>((List<Staging_Order__c>) Database.query(
            selectFields()
                + 'WHERE Id IN :scopeIds AND Processing_Status__c = \'' + STATUS_NEW + '\' '
                + 'FOR UPDATE',
            AccessLevel.SYSTEM_MODE
        ));
        // In the order the run read them (oldest first).
        List<Staging_Order__c> rows = new List<Staging_Order__c>();
        for (Staging_Order__c row : scope) {
            if (locked.containsKey(row.Id)) {
                rows.add(locked.get(row.Id));
            }
        }
        if (rows.isEmpty()) {
            return;
        }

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

            Order existing = prep.existingOrders.get(source.shopifyId);

            if (winners.get(source.shopifyId) != source) {
                // A newer record of the same order is in this run.
                markSkipped(result);
            } else if (existing != null && existing.Status == ORDER_STATUS_CANCELLED) {
                markSkipped(result); // a cancellation is final (A26)
            } else {
                Savepoint beforeRow = Database.setSavepoint();
                try {
                    Id orderId = apply(source, existing, prep);
                    if (orderId == null) {
                        markSkipped(result); // older than what the Order already carries (S9)
                    } else {
                        result.Processing_Status__c = STATUS_PROCESSED;
                        result.Processing_Error__c = existing == null ? null : pointsKeptNote(source, orderId);
                        result.Order__c = orderId;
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

    /**
     * A staging record saved as New while this run was going may have
     * missed its query: another run starts for it. Only records saved after
     * this run was queued count (a second earlier, as the saved time has no
     * milliseconds), so a record that keeps failing a whole run does not
     * start run after run.
     */
    public void finish(Database.BatchableContext context) {
        Datetime since = queuedAt.addSeconds(-1);
        Integer arrived = [
            SELECT COUNT()
            FROM Staging_Order__c
            WHERE Processing_Status__c = :STATUS_NEW
              AND Id__c != null
              AND LastModifiedDate >= :since
            WITH SYSTEM_MODE
        ];
        if (arrived > 0 && (!Test.isRunningTest() || startInTests)) {
            run(context == null ? null : context.getJobId());
        }
    }

    /**
     * A cancellation or full refund that arrives after the cancellation
     * period finds the order's points already released. They are left with
     * the customer (A35), and the record - Processed all the same - says so
     * in Processing Error. Null in every other case.
     */
    private static String pointsKeptNote(Source source, Id orderId) {
        Boolean undone = source.cancelled == true || source.financialStatus == PAYMENT_REFUNDED;
        if (!undone) {
            return null;
        }
        Integer kept = LoyaltyEngine.pointsKept(new Set<Id>{ orderId }).get(orderId);
        if (kept == null || kept == 0) {
            return null;
        }
        return 'Not an error: the Order was ' + (source.cancelled == true ? 'cancelled' : 'refunded')
            + ' after the cancellation period had passed. The ' + kept + ' loyalty points it earned had already been '
            + 'released to the customer, so they were NOT rolled back. Points and a gift voucher redeemed on the order were given back.';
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

    /**
     * Creates the Order, brings the existing one up to date, or cancels it.
     * Null means the record is older than what the Order already carries.
     */
    private static Id apply(Source source, Order existing, Prep prep) {
        if (!PAYMENT_STATUSES.contains(source.financialStatus)) {
            throw new SyncException(
                (source.financialStatus == null
                    ? 'The order has no payment status (financial_status)'
                    : 'The payment status "' + source.financialStatus + '" is not one of the payment statuses of an Order')
                + ', so it cannot be saved as an Order.' + HOW_TO_RETRY
            );
        }
        if (existing == null) {
            return createOrder(source, prep);
        }
        if (source.updatedAt != null && existing.Shopify_Updated_At__c != null
            && source.updatedAt <= existing.Shopify_Updated_At__c) {
            return null; // an older (or the same) version of what the Order already carries
        }
        return source.cancelled == true
            ? cancelOrder(source, existing)
            : applyToExisting(source, existing, prep);
    }

    // ---------------------------------------------------------------------
    // Cancelled in Shopify (A26): the existing Order is cancelled
    // ---------------------------------------------------------------------

    /**
     * Sets the existing Order to Cancelled with Shopify's cancelled_at,
     * cancel_reason, payment status and refunded amount. Its other amounts
     * and its lines are kept as the bill was. Everything that follows -
     * points taken back, points redeemed given back, the voucher reopened,
     * spend and CLV corrected - happens in OrderTrigger on this save, so a
     * refusal there fails the record and rolls the cancellation back.
     *
     * An Order that never earned (still in Draft, never paid) has nothing
     * to reverse: it is only set to Cancelled. A record that says paid and
     * cancelled at once does not earn either: OrderTrigger never earns on a
     * Cancelled Order.
     */
    private static Id cancelOrder(Source source, Order existing) {
        save(new Order(
            Id = existing.Id,
            Status = ORDER_STATUS_CANCELLED,
            Cancelled_At__c = source.cancelledAt(),
            Cancel_Reason__c = source.row.Cancel_Reason__c,
            Payment_Status__c = source.financialStatus,
            Total_Refunded_Amount__c = rupees(source.row.Total_Refunded_Amount__c),
            Shopify_Updated_At__c = source.updatedAt != null ? source.updatedAt : existing.Shopify_Updated_At__c
        ), false, 'Order');
        return existing.Id;
    }

    // ---------------------------------------------------------------------
    // First time: a new Order
    // ---------------------------------------------------------------------

    private static Id createOrder(Source source, Prep prep) {
        Buyer buyer = prep.buyerFor(source);
        List<Line> lines = source.lines(prep);
        if (lines.isEmpty()) {
            throw new SyncException('The order has no line with a quantity above zero, and an Order cannot be saved without a product.' + HOW_TO_RETRY);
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
        prep.setBillNumber(orderRecord, source);
        if (source.cancelled == true) {
            // Carried from the first save: OrderTrigger never earns on an
            // Order that carries Cancelled At, so an order that arrives paid
            // and cancelled does not earn points only to lose them again.
            orderRecord.Cancelled_At__c = source.cancelledAt();
            orderRecord.Cancel_Reason__c = source.row.Cancel_Reason__c;
        }

        save(orderRecord, true, 'Order');

        List<OrderItem> records = new List<OrderItem>();
        for (Line line : lines) {
            records.add(line.toRecord(orderRecord.Id, prep));
        }
        save(records, true, 'Order Product');

        // An order cancelled before it ever reached Salesforce is kept as a
        // Cancelled Order, so the customer's history is complete (A32).
        // Otherwise only a paid order is a completed sale (A25): every
        // other status stays in Draft and earns nothing until the paid
        // push activates it.
        if (source.cancelled == true) {
            save(new Order(Id = orderRecord.Id, Status = ORDER_STATUS_CANCELLED), false, 'Order');
        } else if (source.financialStatus == PAYMENT_PAID) {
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
        // moment; quantity and price changes do not, and a Draft order (one
        // not paid yet, A25) takes every line change as it is.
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
        // already - an Activated sale is never stepped back to Draft by a
        // later record; a refund only changes its payment status. An
        // order not paid yet stays in Draft. A Draft order becoming paid is
        // Activated and earns its loyalty points on this save, and a paid
        // order becoming refunded has them taken back on this save - both
        // through OrderTrigger.
        Boolean endsActivated = source.financialStatus == PAYMENT_PAID
            || existing.Status == ORDER_STATUS_ACTIVATED;
        Order changes = new Order(Id = existing.Id);
        source.applyHeader(changes);
        prep.setBillNumber(changes, source);
        if (endsActivated && (stepsBack || existing.Status != ORDER_STATUS_ACTIVATED)) {
            changes.Status = ORDER_STATUS_ACTIVATED;
        }
        save(changes, false, 'Order');
        return existing.Id;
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
        /** The Order that already holds a bill number. */
        private Map<String, Id> orderByBillNumber = new Map<String, Id>();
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
            Set<String> variantIds = new Set<String>();
            Set<String> skus = new Set<String>();
            Set<String> billNumbers = new Set<String>();

            for (Source source : winners) {
                orderIds.add(source.shopifyId);
                if (source.orderNumber != null) {
                    billNumbers.add(source.orderNumber);
                }
                if (source.customerId != null) {
                    customerIds.add(source.customerId);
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

            for (Order holder : [
                SELECT Id, Bill_Number__c FROM Order WHERE Bill_Number__c IN :billNumbers WITH SYSTEM_MODE
            ]) {
                orderByBillNumber.put(holder.Bill_Number__c, holder.Id);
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

        /**
         * Bill Number: the Shopify order number. It is unique across store
         * bills and Shopify orders, so a number another Order already holds
         * (a store bill with the same digits) is left out rather than losing
         * the order; Order Reference Number still carries it.
         */
        public void setBillNumber(Order orderRecord, Source source) {
            if (source.orderNumber == null) {
                return;
            }
            Id holder = orderByBillNumber.get(source.orderNumber);
            if (holder == null || holder == orderRecord.Id) {
                orderRecord.Bill_Number__c = source.orderNumber;
            }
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
        /** Shopify's order_number, e.g. 9325 (its name is #9325). */
        public String orderNumber;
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
            orderNumber = row.Order_Number__c == null ? null : String.valueOf(row.Order_Number__c.longValue());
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

        /** When Shopify cancelled the order; the time of this run when it sent none. */
        public Datetime cancelledAt() {
            return row.Cancelled_At__c != null ? row.Cancelled_At__c : System.now();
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
            orderRecord.Bill_Amount__c = billAmount();
            // What the total is made of: the products, less the discounts,
            // plus shipping and duties; tax is reported alongside.
            orderRecord.Line_Items_Subtotal_Price__c = rupees(row.Line_Items_Subtotal_Price__c);
            orderRecord.Subtotal_Price__c = rupees(row.Subtotal_Price__c);
            orderRecord.Total_Discounts__c = rupees(row.Total_Discounts__c);
            orderRecord.Tax_Price__c = rupees(row.Tax_Price__c);
            orderRecord.Shipping_Price__c = rupees(row.Shipping_Price__c);
            orderRecord.Total_Duties__c = rupees(row.Total_Duties__c);
            orderRecord.Total_Refunded_Amount__c = rupees(row.Total_Refunded_Amount__c);
            orderRecord.Discount_Codes__c = discountCodes();
            orderRecord.Payment_Gateway__c = gateways();
            // Only when Shopify says it, so a value entered by hand is never blanked.
            String mode = paymentMode();
            if (mode != null) {
                orderRecord.Payment_Mode__c = mode;
            }

            Object billing = parse(row.Billing_Address__c);
            if (billing instanceof Map<String, Object>) {
                new ShopifyCustomerSyncBatch.Address((Map<String, Object>) billing).applyTo(orderRecord, 'Billing');
            }
            Object shipping = parse(row.Shipping_Address__c);
            if (shipping instanceof Map<String, Object>) {
                new ShopifyCustomerSyncBatch.Address((Map<String, Object>) shipping).applyTo(orderRecord, 'Shipping');
            }
        }

        /**
         * The price before discounts. Shopify's total_price is already after
         * them, so they are added back; the Order trigger takes them off
         * again for Net Amount, which is therefore total_price.
         */
        private Decimal billAmount() {
            if (row.Total_Price__c == null) {
                return null;
            }
            Decimal discounts = row.Total_Discounts__c == null ? 0 : row.Total_Discounts__c;
            return rupees(row.Total_Price__c + discounts);
        }

        /**
         * The discount code names on the order, comma separated (O-22). The
         * website's checkout sends its codes (WELCOME500) as "manual"; an
         * "automatic" discount has no code, only a description.
         */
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
                String type = text(application.get('type'));
                if ((type == 'discount_code' || type == 'manual') && title != null && !seen.contains(title)) {
                    seen.add(title);
                    codes.add(title);
                }
            }
            return codes.isEmpty() ? null : cut(String.join(codes, ', '), 255);
        }

        /**
         * How the customer paid: payment_method in the order's attributes,
         * put there by the website's checkout. Without it, an order on the
         * cash on delivery gateway is still known; any other gateway does
         * not tell card from UPI, so the mode stays unknown (null).
         */
        private String paymentMode() {
            Object attributes = parse(row.Attributes__c);
            if (attributes instanceof Map<String, Object>) {
                String method = text(((Map<String, Object>) attributes).get('payment_method'));
                if (method != null && PAYMENT_MODES.containsKey(method.toLowerCase())) {
                    return PAYMENT_MODES.get(method.toLowerCase());
                }
            }
            String names = gateways();
            return names != null && names.containsIgnoreCase(MODE_COD) ? MODE_COD : null;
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
