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
 *   the points spent and earns new ones, Last 12 Month Spend and CLV are
 *   recalculated, and Loyalty Processed At is stamped so the same Order is
 *   never processed twice, however often it is saved again.
 *
 * The two spend figures behave like the roll-up they replace: any change
 * that moves a sale's sums - its amounts, its date, its household, its
 * payment status, or the order being deleted or undeleted - recalculates
 * Last 12 Month Spend and CLV in the same transaction. Only the nightly
 * batch's window-ageing is left to the night.
 *
 * Every other save (Draft orders, a partly paid order, activation,
 * fulfilment changes, the stamping update itself) passes through untouched.
 *
 * Runs without sharing because Last_12M_Spend__c and CLV__c are
 * system-maintained figures: the user saving the order may not have edit
 * access to the household's Account, and the tier must still move.
 * LoyaltyEngine keeps its own sharing rules.
 */
public without sharing class OrderTriggerHandler {

    @TestVisible
    private static final String PAYMENT_STATUS_PAID = 'paid';

    public static void beforeInsert(List<Order> newOrders) {

        List<Order> due = dueOnInsert(newOrders);

        if (!due.isEmpty()) {
            GiftVoucherRedemption.beforeSave(due);
        }
    }

    public static void beforeUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {

        List<Order> due = dueOnUpdate(newOrders, oldOrders);

        if (!due.isEmpty()) {
            GiftVoucherRedemption.beforeSave(due);
        }
    }

    public static void afterInsert(List<Order> newOrders) {
        process(dueOnInsert(newOrders));
    }

    public static void afterUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {
        List<Order> due = dueOnUpdate(newOrders, oldOrders);
        process(due);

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
        accountIds.remove(null);
        recalculate(accountIds);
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

    /** The orders inserted already paid, not yet processed. */
    private static List<Order> dueOnInsert(List<Order> newOrders) {

        List<Order> due = new List<Order>();

        for (Order orderRecord : newOrders) {

            if (orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
                && orderRecord.Loyalty_Processed_At__c == null) {

                due.add(orderRecord);
            }
        }

        return due;
    }

    /** The orders that have just become paid, not yet processed. */
    private static List<Order> dueOnUpdate(List<Order> newOrders, Map<Id, Order> oldOrders) {

        List<Order> due = new List<Order>();

        for (Order orderRecord : newOrders) {

            if (orderRecord.Payment_Status__c == PAYMENT_STATUS_PAID
                && oldOrders.get(orderRecord.Id).Payment_Status__c != PAYMENT_STATUS_PAID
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
     * Last 12 Month Spend keeps the rule the bill trigger had: the total of
     * Bill Amount for the paid orders dated inside the batch's window,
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
            SELECT AccountId accountId, SUM(Bill_Amount__c) totalAmount
            FROM Order
            WHERE AccountId IN :accountIds
              AND Payment_Status__c = :PAYMENT_STATUS_PAID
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
