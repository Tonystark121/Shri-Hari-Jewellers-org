/**
 * Tests for the real-time handling of a paid Order (the bill): the spend
 * figures and tier the moment it lands, and the paid-transition gate that
 * makes sure one Order earns exactly once, however often it is saved.
 *
 * Loyalty earning itself is covered by LoyaltyEngineTest, the voucher by
 * GiftVoucherRedemptionTest and the nightly recalculation by
 * ShreeHariTrailingSpendBatchTest; these are the same tests the Purchase
 * Record trigger had, moved to Order.
 */
@IsTest
private class OrderTriggerHandlerTest {

    private static Integer billCounter = 0;

    // =====================================================================
    // Helpers
    // =====================================================================

    private static Account household(String name, Decimal storedSpend) {
        return new Account(Name = name, Last_12M_Spend__c = storedSpend);
    }

    /** A paid order of `amount`, dated `daysAgo` days before now. */
    private static Order purchase(Id accountId, Decimal amount, Integer daysAgo) {
        billCounter++;
        return new Order(
            AccountId = accountId,
            Bill_Amount__c = amount,
            Bill_Number__c = 'BILL-' + String.valueOf(billCounter).leftPad(6, '0'),
            Purchase_Date__c = Datetime.now().addDays(-daysAgo),
            EffectiveDate = Date.today(),
            Status = 'Draft',
            Payment_Status__c = 'paid'
        );
    }

    private static Account reload(Id accountId) {
        return [
            SELECT Last_12M_Spend__c, CLV__c, Customer_Tier__c
            FROM Account
            WHERE Id = :accountId
            WITH SYSTEM_MODE
        ];
    }

    private static Order reloadOrder(Id orderId) {
        return [
            SELECT Payment_Status__c, Net_Amount__c, Loyalty_Processed_At__c
            FROM Order
            WHERE Id = :orderId
            WITH SYSTEM_MODE
        ];
    }

    private static Decimal balanceOf(Id accountId) {
        return [
            SELECT Points_Balance__c FROM Loyalty_Record__c WHERE Account__c = :accountId WITH SYSTEM_MODE
        ].Points_Balance__c;
    }

    // =====================================================================
    // Real-time recalculation on every paid order
    // =====================================================================

