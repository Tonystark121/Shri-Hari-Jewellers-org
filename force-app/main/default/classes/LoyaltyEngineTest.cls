/**
 * Tests for the loyalty programme.
 *
 * Wherever the specification works an example through, the test uses that
 * example's own numbers, so a failure points at a line in the document rather
 * than at an invented scenario.
 *
 * Everything runs through the Order trigger, because processEarn() is the
 * only way into the engine. A bill is a paid Order: the helpers insert
 * Orders already paid, which is the moment the engine runs. Account.Customer_Tier__c is a formula over Last_12M_Spend__c
 * that the nightly batch maintains, so the tests set Last_12M_Spend__c directly
 * to put a household in a known tier — which is what the batch would have done
 * overnight.
 *
 * POS reports how many points were redeemed on a bill (Points Redeemed); the
 * engine deducts exactly that many. Only points held in earning lots (Earn
 * rows on Loyalty_Transaction__c) can be spent, so a household that is to
 * redeem is given its points through withPoints(), which backs the balance
 * with a lot.
 *
 * Every Account gets its Loyalty Record from the "Account: Create Loyalty
 * Record" flow as soon as it is inserted, so tests set an opening balance on
 * that record (openingBalance() + update) rather than inserting their own.
 */
@IsTest
private class LoyaltyEngineTest {

    private static Integer billCounter = 0;

    // =====================================================================
    // Helpers
    // =====================================================================

    /** A household whose last 12 months of billing puts it in a known tier. */
    private static Account household(String name, Decimal last12MonthSpend) {
        return new Account(Name = name, Last_12M_Spend__c = last12MonthSpend);
    }

    /** A bill of `amount` on which POS reports `pointsRedeemed` points spent (0 for none). */
    private static Order bill(Id accountId, Decimal amount, Integer pointsRedeemed) {
        billCounter++;
        return new Order(
            AccountId = accountId,
            Bill_Amount__c = amount,
            Points_Redeemed__c = pointsRedeemed,
            Bill_Number__c = 'BILL-' + String.valueOf(billCounter).leftPad(6, '0'),
            Purchase_Date__c = Datetime.now(),
            EffectiveDate = Date.today(),
            Status = 'Draft',
            Payment_Status__c = 'paid'
        );
    }

    /**
     * The Loyalty Record the Account flow created for this household, with
     * an opening balance of `points`. Not saved: the caller updates it.
     */
    private static Loyalty_Record__c openingBalance(Id accountId, Integer points) {
        Loyalty_Record__c loyalty = [
            SELECT Id, Account__c
            FROM Loyalty_Record__c
            WHERE Account__c = :accountId
            LIMIT 1
        ];
        loyalty.Points_Balance__c = points;
        loyalty.Total_Points_Earned__c = points;
        loyalty.Total_Points_Redeemed__c = 0;
        return loyalty;
    }

    /**
     * An open earning lot of `points`, credited on `creditDate` and valid
     * for the standard 365 days, as the engine would have saved it.
     */
    private static Loyalty_Transaction__c earnedLot(Id loyaltyId, Integer points, Date creditDate) {
        return new Loyalty_Transaction__c(
            Loyalty_Record__c = loyaltyId,
            Transaction_Type__c = 'Earn',
            Status__c = 'Active',
            Points_Earned__c = points,
            Remaining_Points__c = points,
            Credit_Date__c = creditDate,
            Expiry_Date__c = creditDate.addDays(365),
            Earning_Tier__c = 'Silver',
            Earning_Rate__c = 2
        );
    }

    /** A household holding `points`, all in one lot earned 30 days ago. */
    private static Loyalty_Record__c withPoints(Id accountId, Integer points) {
        Loyalty_Record__c loyalty = openingBalance(accountId, points);
        update loyalty;
        insert earnedLot(loyalty.Id, points, Date.today().addDays(-30));
        return loyalty;
    }

    /** Why the bill was rejected, or null when it saved. */
    /** Why the bill was rejected, or null when it saved. System mode: the new Order fields carry no field-level security until granted. */
    private static String saveError(Order transactionRecord) {
        Database.SaveResult result = Database.insert(transactionRecord, false, AccessLevel.SYSTEM_MODE);
        return result.isSuccess() ? null : result.getErrors()[0].getMessage();
    }

    private static Loyalty_Record__c loyaltyFor(Id accountId) {
        return [
            SELECT Id, Points_Balance__c, Total_Points_Earned__c,
                   Total_Points_Redeemed__c, Last_Transaction_Date__c
            FROM Loyalty_Record__c
            WHERE Account__c = :accountId
            LIMIT 1
        ];
    }

    /** Ledger rows for a household, oldest credit first. */
    private static List<Loyalty_Transaction__c> ledgerFor(Id accountId) {
        return [
            SELECT Id, Transaction_Type__c, Status__c, Points_Earned__c,
                   Remaining_Points__c, Credit_Date__c, Expiry_Date__c,
                   Earning_Tier__c, Earning_Rate__c, Net_Loyalty_Amount__c,
                   Redemption_Value__c, Order__c, Processed_Date__c
            FROM Loyalty_Transaction__c
            WHERE Loyalty_Record__r.Account__c = :accountId
            WITH SYSTEM_MODE
            ORDER BY Credit_Date__c ASC NULLS LAST, CreatedDate ASC, Id ASC
        ];
    }

    private static Loyalty_Transaction__c ledgerRow(Id accountId, String transactionType) {
        return [
            SELECT Id, Transaction_Type__c, Status__c, Points_Earned__c,
                   Remaining_Points__c, Credit_Date__c, Expiry_Date__c,
                   Earning_Tier__c, Earning_Rate__c, Net_Loyalty_Amount__c,
                   Redemption_Value__c, Order__c, Processed_Date__c
            FROM Loyalty_Transaction__c
            WHERE Loyalty_Record__r.Account__c = :accountId
            AND Transaction_Type__c = :transactionType
            AND Order__c != null
            WITH SYSTEM_MODE
        ];
    }

