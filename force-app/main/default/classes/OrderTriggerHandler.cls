/**
 * Trigger logic for Order: the Purchase Record logic, moved.
 *
 * A paid Order is the bill. The moment an Order is paid - inserted already
 * paid (a store conversion, a Shopify order arriving paid) or updated to
 * paid (a partly paid Shopify order completing) - it gets exactly the
 * handling a bill got on insert:
 *
 *   before the save: GiftVoucherRedemption checks the reported figures
 *   (points and gift voucher), links the voucher and stamps Net Amount; an
 *   impossible bill is rejected with the reason;
 *
 *   after the save: the voucher is marked Redeemed, LoyaltyEngine deducts
 *   the points spent and earns new ones (held as Pending for the
 *   cancellation period, then released), Last 12 Month Spend and CLV are
 *   recalculated, and Loyalty Processed At is stamped so the same Order is
 *   never processed twice, however often it is saved again.
 *
 * The two spend figures behave like the roll-up they replace: any change
 * that moves a sale's sums - its amounts, its date, its household, its
 * payment status, or the order being deleted or undeleted - recalculates
 * Last 12 Month Spend and CLV in the same transaction. Only the nightly
 * batch's window-ageing is left to the night. Both are totals of Net Amount,
 * what the customer really paid.
 *
 * An Order already processed keeps its figures in step on every later save,
 * whoever makes it: Net Amount is calculated again from the bill, the points
 * still Pending follow it (LoyaltyEngine.recalculatePending), and the points
 * and voucher redeemed on it are locked. Points already released stay as
 * they are.
 *
 * Every other save (Draft orders, a partly paid order, activation,
 * fulfilment changes, the stamping update itself) passes through untouched.
 *
 * Cancellation and refund: the moment an Order's Status becomes Cancelled,
 * or its Payment Status becomes refunded (the whole payment returned) -
 * from the Shopify sync, or set by hand on the Order - an Order that earned
 * has its loyalty reversed in the same transaction: the voucher it redeemed
 * is made usable again (GiftVoucherRedemption.reopenVouchers), the points
 * it redeemed are given back and the points it earned, still Pending, are
 * dropped - points already released after the cancellation period stay
 * (LoyaltyEngine.reverseCancelled) - and Loyalty Reversed At is stamped so
 * it happens once - an order refunded and later cancelled is reversed on
 * the refund only. An Order that never earned has nothing to reverse.
 * Last 12 Month Spend and CLV count only paid orders that are not
 * Cancelled, so both leave the order out.
 *
 * A cancelled Order is final: Cancelled At is stamped when blank, it cannot
 * be set back to another status, and it never earns - neither does an Order
 * that already carries Cancelled At when it is saved as paid (a Shopify
 * order that arrives paid and cancelled at once), nor one whose loyalty was
 * reversed. A partly refunded order (partially_refunded) keeps its points:
 * only its payment status changes.
 *
 * Runs without sharing because Last_12M_Spend__c and CLV__c are
 * system-maintained figures: the user saving the order may not have edit
 * access to the household's Account, and the tier must still move.
 * LoyaltyEngine keeps its own sharing rules.
 */
