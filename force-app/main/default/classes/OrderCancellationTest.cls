/**
 * Tests for the cancellation period and a cancelled Order (A26, A35).
 *
 *   - points earned on a paid order are held as Pending for the
 *     cancellation period: not in the balance, not spendable;
 *   - after the period they are released into the balance (the flow
 *     "Loyalty Transaction: Release Pending Points" calls the Allot Loyalty
 *     Points action with the row to release);
 *   - an order cancelled inside the period only has its Pending row
 *     cancelled: nothing was ever in the balance;
 *   - an order cancelled after the period keeps its released points;
 *   - the points it redeemed are given back as a Restored lot (365 days);
 *   - the gift voucher it redeemed is Active again (Expired when past its
 *     date);
 *   - Last 12 Month Spend, CLV and the tier leave it out;
 *   - a cancelled Order is final and never earns;
 *   - a full refund (Payment Status refunded) is handled the same way
 *     (A33); a part refund is not.
 *
 * Earning rates come from the org's Loyalty Settings: Silver 2%, Gold 4%.
 * Spend of 7,500 and above is Gold. The cancellation period is set by each
 * test (hold()); a test that does not set it earns at once.
 *
 * Everything runs in system mode: the new Order fields carry no field-level
 * security while they arrive by metadata deploy.
 */
@IsTest
private class OrderCancellationTest {

    private static Integer billCounter = 0;
    private static Id priceEntryId;

    // =====================================================================
    // Helpers
    // =====================================================================

    private static Account household(String name) {
        Account record = new Account(Name = name);
        insert record;
        return record;
    }

    /** The Standard Price Book entry every Order Product here uses. */
    private static Id priceEntry() {
        if (priceEntryId == null) {
            update new Pricebook2(Id = Test.getStandardPricebookId(), IsActive = true);
            Product2 ring = new Product2(Name = 'Gold Ring', IsActive = true);
            insert ring;
            PricebookEntry entry = new PricebookEntry(
                Pricebook2Id = Test.getStandardPricebookId(), Product2Id = ring.Id, UnitPrice = 1000, IsActive = true
            );
            insert entry;
            priceEntryId = entry.Id;
        }
        return priceEntryId;
    }

    /** An unsaved paid bill of `amount`, dated `daysAgo` days back, redeeming `points`. */
    private static Order bill(Id accountId, Decimal amount, Integer daysAgo, Integer points) {
        billCounter++;
        return new Order(
            AccountId = accountId,
            Bill_Amount__c = amount,
            Bill_Number__c = 'CXL-' + String.valueOf(billCounter).leftPad(6, '0'),
            Purchase_Date__c = Datetime.now().addDays(-daysAgo),
            EffectiveDate = Date.today().addDays(-daysAgo),
            Status = 'Draft',
            Payment_Status__c = 'paid',
            Points_Redeemed__c = points,
            Pricebook2Id = Test.getStandardPricebookId()
        );
    }

    /** Saves the bill (it earns on this save), puts one product on it and activates it, as every channel does. */
    private static Order sell(Order record) {
        priceEntry();
        insert as system record;
        insert as system new OrderItem(OrderId = record.Id, PricebookEntryId = priceEntry(), Quantity = 1, UnitPrice = 1000);
        update as system new Order(Id = record.Id, Status = 'Activated');
        return record;
    }

    /** The bill redeems a 1,000 fixed-price voucher at the POS. */
    private static Order withVoucher(Order record, String code) {
        record.Voucher_Code__c = code;
        record.Voucher_Offer_Type__c = 'Fixed Price';
        record.Voucher_Face_Value__c = 1000;
        record.Voucher_Discount__c = 1000;
        record.Voucher_Redemption_Channel__c = 'POS';
        return record;
    }

    /** Points earned from here on are held for 7 days, as in the org. */
    private static void hold() {
        LoyaltyEngine.cancellationPeriodForTest = 7;
    }

    /** What the flow does when the period of the order's Pending row has passed. */
    private static void release(Id orderId) {
        List<LoyaltyEngine.AllotRequest> requests = new List<LoyaltyEngine.AllotRequest>();
        for (Loyalty_Transaction__c row : [
            SELECT Id FROM Loyalty_Transaction__c WHERE Order__c = :orderId AND Transaction_Type__c = 'Earn' WITH SYSTEM_MODE
        ]) {
            LoyaltyEngine.AllotRequest request = new LoyaltyEngine.AllotRequest();
            request.releaseLedgerId = row.Id;
            requests.add(request);
        }
        for (LoyaltyEngine.AllotResult result : LoyaltyEngine.allotBonusPoints(requests)) {
            Assert.isTrue(result.isSuccess, 'Release refused: ' + result.errorMessage);
        }
    }

