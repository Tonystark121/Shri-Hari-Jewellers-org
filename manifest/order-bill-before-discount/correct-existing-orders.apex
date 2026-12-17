// Adds the discount back to Bill Amount on Shopify orders synced before the fix.
// Run only AFTER the new GiftVoucherRedemption is deployed, or Net Amount would rise with the bill.
// Safe to run twice: only a bill that is still "after discount" is changed.
List<Order> fixes = new List<Order>();
for (Order o : [
    SELECT Id, Bill_Amount__c, Total_Discounts__c, Line_Items_Subtotal_Price__c, Shipping_Price__c, Total_Duties__c
    FROM Order
    WHERE Shopify_Order_Id__c != null AND Total_Discounts__c > 0 AND Bill_Amount__c != null
]) {
    Decimal full = (o.Line_Items_Subtotal_Price__c == null ? 0 : o.Line_Items_Subtotal_Price__c)
        + (o.Shipping_Price__c == null ? 0 : o.Shipping_Price__c)
        + (o.Total_Duties__c == null ? 0 : o.Total_Duties__c);
    if (Math.abs(o.Bill_Amount__c + o.Total_Discounts__c - full) < 1) {
        fixes.add(new Order(Id = o.Id, Bill_Amount__c = o.Bill_Amount__c + o.Total_Discounts__c));
    }
}
update fixes;
System.debug('Corrected orders: ' + fixes.size());