public without sharing class OrderTriggerHandler {

    @TestVisible
    private static final String PAYMENT_STATUS_PAID = 'paid';

    @TestVisible
    private static final String PAYMENT_STATUS_REFUNDED = 'refunded';

    @TestVisible
    private static final String STATUS_CANCELLED = 'Cancelled';

    private static final String STATUS_DRAFT = 'Draft';

    private static final String STATUS_ACTIVATED = 'Activated';

    @TestVisible
    private static final String CANNOT_REOPEN = 'A cancelled Order cannot be set back to another status.';

    @TestVisible
    private static final String CUSTOMER_REQUIRED = 'The bill was not saved: a paid order needs a customer. Select the Account.';

    @TestVisible
    private static final String BILL_AMOUNT_REQUIRED = 'The bill was not saved: a paid order needs a Bill Amount. Enter the total the customer was billed.';

    public static void beforeInsert(List<Order> newOrders) {

        List<Order> due = dueOnInsert(newOrders);

        if (!due.isEmpty()) {
            GiftVoucherRedemption.beforeSave(completeBills(due));
        }
    }

    public static void beforeUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {

        List<Order> paidDrafts = new List<Order>();
        for (Order orderRecord : newOrders) {
            Order old = oldOrders.get(orderRecord.Id);
            if (old.Status == STATUS_CANCELLED && orderRecord.Status != STATUS_CANCELLED) {
                orderRecord.Status.addError(CANNOT_REOPEN);
            } else if (isNewlyCancelled(orderRecord, old) && orderRecord.Cancelled_At__c == null) {
                orderRecord.Cancelled_At__c = Datetime.now();
            } else if (isNewlyPaidDraft(orderRecord, old)) {
                paidDrafts.add(orderRecord);
            }
        }
        activate(paidDrafts);

        List<Order> due = dueOnUpdate(newOrders, oldOrders);

        if (!due.isEmpty()) {
            GiftVoucherRedemption.beforeSave(completeBills(due));
        }

        List<Order> processed = new List<Order>();
        for (Order orderRecord : newOrders) {
            if (oldOrders.get(orderRecord.Id).Loyalty_Processed_At__c != null) {
                processed.add(orderRecord);
            }
        }
        if (!processed.isEmpty()) {
            GiftVoucherRedemption.beforeSaveOfProcessed(processed, oldOrders);
        }
    }

    public static void afterInsert(List<Order> newOrders) {
        process(dueOnInsert(newOrders));
    }

    public static void afterUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {
        List<Order> due = dueOnUpdate(newOrders, oldOrders);
        process(due);

        // An order that has just been cancelled or fully refunded: its
        // loyalty is reversed (when it earned). A cancelled order also
        // leaves its household's figures; a refunded one does through the
        // payment status check below.
        List<Order> cancelled = new List<Order>();
        List<Order> undone = new List<Order>();
        for (Order orderRecord : newOrders) {
            Order old = oldOrders.get(orderRecord.Id);
            if (isNewlyCancelled(orderRecord, old)) {
                cancelled.add(orderRecord);
                undone.add(orderRecord);
            } else if (isNewlyRefunded(orderRecord, old)) {
                undone.add(orderRecord);
            }
        }
        reverse(undone);

        // The bill of a processed sale has changed: the points it earned
        // follow, as long as they are still Pending. A sale undone has none.
        List<Order> repriced = new List<Order>();
        for (Order orderRecord : newOrders) {
            Order old = oldOrders.get(orderRecord.Id);
            if (old.Loyalty_Processed_At__c != null
                && orderRecord.Net_Amount__c != old.Net_Amount__c
                && orderRecord.Status != STATUS_CANCELLED
                && orderRecord.Payment_Status__c != PAYMENT_STATUS_REFUNDED) {
                repriced.add(orderRecord);
            }
        }
        LoyaltyEngine.recalculatePending(repriced);

        // An edit that moves the figures of a sale recalculates them at
        // once, like the old roll-up did. The orders processed above are
        // already recalculated; the stamping update and the Draft and
        // Activated flips change none of the watched fields.
        Set<Id> dueIds = new Map<Id, Order>(due).keySet();
        Set<Id> accountIds = new Set<Id>();
        for (Order orderRecord : newOrders) {
            if (dueIds.contains(orderRecord.Id)) {
                continue;
            }
            Order old = oldOrders.get(orderRecord.Id);
            Boolean involvesPaid = orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
                || old.Payment_Status__c == PAYMENT_STATUS_PAID;
            Boolean figuresMoved = orderRecord.Payment_Status__c != old.Payment_Status__c
                || orderRecord.Bill_Amount__c != old.Bill_Amount__c
                || orderRecord.Net_Amount__c != old.Net_Amount__c
                || orderRecord.Purchase_Date__c != old.Purchase_Date__c
                || orderRecord.AccountId != old.AccountId;
            if (involvesPaid && figuresMoved) {
                accountIds.add(orderRecord.AccountId);
                accountIds.add(old.AccountId);
            }
        }
        for (Order orderRecord : cancelled) {
            accountIds.add(orderRecord.AccountId);
            accountIds.add(oldOrders.get(orderRecord.Id).AccountId);
        }
        accountIds.remove(null);
        recalculate(accountIds);
    }

    private static Boolean isNewlyCancelled(Order orderRecord, Order old) {
        return orderRecord.Status == STATUS_CANCELLED && old.Status != STATUS_CANCELLED;
    }

    /** A Draft order, not cancelled, whose Payment Status has just become paid. */
    private static Boolean isNewlyPaidDraft(Order orderRecord, Order old) {
        return orderRecord.Status == STATUS_DRAFT
            && orderRecord.Cancelled_At__c == null
            && orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
            && old.Payment_Status__c != PAYMENT_STATUS_PAID;
    }

    /**
     * A paid order is a completed sale, so a Draft order marked paid - by
     * hand, or by the Shopify sync - is Activated in the same save, as the
     * sync does it. Only an order with at least one Order Product: the
     * platform cannot activate one without, and such an order stays in
     * Draft (it still earns, as before). The reverse is the validation rule
     * Activate_Only_When_Paid: an order cannot be Activated unless paid.
     */
    private static void activate(List<Order> paidDrafts) {
        if (paidDrafts.isEmpty()) {
            return;
        }
        Set<Id> withProducts = new Set<Id>();
        for (AggregateResult result : [
            SELECT OrderId orderId FROM OrderItem
            WHERE OrderId IN :new Map<Id, Order>(paidDrafts).keySet()
            WITH SYSTEM_MODE
            GROUP BY OrderId
        ]) {
            withProducts.add((Id) result.get('orderId'));
        }
        for (Order orderRecord : paidDrafts) {
            if (withProducts.contains(orderRecord.Id)) {
                orderRecord.Status = STATUS_ACTIVATED;
            }
        }
    }

    private static Boolean isNewlyRefunded(Order orderRecord, Order old) {
        return orderRecord.Payment_Status__c == PAYMENT_STATUS_REFUNDED && old.Payment_Status__c != PAYMENT_STATUS_REFUNDED;
    }

    /**
     * Reverses the loyalty of the cancelled or refunded orders that earned
     * and are not reversed yet: the voucher reopened, points redeemed given
     * back and Pending points dropped, then Loyalty Reversed At stamped. The stamping update
     * re-fires this trigger and passes straight through: neither the Status
     * nor the Payment Status changes.
     */
    private static void reverse(List<Order> undone) {

        List<Order> toReverse = new List<Order>();
        for (Order orderRecord : undone) {
            if (orderRecord.Loyalty_Processed_At__c != null && orderRecord.Loyalty_Reversed_At__c == null) {
                toReverse.add(orderRecord);
            }
        }
        if (toReverse.isEmpty()) {
            return;
        }

        GiftVoucherRedemption.reopenVouchers(toReverse);
        LoyaltyEngine.reverseCancelled(toReverse);

        Datetime reversedAt = Datetime.now();
        List<Order> stamps = new List<Order>();
        for (Order orderRecord : toReverse) {
            stamps.add(new Order(Id = orderRecord.Id, Loyalty_Reversed_At__c = reversedAt));
        }
        update as system stamps;
    }

    /** A deleted sale comes off the figures at once (an Account merge arrives here too). */
    public static void afterDelete(List<Order> oldOrders) {
        recalculate(paidAccountsOf(oldOrders));
    }

    /** A restored sale counts again at once. Its points were never taken away. */
    public static void afterUndelete(List<Order> newOrders) {
        recalculate(paidAccountsOf(newOrders));
    }

    private static Set<Id> paidAccountsOf(List<Order> orders) {
        Set<Id> accountIds = new Set<Id>();
        for (Order orderRecord : orders) {
            if (orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID && orderRecord.AccountId != null) {
                accountIds.add(orderRecord.AccountId);
            }
        }
        return accountIds;
    }

    /**
     * The bill details every sale needs before it earns, whatever created the
     * order - the New Order and Convert Lead screens, the Shopify sync, a
     * user on the Order itself, the API or a data load:
     *   - a customer and a Bill Amount: refused without them, because the
     *     order is processed only once and would never earn (0 is allowed);
     *   - a Purchase Date: today when none was given. Without one the sale
     *     would earn but be missing from Last 12 Month Spend.
     * Returns the orders that are complete.
     */
    private static List<Order> completeBills(List<Order> due) {

        List<Order> complete = new List<Order>();

        for (Order orderRecord : due) {
            if (orderRecord.AccountId == null) {
                orderRecord.addError(CUSTOMER_REQUIRED);
            } else if (orderRecord.Bill_Amount__c == null) {
                orderRecord.addError(BILL_AMOUNT_REQUIRED);
            } else {
                if (orderRecord.Purchase_Date__c == null) {
                    orderRecord.Purchase_Date__c = Datetime.now();
                }
                complete.add(orderRecord);
            }
        }

        return complete;
    }

    /** The orders inserted already paid, not yet processed and not cancelled. */
    private static List<Order> dueOnInsert(List<Order> newOrders) {

        List<Order> due = new List<Order>();

        for (Order orderRecord : newOrders) {

            if (orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
                && orderRecord.Status != STATUS_CANCELLED
                && orderRecord.Cancelled_At__c == null
                && orderRecord.Loyalty_Processed_At__c == null) {

                due.add(orderRecord);
            }
        }

        return due;
    }

    /** The orders that have just become paid, not yet processed and not cancelled. */
    private static List<Order> dueOnUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {

        List<Order> due = new List<Order>();

        for (Order orderRecord : newOrders) {

            if (orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
                && oldOrders.get(orderRecord.Id).Payment_Status__c != PAYMENT_STATUS_PAID
                && orderRecord.Status != STATUS_CANCELLED
                && orderRecord.Cancelled_At__c == null
                && orderRecord.Loyalty_Processed_At__c == null) {

                due.add(orderRecord);
            }
        }

        return due;
    }

    /** What TransactionTriggerHandler.afterInsert did for a bill, plus the stamp. */
    private static void process(List<Order> due) {

        if (due.isEmpty()) {
            return;
        }

        // ---------------------------------------------------------
        // 1. Mark redeemed gift vouchers
        // ---------------------------------------------------------

        GiftVoucherRedemption.afterSave(due);

        // ---------------------------------------------------------
        // 2. Deduct the points reported as redeemed, earn new ones
        // ---------------------------------------------------------

        LoyaltyEngine.processEarn(due);

        // ---------------------------------------------------------
        // 3. Recalculate Last 12 Month Spend and CLV
        // ---------------------------------------------------------

        recalculateSpendAndClv(due);

        // ---------------------------------------------------------
        // 4. Stamp, so the same Order never earns twice
        // ---------------------------------------------------------

        stampProcessed(due);
    }

    /**
     * Recalculates Last_12M_Spend__c and CLV__c for the households on these
     * orders, so Customer_Tier__c moves as soon as the bill lands instead of
     * waiting for the nightly ShreeHariTrailingSpendBatch.
     *
     * Last 12 Month Spend is the total of Net Amount - the same figure the
     * nightly batch uses - for the paid orders dated inside its window,
     * rounded to 2 decimals, written only when the figure has changed. CLV
     * is what its old roll-up was: the Net Amount of every paid order, all
     * time. The trigger owns both figures in real time - create, edit,
     * delete and undelete; the nightly batch only ages bills out of the
     * window for Last 12 Month Spend.
     *
     * The Accounts are locked with FOR UPDATE so two orders for the same
     * household saved at the same moment cannot each total the figures
     * without the other's order and overwrite each other.
     */
    @TestVisible
    private static void recalculateSpendAndClv(List<Order> newOrders) {

        Set<Id> accountIds = new Set<Id>();

        for (Order orderRecord : newOrders) {

            if (orderRecord.AccountId != null) {
                accountIds.add(orderRecord.AccountId);
            }
        }

        recalculate(accountIds);
    }

    /** Rebuilds both figures for these households from their paid orders. */
    @TestVisible
    private static void recalculate(Set<Id> accountIds) {

        if (accountIds.isEmpty()) {
            return;
        }

        // ---------------------------------------------------------
        // 1. Window - same bounds as ShreeHariTrailingSpendBatch
        // ---------------------------------------------------------

        Datetime windowStart = ShreeHariTrailingSpendBatch.windowStartFor(Date.today());
        Datetime windowEndExclusive = ShreeHariTrailingSpendBatch.windowEndExclusiveFor(Date.today());

        // ---------------------------------------------------------
        // 2. Lock the Accounts, then total their paid orders
        // ---------------------------------------------------------

        List<Account> accounts = [
            SELECT Id, Last_12M_Spend__c, CLV__c
            FROM Account
            WHERE Id IN :accountIds
            WITH SYSTEM_MODE
            FOR UPDATE
        ];

        Map<Id, Decimal> windowTotals = new Map<Id, Decimal>();
        for (AggregateResult result : [
            SELECT AccountId accountId, SUM(Net_Amount__c) totalAmount
            FROM Order
            WHERE AccountId IN :accountIds
              AND Payment_Status__c = :PAYMENT_STATUS_PAID
              AND Status != :STATUS_CANCELLED
              AND Purchase_Date__c >= :windowStart
              AND Purchase_Date__c < :windowEndExclusive
            WITH SYSTEM_MODE
            GROUP BY AccountId
        ]) {
            Decimal totalAmount = (Decimal) result.get('totalAmount');
            windowTotals.put( (Id) result.get('accountId'), totalAmount == null ? 0 : totalAmount );
        }

        Map<Id, Decimal> lifetimeTotals = new Map<Id, Decimal>();
        for (AggregateResult result : [
            SELECT AccountId accountId, SUM(Net_Amount__c) totalAmount
            FROM Order
            WHERE AccountId IN :accountIds
              AND Payment_Status__c = :PAYMENT_STATUS_PAID
              AND Status != :STATUS_CANCELLED
            WITH SYSTEM_MODE
            GROUP BY AccountId
        ]) {
            Decimal totalAmount = (Decimal) result.get('totalAmount');
            lifetimeTotals.put( (Id) result.get('accountId'), totalAmount == null ? 0 : totalAmount );
        }

        // ---------------------------------------------------------
        // 3. Write only the figures that have moved
        // ---------------------------------------------------------

        List<Account> accountsToUpdate = new List<Account>();

        for (Account accountRecord : accounts) {

            Decimal storedSpend = accountRecord.Last_12M_Spend__c == null ? 0 : accountRecord.Last_12M_Spend__c;
            Decimal spend = (windowTotals.containsKey(accountRecord.Id) ? windowTotals.get(accountRecord.Id) : 0)
                .setScale(2, System.RoundingMode.HALF_UP);

            Decimal storedClv = accountRecord.CLV__c == null ? 0 : accountRecord.CLV__c;
            Decimal clv = (lifetimeTotals.containsKey(accountRecord.Id) ? lifetimeTotals.get(accountRecord.Id) : 0)
                .setScale(2, System.RoundingMode.HALF_UP);

            if (storedSpend == spend && storedClv == clv) {
                continue;
            }

            Account changes = new Account(Id = accountRecord.Id);
            if (storedSpend != spend) {
                changes.Last_12M_Spend__c = spend;
            }
            if (storedClv != clv) {
                changes.CLV__c = clv;
            }
            accountsToUpdate.add(changes);
        }

        // ---------------------------------------------------------
        // 4. Save
        //
        // allOrNone = false, same as the batch: an Account that
        // fails validation must not block the order from saving. The
        // nightly batch corrects any figure missed here.
        // ---------------------------------------------------------

        if (!accountsToUpdate.isEmpty()) {
            // System mode, allOrNone false: the figures are system-maintained
            // and an Account that fails validation must not block the order.
            Database.update(accountsToUpdate, false, AccessLevel.SYSTEM_MODE);
        }
    }

    /**
     * Stamps Loyalty Processed At on the orders just handled, so a later
     * save of the same Order (activation, a fulfilment change, Shopify
     * sending the order again) earns nothing twice. The stamping update
     * re-fires this trigger and passes straight through: the payment status
     * does not change and the stamp is set.
     */
    private static void stampProcessed(List<Order> due) {

        Datetime processedAt = Datetime.now();
        List<Order> stamps = new List<Order>();

        for (Order orderRecord : due) {
            stamps.add(new Order(Id = orderRecord.Id, Loyalty_Processed_At__c = processedAt));
        }

        update as system stamps;
    }
}