    private static void cancel(Id orderId) {
        update as system new Order(Id = orderId, Status = 'Cancelled');
    }

    private static Order reloadOrder(Id orderId) {
        return [
            SELECT Status, Payment_Status__c, Cancelled_At__c, Loyalty_Processed_At__c, Loyalty_Reversed_At__c
            FROM Order WHERE Id = :orderId WITH SYSTEM_MODE
        ];
    }

    private static Loyalty_Record__c loyaltyOf(Id accountId) {
        return [
            SELECT Points_Balance__c, Pending_Points__c, Total_Points_Earned__c, Total_Points_Redeemed__c,
                   Total_Points_Expired__c, Last_Transaction_Date__c
            FROM Loyalty_Record__c WHERE Account__c = :accountId WITH SYSTEM_MODE
        ];
    }

    private static Account figuresOf(Id accountId) {
        return [SELECT Last_12M_Spend__c, CLV__c, Customer_Tier__c FROM Account WHERE Id = :accountId WITH SYSTEM_MODE];
    }

    private static Loyalty_Transaction__c ledgerRow(Id orderId, String type) {
        return [
            SELECT Status__c, Points_Earned__c, Remaining_Points__c, Credit_Date__c, Expiry_Date__c, Reason__c, Source__c
            FROM Loyalty_Transaction__c
            WHERE Order__c = :orderId AND Transaction_Type__c = :type
            WITH SYSTEM_MODE
        ];
    }

    // =====================================================================
    // The bill changes after it was paid: every figure follows
    // =====================================================================

    private static Order amountsOf(Id orderId) {
        return [
            SELECT Bill_Amount__c, Net_Amount__c, Points_Redeemed__c, Voucher_Discount__c, Voucher_Code__c
            FROM Order WHERE Id = :orderId WITH SYSTEM_MODE
        ];
    }

    private static void assertRefused(Order changes, String expected) {
        Database.SaveResult result = Database.update(changes, false, AccessLevel.SYSTEM_MODE);
        Assert.isFalse(result.isSuccess(), 'Refused: ' + expected);
        Assert.isTrue(result.getErrors()[0].getMessage().contains(expected), result.getErrors()[0].getMessage());
    }