    // =====================================================================
    // Earning
    // =====================================================================

    /**
     * The document's first worked example: a 2,000 purchase discounted to
     * 1,600 earns at Silver: 1600 x 2% = 32, taken down to 30 points.
     */
    @IsTest
    static void testEarnPoints() {
        Account acct = household('First Purchase', null);
        insert acct;

        Test.startTest();
        insert as system bill(acct.Id, 1600, 0);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(30, loyalty.Points_Balance__c, '1600 at Silver 2% is 32, taken down to 30 points');
        Assert.areEqual(30, loyalty.Total_Points_Earned__c, 'Lifetime earned should match');
        Assert.areEqual(0, loyalty.Total_Points_Redeemed__c, 'Nothing was redeemed');
        Assert.areEqual(Date.today(), loyalty.Last_Transaction_Date__c, 'Stamped with the bill date');
    }

    /**
     * Each tier's percentage, taken from the slab table. A household is put
     * in the tier by its last 12 months of billing, then billed 10,000.
     */
    @IsTest
    static void testEarnRatePerTier() {
        Account silver = household('Silver', 5000);        // 2%
        Account gold = household('Gold', 10000);           // 4%
        Account platinum = household('Platinum', 30000);   // 7%
        Account diamond = household('Diamond', 150000);    // 10%
        insert new List<Account>{ silver, gold, platinum, diamond };

        Test.startTest();
        insert as system new List<Order>{
            bill(silver.Id, 10000, 0),
            bill(gold.Id, 10000, 0),
            bill(platinum.Id, 10000, 0),
            bill(diamond.Id, 10000, 0)
        };
        Test.stopTest();

        Assert.areEqual(200, loyaltyFor(silver.Id).Points_Balance__c, 'Silver earns 2%');
        Assert.areEqual(400, loyaltyFor(gold.Id).Points_Balance__c, 'Gold earns 4%');
        Assert.areEqual(700, loyaltyFor(platinum.Id).Points_Balance__c, 'Platinum earns 7%');
        Assert.areEqual(1000, loyaltyFor(diamond.Id).Points_Balance__c, 'Diamond earns 10%');
    }

    /**
     * The tier is the one the household held *before* this bill. In the
     * document the third purchase still earns at Silver even though it pushes
     * the running total into Gold; only the fourth purchase earns 4%. Here
     * the household is already Gold on 8,800 of billing, so its next bill of
     * 2,400 earns at 4%: 2400 x 4% = 96, taken down to 90.
     */
    @IsTest
    static void testEarnsAtTheTierHeldBeforeTheBill() {
        Account acct = household('Fourth Purchase', 8800);
        insert acct;
        update openingBalance(acct.Id, 176);

        Test.startTest();
        insert as system bill(acct.Id, 2400, 0);
        Test.stopTest();

        Assert.areEqual(
            266,
            loyaltyFor(acct.Id).Points_Balance__c,
            '2400 x 4% = 96, taken down to 90, on top of the 176 already held'
        );
    }

    /** Points are the tier % of the bill, taken down to a multiple of 10. */
    @IsTest
    static void testPointsAreTakenDownToAMultipleOfTen() {
        Account acct = household('Rounding', null);
        insert acct;

        Test.startTest();
        insert as system bill(acct.Id, 3099, 0);
        Test.stopTest();

        Assert.areEqual(
            60,
            loyaltyFor(acct.Id).Points_Balance__c,
            '3,099 at 2% is 61.98, taken down to 60'
        );
    }

    /** A household with no billing history earns at the entry tier. */
    @IsTest
    static void testUnknownTierEarnsAtSilver() {
        Account acct = household('Brand New', null);
        insert acct;

        Test.startTest();
        insert as system bill(acct.Id, 5000, 0);
        Test.stopTest();

        Assert.areEqual(100, loyaltyFor(acct.Id).Points_Balance__c, 'Entry tier is Silver at 2%');
    }

    /** A bill of nothing earns nothing rather than failing. */
    @IsTest
    static void testZeroValueBillEarnsNothing() {
        Account acct = household('Zero Bill', 5000);
        insert acct;

        Test.startTest();
        insert as system bill(acct.Id, 0, 0);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(0, loyalty.Points_Balance__c, 'Nothing billed, nothing earned');
        Assert.areEqual(0, loyalty.Total_Points_Redeemed__c, 'And nothing redeemed');
        Assert.areEqual(0, ledgerFor(acct.Id).size(), 'No zero-point ledger events');
    }

    @IsTest
    static void testEarningIsBulkSafe() {
        List<Account> households = new List<Account>();
        for (Integer i = 0; i < 200; i++) {
            households.add(household('Bulk ' + i, 10000)); // Gold, 4%
        }
        insert households;

        List<Order> bills = new List<Order>();
        for (Account acct : households) {
            bills.add(bill(acct.Id, 5000, 0));
        }

        Test.startTest();
        insert as system bills;
        Test.stopTest();

        Assert.areEqual(
            200,
            [
                SELECT COUNT()
                FROM Loyalty_Record__c
                WHERE Account__c IN :households AND Points_Balance__c = 200
            ],
            'Every household in the batch should have earned 5000 x 4% = 200'
        );
    }

    // =====================================================================
    // Redemption at the till
    // =====================================================================