    /** The figures and tier move when the bill is saved, without the batch. */
    @IsTest
    static void recalculatesSpendTierAndClvAsSoonAsAPaidOrderLands() {
        Account acct = household('Walk In', null);
        insert acct;

        Test.startTest();
        Order sale = purchase(acct.Id, 30000.00, 0);
        insert as system sale;
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(30000.00, refreshed.Last_12M_Spend__c, 'The bill counts the moment it is saved');
        Assert.areEqual('Platinum', refreshed.Customer_Tier__c, 'The tier follows without waiting for the nightly run');
        Assert.areEqual(30000.00, refreshed.CLV__c, 'CLV counts it too, as the old roll-up did');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'The order is stamped as processed');
        Assert.areEqual(30000.00, reloadOrder(sale.Id).Net_Amount__c, 'Net Amount stamped before the save');
    }

    /** A bill that sits outside the window adds to CLV but not to the figure. */
    @IsTest
    static void aBackDatedOrderOutsideTheWindowDoesNotCount() {
        Account acct = household('Old Import', null);
        insert acct;
        insert as system purchase(acct.Id, 5000.00, 30);

        Test.startTest();
        insert as system purchase(acct.Id, 200000.00, 400);
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(5000.00, refreshed.Last_12M_Spend__c, 'Only billing inside the 365 day window counts');
        Assert.areEqual('Silver', refreshed.Customer_Tier__c, 'The old bill does not lift the tier');
        Assert.areEqual(205000.00, refreshed.CLV__c, 'Lifetime CLV still counts every purchase');
    }

    /** A return reduces the figure straight away. */
    @IsTest
    static void aReturnReducesTheFigureStraightAway() {
        Account acct = household('Returned Goods', null);
        insert acct;
        insert as system purchase(acct.Id, 30000.00, 20);

        Test.startTest();
        insert as system purchase(acct.Id, -25000.00, 0);
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(5000.00, refreshed.Last_12M_Spend__c, 'The return is netted off');
        Assert.areEqual('Silver', refreshed.Customer_Tier__c, 'The tier follows the net figure');
    }

    /**
     * The bill that crosses a slab still earns at the tier held before it;
     * only the next bill earns at the new tier.
     *
     * 7,000 at Silver 2%  = 140 points, spend 7,000 (Silver)
     * 1,000 at Silver 2%  =  20 points, spend 8,000 (Gold)
     * 1,000 at Gold 4%    =  40 points, spend 9,000 (Gold)
     */
    @IsTest
    static void theNextOrderEarnsAtTheNewTier() {
        Account acct = household('Moving Up', null);
        insert acct;

        Test.startTest();
        insert as system purchase(acct.Id, 7000.00, 0);
        Assert.areEqual('Silver', reload(acct.Id).Customer_Tier__c, '7,000 is Silver');

        insert as system purchase(acct.Id, 1000.00, 0);
        Assert.areEqual('Gold', reload(acct.Id).Customer_Tier__c, '8,000 crosses into Gold');

        insert as system purchase(acct.Id, 1000.00, 0);
        Test.stopTest();

        Assert.areEqual(9000.00, reload(acct.Id).Last_12M_Spend__c, 'All three bills count');
        Assert.areEqual(200, balanceOf(acct.Id), '140 + 20 at Silver, then 40 at Gold');
    }

    /** A full trigger chunk of households is recalculated in one go. */
    @IsTest
    static void recalculatesEveryHouseholdInABulkInsert() {
        List<Account> households = new List<Account>();
        for (Integer i = 0; i < 200; i++) {
            households.add(household('Bulk Bill ' + i, null));
        }
        insert households;

        List<Order> purchases = new List<Order>();
        for (Account acct : households) {
            purchases.add(purchase(acct.Id, 10000.00, 0));
        }

        Test.startTest();
        insert as system purchases;
        Test.stopTest();

        Assert.areEqual(
            200,
            [
                SELECT COUNT()
                FROM Account
                WHERE Id IN :households
                  AND Last_12M_Spend__c = 10000
                  AND Customer_Tier__c = 'Gold'
            ],
            'Every household in the insert should be recalculated'
        );
    }

    // =====================================================================
    // The paid transition: one Order earns exactly once
    // =====================================================================

    /** A partly paid order is not a bill yet; it earns the moment it becomes paid. */
    @IsTest
    static void aPartlyPaidOrderEarnsOnlyWhenFullyPaid() {
        Account acct = household('Advance Payer', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        sale.Payment_Status__c = 'partially_paid';
        insert as system sale;

        Assert.isNull(reload(acct.Id).Last_12M_Spend__c, 'Not yet a sale: no spend');
        Assert.isNull(reloadOrder(sale.Id).Net_Amount__c, 'No Net Amount before it is paid');
        Assert.isNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'Not processed');
        Assert.areEqual(
            0,
            [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE],
            'No points yet'
        );

        Test.startTest();
        sale.Payment_Status__c = 'paid';
        update as system sale;
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(10000.00, refreshed.Last_12M_Spend__c, 'Counted the moment it is paid');
        Assert.areEqual(10000.00, refreshed.CLV__c, 'In CLV too');
        Assert.areEqual(200, balanceOf(acct.Id), '10,000 at Silver 2% is 200 points');
        Assert.areEqual(10000.00, reloadOrder(sale.Id).Net_Amount__c, 'Net Amount stamped on the paid save');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'Stamped as processed');
    }

    /** A paid order saved again (activation, fulfilment, Shopify re-send) earns nothing twice. */
    @IsTest
    static void aProcessedOrderNeverEarnsAgain() {
        Account acct = household('Sent Twice', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        insert as system sale;
        Assert.areEqual(200, balanceOf(acct.Id), 'Earned once on insert');

        Test.startTest();
        sale.Fulfillment_Status__c = 'fulfilled';
        update as system sale;
        sale.Description = 'Edited again';
        update as system sale;
        Test.stopTest();

        Assert.areEqual(200, balanceOf(acct.Id), 'Still the one earning');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE],
            'One Earn lot, not two'
        );
        Assert.areEqual(10000.00, reload(acct.Id).Last_12M_Spend__c, 'The figure holds');
    }

    /** An order arriving with the stamp already set (a migration, a replay) is left alone. */
    @IsTest
    static void anOrderInsertedAlreadyStampedEarnsNothing() {
        Account acct = household('Migrated', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        sale.Loyalty_Processed_At__c = Datetime.now().addDays(-1);

        Test.startTest();
        insert as system sale;
        Test.stopTest();

        Assert.areEqual(
            0,
            [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE],
            'Its points were handled wherever it came from'
        );
        Assert.isNull(reload(acct.Id).Last_12M_Spend__c, 'The figures are left to the nightly batch');
    }

    /** An unpaid order passes through untouched: no figures, no defaults, no stamp. */
    @IsTest
    static void anUnpaidOrderIsUntouched() {
        Account acct = household('Just Browsing', null);
        insert acct;
        Order draft = purchase(acct.Id, 10000.00, 0);
        draft.Payment_Status__c = null;

        Test.startTest();
        insert as system draft;
        Test.stopTest();

        Order saved = [
            SELECT Net_Amount__c, Points_Redeemed__c, Loyalty_Processed_At__c
            FROM Order WHERE Id = :draft.Id WITH SYSTEM_MODE
        ];
        Assert.isNull(saved.Net_Amount__c, 'No Net Amount');
        Assert.isNull(saved.Points_Redeemed__c, 'Points not defaulted: the bill checks run only when it is paid');
        Assert.isNull(saved.Loyalty_Processed_At__c, 'Not processed');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'No points');
    }

    /** Becoming paid runs the same figure checks a bill had on insert. */
    @IsTest
    static void becomingPaidChecksTheFigures() {
        Account acct = household('Optimist', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        sale.Payment_Status__c = 'pending';
        sale.Points_Redeemed__c = 150;
        insert as system sale;

        Test.startTest();
        sale.Payment_Status__c = 'paid';
        Database.SaveResult result = Database.update(sale, false, AccessLevel.SYSTEM_MODE);
        Test.stopTest();

        Assert.isFalse(result.isSuccess(), 'The customer holds no points');
        Assert.isTrue(
            result.getErrors()[0].getMessage().contains('is more than the points this customer can use'),
            result.getErrors()[0].getMessage()
        );
        Assert.areEqual('pending', reloadOrder(sale.Id).Payment_Status__c, 'The update is refused');
        Assert.isNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'Not processed');
    }

    // =====================================================================
    // The same rules for every source
    // =====================================================================

    /** The same bill gives the same Net Amount, points and spend whichever channel it comes from. */
    @IsTest
    static void everyChannelIsTreatedTheSame() {
        List<String> channels = new List<String>{ 'Store', 'POS', 'Shopify', null };
        List<Account> accounts = new List<Account>();
        for (Integer i = 0; i < channels.size(); i++) {
            accounts.add(household('Channel ' + i, null));
        }
        insert accounts;
        List<Order> sales = new List<Order>();
        for (Integer i = 0; i < channels.size(); i++) {
            Order sale = purchase(accounts[i].Id, 10000.00, 1);
            sale.Channel__c = channels[i];
            sales.add(sale);
        }

        Test.startTest();
        insert as system sales;
        Test.stopTest();

        for (Integer i = 0; i < channels.size(); i++) {
            Assert.areEqual(10000.00, reloadOrder(sales[i].Id).Net_Amount__c, 'Net Amount, ' + channels[i]);
            Assert.areEqual(
                200,
                [SELECT Points_Balance__c FROM Loyalty_Record__c WHERE Account__c = :accounts[i].Id WITH SYSTEM_MODE].Points_Balance__c,
                'Silver 2%, ' + channels[i]
            );
            Assert.areEqual(
                10000.00,
                [SELECT Last_12M_Spend__c FROM Account WHERE Id = :accounts[i].Id WITH SYSTEM_MODE].Last_12M_Spend__c,
                'Spend, ' + channels[i]
            );
        }
    }

    /** A paid order without a Bill Amount would never earn, so it is refused - created paid, or marked paid later. */
    @IsTest
    static void aPaidOrderNeedsABillAmount() {
        Account acct = household('No Amount', null);
        insert acct;
        Order createdPaid = purchase(acct.Id, null, 0);
        Order paidLater = purchase(acct.Id, null, 0);
        paidLater.Payment_Status__c = 'pending';

        Test.startTest();
        Database.SaveResult onInsert = Database.insert(createdPaid, false, AccessLevel.SYSTEM_MODE);
        insert as system paidLater;
        paidLater.Payment_Status__c = 'paid';
        Database.SaveResult onUpdate = Database.update(paidLater, false, AccessLevel.SYSTEM_MODE);
        paidLater.Bill_Amount__c = 10000;
        update as system paidLater;
        Test.stopTest();

        Assert.areEqual(OrderTriggerHandler.BILL_AMOUNT_REQUIRED, onInsert.getErrors()[0].getMessage());
        Assert.areEqual(OrderTriggerHandler.BILL_AMOUNT_REQUIRED, onUpdate.getErrors()[0].getMessage());
        Assert.areEqual(
            200,
            [SELECT Points_Balance__c FROM Loyalty_Record__c WHERE Account__c = :acct.Id WITH SYSTEM_MODE].Points_Balance__c,
            'Earns once the amount is entered'
        );
    }

    /** A paid order without a Purchase Date was bought today, so it counts in Last 12 Month Spend. */
    @IsTest
    static void aMissingPurchaseDateIsToday() {
        Account acct = household('No Date', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        sale.Purchase_Date__c = null;

        Test.startTest();
        insert as system sale;
        Test.stopTest();

        Datetime saved = [SELECT Purchase_Date__c FROM Order WHERE Id = :sale.Id WITH SYSTEM_MODE].Purchase_Date__c;
        Assert.areEqual(Date.today(), saved.date(), 'Today');
        Assert.areEqual(
            10000.00,
            [SELECT Last_12M_Spend__c FROM Account WHERE Id = :acct.Id WITH SYSTEM_MODE].Last_12M_Spend__c,
            'Counted'
        );
    }

    /** A paid order without a customer has nobody to earn the points. */
    @IsTest
    static void aPaidOrderNeedsACustomer() {
        Test.startTest();
        Database.SaveResult result = Database.insert(purchase(null, 10000.00, 0), false, AccessLevel.SYSTEM_MODE);
        Test.stopTest();

        Assert.isFalse(result.isSuccess(), 'Refused');
    }

    // =====================================================================
    // Edits, deletes and undeletes move the figures at once (like the roll-up)
    // =====================================================================

    /** A hand edit of a paid order's amounts moves spend and CLV in the same save; the points stay. */
    @IsTest
    static void anEditedPaidOrderMovesTheFiguresAtOnce() {
        Account acct = household('Corrected Bill', null);
        insert acct;
        Order sale = purchase(acct.Id, 30000.00, 0);
        insert as system sale;
        Assert.areEqual(600, balanceOf(acct.Id), '30,000 at Silver 2%');

        Test.startTest();
        sale.Bill_Amount__c = 20000.00;
        sale.Net_Amount__c = 20000.00;
        update as system sale;
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(20000.00, refreshed.Last_12M_Spend__c, 'Spend follows the edit at once');
        Assert.areEqual(20000.00, refreshed.CLV__c, 'CLV follows the edit at once');
        Assert.areEqual('Gold', refreshed.Customer_Tier__c, 'The tier moves with it');
        Assert.areEqual(600, balanceOf(acct.Id), 'The points are never recalculated (S11)');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE],
            'Still the one earning'
        );
    }

    /** Payment status edited away from paid: the sale comes off the figures; back to paid, it returns - earning only once. */
    @IsTest
    static void aPaymentEditDropsTheFiguresButKeepsThePoints() {
        Account acct = household('Refund Prep', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        insert as system sale;
        Assert.areEqual(10000.00, reload(acct.Id).Last_12M_Spend__c, 'Counted while paid');

        Test.startTest();
        sale.Payment_Status__c = 'pending';
        update as system sale;
        Assert.areEqual(0.00, reload(acct.Id).Last_12M_Spend__c, 'Off the spend at once');
        Assert.areEqual(0.00, reload(acct.Id).CLV__c, 'Off the CLV at once');
        Assert.areEqual(200, balanceOf(acct.Id), 'The points stay (refunds are a later phase)');

        sale.Payment_Status__c = 'paid';
        update as system sale;
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(10000.00, refreshed.Last_12M_Spend__c, 'Back on the figures');
        Assert.areEqual(10000.00, refreshed.CLV__c, 'Back on CLV');
        Assert.areEqual(200, balanceOf(acct.Id), 'The stamp stops a second earning');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE],
            'One earning, however often the status flaps'
        );
    }

    /** A deleted sale comes off the figures at once; undeleted, it counts again - without earning again. */
    @IsTest
    static void aDeletedPaidOrderDropsTheFiguresAndAnUndeleteRestoresThem() {
        Account acct = household('Deleted Bill', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        insert as system sale;
        Assert.areEqual(10000.00, reload(acct.Id).Last_12M_Spend__c);

        Test.startTest();
        delete sale;
        Assert.areEqual(0.00, reload(acct.Id).Last_12M_Spend__c, 'Off the spend the moment it is deleted');
        Assert.areEqual(0.00, reload(acct.Id).CLV__c, 'Off the CLV too');
        Assert.areEqual(200, balanceOf(acct.Id), 'The ledger survives the delete');

        undelete sale;
        Test.stopTest();

        Account refreshed = reload(acct.Id);
        Assert.areEqual(10000.00, refreshed.Last_12M_Spend__c, 'Counts again the moment it is restored');
        Assert.areEqual(10000.00, refreshed.CLV__c, 'CLV too');
        Assert.areEqual(200, balanceOf(acct.Id), 'And it earns nothing a second time');
        Assert.areEqual(
            1,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE],
            'One earning across delete and undelete'
        );
    }

    /** Moving a sale to another household recalculates both households at once (an Account merge arrives the same way). */
    @IsTest
    static void aReparentedOrderMovesBothHouseholds() {
        Account first = household('First Household', null);
        Account second = household('Second Household', null);
        insert new List<Account>{ first, second };
        Order sale = purchase(first.Id, 10000.00, 0);
        insert as system sale;
        Assert.areEqual(10000.00, reload(first.Id).Last_12M_Spend__c);

        Test.startTest();
        sale.AccountId = second.Id;
        update as system sale;
        Test.stopTest();

        Assert.areEqual(0.00, reload(first.Id).Last_12M_Spend__c, 'Off the old household');
        Assert.areEqual(0.00, reload(first.Id).CLV__c);
        Assert.areEqual(10000.00, reload(second.Id).Last_12M_Spend__c, 'Onto the new household');
        Assert.areEqual(10000.00, reload(second.Id).CLV__c);
    }

    /** Deleting an order that never was a sale changes nothing. */
    @IsTest
    static void deletingAnUnpaidOrderChangesNothing() {
        Account acct = household('Steady', null);
        insert acct;
        insert as system purchase(acct.Id, 10000.00, 0);
        Order browse = purchase(acct.Id, 99999.00, 0);
        browse.Payment_Status__c = null;
        insert as system browse;

        Test.startTest();
        delete browse;
        Test.stopTest();

        Assert.areEqual(10000.00, reload(acct.Id).Last_12M_Spend__c, 'Only the sale ever counted');
        Assert.areEqual(10000.00, reload(acct.Id).CLV__c);
    }
    // =====================================================================
    // Order Status follows Payment Status
    // =====================================================================

    /** A Draft order of `amount` with one Order Product, at the payment status given. */
    private static Order draftWithProduct(Id accountId, Decimal amount, String paymentStatus) {
        update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
        Product2 item = new Product2(Name = 'Ring', IsActive = true);
        insert as system item;
        PricebookEntry price = new PricebookEntry(
            Pricebook2Id = Test.getStandardPricebookId(), Product2Id = item.Id, UnitPrice = amount, IsActive = true
        );
        insert as system price;

        Order sale = purchase(accountId, amount, 0);
        sale.Payment_Status__c = paymentStatus;
        sale.Pricebook2Id = Test.getStandardPricebookId();
        insert as system sale;
        insert as system new OrderItem(OrderId = sale.Id, PricebookEntryId = price.Id, Quantity = 1, UnitPrice = amount);
        return sale;
    }

    private static String statusOf(Id orderId) {
        return [SELECT Status FROM Order WHERE Id = :orderId WITH SYSTEM_MODE].Status;
    }

    /** A Draft order marked paid by hand is Activated in the same save, and earns. */
    @IsTest
    static void aDraftOrderMarkedPaidIsActivated() {
        Account acct = household('Paid Later', null);
        insert acct;
        Order sale = draftWithProduct(acct.Id, 10000.00, 'pending');

        Test.startTest();
        update as system new Order(Id = sale.Id, Payment_Status__c = 'paid');
        Test.stopTest();

        Assert.areEqual('Activated', statusOf(sale.Id), 'Paid means a completed sale');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'It earned on the same save');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE]);
    }

    /** A Draft order without products marked paid stays in Draft: the platform cannot activate it. */
    @IsTest
    static void aDraftOrderWithoutProductsMarkedPaidStaysInDraft() {
        Account acct = household('No Lines', null);
        insert acct;
        Order sale = purchase(acct.Id, 10000.00, 0);
        sale.Payment_Status__c = 'pending';
        insert as system sale;

        Test.startTest();
        update as system new Order(Id = sale.Id, Payment_Status__c = 'paid');
        Test.stopTest();

        Assert.areEqual('Draft', statusOf(sale.Id), 'Nothing to activate');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'It still earns, as before');
    }

    /** An order that is not paid cannot be Activated by hand (validation rule Activate_Only_When_Paid). */
    @IsTest
    static void anOrderCannotBeActivatedUnlessPaid() {
        Account acct = household('Too Early', null);
        insert acct;
        Order sale = draftWithProduct(acct.Id, 10000.00, 'pending');

        Test.startTest();
        Database.SaveResult result = Database.update(new Order(Id = sale.Id, Status = 'Activated'), false, AccessLevel.SYSTEM_MODE);
        Test.stopTest();

        Assert.isFalse(result.isSuccess(), 'Refused');
        Assert.isTrue(result.getErrors()[0].getMessage().contains('only when its Payment Status is paid'), result.getErrors()[0].getMessage());
        Assert.areEqual('Draft', statusOf(sale.Id));
        Assert.isNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'Nothing earned');
    }

    /** An order already processed as paid may be activated again whatever its payment status now (the sync steps back to change lines). */
    @IsTest
    static void aProcessedOrderCanBeActivatedAgain() {
        Account acct = household('Changed Lines', null);
        insert acct;
        Order sale = draftWithProduct(acct.Id, 10000.00, 'paid');
        update as system new Order(Id = sale.Id, Status = 'Activated');
        update as system new Order(Id = sale.Id, Payment_Status__c = 'partially_refunded');

        Test.startTest();
        update as system new Order(Id = sale.Id, Status = 'Draft');
        update as system new Order(Id = sale.Id, Status = 'Activated');
        Test.stopTest();

        Assert.areEqual('Activated', statusOf(sale.Id), 'Re-activated');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Transaction_Type__c = 'Earn' WITH SYSTEM_MODE], 'Earned once');
    }
}
