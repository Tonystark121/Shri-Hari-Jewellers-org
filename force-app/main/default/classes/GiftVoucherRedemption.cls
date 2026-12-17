/**
 * @description
 * Redemptions on an Order (the bill), as reported by the till.
 *
 * POS decides the redemption; Salesforce records it. The bill carries what
 * happened at the till:
 *   - Points Redeemed (any whole number, 0 for none) - LoyaltyEngine deducts
 *     them from the balance after the bill is saved,
 *   - a gift voucher: Voucher Code, Offer Type, Face Value (Fixed Price) or
 *     Discount Percentage (Percentage), Voucher Discount in rupees and the
 *     Redemption Channel.
 * Both may appear on the same bill.
 *
 * Called by OrderTriggerHandler for every Order that becomes paid, so every
 * bill is checked however it is created (Convert screen, Shopify, POS, data
 * load). A bill
 * is rejected, with the reason, when:
 *   - a reported figure is missing or impossible (negative points, a voucher
 *     discount or points above the bill),
 *   - the voucher code is not in Salesforce, belongs to another customer,
 *     is not Active (already Redeemed, Cancelled or Expired) or is past its
 *     Expiry Date,
 *   - the same voucher is on two bills in one save.
 * The voucher's own offer, face value and bill range are not re-checked:
 * POS applied the offer, and its figures are kept on the bill.
 *
 * Net Amount = Bill Amount - Total Discounts - Voucher Discount - Points Redeemed: what the
 * customer really paid. Points are earned on it, and Last 12 Month Spend and
 * CLV are totals of it. Once a bill is processed it follows every later
 * change of the Amount, and the redemption itself is locked
 * (beforeSaveOfProcessed).
 *
 * Vouchers are read and updated in system mode: the user or integration
 * saving the order does not need access to the voucher records.
 */