    /** Net Amount, CLV, Spend and the Pending points follow the bill, up and down; the rate stays the one earned under. */
    @IsTest
    static void aChangedBillMovesEveryFigureAndThePendingPoints() {
        hold();
        Account acct = household('Repriced Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        Date releaseDay = ledgerRow(sale.Id, 'Earn').Credit_Date__c;

        Test.startTest();
        update as system new Order(Id = sale.Id, Bill_Amount__c = 20000);

        Assert.areEqual(20000, amountsOf(sale.Id).Net_Amount__c, 'Net Amount follows the bill');
        Assert.areEqual(20000, figuresOf(acct.Id).CLV__c, 'CLV follows');
        Assert.areEqual(20000, figuresOf(acct.Id).Last_12M_Spend__c, 'Spend follows');
        Assert.areEqual(400, ledgerRow(sale.Id, 'Earn').Points_Earned__c, '20,000 at the Silver 2% it was earned under');
        Assert.areEqual(400, loyaltyOf(acct.Id).Pending_Points__c);

        update as system new Order(Id = sale.Id, Bill_Amount__c = 5000);
        Test.stopTest();

        Assert.areEqual(5000, amountsOf(sale.Id).Net_Amount__c);
        Assert.areEqual(5000, figuresOf(acct.Id).CLV__c);
        Assert.areEqual(5000, figuresOf(acct.Id).Last_12M_Spend__c);
        Loyalty_Transaction__c held = ledgerRow(sale.Id, 'Earn');
        Assert.areEqual('Pending', held.Status__c);
        Assert.areEqual(100, held.Points_Earned__c);
        Assert.areEqual(100, held.Remaining_Points__c);
        Assert.areEqual(releaseDay, held.Credit_Date__c, 'Still released on the same day');

        release(sale.Id);
        Assert.areEqual(100, loyaltyOf(acct.Id).Points_Balance__c, 'The points of the final bill are released');
    }

    /** Points already released stay with the customer; the money figures still follow. */
    @IsTest
    static void aChangedBillLeavesReleasedPointsAlone() {
        hold();
        Account acct = household('Released Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        release(sale.Id);

        Test.startTest();
        update as system new Order(Id = sale.Id, Bill_Amount__c = 20000);
        Test.stopTest();

        Assert.areEqual(200, ledgerRow(sale.Id, 'Earn').Points_Earned__c, 'Not recalculated');
        Assert.areEqual(200, loyaltyOf(acct.Id).Points_Balance__c);
        Assert.areEqual(20000, amountsOf(sale.Id).Net_Amount__c);
        Assert.areEqual(20000, figuresOf(acct.Id).CLV__c);
    }

    /** A discount comes off the bill: Net Amount, CLV, Spend and points count only what was paid, also when it changes later. */
    @IsTest
    static void aDiscountComesOffNetAmountAndEveryFigure() {
        hold();
        Account acct = household('Discount Family');
        Order record = bill(acct.Id, 10500, 1, 0);
        record.Total_Discounts__c = 500;
        Order sale = sell(record);
        Assert.areEqual(10500, amountsOf(sale.Id).Bill_Amount__c, 'The bill keeps the full price');
        Assert.areEqual(10000, amountsOf(sale.Id).Net_Amount__c, '10,500 less 500');
        Assert.areEqual(10000, figuresOf(acct.Id).CLV__c);
        Assert.areEqual(10000, figuresOf(acct.Id).Last_12M_Spend__c);
        Assert.areEqual(200, ledgerRow(sale.Id, 'Earn').Points_Earned__c, '10,000 at Silver 2%');

        Test.startTest();
        update as system new Order(Id = sale.Id, Total_Discounts__c = 5500);
        new ShreeHariTrailingSpendBatch().execute(null, [SELECT Id, Last_12M_Spend__c FROM Account WHERE Id = :acct.Id]);
        Test.stopTest();

        Assert.areEqual(5000, amountsOf(sale.Id).Net_Amount__c, 'A changed discount moves Net Amount');
        Assert.areEqual(5000, figuresOf(acct.Id).CLV__c);
        Assert.areEqual(5000, figuresOf(acct.Id).Last_12M_Spend__c, 'Trigger and nightly batch agree');
        Assert.areEqual(100, ledgerRow(sale.Id, 'Earn').Points_Earned__c);
    }

    /** The correction of older orders: the discount is added to the bill and nothing the customer paid or earned moves. */
    @IsTest
    static void addingTheDiscountBackToTheBillMovesNothingElse() {
        hold();
        Account acct = household('Corrected Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));

        Test.startTest();
        update as system new Order(Id = sale.Id, Bill_Amount__c = 10500, Total_Discounts__c = 500);
        Test.stopTest();

        Assert.areEqual(10500, amountsOf(sale.Id).Bill_Amount__c);
        Assert.areEqual(10000, amountsOf(sale.Id).Net_Amount__c);
        Assert.areEqual(10000, figuresOf(acct.Id).CLV__c);
        Assert.areEqual(10000, figuresOf(acct.Id).Last_12M_Spend__c);
        Assert.areEqual(200, ledgerRow(sale.Id, 'Earn').Points_Earned__c);
    }

    /** A Net Amount typed in by hand is put right on the same save. */
    @IsTest
    static void aNetAmountTypedInIsPutRight() {
        Account acct = household('Typed Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));

        Test.startTest();
        update as system new Order(Id = sale.Id, Net_Amount__c = 1);
        Test.stopTest();

        Assert.areEqual(10000, amountsOf(sale.Id).Net_Amount__c);
        Assert.areEqual(10000, figuresOf(acct.Id).CLV__c);
    }

    /** Spend and CLV count what was paid after the voucher; the nightly batch agrees. The redemption is locked. */
    @IsTest
    static void aRedemptionIsLockedOncePaidAndSpendIsWhatWasPaid() {
        Account acct = household('Locked Family');
        insert as system new Gift_Voucher__c(
            Account__c = acct.Id, Voucher_Code__c = 'GV-LOCK', Offer_Type__c = 'Fixed Price',
            Face_Value__c = 1000, Status__c = 'Active', Expiry_Date__c = Date.today().addDays(30)
        );
        Order sale = sell(withVoucher(bill(acct.Id, 10000, 1, 0), 'GV-LOCK'));
        Assert.areEqual(9000, figuresOf(acct.Id).Last_12M_Spend__c, '10,000 less the 1,000 voucher');
        Assert.areEqual(9000, figuresOf(acct.Id).CLV__c);

        Test.startTest();
        assertRefused(new Order(Id = sale.Id, Points_Redeemed__c = 50), GiftVoucherRedemption.REDEMPTION_LOCKED);
        assertRefused(new Order(Id = sale.Id, Voucher_Discount__c = 500), GiftVoucherRedemption.REDEMPTION_LOCKED);
        assertRefused(new Order(Id = sale.Id, Voucher_Code__c = null), GiftVoucherRedemption.REDEMPTION_LOCKED);
        assertRefused(new Order(Id = sale.Id, Bill_Amount__c = 900), 'is less than the voucher discount and points already redeemed');
        update as system new Order(Id = sale.Id, Bill_Amount__c = 12000);
        new ShreeHariTrailingSpendBatch().execute(null, [SELECT Id, Last_12M_Spend__c FROM Account WHERE Id = :acct.Id]);
        Test.stopTest();

        Assert.areEqual(11000, amountsOf(sale.Id).Net_Amount__c, '12,000 less the voucher');
        Assert.areEqual(11000, figuresOf(acct.Id).Last_12M_Spend__c, 'Trigger and nightly batch agree');
        Assert.areEqual(11000, figuresOf(acct.Id).CLV__c);
    }

    // =====================================================================
    // The cancellation period (A35)
    // =====================================================================

    /** 10,000 at Silver 2% earns 200 points - held: Pending, out of the balance, dated for the day the period ends. */
    @IsTest
    static void pointsEarnedAreHeldForTheCancellationPeriod() {
        hold();
        Account acct = household('Held Family');

        Test.startTest();
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        Test.stopTest();

        Loyalty_Transaction__c held = ledgerRow(sale.Id, 'Earn');
        Assert.areEqual('Pending', held.Status__c);
        Assert.areEqual(200, held.Points_Earned__c);
        Assert.areEqual(200, held.Remaining_Points__c);
        Assert.areEqual(Date.today().addDays(7), held.Credit_Date__c, 'The day the period ends');

        Loyalty_Record__c loyalty = loyaltyOf(acct.Id);
        Assert.areEqual(0, loyalty.Points_Balance__c, 'Not in the balance yet');
        Assert.areEqual(200, loyalty.Pending_Points__c, 'Shown as pending');
        Assert.areEqual(0, loyalty.Total_Points_Earned__c);
        Assert.isNull(loyalty.Last_Transaction_Date__c, 'Nothing earned yet');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Processed_At__c, 'The bill itself is processed');

        Account figures = figuresOf(acct.Id);
        Assert.areEqual(10000, figures.Last_12M_Spend__c, 'Spend counts at once');
        Assert.areEqual('Gold', figures.Customer_Tier__c, 'And so does the tier');
    }

    /** After the period the flow releases the row: an Active lot from today, in the balance. A second call changes nothing. */
    @IsTest
    static void heldPointsAreReleasedAfterThePeriod() {
        hold();
        Account acct = household('Release Family');
        Order sale = sell(bill(acct.Id, 10000, 3, 0));

        Test.startTest();
        release(sale.Id);
        release(sale.Id);
        Test.stopTest();

        Loyalty_Transaction__c lot = ledgerRow(sale.Id, 'Earn');
        Assert.areEqual('Active', lot.Status__c);
        Assert.areEqual(200, lot.Remaining_Points__c);
        Assert.areEqual(Date.today(), lot.Credit_Date__c, 'Credited on the release date');
        Assert.areEqual(Date.today().addDays(365), lot.Expiry_Date__c, '365 days from the release');

        Loyalty_Record__c loyalty = loyaltyOf(acct.Id);
        Assert.areEqual(200, loyalty.Points_Balance__c, 'Released once');
        Assert.areEqual(200, loyalty.Total_Points_Earned__c);
        Assert.isTrue(loyalty.Pending_Points__c == null || loyalty.Pending_Points__c == 0, 'Nothing left pending');
        Assert.areEqual(sale.Purchase_Date__c.date(), loyalty.Last_Transaction_Date__c, 'The bill that earned');
    }

    /** Held points cannot pay for another bill. */
    @IsTest
    static void heldPointsCannotBeSpent() {
        hold();
        Account acct = household('No Spend Family');
        sell(bill(acct.Id, 10000, 3, 0));

        Test.startTest();
        try {
            sell(bill(acct.Id, 5000, 1, 100));
            Assert.fail('Pending points must not be redeemable');
        } catch (DmlException e) {
            Assert.isTrue(e.getMessage().contains('is more than the points'), e.getMessage());
        }
        Test.stopTest();

        Assert.areEqual(0, loyaltyOf(acct.Id).Points_Balance__c);
    }

    // =====================================================================
    // Cancelled inside the period
    // =====================================================================

    /**
     * The sale lifted the household to Gold and holds 200 points. Cancelled
     * inside the period, it is as if it never happened: the Pending row is
     * Cancelled, the balance was never touched, and spend, CLV and tier go
     * back. The order keeps its payment status. A late release does nothing.
     */
    @IsTest
    static void aSaleCancelledInsideThePeriodNeverReleasesItsPoints() {
        hold();
        Account acct = household('Cancel Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        Assert.areEqual('Gold', figuresOf(acct.Id).Customer_Tier__c, 'The sale lifted the tier');

        Test.startTest();
        cancel(sale.Id);
        release(sale.Id);
        Test.stopTest();

        Order cancelled = reloadOrder(sale.Id);
        Assert.areEqual('Cancelled', cancelled.Status);
        Assert.areEqual('paid', cancelled.Payment_Status__c, 'The payment status is left as it was');
        Assert.isNotNull(cancelled.Cancelled_At__c, 'Stamped when no time was given');
        Assert.isNotNull(cancelled.Loyalty_Reversed_At__c, 'Reversed once, stamped');

        Loyalty_Transaction__c row = ledgerRow(sale.Id, 'Earn');
        Assert.areEqual('Cancelled', row.Status__c, 'Not released, not Expired');
        Assert.areEqual(0, row.Remaining_Points__c);
        Assert.areEqual(200, row.Points_Earned__c, 'The record of what it would have earned stays');
        Assert.isTrue(row.Reason__c.contains('cancelled within the cancellation period: its 200 points were never released.'), row.Reason__c);

        Loyalty_Record__c loyalty = loyaltyOf(acct.Id);
        Assert.areEqual(0, loyalty.Points_Balance__c);
        Assert.areEqual(0, loyalty.Total_Points_Earned__c);
        Assert.isTrue(loyalty.Pending_Points__c == null || loyalty.Pending_Points__c == 0);
        Assert.isTrue(loyalty.Total_Points_Expired__c == null || loyalty.Total_Points_Expired__c == 0, 'Not counted as expired');
        Assert.isTrue(LoyaltyEngine.pointsKept(new Set<Id>{ sale.Id }).isEmpty(), 'Nothing was kept');

        Account figures = figuresOf(acct.Id);
        Assert.areEqual(0, figures.Last_12M_Spend__c, 'Spend leaves the cancelled order out');
        Assert.areEqual(0, figures.CLV__c, 'CLV too');
        Assert.areEqual('Silver', figures.Customer_Tier__c, 'The tier follows');
    }

    /** The second check: a row still Pending when its order is already Cancelled is not released - it is Cancelled. */
    @IsTest
    static void aPendingRowOfACancelledOrderIsNeverReleased() {
        hold();
        Account acct = household('Second Check Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        cancel(sale.Id);
        // As if the cancellation had not reached the row.
        update as system new Loyalty_Transaction__c(
            Id = [SELECT Id FROM Loyalty_Transaction__c WHERE Order__c = :sale.Id AND Transaction_Type__c = 'Earn' WITH SYSTEM_MODE].Id,
            Status__c = 'Pending', Remaining_Points__c = 200
        );

        Test.startTest();
        release(sale.Id);
        Test.stopTest();

        Assert.areEqual('Cancelled', ledgerRow(sale.Id, 'Earn').Status__c);
        Assert.areEqual(0, loyaltyOf(acct.Id).Points_Balance__c, 'Nothing credited');
    }

    // =====================================================================
    // Cancelled after the period
    // =====================================================================

    /** The points were released before the cancellation: they stay with the customer. Spend and CLV still leave the order out. */
    @IsTest
    static void aSaleCancelledAfterThePeriodKeepsItsPoints() {
        hold();
        Account acct = household('Late Cancel Family');
        Order sale = sell(bill(acct.Id, 10000, 3, 0));
        release(sale.Id);

        Test.startTest();
        cancel(sale.Id);
        Test.stopTest();

        Loyalty_Transaction__c lot = ledgerRow(sale.Id, 'Earn');
        Assert.areEqual('Active', lot.Status__c, 'Left as it was');
        Assert.areEqual(200, lot.Remaining_Points__c);
        Loyalty_Record__c loyalty = loyaltyOf(acct.Id);
        Assert.areEqual(200, loyalty.Points_Balance__c, 'Not rolled back');
        Assert.areEqual(200, loyalty.Total_Points_Earned__c);
        Assert.areEqual(200, LoyaltyEngine.pointsKept(new Set<Id>{ sale.Id }).get(sale.Id), 'Reported as kept');
        Assert.isNotNull(reloadOrder(sale.Id).Loyalty_Reversed_At__c, 'Handled once');

        Account figures = figuresOf(acct.Id);
        Assert.areEqual(0, figures.Last_12M_Spend__c, 'Spend leaves the cancelled order out');
        Assert.areEqual(0, figures.CLV__c);
    }

    // =====================================================================
    // Points the order redeemed
    // =====================================================================

    /**
     * Bill A's 200 points are released. Bill B (5,000, Gold 4%) redeems 100:
     * net 4,900 holds 190. B is cancelled inside its period: its 100 come
     * back as a Restored lot and its 190 are never released. A's lot is not
     * refilled.
     */
    @IsTest
    static void pointsRedeemedOnTheBillAreGivenBack() {
        hold();
        Account acct = household('Restore Family');
        Order first = sell(bill(acct.Id, 10000, 3, 0));
        release(first.Id);
        // Dated today: points released today cannot pay for an earlier bill.
        Order second = sell(bill(acct.Id, 5000, 0, 100));
        Assert.areEqual(100, loyaltyOf(acct.Id).Points_Balance__c, '200 - 100; the 190 are held');
        Assert.areEqual(190, loyaltyOf(acct.Id).Pending_Points__c);

        Test.startTest();
        cancel(second.Id);
        Test.stopTest();

        Loyalty_Transaction__c restored = ledgerRow(second.Id, 'Restored');
        Assert.areEqual('Active', restored.Status__c, 'Spendable');
        Assert.areEqual(100, restored.Points_Earned__c);
        Assert.areEqual(100, restored.Remaining_Points__c);
        Assert.areEqual(Date.today(), restored.Credit_Date__c);
        Assert.areEqual(Date.today().addDays(365), restored.Expiry_Date__c, '365 days from the cancellation');
        Assert.isTrue(restored.Reason__c.startsWith('Points redeemed on cancelled order'), restored.Reason__c);

        Assert.areEqual('Cancelled', ledgerRow(second.Id, 'Earn').Status__c, 'B\'s 190 never released');
        Assert.areEqual(100, ledgerRow(first.Id, 'Earn').Remaining_Points__c, 'A\'s lot is not refilled');

        Loyalty_Record__c loyalty = loyaltyOf(acct.Id);
        Assert.areEqual(200, loyalty.Points_Balance__c, '100 + 100: as if B never happened');
        Assert.areEqual(200, loyalty.Total_Points_Earned__c, 'Only A earned');
        Assert.areEqual(0, loyalty.Total_Points_Redeemed__c, 'The redemption is undone');
        Assert.isTrue(loyalty.Pending_Points__c == null || loyalty.Pending_Points__c == 0);
    }

    /** A Restored lot is a lot like any other: it expires through the existing expiry job. */
    @IsTest
    static void restoredPointsExpireLikeAnyOther() {
        Account acct = household('Expiry Family');
        sell(bill(acct.Id, 10000, 3, 0));
        Order second = sell(bill(acct.Id, 5000, 1, 100));
        cancel(second.Id);

        Test.startTest();
        Database.executeBatch(new LoyaltyPointsExpiryBatch(Date.today().addDays(400)));
        Test.stopTest();

        Assert.areEqual('Expired', ledgerRow(second.Id, 'Restored').Status__c, 'Expired after its 365 days');
        Assert.areEqual(0, loyaltyOf(acct.Id).Points_Balance__c, 'All points past their date');
    }

    // =====================================================================
    // The gift voucher
    // =====================================================================

    /** The voucher a cancelled bill redeemed is Active again - or Expired when past its date. */
    @IsTest
    static void theRedeemedVoucherCanBeUsedAgain() {
        Account acct = household('Voucher Family');
        Gift_Voucher__c stillValid = new Gift_Voucher__c(
            Account__c = acct.Id, Voucher_Code__c = 'CXL-VALID', Offer_Type__c = 'Fixed Price',
            Face_Value__c = 1000, Status__c = 'Active', Expiry_Date__c = Date.today().addDays(30)
        );
        Gift_Voucher__c nowPast = new Gift_Voucher__c(
            Account__c = acct.Id, Voucher_Code__c = 'CXL-PAST', Offer_Type__c = 'Fixed Price',
            Face_Value__c = 1000, Status__c = 'Active', Expiry_Date__c = Date.today().addDays(-1)
        );
        insert as system new List<Gift_Voucher__c>{ stillValid, nowPast };

        Order withValid = withVoucher(bill(acct.Id, 10000, 1, 0), 'CXL-VALID');
        Order withPast = withVoucher(bill(acct.Id, 10000, 3, 0), 'CXL-PAST'); // redeemed before the voucher's date
        sell(withPast);
        sell(withValid);
        Assert.areEqual('Redeemed', [SELECT Status__c FROM Gift_Voucher__c WHERE Id = :stillValid.Id WITH SYSTEM_MODE].Status__c);

        Test.startTest();
        update as system new List<Order>{
            new Order(Id = withValid.Id, Status = 'Cancelled'),
            new Order(Id = withPast.Id, Status = 'Cancelled')
        };
        Test.stopTest();

        Gift_Voucher__c reopened = [
            SELECT Status__c, Redemption_Date__c, Redemption_Channel__c FROM Gift_Voucher__c WHERE Id = :stillValid.Id WITH SYSTEM_MODE
        ];
        Assert.areEqual('Active', reopened.Status__c, 'Usable again');
        Assert.isNull(reopened.Redemption_Date__c, 'Redemption cleared');
        Assert.isNull(reopened.Redemption_Channel__c);
        Assert.areEqual('Expired', [SELECT Status__c FROM Gift_Voucher__c WHERE Id = :nowPast.Id WITH SYSTEM_MODE].Status__c,
            'Past its date: Expired, not Active');
        Assert.areEqual(stillValid.Id, [SELECT Gift_Voucher__c FROM Order WHERE Id = :withValid.Id WITH SYSTEM_MODE].Gift_Voucher__c,
            'The cancelled bill keeps its link as history');
    }

    /**
     * A voucher set back to Active by hand and redeemed again by a second
     * bill is that bill's: cancelling the first bill does not reopen it.
     */
    @IsTest
    static void aVoucherAnotherBillHoldsIsNotReopened() {
        Account acct = household('Reused Voucher Family');
        Gift_Voucher__c voucher = new Gift_Voucher__c(
            Account__c = acct.Id, Voucher_Code__c = 'CXL-REUSED', Offer_Type__c = 'Fixed Price',
            Face_Value__c = 1000, Status__c = 'Active', Expiry_Date__c = Date.today().addDays(30)
        );
        insert as system voucher;
        Order first = sell(withVoucher(bill(acct.Id, 10000, 3, 0), 'CXL-REUSED'));
        update as system new Gift_Voucher__c(Id = voucher.Id, Status__c = 'Active');
        Order second = sell(withVoucher(bill(acct.Id, 10000, 1, 0), 'CXL-REUSED'));

        Test.startTest();
        cancel(first.Id);
        Test.stopTest();

        Assert.areEqual('Redeemed', [SELECT Status__c FROM Gift_Voucher__c WHERE Id = :voucher.Id WITH SYSTEM_MODE].Status__c,
            'The second bill still holds it');
        Assert.isNotNull(reloadOrder(first.Id).Loyalty_Reversed_At__c, 'The first bill is handled all the same');
        Assert.isNull(reloadOrder(second.Id).Loyalty_Reversed_At__c);
    }

    // =====================================================================
    // A full refund (A33)
    // =====================================================================

    /**
     * Payment Status refunded inside the period is handled exactly as a
     * cancellation; the Order keeps its Status, and the ledger says
     * refunded. Bill B redeemed 100 and holds 190.
     */
    @IsTest
    static void aFullRefundIsHandledLikeACancellation() {
        hold();
        Account acct = household('Refund Family');
        Order first = sell(bill(acct.Id, 10000, 3, 0));
        release(first.Id);
        // Dated today: points released today cannot pay for an earlier bill.
        Order second = sell(bill(acct.Id, 5000, 0, 100));

        Test.startTest();
        update as system new Order(Id = second.Id, Payment_Status__c = 'refunded');
        Test.stopTest();

        Order refunded = reloadOrder(second.Id);
        Assert.areEqual('Activated', refunded.Status, 'Refunded, not cancelled');
        Assert.isNull(refunded.Cancelled_At__c);
        Assert.isNotNull(refunded.Loyalty_Reversed_At__c);
        Assert.isTrue(ledgerRow(second.Id, 'Restored').Reason__c.startsWith('Points redeemed on refunded order'),
            ledgerRow(second.Id, 'Restored').Reason__c);
        Loyalty_Transaction__c row = ledgerRow(second.Id, 'Earn');
        Assert.areEqual('Cancelled', row.Status__c);
        Assert.isTrue(row.Reason__c.contains('refunded within the cancellation period: its 190 points were never released.'), row.Reason__c);
        Assert.areEqual(200, loyaltyOf(acct.Id).Points_Balance__c, 'As if B never happened');
        Assert.areEqual(10000, figuresOf(acct.Id).Last_12M_Spend__c, 'Only the first bill is still paid');

        // Cancelled afterwards: nothing more happens.
        cancel(second.Id);
        Assert.areEqual(200, loyaltyOf(acct.Id).Points_Balance__c, 'Handled once only');
        Assert.areEqual(1, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Order__c = :second.Id AND Transaction_Type__c = 'Restored' WITH SYSTEM_MODE]);
    }

    /** A partly refunded order keeps its points. */
    @IsTest
    static void aPartRefundIsNotReversed() {
        Account acct = household('Part Refund Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));

        Test.startTest();
        update as system new Order(Id = sale.Id, Payment_Status__c = 'partially_refunded');
        Test.stopTest();

        Assert.isNull(reloadOrder(sale.Id).Loyalty_Reversed_At__c);
        Assert.areEqual(200, loyaltyOf(acct.Id).Points_Balance__c, 'Kept');
    }

    // =====================================================================
    // The rules around it
    // =====================================================================

    /** A cancelled Order is final. */
    @IsTest
    static void aCancelledOrderCannotBeReopened() {
        Account acct = household('Final Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        cancel(sale.Id);

        Test.startTest();
        try {
            update as system new Order(Id = sale.Id, Status = 'Activated');
            Assert.fail('Reopening must be refused');
        } catch (DmlException e) {
            Assert.isTrue(e.getMessage().contains(OrderTriggerHandler.CANNOT_REOPEN), e.getMessage());
        }
        Test.stopTest();

        Assert.areEqual('Cancelled', reloadOrder(sale.Id).Status);
    }

    /** A partly paid advance that is cancelled never earned: nothing to reverse, and it never earns afterwards either. */
    @IsTest
    static void aCancelledAdvanceNeverEarns() {
        Account acct = household('Advance Family');
        Order advance = bill(acct.Id, 10000, 1, 0);
        advance.Payment_Status__c = 'partially_paid';
        insert as system advance;
        insert as system new OrderItem(OrderId = advance.Id, PricebookEntryId = priceEntry(), Quantity = 1, UnitPrice = 1000);

        Test.startTest();
        update as system new Order(Id = advance.Id, Status = 'Cancelled', Cancel_Reason__c = 'customer');
        update as system new Order(Id = advance.Id, Payment_Status__c = 'paid');
        Test.stopTest();

        Order cancelled = reloadOrder(advance.Id);
        Assert.areEqual('Cancelled', cancelled.Status, 'A Draft order with products can be cancelled');
        Assert.isNotNull(cancelled.Cancelled_At__c);
        Assert.isNull(cancelled.Loyalty_Processed_At__c, 'Never earned, even once marked paid');
        Assert.isNull(cancelled.Loyalty_Reversed_At__c, 'Nothing to reverse');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'No ledger rows at all');
        Assert.isTrue(figuresOf(acct.Id).Last_12M_Spend__c == null || figuresOf(acct.Id).Last_12M_Spend__c == 0, 'Never counted');
    }

    /** An order saved as paid that already carries Cancelled At (it arrived paid and cancelled at once) never earns. */
    @IsTest
    static void anOrderThatCarriesCancelledAtNeverEarns() {
        Account acct = household('Arrived Cancelled Family');
        Order arrived = bill(acct.Id, 10000, 1, 0);
        arrived.Cancelled_At__c = Datetime.now().addHours(-1);

        Test.startTest();
        insert as system arrived;
        insert as system new OrderItem(OrderId = arrived.Id, PricebookEntryId = priceEntry(), Quantity = 1, UnitPrice = 1000);
        update as system new Order(Id = arrived.Id, Status = 'Cancelled');
        Test.stopTest();

        Order cancelled = reloadOrder(arrived.Id);
        Assert.areEqual('Cancelled', cancelled.Status);
        Assert.isNull(cancelled.Loyalty_Processed_At__c, 'Never earned');
        Assert.isNull(cancelled.Loyalty_Reversed_At__c, 'Nothing to reverse');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WITH SYSTEM_MODE], 'No ledger rows at all');
        Assert.isTrue(figuresOf(acct.Id).Last_12M_Spend__c == null || figuresOf(acct.Id).Last_12M_Spend__c == 0, 'Never counted');
    }

    /** Two households' orders cancelled in one save are each handled in their own household. */
    @IsTest
    static void ordersCancelledTogetherAreEachReversed() {
        hold();
        Account sharma = household('Sharma Bulk');
        Account verma = household('Verma Bulk');
        Order first = sell(bill(sharma.Id, 10000, 1, 0));
        Order second = sell(bill(verma.Id, 5000, 1, 0));

        Test.startTest();
        update as system new List<Order>{
            new Order(Id = first.Id, Status = 'Cancelled'),
            new Order(Id = second.Id, Status = 'Cancelled')
        };
        Test.stopTest();

        Assert.areEqual(0, loyaltyOf(sharma.Id).Points_Balance__c);
        Assert.areEqual(0, loyaltyOf(verma.Id).Points_Balance__c);
        Assert.areEqual('Cancelled', ledgerRow(first.Id, 'Earn').Status__c);
        Assert.areEqual('Cancelled', ledgerRow(second.Id, 'Earn').Status__c);
        Assert.areEqual(200, ledgerRow(first.Id, 'Earn').Points_Earned__c);
        Assert.areEqual(100, ledgerRow(second.Id, 'Earn').Points_Earned__c);
        Assert.areEqual(0, figuresOf(sharma.Id).Last_12M_Spend__c);
        Assert.areEqual(0, figuresOf(verma.Id).Last_12M_Spend__c);
    }

    /** The nightly window also leaves a cancelled order out. */
    @IsTest
    static void theNightlyBatchLeavesACancelledOrderOut() {
        Account acct = household('Nightly Family');
        Order sale = sell(bill(acct.Id, 10000, 1, 0));
        cancel(sale.Id);
        update as system new Account(Id = acct.Id, Last_12M_Spend__c = 12345);

        Test.startTest();
        Database.executeBatch(new ShreeHariTrailingSpendBatch());
        Test.stopTest();

        Assert.areEqual(0, figuresOf(acct.Id).Last_12M_Spend__c, 'Rebuilt without the cancelled order');
    }
}
