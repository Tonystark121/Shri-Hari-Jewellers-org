/**
 * Staging Order: one trigger per object, no logic in the trigger body.
 *
 *   - ShreeHariOrderService.stampOrderNotes: the ShreeHari agent's note
 *     stamp on a new shopping order (existing, unchanged).
 *   - ShopifyOrderSyncBatch.startForSavedRecords: a Shopify order is turned
 *     into an Order in real time - a sync run starts as soon as a record
 *     with a Shopify order id arrives, or is set back to New to retry it.
 */
trigger StagingOrderTrigger on Staging_Order__c (after insert, after update) {

    if (Trigger.isAfter && Trigger.isInsert) {
        ShreeHariOrderService.stampOrderNotes(Trigger.new);
        ShopifyOrderSyncBatch.startForSavedRecords(Trigger.new, null);
    }

    if (Trigger.isAfter && Trigger.isUpdate) {
        ShopifyOrderSyncBatch.startForSavedRecords(Trigger.new, Trigger.oldMap);
    }
}