    /**
     * The document's "Method 2": the customer holds 112 points and POS
     * reports all 112 spent on a 3,200 bill, so the bill earns on 3,088. The document writes the result as "3088 X 2% = 61.76 (60)" —
     * taken down to a multiple of 10 — and carries 60 forward.
     */
    @IsTest
    static void testReportedPointsAreSpentAndTheNetAmountEarns() {
        Account acct = household('Method Two', 5600);
        insert acct;
        withPoints(acct.Id, 112);

        Test.startTest();
        insert as system bill(acct.Id, 3200, 112);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(
            60,
            loyalty.Points_Balance__c,
            '112 spent, 60 earned on the net 3,088: the document carries 60 forward'
        );
        Assert.areEqual(172, loyalty.Total_Points_Earned__c, 'Lifetime earned is 112 + 60');
        Assert.areEqual(112, loyalty.Total_Points_Redeemed__c, 'Lifetime redeemed is the 112 spent');
        Assert.areEqual(Date.today(), loyalty.Last_Transaction_Date__c, 'The bill earned points, so it is stamped');
    }

    /**
     * The "Method 2" bill carries its own figures: 112 points redeemed and a
     * net amount of 3,088. A bill with no redemption keeps Net Amount equal
     * to Amount.
     */
    @IsTest
    static void testBillShowsPointsRedeemedAndNetAmount() {
        Account acct = household('Method Two Bill', 5600);
        insert acct;
        withPoints(acct.Id, 112);

        Order redeeming = bill(acct.Id, 3200, 112);
        Order plain = bill(acct.Id, 1500, 0);
        plain.Purchase_Date__c = Datetime.now().addMinutes(1);

        Test.startTest();
        insert as system new List<Order>{ redeeming, plain };
        Test.stopTest();

        Map<Id, Order> saved = new Map<Id, Order>([
            SELECT Id, Points_Redeemed__c, Net_Amount__c, Voucher_Discount__c
            FROM Order
            WHERE AccountId = :acct.Id
            WITH SYSTEM_MODE
        ]);
        Assert.areEqual(112, saved.get(redeeming.Id).Points_Redeemed__c, 'All 112 points were spent on the bill');
        Assert.areEqual(3088, saved.get(redeeming.Id).Net_Amount__c, '3,200 - 112');
        Assert.areEqual(0, saved.get(redeeming.Id).Voucher_Discount__c, 'No voucher on this bill');
        Assert.areEqual(0, saved.get(plain.Id).Points_Redeemed__c, 'Nothing redeemed');
        Assert.areEqual(1500, saved.get(plain.Id).Net_Amount__c, 'Net Amount equals Amount without a redemption');
    }

    /**
     * The same "Method 2" bill, read from the ledger: one Redeemed event for
     * the 112 spent, one Earn event (the new lot) for the 60 earned on
     * 3,088, and the lot that held the 112 emptied and marked Redeemed.
     */
    @IsTest
    static void testRedemptionAndEarningAreBothWrittenToTheLedger() {
        Account acct = household('Method Two Ledger', 5600);
        insert acct;
        withPoints(acct.Id, 112);
        Order purchase = bill(acct.Id, 3200, 112);

        Test.startTest();
        insert as system purchase;
        Test.stopTest();

        List<Loyalty_Transaction__c> ledger = ledgerFor(acct.Id);
        Assert.areEqual(3, ledger.size(), 'Opening lot + Redeemed event + new Earn lot');

        Loyalty_Transaction__c openingLot = ledger[0];
        Assert.areEqual(0, openingLot.Remaining_Points__c, 'All 112 were spent');
        Assert.areEqual('Redeemed', openingLot.Status__c, 'An emptied lot is Redeemed');
        Assert.areEqual(112, openingLot.Points_Earned__c, 'The original points are kept for history');

        Loyalty_Transaction__c redeemed = ledgerRow(acct.Id, 'Redeemed');
        Assert.areEqual('Redeemed', redeemed.Status__c, 'Redeemed event status');
        Assert.areEqual(112, redeemed.Points_Earned__c, 'Points spent');
        Assert.areEqual(0, redeemed.Remaining_Points__c, 'A redemption is not a lot');
        Assert.areEqual(112, redeemed.Redemption_Value__c, 'Rs 1 per point');
        Assert.areEqual(purchase.Id, redeemed.Order__c, 'Linked to the bill');
        Assert.isNotNull(redeemed.Processed_Date__c, 'Processed date is stamped');

        Loyalty_Transaction__c earned = ledgerRow(acct.Id, 'Earn');
        Assert.areEqual('Active', earned.Status__c, 'A new lot is Active');
        Assert.areEqual(60, earned.Points_Earned__c, '3,088 at Silver 2% earns 60');
        Assert.areEqual(60, earned.Remaining_Points__c, 'Nothing spent from the new lot');
        Assert.areEqual(Date.today(), earned.Credit_Date__c, 'Credited on the bill date');
        Assert.areEqual(Date.today().addDays(365), earned.Expiry_Date__c, 'Valid for 365 days from credit');
        Assert.areEqual('Silver', earned.Earning_Tier__c, 'Tier snapshot');
        Assert.areEqual(2, earned.Earning_Rate__c, 'Rate snapshot');
        Assert.areEqual(3088, earned.Net_Loyalty_Amount__c, 'Earned on the bill less the points spent');
        Assert.areEqual(purchase.Id, earned.Order__c, 'Linked to the bill');
    }