public with sharing class GiftVoucherRedemption {

    @TestVisible
    private static final String REJECTED = 'The bill was not saved: ';

    @TestVisible
    private static final String REDEMPTION_LOCKED =
        'Points Redeemed and the gift voucher cannot be changed once the Order is paid. '
        + 'Cancel the Order to give them back, then enter it again.';

    private static final String STATUS_ACTIVE = 'Active';
    private static final String STATUS_REDEEMED = 'Redeemed';
    private static final String STATUS_EXPIRED = 'Expired';
    private static final String OFFER_FIXED = 'Fixed Price';
    private static final String OFFER_PERCENTAGE = 'Percentage';

    // =====================================================================
    // Before the save of an Order that is becoming paid
    // =====================================================================

    /**
     * @description
     * Checks the reported redemptions, links the voucher and stamps Net
     * Amount. The vouchers are locked (FOR UPDATE), so two bills saved at the
     * same moment cannot both redeem the same voucher.
     */
    public static void beforeSave(List<Order> bills) {
        Set<String> codes = new Set<String>();
        List<Order> voucherBills = new List<Order>();

        for (Order bill : bills) {
            // Only the system links the voucher record.
            bill.Gift_Voucher__c = null;
            bill.Points_Redeemed__c = bill.Points_Redeemed__c == null ? 0 : bill.Points_Redeemed__c;

            String problem = String.isBlank(bill.Voucher_Code__c) ? problemWithoutVoucher(bill) : problemWithVoucherDetails(bill);
            if (problem == null) {
                problem = problemWithPoints(bill);
            }
            if (problem != null) {
                bill.addError(REJECTED + problem);
                continue;
            }

            bill.Net_Amount__c = netAmountOf(bill);

            if (String.isNotBlank(bill.Voucher_Code__c)) {
                bill.Voucher_Code__c = bill.Voucher_Code__c.trim();
                codes.add(bill.Voucher_Code__c);
                voucherBills.add(bill);
            }
        }

        if (codes.isEmpty()) {
            return;
        }

        Map<String, Gift_Voucher__c> voucherByCode = new Map<String, Gift_Voucher__c>();
        for (Gift_Voucher__c voucher : [
            SELECT Id, Account__c, Voucher_Code__c, Status__c, Expiry_Date__c
            FROM Gift_Voucher__c
            WHERE Voucher_Code__c IN :codes
            WITH SYSTEM_MODE
            FOR UPDATE
        ]) {
            voucherByCode.put(voucher.Voucher_Code__c.toLowerCase(), voucher);
        }

        Set<Id> usedInThisSave = new Set<Id>();
        for (Order bill : voucherBills) {
            Gift_Voucher__c voucher = voucherByCode.get(bill.Voucher_Code__c.toLowerCase());
            Date billDate = bill.Purchase_Date__c == null ? Date.today() : bill.Purchase_Date__c.date();
            String problem = problemWith(voucher, bill.Voucher_Code__c, bill.AccountId, billDate);

            if (problem == null && usedInThisSave.contains(voucher.Id)) {
                problem = 'voucher ' + bill.Voucher_Code__c + ' is on another bill in the same save.';
            }
            if (problem != null) {
                bill.addError(REJECTED + problem);
                continue;
            }

            usedInThisSave.add(voucher.Id);
            bill.Gift_Voucher__c = voucher.Id;
        }
    }

    // =====================================================================
    // Before every later save of an Order already processed as paid
    // =====================================================================

    /**
     * @description
     * Called by OrderTriggerHandler for every update of an Order whose
     * loyalty was already processed, whoever makes it - the Shopify sync, a
     * user, POS, a data load:
     *   - the redemption is locked: the points have left the balance and the
     *     voucher is Redeemed, so changing the figures on the bill would
     *     only make the two disagree;
     *   - the bill cannot fall below what was redeemed on it;
     *   - Net Amount is calculated again, so it always agrees with the bill,
     *     also when it was typed in by hand.
     */
    public static void beforeSaveOfProcessed(List<Order> bills, Map<Id, Order> oldBills) {
        for (Order bill : bills) {
            Order old = oldBills.get(bill.Id);

            if (redemptionChanged(bill, old)) {
                bill.addError(REDEMPTION_LOCKED);
                continue;
            }

            Decimal redeemed = zeroIfNull(bill.Voucher_Discount__c) + zeroIfNull(bill.Points_Redeemed__c);
            Decimal discounted = amountAfterDiscounts(bill);
            if (discounted != amountAfterDiscounts(old) && redeemed > 0 && discounted < redeemed) {
                bill.addError(
                    REJECTED + 'the bill Amount after discounts (' + rupees(discounted)
                    + ') is less than the voucher discount and points already redeemed on it (' + rupees(redeemed) + ').'
                );
                continue;
            }

            bill.Net_Amount__c = netAmountOf(bill);
        }
    }

    private static Boolean redemptionChanged(Order bill, Order old) {
        return zeroIfNull(bill.Points_Redeemed__c) != zeroIfNull(old.Points_Redeemed__c)
            || zeroIfNull(bill.Voucher_Discount__c) != zeroIfNull(old.Voucher_Discount__c)
            || bill.Voucher_Code__c != old.Voucher_Code__c
            || bill.Gift_Voucher__c != old.Gift_Voucher__c
            || bill.Voucher_Offer_Type__c != old.Voucher_Offer_Type__c
            || bill.Voucher_Face_Value__c != old.Voucher_Face_Value__c
            || bill.Voucher_Discount_Percentage__c != old.Voucher_Discount_Percentage__c
            || bill.Voucher_Redemption_Channel__c != old.Voucher_Redemption_Channel__c;
    }

    /** What the customer really paid: the bill less its discounts, the voucher discount and the points (Rs. 1 each). */
    private static Decimal netAmountOf(Order bill) {
        return amountAfterDiscounts(bill) - zeroIfNull(bill.Voucher_Discount__c) - zeroIfNull(bill.Points_Redeemed__c);
    }

    /** Bill Amount is the price before discounts; Total Discounts is what Shopify took off it. */
    private static Decimal amountAfterDiscounts(Order bill) {
        return zeroIfNull(bill.Bill_Amount__c) - zeroIfNull(bill.Total_Discounts__c);
    }

    private static Decimal zeroIfNull(Decimal value) {
        return value == null ? 0 : value;
    }

    // =====================================================================
    // After the save
    // =====================================================================

    /**
     * @description
     * Marks each redeemed voucher: Status Redeemed, Redemption Date = the
     * purchase date, Redemption Channel = the bill's Voucher Redemption
     * Channel.
     */
    public static void afterSave(List<Order> bills) {
        List<Gift_Voucher__c> redeemed = new List<Gift_Voucher__c>();
        for (Order bill : bills) {
            if (bill.Gift_Voucher__c == null) {
                continue;
            }
            redeemed.add(new Gift_Voucher__c(
                Id = bill.Gift_Voucher__c,
                Status__c = STATUS_REDEEMED,
                Redemption_Date__c = bill.Purchase_Date__c == null ? Date.today() : bill.Purchase_Date__c.date(),
                Redemption_Channel__c = bill.Voucher_Redemption_Channel__c
            ));
        }
        if (!redeemed.isEmpty()) {
            update as system redeemed;
        }
    }

    /**
     * @description
     * Called by OrderTriggerHandler for orders that have just been
     * cancelled. The voucher a cancelled bill redeemed can be used again:
     * Status back to Active - or Expired when its Expiry Date has passed -
     * and Redemption Date and Redemption Channel cleared. Only a voucher
     * still Redeemed is touched; one that was changed by hand since is left
     * as it is - and so is one that another bill, still standing, has
     * redeemed since (a voucher set back to Active by hand and used again):
     * that redemption is not this order's to undo. The cancelled Order keeps
     * its link to the voucher as history.
     */
    public static void reopenVouchers(List<Order> cancelledBills) {
        Set<Id> voucherIds = new Set<Id>();
        for (Order bill : cancelledBills) {
            if (bill.Gift_Voucher__c != null) {
                voucherIds.add(bill.Gift_Voucher__c);
            }
        }
        if (voucherIds.isEmpty()) {
            return;
        }

        // A voucher another bill redeemed, and still holds, stays Redeemed.
        for (Order other : [
            SELECT Gift_Voucher__c
            FROM Order
            WHERE Gift_Voucher__c IN :voucherIds
              AND Id NOT IN :cancelledBills
              AND Loyalty_Processed_At__c != null
              AND Loyalty_Reversed_At__c = null
            WITH SYSTEM_MODE
        ]) {
            voucherIds.remove(other.Gift_Voucher__c);
        }

        Date today = Date.today();
        List<Gift_Voucher__c> reopened = new List<Gift_Voucher__c>();
        for (Gift_Voucher__c voucher : [
            SELECT Id, Status__c, Expiry_Date__c
            FROM Gift_Voucher__c
            WHERE Id IN :voucherIds
            WITH SYSTEM_MODE
            FOR UPDATE
        ]) {
            if (voucher.Status__c != STATUS_REDEEMED) {
                continue;
            }
            Boolean stillValid = voucher.Expiry_Date__c == null || voucher.Expiry_Date__c >= today;
            reopened.add(new Gift_Voucher__c(
                Id = voucher.Id,
                Status__c = stillValid ? STATUS_ACTIVE : STATUS_EXPIRED,
                Redemption_Date__c = null,
                Redemption_Channel__c = null
            ));
        }
        if (!reopened.isEmpty()) {
            update as system reopened;
        }
    }

    // =====================================================================
    // Rules
    // =====================================================================

    /** A bill without a voucher code must not carry a voucher discount; other voucher details are cleared. */
    private static String problemWithoutVoucher(Order bill) {
        if (bill.Voucher_Discount__c != null && bill.Voucher_Discount__c != 0) {
            return 'a Voucher Discount is reported without a Voucher Code.';
        }
        bill.Voucher_Discount__c = 0;
        bill.Voucher_Offer_Type__c = null;
        bill.Voucher_Face_Value__c = null;
        bill.Voucher_Discount_Percentage__c = null;
        bill.Voucher_Redemption_Channel__c = null;
        return null;
    }

    /** Why the reported voucher details are incomplete or impossible, or null when they are fine. */
    @TestVisible
    private static String problemWithVoucherDetails(Order bill) {
        String code = bill.Voucher_Code__c.trim();
        Decimal amount = amountAfterDiscounts(bill);

        if (bill.Voucher_Offer_Type__c != OFFER_FIXED && bill.Voucher_Offer_Type__c != OFFER_PERCENTAGE) {
            return 'enter the Voucher Offer Type (Fixed Price or Percentage) of voucher ' + code + '.';
        }
        if (bill.Voucher_Offer_Type__c == OFFER_FIXED && (bill.Voucher_Face_Value__c == null || bill.Voucher_Face_Value__c <= 0)) {
            return 'enter the Voucher Face Value of voucher ' + code + '.';
        }
        if (bill.Voucher_Offer_Type__c == OFFER_PERCENTAGE
            && (bill.Voucher_Discount_Percentage__c == null || bill.Voucher_Discount_Percentage__c <= 0 || bill.Voucher_Discount_Percentage__c > 100)) {
            return 'enter the Voucher Discount Percentage (more than 0, up to 100) of voucher ' + code + '.';
        }
        if (bill.Voucher_Discount__c == null || bill.Voucher_Discount__c <= 0) {
            return 'enter the Voucher Discount (rupees taken off the bill) of voucher ' + code + '.';
        }
        if (bill.Voucher_Discount__c > amount) {
            return 'the Voucher Discount (' + rupees(bill.Voucher_Discount__c) + ') is more than the bill Amount (' + rupees(amount) + ').';
        }
        if (String.isBlank(bill.Voucher_Redemption_Channel__c)) {
            return 'select the Voucher Redemption Channel of voucher ' + code + '.';
        }
        return null;
    }

    /** Why the reported points are impossible on this bill, or null when they are fine. */
    @TestVisible
    private static String problemWithPoints(Order bill) {
        Decimal points = bill.Points_Redeemed__c;
        if (points < 0 || points != points.round(System.RoundingMode.DOWN)) {
            return 'Points Redeemed must be a whole number of 0 or more.';
        }
        // A return (negative Amount) reports no points, so only a redemption is compared with the bill.
        Decimal payable = amountAfterDiscounts(bill) - zeroIfNull(bill.Voucher_Discount__c);
        if (points > 0 && points > payable) {
            return 'Points Redeemed (' + points.intValue() + ') is more than the bill after the voucher discount (' + rupees(payable) + ').';
        }
        return null;
    }

    /** Why the voucher cannot be recorded as redeemed on this bill, or null when it can. */
    @TestVisible
    private static String problemWith(Gift_Voucher__c voucher, String code, Id accountId, Date billDate) {
        if (voucher == null) {
            return 'voucher ' + code + ' is not in Salesforce. Check the code on the POS bill.';
        }
        if (voucher.Account__c != accountId) {
            return 'voucher ' + code + ' belongs to another customer.';
        }
        if (voucher.Status__c != STATUS_ACTIVE) {
            return 'voucher ' + code + ' is ' + (String.isBlank(voucher.Status__c) ? 'not Active' : voucher.Status__c) + ' in Salesforce.';
        }
        if (voucher.Expiry_Date__c != null && voucher.Expiry_Date__c < billDate) {
            return 'voucher ' + code + ' expired on ' + voucher.Expiry_Date__c.format() + '.';
        }
        return null;
    }

    private static String rupees(Decimal value) {
        return '₹' + (value == null ? '0' : value.setScale(2).format());
    }
}