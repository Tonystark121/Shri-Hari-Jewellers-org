/**
 * Purchase Records are retired: every new bill is refused and points the
 * saver at Orders. The behaviour that lived here moved to Order and is
 * covered by OrderTriggerHandlerTest, LoyaltyEngineTest,
 * GiftVoucherRedemptionTest and ShreeHariTrailingSpendBatchTest.
 */
@IsTest
private class TransactionTriggerHandlerTest {

    @IsTest
    static void aNewBillIsRefused() {
        Account acct = new Account(Name = 'Walk In');
        insert acct;
        Transaction_Record__c bill = new Transaction_Record__c(
            Account__c = acct.Id,
            Amount__c = 1000,
            Bill_Number__c = 'BILL-RETIRED-1',
            Transaction_Date__c = Datetime.now()
        );

        Test.startTest();
        Database.SaveResult result = Database.insert(bill, false, AccessLevel.SYSTEM_MODE);
        Test.stopTest();

        // The guards of the retired handler, for coverage: they do nothing.
        TransactionTriggerHandler.beforeInsert(null);
        TransactionTriggerHandler.afterInsert(new List<Transaction_Record__c>());

        Assert.isFalse(result.isSuccess(), 'A new Purchase Record is refused');
        Assert.isTrue(
            result.getErrors()[0].getMessage().contains('Purchase Records are retired'),
            result.getErrors()[0].getMessage()
        );
        Assert.areEqual(0, [SELECT COUNT() FROM Transaction_Record__c], 'Nothing is saved');
        Assert.areEqual(
            0,
            [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE],
            'And nothing earns points'
        );
    }
}