    /** A bill with no points reported earns on the whole bill and spends nothing. */
    @IsTest
    static void testNoPointsReportedLeavesTheBalanceAlone() {
        Account acct = household('Saving Up', 5000);
        insert acct;
        update openingBalance(acct.Id, 500);

        Test.startTest();
        insert as system bill(acct.Id, 3200, 0);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(
            560,
            loyalty.Points_Balance__c,
            'The 500 is untouched and the full 3,200 earns 60 at Silver (64 taken down to 60)'
        );
        Assert.areEqual(0, loyalty.Total_Points_Redeemed__c, 'Nothing was redeemed');
        Assert.areEqual(
            0,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Loyalty_Record__r.Account__c = :acct.Id AND Transaction_Type__c = 'Redeemed'],
            'No Redeemed event when no points are reported'
        );
    }

    /** POS may spend part of the balance: exactly the reported points are deducted. */
    @IsTest
    static void testAPartialRedemptionDeductsExactlyThePointsReported() {
        Account acct = household('Part Spend', 5000);
        insert acct;
        withPoints(acct.Id, 500);

        Test.startTest();
        insert as system bill(acct.Id, 3200, 250);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(250, loyalty.Total_Points_Redeemed__c, 'The 250 POS reported');
        Assert.areEqual(
            300,
            loyalty.Points_Balance__c,
            '500 - 250, plus 2,950 net at Silver 2% = 59, taken down to 50'
        );
    }

    /** Fewer than 100 points cannot be redeemed, even when the customer holds them: the bill is refused and nothing changes. */
    @IsTest
    static void testARedemptionBelowTheMinimumIsRefused() {
        Account acct = household('Small Spend', 5000);
        insert acct;
        withPoints(acct.Id, 500);

        Test.startTest();
        String error = saveError(bill(acct.Id, 1000, 99));
        Test.stopTest();

        Assert.isTrue(error.contains('Points Redeemed (99) is below the minimum of 100 points'), error);
        Assert.areEqual(0, [SELECT COUNT() FROM Order], 'The bill is not saved');
        Assert.areEqual(500, loyaltyFor(acct.Id).Points_Balance__c, 'The balance is untouched');
    }

    /** Exactly the minimum is accepted, on a bill without any gift voucher. */
    @IsTest
    static void testTheMinimumItselfCanBeRedeemed() {
        Account acct = household('Just Enough', 5000);
        insert acct;
        withPoints(acct.Id, 100);

        Test.startTest();
        insert as system bill(acct.Id, 1000, 100);
        Test.stopTest();

        Assert.areEqual(100, loyaltyFor(acct.Id).Total_Points_Redeemed__c, 'The 100 points are spent');
    }

    /** The minimum follows the setting; 0 means there is none. */
    @IsTest
    static void testTheMinimumFollowsTheSetting() {
        Account acct = household('New Rule', 5000);
        insert acct;
        withPoints(acct.Id, 500);

        Test.startTest();
        LoyaltyEngine.minimumRedemptionForTest = 200;
        String belowNew = saveError(bill(acct.Id, 1000, 150));
        LoyaltyEngine.minimumRedemptionForTest = 0;
        insert as system bill(acct.Id, 1000, 40);
        Test.stopTest();

        Assert.isTrue(belowNew.contains('below the minimum of 200 points'), belowNew);
        Assert.areEqual(40, loyaltyFor(acct.Id).Total_Points_Redeemed__c, 'No minimum: 40 points are spent');
    }

    /** One refused bill does not stop the others saved with it. */
    @IsTest
    static void testOnlyTheBillBelowTheMinimumIsRefused() {
        Account acct = household('Mixed Save', 5000);
        insert acct;
        withPoints(acct.Id, 500);

        Test.startTest();
        List<Database.SaveResult> results = Database.insert(
            new List<Order>{ bill(acct.Id, 1000, 50), bill(acct.Id, 1000, 100), bill(acct.Id, 1000, 0) },
            false,
            AccessLevel.SYSTEM_MODE
        );
        Test.stopTest();

        Assert.isFalse(results[0].isSuccess(), '50 is refused');
        Assert.isTrue(results[1].isSuccess(), '100 is accepted');
        Assert.isTrue(results[2].isSuccess(), 'A bill without points has no minimum');
        Assert.areEqual(100, loyaltyFor(acct.Id).Total_Points_Redeemed__c, 'Only the 100 points are spent');
    }

    /**
     * POS reporting more points than the customer holds is rejected with the
     * reason, and nothing changes.
     */
    @IsTest
    static void testMorePointsThanTheBalanceRejectsTheBill() {
        Account acct = household('Over Spend', 5000);
        insert acct;
        withPoints(acct.Id, 300);

        Test.startTest();
        String error = saveError(bill(acct.Id, 3200, 500));
        Test.stopTest();

        Assert.isNotNull(error, 'Rejected');
        Assert.isTrue(error.contains('Points Redeemed (500) is more than the points this customer can use'), error);
        Assert.isTrue(error.contains('(300)'), 'Says how many are available: ' + error);
        Assert.areEqual(0, [SELECT COUNT() FROM Order], 'The bill is not saved');
        Assert.areEqual(300, loyaltyFor(acct.Id).Points_Balance__c, 'The balance is untouched');
    }

    /** Points can never be more than the bill after the voucher discount. */
    @IsTest
    static void testMorePointsThanTheBillRejectsTheBill() {
        Account acct = household('Points Rich', 5000);
        insert acct;
        withPoints(acct.Id, 5000);

        Test.startTest();
        String error = saveError(bill(acct.Id, 3200, 3300));
        Test.stopTest();

        Assert.isNotNull(error, 'Rejected');
        Assert.isTrue(error.contains('more than the bill after the voucher discount'), error);
        Assert.areEqual(5000, loyaltyFor(acct.Id).Points_Balance__c, 'The balance is untouched');
    }

    /** Points must be a whole number of 0 or more. */
    @IsTest
    static void testNegativePointsAreRejected() {
        Account acct = household('Negative', 5000);
        insert acct;

        Test.startTest();
        String error = saveError(bill(acct.Id, 3200, -10));
        Test.stopTest();

        Assert.isTrue(error.contains('whole number of 0 or more'), error);
    }

    /** A bill settled entirely in points earns nothing. */
    @IsTest
    static void testBillSettledEntirelyInPointsEarnsNothing() {
        Account acct = household('All Points', 5000);
        insert acct;
        withPoints(acct.Id, 900);

        Test.startTest();
        insert as system bill(acct.Id, 800, 800);
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(100, loyalty.Points_Balance__c, '800 of the 900 points settled the bill');
        Assert.areEqual(900, loyalty.Total_Points_Earned__c, 'A bill paid entirely in points earns nothing');
        Assert.isNull(loyalty.Last_Transaction_Date__c, 'A redemption that earned nothing does not move the last earning date');
        Assert.areEqual(
            0,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Loyalty_Record__r.Account__c = :acct.Id AND Transaction_Type__c = 'Earn' AND Order__c != null WITH SYSTEM_MODE],
            'No zero-point Earn event'
        );
    }

    // =====================================================================
    // Last Transaction Date
    // =====================================================================

    /** A back-dated bill does not move the last transaction date back. */
    @IsTest
    static void testBackDatedBillLeavesLastTransactionDateAlone() {
        Account acct = household('Back Dated', 5000);
        insert acct;
        Loyalty_Record__c opening = openingBalance(acct.Id, 500);
        opening.Last_Transaction_Date__c = Date.today();
        update opening;

        Order oldBill = bill(acct.Id, 3200, 0);
        oldBill.Purchase_Date__c = Datetime.now().addDays(-10);

        Test.startTest();
        insert as system oldBill;
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(Date.today(), loyalty.Last_Transaction_Date__c, 'The later date is kept');
    }

    // =====================================================================
    // FIFO redemption
    // =====================================================================

    /**
     * Lots of 100 (oldest), 200 and 300; a 150 redemption empties the oldest,
     * takes 50 from the next and leaves the newest alone. The part-used lot
     * stays the lot - no new Earn row stands in for its remainder.
     */
    @IsTest
    static void testRedemptionConsumesTheOldestLotFirst() {
        Account acct = household('Three Lots', 5000);
        insert acct;
        Loyalty_Record__c loyalty = openingBalance(acct.Id, 600);
        update loyalty;

        Loyalty_Transaction__c lt001 = earnedLot(loyalty.Id, 100, Date.today().addDays(-30));
        Loyalty_Transaction__c lt002 = earnedLot(loyalty.Id, 200, Date.today().addDays(-20));
        Loyalty_Transaction__c lt003 = earnedLot(loyalty.Id, 300, Date.today().addDays(-10));
        insert new List<Loyalty_Transaction__c>{ lt003, lt001, lt002 };

        Test.startTest();
        insert as system bill(acct.Id, 150, 150);
        Test.stopTest();

        Map<Id, Loyalty_Transaction__c> lots = new Map<Id, Loyalty_Transaction__c>([
            SELECT Id, Status__c, Remaining_Points__c, SystemModstamp, CreatedDate
            FROM Loyalty_Transaction__c
            WHERE Id IN :new List<Id>{ lt001.Id, lt002.Id, lt003.Id }
        ]);

        Assert.areEqual(0, lots.get(lt001.Id).Remaining_Points__c, 'Oldest lot emptied');
        Assert.areEqual('Redeemed', lots.get(lt001.Id).Status__c, 'Emptied lot is Redeemed');
        Assert.areEqual(150, lots.get(lt002.Id).Remaining_Points__c, '50 taken from the second lot');
        Assert.areEqual('Active', lots.get(lt002.Id).Status__c, 'Part-used lot stays Active');
        Assert.areEqual(300, lots.get(lt003.Id).Remaining_Points__c, 'Newest lot untouched');
        Assert.areEqual('Active', lots.get(lt003.Id).Status__c, 'Newest lot still Active');

        Loyalty_Transaction__c redeemed = ledgerRow(acct.Id, 'Redeemed');
        Assert.areEqual(150, redeemed.Points_Earned__c, 'One Redeemed event for the whole 150');
        Assert.areEqual(0, redeemed.Remaining_Points__c, 'A redemption is not a lot');

        Assert.areEqual(
            4,
            [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Loyalty_Record__c = :loyalty.Id],
            'Three lots + one Redeemed event; the 150 bill settled in points earns nothing'
        );
        Assert.areEqual(450, loyaltyFor(acct.Id).Points_Balance__c, '600 - 150');
    }

    /** Only the lots a redemption draws on are saved again. */
    @IsTest
    static void testUntouchedLotsAreNotUpdated() {
        Account acct = household('Leave Me Be', 5000);
        insert acct;
        Loyalty_Record__c loyalty = openingBalance(acct.Id, 400);
        update loyalty;

        Loyalty_Transaction__c oldest = earnedLot(loyalty.Id, 200, Date.today().addDays(-20));
        Loyalty_Transaction__c newest = earnedLot(loyalty.Id, 200, Date.today().addDays(-10));
        insert new List<Loyalty_Transaction__c>{ oldest, newest };

        Datetime newestStampBefore = [SELECT SystemModstamp FROM Loyalty_Transaction__c WHERE Id = :newest.Id].SystemModstamp;

        Test.startTest();
        insert as system bill(acct.Id, 150, 150);
        Test.stopTest();

        Loyalty_Transaction__c newestAfter = [SELECT Remaining_Points__c, SystemModstamp FROM Loyalty_Transaction__c WHERE Id = :newest.Id];
        Assert.areEqual(200, newestAfter.Remaining_Points__c, 'Newest lot keeps its points');
        Assert.areEqual(newestStampBefore, newestAfter.SystemModstamp, 'Newest lot was not saved again');
    }

    /**
     * Expired lots are never redeemed, even when still marked Active: only
     * the 150 in the fresh lot can be spent, and asking for more is rejected.
     */
    @IsTest
    static void testExpiredLotIsNeverRedeemed() {
        Account acct = household('Stale Points', 5000);
        insert acct;
        Loyalty_Record__c loyalty = openingBalance(acct.Id, 650);
        update loyalty;

        Loyalty_Transaction__c expired = earnedLot(loyalty.Id, 500, Date.today().addDays(-400));
        Loyalty_Transaction__c fresh = earnedLot(loyalty.Id, 150, Date.today().addDays(-10));
        insert new List<Loyalty_Transaction__c>{ expired, fresh };

        Test.startTest();
        String tooMany = saveError(bill(acct.Id, 1000, 600));
        insert as system bill(acct.Id, 1000, 150);
        Test.stopTest();

        Assert.isTrue(tooMany.contains('(150)'), 'Only the unexpired 150 count as available: ' + tooMany);
        Assert.areEqual(
            500,
            [SELECT Remaining_Points__c FROM Loyalty_Transaction__c WHERE Id = :expired.Id].Remaining_Points__c,
            'The expired lot is not drawn on'
        );
        Assert.areEqual(
            0,
            [SELECT Remaining_Points__c FROM Loyalty_Transaction__c WHERE Id = :fresh.Id].Remaining_Points__c,
            'Only the unexpired lot is spent'
        );
        Assert.areEqual(150, loyaltyFor(acct.Id).Total_Points_Redeemed__c, 'The 150 reported');
    }

    /** Expiry_Date__c is the last day a lot can be used. */
    @IsTest
    static void testLotIsUsableOnItsExpiryDate() {
        Account lastDay = household('Last Day', 5000);
        Account dayAfter = household('Day After', 5000);
        insert new List<Account>{ lastDay, dayAfter };

        Loyalty_Record__c lastDayLoyalty = openingBalance(lastDay.Id, 200);
        Loyalty_Record__c dayAfterLoyalty = openingBalance(dayAfter.Id, 200);
        update new List<Loyalty_Record__c>{ lastDayLoyalty, dayAfterLoyalty };

        insert new List<Loyalty_Transaction__c>{
            earnedLot(lastDayLoyalty.Id, 200, Date.today().addDays(-365)),  // expires today
            earnedLot(dayAfterLoyalty.Id, 200, Date.today().addDays(-366))  // expired yesterday
        };

        Test.startTest();
        String lastDayError = saveError(bill(lastDay.Id, 1000, 200));
        String dayAfterError = saveError(bill(dayAfter.Id, 1000, 200));
        Test.stopTest();

        Assert.isNull(lastDayError, 'Usable on the expiry date itself');
        Assert.areEqual(200, loyaltyFor(lastDay.Id).Total_Points_Redeemed__c, 'Spent on the last day');
        Assert.isNotNull(dayAfterError, 'Not usable the day after, so the bill is rejected');
        Assert.areEqual(0, loyaltyFor(dayAfter.Id).Total_Points_Redeemed__c, 'Nothing spent');
    }

    /**
     * A lot with its own Expiry_Date__c (e.g. a gift voucher coupon) is
     * governed by that date, not by Credit Date + 365.
     */
    @IsTest
    static void testCustomExpiryDateIsRespected() {
        Account extended = household('Extended Validity', 5000);
        Account shortened = household('Short Validity', 5000);
        insert new List<Account>{ extended, shortened };

        Loyalty_Record__c extendedLoyalty = openingBalance(extended.Id, 200);
        Loyalty_Record__c shortenedLoyalty = openingBalance(shortened.Id, 200);
        update new List<Loyalty_Record__c>{ extendedLoyalty, shortenedLoyalty };

        // Credited 400 days ago but still valid for another 30 days.
        Loyalty_Transaction__c extendedLot = earnedLot(extendedLoyalty.Id, 200, Date.today().addDays(-400));
        extendedLot.Expiry_Date__c = Date.today().addDays(30);

        // Credited 10 days ago but already expired yesterday.
        Loyalty_Transaction__c shortenedLot = earnedLot(shortenedLoyalty.Id, 200, Date.today().addDays(-10));
        shortenedLot.Expiry_Date__c = Date.today().addDays(-1);

        insert new List<Loyalty_Transaction__c>{ extendedLot, shortenedLot };

        Test.startTest();
        String extendedError = saveError(bill(extended.Id, 1000, 200));
        String shortenedError = saveError(bill(shortened.Id, 1000, 200));
        Test.stopTest();

        Assert.isNull(extendedError, 'Usable until its own expiry date');
        Assert.areEqual(200, loyaltyFor(extended.Id).Total_Points_Redeemed__c, 'Spent');
        Assert.isNotNull(shortenedError, 'Not usable after its own expiry date, so the bill is rejected');
        Assert.areEqual(0, loyaltyFor(shortened.Id).Total_Points_Redeemed__c, 'Nothing spent');
    }

    // =====================================================================
    // Ordering
    // =====================================================================

    /** Points earned on a bill are not available to that same bill. */
    @IsTest
    static void testPointsEarnedOnABillCannotBeSpentOnIt() {
        Account acct = household('First Visit Redeemer', 5000);
        insert acct;

        Test.startTest();
        String error = saveError(bill(acct.Id, 10000, 100));
        Test.stopTest();

        Assert.isTrue(error.contains('(0)'), 'A first bill has no points to spend: ' + error);
        Assert.areEqual(0, loyaltyFor(acct.Id).Total_Points_Earned__c, 'The rejected bill earns nothing either');
    }

    /**
     * Bills saved together are processed by Purchase_Date__c, not by
     * their order in Trigger.new: the 10:00 bill earns 100, so the 15:00
     * bill can redeem them, even though it is listed first.
     */
    @IsTest
    static void testBillsInOneSaveAreProcessedInDateOrder() {
        Account acct = household('Morning And Afternoon', 5000);
        insert acct;

        Order morning = bill(acct.Id, 5000, 0);
        morning.Purchase_Date__c = Datetime.newInstance(Date.today(), Time.newInstance(10, 0, 0, 0));

        Order afternoon = bill(acct.Id, 1000, 100);
        afternoon.Purchase_Date__c = Datetime.newInstance(Date.today(), Time.newInstance(15, 0, 0, 0));

        Test.startTest();
        insert as system new List<Order>{ afternoon, morning };
        Test.stopTest();

        Loyalty_Record__c loyalty = loyaltyFor(acct.Id);
        Assert.areEqual(100, loyalty.Total_Points_Redeemed__c, 'The afternoon bill spent the morning points');
        Assert.areEqual(110, loyalty.Total_Points_Earned__c, '100 in the morning + 900 net x 2% = 18, taken down to 10');
        Assert.areEqual(10, loyalty.Points_Balance__c, '100 - 100 + 10');

        Loyalty_Transaction__c morningLot = [
            SELECT Remaining_Points__c, Status__c
            FROM Loyalty_Transaction__c
            WHERE Order__c = :morning.Id AND Transaction_Type__c = 'Earn'
            WITH SYSTEM_MODE
        ];
        Assert.areEqual(0, morningLot.Remaining_Points__c, 'The morning lot was saved already spent');
        Assert.areEqual('Redeemed', morningLot.Status__c, 'And marked Redeemed');
    }

    // =====================================================================
    // Bonus points (Allot Loyalty Points flow)
    // =====================================================================

    private static LoyaltyEngine.AllotResult allot(
        List<Id> accountIds, String allotmentType, Decimal points, Decimal percentage, Date expiry, String reason
    ) {
        LoyaltyEngine.AllotRequest request = new LoyaltyEngine.AllotRequest();
        request.accountIds = new List<String>();
        for (Id accountId : accountIds) {
            request.accountIds.add(accountId);
        }
        request.allotmentType = allotmentType;
        request.points = points;
        request.percentage = percentage;
        request.expiryDate = expiry;
        request.reason = reason;
        return LoyaltyEngine.allotBonusPoints(new List<LoyaltyEngine.AllotRequest>{ request })[0];
    }

    /** Fixed points: every customer gets the same Bonus lot; no purchase is recorded. */
    @IsTest
    static void testFixedPointsAreGivenAsABonusLot() {
        Account first = household('Bonus One', 5000);
        Account second = household('Bonus Two', 5000);
        insert new List<Account>{ first, second };
        Date expiry = Date.today().addDays(30);

        Test.startTest();
        LoyaltyEngine.AllotResult result = allot(new List<Id>{ first.Id, second.Id }, 'Fixed Points', 500, null, expiry, ' Diwali bonus ');
        Test.stopTest();

        Assert.isTrue(result.isSuccess, 'Should be allotted: ' + result.errorMessage);
        Assert.areEqual(2, result.customersGiven, 'Both customers');
        Assert.areEqual(1000, result.totalPoints, '2 x 500');

        Loyalty_Transaction__c lot = [
            SELECT Transaction_Type__c, Status__c, Source__c, Reason__c, Points_Earned__c, Remaining_Points__c,
                   Credit_Date__c, Expiry_Date__c, Order__c
            FROM Loyalty_Transaction__c
            WHERE Loyalty_Record__r.Account__c = :first.Id
            WITH SYSTEM_MODE
        ];
        Assert.areEqual('Bonus', lot.Transaction_Type__c, 'A Bonus row');
        Assert.areEqual('Active', lot.Status__c, 'Spendable');
        Assert.areEqual('Manual', lot.Source__c, 'Given by hand');
        Assert.areEqual('Diwali bonus', lot.Reason__c, 'With the reason');
        Assert.areEqual(500, lot.Remaining_Points__c, 'All 500 unspent');
        Assert.areEqual(Date.today(), lot.Credit_Date__c, 'Credited today');
        Assert.areEqual(expiry, lot.Expiry_Date__c, 'Expires on the chosen date');
        Assert.isNull(lot.Order__c, 'Not tied to a bill');

        Loyalty_Record__c loyalty = loyaltyFor(first.Id);
        Assert.areEqual(500, loyalty.Points_Balance__c, 'Balance up by 500');
        Assert.areEqual(500, loyalty.Total_Points_Earned__c, 'Lifetime earned up by 500');
        Assert.isNull(loyalty.Last_Transaction_Date__c, 'A bonus is not a purchase');
    }

    /**
     * Percentage: the % of each customer's Last 12 Month Spend, taken down to
     * a multiple of 10. 2% of 12,345 = 246.9 -> 240; 2% of 300 = 6 -> 0, so
     * that customer is skipped.
     */
    @IsTest
    static void testPercentageOfLastTwelveMonthSpend() {
        Account bigSpender = household('Big Spender', 12345);
        Account smallSpender = household('Small Spender', 300);
        insert new List<Account>{ bigSpender, smallSpender };

        Test.startTest();
        LoyaltyEngine.AllotResult result = allot(
            new List<Id>{ bigSpender.Id, smallSpender.Id }, 'Percentage', null, 2, Date.today().addDays(90), 'Anniversary bonus'
        );
        Test.stopTest();

        Assert.isTrue(result.isSuccess, 'Should be allotted: ' + result.errorMessage);
        Assert.areEqual(1, result.customersGiven, 'Only the big spender');
        Assert.areEqual(1, result.customersSkipped, '6 points rounds down to 0');
        Assert.areEqual(240, result.totalPoints, '246.9 taken down to 240');

        Loyalty_Transaction__c lot = [
            SELECT Points_Earned__c, Earning_Rate__c, Net_Loyalty_Amount__c
            FROM Loyalty_Transaction__c
            WHERE Loyalty_Record__r.Account__c = :bigSpender.Id
            WITH SYSTEM_MODE
        ];
        Assert.areEqual(240, lot.Points_Earned__c, 'Points given');
        Assert.areEqual(2, lot.Earning_Rate__c, 'The % used');
        Assert.areEqual(12345, lot.Net_Loyalty_Amount__c, 'The spend it was worked out on');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c WHERE Loyalty_Record__r.Account__c = :smallSpender.Id], 'No 0-point row');
    }

    /** Bonus points are spent on a bill like earned points. */
    @IsTest
    static void testBonusPointsCanBeRedeemed() {
        Account acct = household('Bonus Spender', 5000);
        insert acct;
        Assert.isTrue(allot(new List<Id>{ acct.Id }, 'Fixed Points', 300, null, Date.today().addDays(30), 'Welcome bonus').isSuccess, 'Given');

        Test.startTest();
        insert as system bill(acct.Id, 1000, 200);
        Test.stopTest();

        Loyalty_Transaction__c lot = [
            SELECT Remaining_Points__c, Status__c
            FROM Loyalty_Transaction__c
            WHERE Loyalty_Record__r.Account__c = :acct.Id AND Transaction_Type__c = 'Bonus'
            WITH SYSTEM_MODE
        ];
        Assert.areEqual(100, lot.Remaining_Points__c, '200 of the 300 spent');
        Assert.areEqual('Active', lot.Status__c, 'Still has points');
    }

    @IsTest
    static void testAnInvalidAllotmentSavesNothing() {
        Account acct = household('Refused', 5000);
        insert acct;
        List<Id> ids = new List<Id>{ acct.Id };
        Date nextMonth = Date.today().addDays(30);

        Assert.areEqual('Select at least one customer.', allot(new List<Id>(), 'Fixed Points', 100, null, nextMonth, 'X').errorMessage, 'Customers');
        Assert.areEqual('Points must be a whole number greater than 0.', allot(ids, 'Fixed Points', 0, null, nextMonth, 'X').errorMessage, 'Points');
        Assert.areEqual('Points must be a whole number greater than 0.', allot(ids, 'Fixed Points', 10.5, null, nextMonth, 'X').errorMessage, 'Whole points');
        Assert.areEqual('Percentage must be greater than 0 and at most 100.', allot(ids, 'Percentage', null, 150, nextMonth, 'X').errorMessage, 'Percentage');
        Assert.areEqual('Expiry Date must be after today.', allot(ids, 'Fixed Points', 100, null, Date.today(), 'X').errorMessage, 'Expiry');
        Assert.areEqual('Enter the Reason.', allot(ids, 'Fixed Points', 100, null, nextMonth, '  ').errorMessage, 'Reason');
        Assert.isTrue(allot(ids, 'Percentage', null, 0.01, nextMonth, 'X').errorMessage.startsWith('None of the selected customers gets any points'), 'All skipped');
        Assert.areEqual(0, [SELECT COUNT() FROM Loyalty_Transaction__c], 'Nothing saved');
    }

    // =====================================================================
    // Historical snapshot
    // =====================================================================

    /** The Earn row records the tier and rate the points were earned under. */
    @IsTest
    static void testEarnRowSnapshotsTierAndRate() {
        Account acct = household('Gold Snapshot', 10000);
        insert acct;

        Test.startTest();
        insert as system bill(acct.Id, 5000, 0);
        Test.stopTest();

        Loyalty_Transaction__c earned = ledgerRow(acct.Id, 'Earn');
        Assert.areEqual('Gold', earned.Earning_Tier__c, 'Tier held before the bill');
        Assert.areEqual(4, earned.Earning_Rate__c, 'Gold rate');
        Assert.areEqual(200, earned.Points_Earned__c, '5000 x 4%');
    }

    // =====================================================================
    // Data integrity and plumbing
    // =====================================================================

    /**
     * The balance is a household total, so two loyalty records for one
     * household is a state the engine refuses to guess its way through.
     */
    @IsTest
    static void testDuplicateLoyaltyRecordsAreRejected() {
        Account acct = household('Double Enrolled', 5000);
        insert acct;
        // The Account flow already created one Loyalty Record; add a second.
        insert new Loyalty_Record__c(
            Account__c = acct.Id,
            Points_Balance__c = 250,
            Total_Points_Earned__c = 250,
            Total_Points_Redeemed__c = 0
        );

        String message;
        Test.startTest();
        try {
            insert as system bill(acct.Id, 3200, 0);
            Assert.fail('A household with two loyalty records should have been rejected');
        } catch (DmlException e) {
            message = e.getDmlMessage(0);
        }
        Test.stopTest();

        Assert.isTrue(
            message.contains('Multiple Loyalty Records'),
            'The error should name the problem. Got: ' + message
        );
    }

    /** Every tier in the slab table has a rate configured. */
    @IsTest
    static void testEveryTierHasAnEarningRate() {
        Map<String, Decimal> rates = LoyaltyEngine.earningRates();

        Assert.areEqual(2, rates.get('Silver'), 'Silver is 2%');
        Assert.areEqual(4, rates.get('Gold'), 'Gold is 4%');
        Assert.areEqual(7, rates.get('Platinum'), 'Platinum is 7%');
        Assert.areEqual(10, rates.get('Diamond'), 'Diamond is 10%');
    }
}