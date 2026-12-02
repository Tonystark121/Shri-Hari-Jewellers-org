/**
 * Every Order that becomes paid is the bill of a sale: it earns loyalty
 * points as it lands, and a gift voucher on it is checked before it is
 * saved.
 *
 * One trigger per object, no logic in the trigger body.
 */
trigger OrderTrigger on Order (before insert, before update, after insert, after update, after delete, after undelete) {

    if (Trigger.isBefore && Trigger.isInsert) {
        OrderTriggerHandler.beforeInsert(Trigger.new);
    }

    if (Trigger.isBefore && Trigger.isUpdate) {
        OrderTriggerHandler.beforeUpdate(Trigger.new, Trigger.oldMap);
    }

    if (Trigger.isAfter && Trigger.isInsert) {
        OrderTriggerHandler.afterInsert(Trigger.new);
    }

    if (Trigger.isAfter && Trigger.isUpdate) {
        OrderTriggerHandler.afterUpdate(Trigger.new, Trigger.oldMap);
    }

    if (Trigger.isAfter && Trigger.isDelete) {
        OrderTriggerHandler.afterDelete(Trigger.old);
    }

    if (Trigger.isAfter && Trigger.isUndelete) {
        OrderTriggerHandler.afterUndelete(Trigger.new);
    }
}
