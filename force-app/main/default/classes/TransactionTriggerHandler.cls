/**
 * Purchase Records are retired: a sale is recorded as an Order with its
 * Order Products, and OrderTriggerHandler now carries the logic that lived
 * here (figures and Net Amount, gift voucher, loyalty points, Last 12 Month
 * Spend and CLV).
 *
 * This handler only refuses new bills, so none can slip in half-handled
 * while the New Purchase screen and the POS push move to Orders (phase 4).
 * The object and its records are removed in phase 5.
 */
public without sharing class TransactionTriggerHandler {

    @TestVisible
    private static final String RETIRED =
        'Purchase Records are retired: record the sale as an Order with its Order Products.';

    public static void beforeInsert(List<Transaction_Record__c> newTransactions) {

        if (newTransactions == null) {
            return;
        }

        for (Transaction_Record__c bill : newTransactions) {
            bill.addError(RETIRED);
        }
    }

    /** Nothing reaches after insert: every bill is refused before it. */
    public static void afterInsert(List<Transaction_Record__c> newTransactions) {}
}
