/**
 * Nightly recalculation of Last_12M_Spend__c on the Account - the Net
 * Amount of the paid Orders of the last 365 days; Customer_Tier__c is a
 * formula over it.
 *
 * OrderTriggerHandler keeps the figure right in real time on every create,
 * edit, delete and undelete of a sale, and owns CLV__c entirely. The one
 * thing only a nightly run can do is age: a bill falls out of the 365-day
 * window at midnight without any record changing, so the window total is
 * rebuilt every night. CLV is all-time and never ages, which is why it has
 * no place here.
 */
public without sharing class ShreeHariTrailingSpendBatch
    implements Database.Batchable<sObject>, Schedulable {

    public static final Integer WINDOW_DAYS = 365;

    @TestVisible
    private static final String PAYMENT_STATUS_PAID = 'paid';

    /** A cancelled order is no longer a sale and counts for nothing. */
    @TestVisible
    private static final String STATUS_CANCELLED = 'Cancelled';

    /**
     * Purchase_Date__c is a DateTime, so both bounds are DateTimes too.
     *
     * The window is a rolling 365 days ending with today:
     *
     *   Purchase_Date__c >= (today - 364 days) 00:00:00
     *   Purchase_Date__c <  tomorrow 00:00:00
     *
     * The exclusive upper bound takes in all of today's trading. A bound of
     * `<= today 00:00:00` would drop every bill raised later today.
     */
    private final Datetime windowStart;
    private final Datetime windowEndExclusive;

    public ShreeHariTrailingSpendBatch() {

        Date today = Date.today();

        this.windowStart = windowStartFor(today);
        this.windowEndExclusive = windowEndExclusiveFor(today);
    }

    /** First instant inside the window: (today - 364 days) 00:00:00. */
    public static Datetime windowStartFor(Date today) {

        return Datetime.newInstance(
            today.addDays(-(WINDOW_DAYS - 1)),
            Time.newInstance(0, 0, 0, 0)
        );
    }

    /** First instant after the window: tomorrow 00:00:00. */
    public static Datetime windowEndExclusiveFor(Date today) {

        return Datetime.newInstance(
            today.addDays(1),
            Time.newInstance(23, 59, 59, 59)
        );
    }

    // =====================================================================
    // SCHEDULABLE
    // =====================================================================

    public void execute(SchedulableContext context) {

        Database.executeBatch(
            new ShreeHariTrailingSpendBatch(),
            200
        );
    }

    // =====================================================================
    // BATCHABLE
    // =====================================================================

    public Database.QueryLocator start(Database.BatchableContext context) {

        return Database.getQueryLocator([
            SELECT Id, Last_12M_Spend__c
            FROM Account
            WITH SYSTEM_MODE
        ]);
    }

    public void execute( Database.BatchableContext context, List<Account> scope ) {

        if (scope.isEmpty()) {
            return;
        }

        Set<Id> accountIds = new Map<Id, Account>(scope).keySet();

        // One aggregate query per figure, however many households the chunk holds.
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

        List<Account> accountsToUpdate = new List<Account>();

        for (Account accountRecord : scope) {

            Decimal storedSpend = accountRecord.Last_12M_Spend__c == null ? 0 : accountRecord.Last_12M_Spend__c;
            Decimal spend = (windowTotals.containsKey(accountRecord.Id) ? windowTotals.get(accountRecord.Id) : 0)
                .setScale( 2, System.RoundingMode.HALF_UP );

            if (storedSpend == spend) {
                continue;
            }

            accountsToUpdate.add(
                new Account( Id = accountRecord.Id, Last_12M_Spend__c = spend )
            );
        }

        if (!accountsToUpdate.isEmpty()) {
            Database.update(accountsToUpdate, false, AccessLevel.SYSTEM_MODE);
        }
    }

    /**
     * Called after all batch chunks have completed.
     *
     * No Database.Stateful is required because we are not carrying
     * counters or collections between execute() transactions.
     */
    public void finish(Database.BatchableContext context) {

        System.debug(
            LoggingLevel.INFO,
            'ShreeHariTrailingSpendBatch completed. ' +
            'Window: ' +
            String.valueOf(windowStart) +
            ' up to (excluding) ' +
            String.valueOf(windowEndExclusive)
        );
    }
}
