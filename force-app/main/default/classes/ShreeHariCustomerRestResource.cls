/**
 * Inbound REST endpoint that records Shopify customers in Staging_Customer__c.
 *
 *   POST /services/apexrest/shreehari/v1/customers
 *
 * One customer per call, in the plain Shopify customer shape
 * (https://shopify.dev/docs/api/liquid/objects/customer). A body of the form
 * {"customer": {...}} is also accepted and unwrapped.
 *
 * Every call creates a new Staging Customer record (SC-1, SC-2, ...), so the
 * object is a complete history of what was sent. Each documented property has
 * a field named after it (first_name -> First_Name__c, id -> Id__c,
 * has_avatar? -> Has_Avatar__c). The documentation gives no property a fixed
 * set of values, so there are no picklists. Nothing is converted:
 *
 *   - text, number and true/false properties go to typed fields; numbers and
 *     true/false may also arrive as strings ("5600", "true");
 *   - arrays and nested objects (addresses, default_address, orders,
 *     last_order, tags, metafields, ...) are stored as JSON text; a plain
 *     string (e.g. tags sent as "vip, newsletter") is kept exactly as sent;
 *   - any key that is not a documented customer property is kept in
 *     Additional_Properties__c, so no information is dropped.
 *
 * id is the only required property. null, and an empty string sent for a
 * number or true/false property, mean "no value" and leave the field blank.
 * When a value cannot be stored (wrong type, longer than its field) the whole
 * call is rejected with 400 and a body naming the property and the reason;
 * nothing is saved.
 *
 * Responses use the same envelope as the Product and Order APIs:
 *   201 {success, stagingCustomerId, stagingCustomerNumber, shopifyCustomerId, message}
 *   4xx/5xx {success:false, errorCode, message, field, httpStatus}
 *
 * Several customers may be sent in one call (at most 100): as a JSON array of
 * customers, or as {"customers": [...]}. Each customer of the list is checked and
 * saved on its own; the answer lists every customer in the order sent:
 *   201 / 207 / 400 {success, total, stored, failed, errorCode, message,
 *        results: [{index, success, stagingCustomerId, stagingCustomerNumber,
 *        shopifyCustomerId, message} or {index, success:false, shopifyCustomerId,
 *        errorCode, message, field, httpStatus}]}
 * 201 when every customer is stored, 207 when some are, 400 when none is.
 * A single customer sent as one JSON object is answered exactly as before.
 *
 * Authentication is handled by the platform (Shree Hari Website API External
 * Client App); the integration user needs access to this class and create
 * and read access on Staging_Customer__c and its fields.
 */
@RestResource(urlMapping='/shreehari/v1/customers/*')
global with sharing class ShreeHariCustomerRestResource {

    private static final String CONTENT_TYPE = 'application/json; charset=UTF-8';
    @TestVisible
    private static final String STATUS_NEW = 'New';
    /** The most customers accepted in one call. */
    @TestVisible
    private static final Integer MAX_RECORDS = 100;
    /** {"customers": [...]}: the key of a call that carries several customers. */
    private static final String BULK_KEY = 'customers';
    @TestVisible
    private static final String RECORDS_REJECTED = 'RECORDS_REJECTED';

    private enum Kind { TEXT, NUM, BOOL, JSON_TEXT }

    /**
     * Shopify property -> Staging_Customer__c field, in documentation order.
     * Keys ending in "?" are the Liquid names; the same name without "?" is
     * accepted as well.
     */
    @TestVisible
    private static final List<Mapping> MAPPINGS = new List<Mapping>{
        new Mapping('accepts_marketing', Staging_Customer__c.Accepts_Marketing__c, Kind.BOOL),
        new Mapping('addresses', Staging_Customer__c.Addresses__c, Kind.JSON_TEXT),
        new Mapping('addresses_count', Staging_Customer__c.Addresses_Count__c, Kind.NUM),
        new Mapping('b2b?', Staging_Customer__c.B2B__c, Kind.BOOL),
        new Mapping('company_available_locations', Staging_Customer__c.Company_Available_Locations__c, Kind.JSON_TEXT),
        new Mapping('company_available_locations_count', Staging_Customer__c.Company_Available_Locations_Count__c, Kind.NUM),
        new Mapping('current_company', Staging_Customer__c.Current_Company__c, Kind.JSON_TEXT),
        new Mapping('current_location', Staging_Customer__c.Current_Location__c, Kind.JSON_TEXT),
        new Mapping('default_address', Staging_Customer__c.Default_Address__c, Kind.JSON_TEXT),
        new Mapping('email', Staging_Customer__c.Email__c, Kind.TEXT),
        new Mapping('first_name', Staging_Customer__c.First_Name__c, Kind.TEXT),
        new Mapping('has_account', Staging_Customer__c.Has_Account__c, Kind.BOOL),
        new Mapping('has_avatar?', Staging_Customer__c.Has_Avatar__c, Kind.BOOL),
        new Mapping('id', Staging_Customer__c.Id__c, Kind.TEXT),
        new Mapping('last_name', Staging_Customer__c.Last_Name__c, Kind.TEXT),
        new Mapping('last_order', Staging_Customer__c.Last_Order__c, Kind.JSON_TEXT),
        new Mapping('metafields', Staging_Customer__c.Metafields__c, Kind.JSON_TEXT),
        new Mapping('name', Staging_Customer__c.Name__c, Kind.TEXT),
        new Mapping('orders', Staging_Customer__c.Orders__c, Kind.JSON_TEXT),
        new Mapping('orders_count', Staging_Customer__c.Orders_Count__c, Kind.NUM),
        new Mapping('payment_methods', Staging_Customer__c.Payment_Methods__c, Kind.JSON_TEXT),
        new Mapping('phone', Staging_Customer__c.Phone__c, Kind.TEXT),
        new Mapping('store_credit_account', Staging_Customer__c.Store_Credit_Account__c, Kind.JSON_TEXT),
        new Mapping('tags', Staging_Customer__c.Tags__c, Kind.JSON_TEXT),
        new Mapping('tax_exempt', Staging_Customer__c.Tax_Exempt__c, Kind.BOOL),
        new Mapping('total_spent', Staging_Customer__c.Total_Spent__c, Kind.NUM)
    };

    @TestVisible
    private static final String ADDITIONAL_PROPERTIES = 'additional properties';

    // =====================================================================
    // HTTP entry point
    // =====================================================================

    @HttpPost
    global static void receiveCustomer() {
        RestResponse response = RestContext.response;
        if (response == null) {
            response = new RestResponse();
            RestContext.response = response;
        }
        response.addHeader('Content-Type', CONTENT_TYPE);

        try {
            RestRequest request = RestContext.request;
            String body = (request != null && request.requestBody != null)
                ? request.requestBody.toString()
                : null;

            Object parsed = parseJson(body);
            List<Object> customers = bulkOf(parsed);
            if (customers != null) {
                receiveCustomers(response, customers);
                return;
            }

            Staging_Customer__c record = buildRecord(single(parsed));
            try {
                insert record;
            } catch (DmlException e) {
                throw error('DML_EXCEPTION', 500, null, e.getDmlMessage(0));
            }

            Staging_Customer__c saved = [
                SELECT Id, Name, Id__c FROM Staging_Customer__c WHERE Id = :record.Id WITH SYSTEM_MODE
            ];
            CustomerResponse result = new CustomerResponse();
            result.success = true;
            result.stagingCustomerId = saved.Id;
            result.stagingCustomerNumber = saved.Name;
            result.shopifyCustomerId = saved.Id__c;
            result.message = 'Customer received and stored as ' + saved.Name + '.';

            response.statusCode = 201;
            response.responseBody = Blob.valueOf(JSON.serialize(result, true));

        } catch (ApiException e) {
            writeError(response, e.errorCode, e.httpStatus, e.jsonField, e.getMessage());
            IntegrationLogService.logError(IntegrationLogService.API_CUSTOMER, 'ShreeHariCustomerRestResource', 'receiveCustomer', e);
        } catch (Exception e) {
            writeError(response, 'DML_EXCEPTION', 500, null, e.getMessage());
            IntegrationLogService.logError(IntegrationLogService.API_CUSTOMER, 'ShreeHariCustomerRestResource', 'receiveCustomer', e);
        }
    }

    // =====================================================================
    // Parsing
    // =====================================================================

    /** The body as JSON. Whether it is one customer or a list is decided by bulkOf(). */
    private static Object parseJson(String body) {
        if (String.isBlank(body)) {
            throw badRequest('INVALID_JSON', null, 'Request body is empty. Send one Shopify customer as a JSON object.');
        }
        try {
            return JSON.deserializeUntyped(body);
        } catch (Exception e) {
            throw badRequest('INVALID_JSON', null, 'Request body could not be parsed as JSON: ' + e.getMessage());
        }
    }

    /**
     * The customers of a call that carries several: a JSON array, or an object
     * whose only key is "customers" holding an array. Null for any other body,
     * which is then read as one customer.
     */
    private static List<Object> bulkOf(Object parsed) {
        if (parsed instanceof List<Object>) {
            return (List<Object>) parsed;
        }
        if (parsed instanceof Map<String, Object>) {
            Map<String, Object> wrapper = (Map<String, Object>) parsed;
            if (wrapper.size() == 1 && wrapper.get(BULK_KEY) instanceof List<Object>) {
                return (List<Object>) wrapper.get(BULK_KEY);
            }
        }
        return null;
    }

    private static Map<String, Object> single(Object parsed) {
        if (!(parsed instanceof Map<String, Object>)) {
            throw badRequest(
                'INVALID_JSON', null,
                'Request body must be one customer as a JSON object, or several customers as a JSON array.'
            );
        }
        return unwrapped((Map<String, Object>) parsed);
    }

    /** {"customer": {...}}, the Shopify Admin API / webhook wrapper, is unwrapped. */
    private static Map<String, Object> unwrapped(Map<String, Object> customer) {
        if (customer.size() == 1 && customer.get('customer') instanceof Map<String, Object>) {
            return (Map<String, Object>) customer.get('customer');
        }
        return customer;
    }

    /** One entry of a list of customers. */
    private static Map<String, Object> entry(Object sent) {
        if (!(sent instanceof Map<String, Object>)) {
            throw badRequest('INVALID_JSON', null, 'Each entry of the list must be one customer as a JSON object.');
        }
        return unwrapped((Map<String, Object>) sent);
    }

    /** The id as sent, to name the customer in the result even when it is rejected. */
    private static String sentId(Map<String, Object> customer) {
        Object value = customer.get('id');
        if (value == null || value instanceof Map<String, Object> || value instanceof List<Object>) {
            return null;
        }
        return String.valueOf(value).left(255);
    }

    // =====================================================================
    // Several customers in one call
    // =====================================================================

    /**
     * Stores the customers of a list. Each customer is checked and saved on its
     * own, exactly as a single customer is: a valid one is stored, a rejected
     * one is reported with its position in the list (index, from 0), its id
     * and the same errorCode, message and field a single call would get.
     *
     *   201 every customer stored
     *   207 some stored, some rejected
     *   400 none stored (500 when a rejection was a save failure)
     *
     * An empty list, or more than MAX_RECORDS customers, rejects the whole call.
     */
    private static void receiveCustomers(RestResponse response, List<Object> customers) {
        if (customers.isEmpty()) {
            throw badRequest('INVALID_JSON', null, 'The list of customers is empty. Send at least one customer.');
        }
        if (customers.size() > MAX_RECORDS) {
            throw badRequest(
                'TOO_MANY_RECORDS', null,
                customers.size() + ' customers were sent in one call; at most ' + MAX_RECORDS + ' are accepted. Nothing was saved.'
            );
        }

        // 1. Check every customer; nothing is saved yet
        List<BulkResult> results = new List<BulkResult>();
        List<Staging_Customer__c> records = new List<Staging_Customer__c>();
        List<BulkResult> resultOfRecord = new List<BulkResult>();
        for (Integer i = 0; i < customers.size(); i++) {
            BulkResult result = new BulkResult();
            result.index = i;
            results.add(result);
            try {
                Map<String, Object> customer = entry(customers[i]);
                result.shopifyCustomerId = sentId(customer);
                records.add(buildRecord(customer));
                resultOfRecord.add(result);
            } catch (ApiException e) {
                result.reject(e.errorCode, e.httpStatus, e.jsonField, e.getMessage());
            }
        }

        // 2. Save the valid ones; one that cannot be saved does not stop the others
        List<Database.SaveResult> saves;
        try {
            saves = Database.insert(records, false);
        } catch (DmlException e) {
            throw error('DML_EXCEPTION', 500, null, e.getDmlMessage(0));
        }
        Set<Id> savedIds = new Set<Id>();
        for (Integer i = 0; i < saves.size(); i++) {
            if (saves[i].isSuccess()) {
                resultOfRecord[i].stagingCustomerId = saves[i].getId();
                savedIds.add(saves[i].getId());
            } else {
                resultOfRecord[i].reject('DML_EXCEPTION', 500, null, saves[i].getErrors()[0].getMessage());
            }
        }

        // 3. Answer for each customer, in the order sent
        Map<Id, Staging_Customer__c> saved = new Map<Id, Staging_Customer__c>([
            SELECT Id, Name, Id__c FROM Staging_Customer__c WHERE Id IN :savedIds WITH SYSTEM_MODE
        ]);
        for (BulkResult result : results) {
            Staging_Customer__c row = saved.get(result.stagingCustomerId);
            if (row != null) {
                result.success = true;
                result.stagingCustomerNumber = row.Name;
                result.shopifyCustomerId = row.Id__c;
                result.message = 'Customer received and stored as ' + row.Name + '.';
            }
        }
        writeResults(response, results);
    }

    /** Counts the results, writes the response and logs a call that had rejections. */
    private static void writeResults(RestResponse response, List<BulkResult> results) {
        BulkResponse body = new BulkResponse();
        body.total = results.size();
        body.results = results;

        Integer worstStatus = 400;
        List<String> reasons = new List<String>();
        for (BulkResult result : results) {
            if (result.success) {
                body.stored++;
            } else {
                body.failed++;
                worstStatus = Math.max(worstStatus, result.httpStatus);
                reasons.add('[' + result.index + '] ' + result.message);
            }
        }
        body.success = body.failed == 0;
        body.errorCode = body.failed == 0 ? null : RECORDS_REJECTED;
        body.message = body.stored + ' of ' + body.total + ' customers stored.'
            + (body.failed == 0 ? '' : ' ' + body.failed + ' rejected: see results.');

        response.statusCode = body.failed == 0 ? 201 : (body.stored > 0 ? 207 : worstStatus);
        response.responseBody = Blob.valueOf(JSON.serialize(body, true));

        if (body.failed > 0) {
            IntegrationLogService.logError(
                IntegrationLogService.API_CUSTOMER, 'ShreeHariCustomerRestResource', 'receiveCustomer',
                error(RECORDS_REJECTED, response.statusCode, null,
                    body.failed + ' of ' + body.total + ' customers rejected. ' + String.join(reasons, ' | '))
            );
        }
    }

    // =====================================================================
    // Mapping
    // =====================================================================

    private static Staging_Customer__c buildRecord(Map<String, Object> customer) {
        Staging_Customer__c record = new Staging_Customer__c(Processing_Status__c = STATUS_NEW);
        Set<String> used = new Set<String>();

        for (Mapping m : MAPPINGS) {
            String key = m.keyIn(customer);
            if (key == null) {
                continue;
            }
            used.add(key);
            Object value = customer.get(key);
            if (value == null || isBlankForTypedField(m, value)) {
                continue;
            }
            record.put(m.field, convert(m, key, value));
        }

        if (String.isBlank(record.Id__c)) {
            throw badRequest('MISSING_REQUIRED_FIELD', 'id', 'id is required: the Shopify customer ID.');
        }

        Map<String, Object> additional = new Map<String, Object>();
        for (String key : customer.keySet()) {
            if (!used.contains(key)) {
                additional.put(key, customer.get(key));
            }
        }
        if (!additional.isEmpty()) {
            String text = JSON.serialize(additional);
            checkLength(Staging_Customer__c.Additional_Properties__c, ADDITIONAL_PROPERTIES, text);
            record.Additional_Properties__c = text;
        }
        return record;
    }

    /** An empty string has no meaning for a number or true/false: it is "no value". */
    private static Boolean isBlankForTypedField(Mapping m, Object value) {
        return (m.kind == Kind.NUM || m.kind == Kind.BOOL)
            && value instanceof String && String.isBlank((String) value);
    }

    private static Object convert(Mapping m, String key, Object value) {
        switch on m.kind {
            when TEXT {
                if (value instanceof Map<String, Object> || value instanceof List<Object>) {
                    throw badRequest('INVALID_TYPE', key, key + ' must be text, but an object or array was sent.');
                }
                String text = String.valueOf(value);
                checkLength(m.field, key, text);
                return text;
            }
            when NUM {
                return toNumber(m.field, key, value);
            }
            when BOOL {
                return toBoolean(key, value);
            }
            when else {
                String text = (value instanceof String) ? (String) value : JSON.serialize(value);
                checkLength(m.field, key, text);
                return text;
            }
        }
    }

    private static Decimal toNumber(Schema.SObjectField field, String key, Object value) {
        Decimal result;
        if (value instanceof Decimal || value instanceof Integer || value instanceof Long || value instanceof Double) {
            result = Decimal.valueOf(String.valueOf(value));
        } else if (value instanceof String) {
            try {
                result = Decimal.valueOf(((String) value).trim());
            } catch (Exception e) {
                result = null;
            }
        }
        if (result == null) {
            throw badRequest('INVALID_NUMBER', key, key + ' must be a number, but "' + String.valueOf(value) + '" was sent.');
        }
        Schema.DescribeFieldResult d = field.getDescribe();
        Integer maxDigits = d.getPrecision() - d.getScale();
        Integer digits = result.abs().setScale(0, RoundingMode.DOWN).toPlainString().length();
        if (digits > maxDigits) {
            throw badRequest('VALUE_TOO_LONG', key, key + ' is too large: at most ' + maxDigits + ' digits before the decimal point are allowed.');
        }
        return result;
    }

    private static Boolean toBoolean(String key, Object value) {
        if (value instanceof Boolean) {
            return (Boolean) value;
        }
        if (value instanceof String) {
            String text = ((String) value).trim().toLowerCase();
            if (text == 'true') {
                return true;
            }
            if (text == 'false') {
                return false;
            }
        }
        throw badRequest('INVALID_BOOLEAN', key, key + ' must be true or false, but "' + String.valueOf(value) + '" was sent.');
    }

    private static void checkLength(Schema.SObjectField field, String key, String text) {
        Integer maxLength = field.getDescribe().getLength();
        if (text.length() > maxLength) {
            throw badRequest(
                'VALUE_TOO_LONG',
                key,
                key + ' is ' + text.length() + ' characters long; at most ' + maxLength + ' can be stored.'
            );
        }
    }

    // =====================================================================
    // Responses and errors
    // =====================================================================

    private static void writeError(
        RestResponse response,
        String errorCode,
        Integer httpStatus,
        String jsonField,
        String message
    ) {
        Integer status = (httpStatus == null) ? 500 : httpStatus;

        JSONGenerator json = JSON.createGenerator(true);
        json.writeStartObject();
        json.writeBooleanField('success', false);
        json.writeStringField('errorCode', errorCode);
        json.writeStringField('message', message == null ? '' : message);
        if (String.isNotBlank(jsonField)) {
            json.writeStringField('field', jsonField);
        }
        json.writeNumberField('httpStatus', status);
        json.writeEndObject();

        response.statusCode = status;
        response.responseBody = Blob.valueOf(json.getAsString());
    }

    private static ApiException error(String errorCode, Integer httpStatus, String jsonField, String message) {
        ApiException e = new ApiException(message);
        e.errorCode = errorCode;
        e.httpStatus = httpStatus;
        e.jsonField = jsonField;
        return e;
    }

    private static ApiException badRequest(String errorCode, String jsonField, String message) {
        return error(errorCode, 400, jsonField, message);
    }

    // =====================================================================
    // Inner types
    // =====================================================================

    @TestVisible
    private class Mapping {
        public final String key;
        public final Schema.SObjectField field;
        public final Kind kind;

        public Mapping(String key, Schema.SObjectField field, Kind kind) {
            this.key = key;
            this.field = field;
            this.kind = kind;
        }

        /** The key present in the payload: the documented name, or it without a trailing "?". */
        public String keyIn(Map<String, Object> customer) {
            if (customer.containsKey(key)) {
                return key;
            }
            String plain = key.removeEnd('?');
            return (plain != key && customer.containsKey(plain)) ? plain : null;
        }
    }

    global class CustomerResponse {
        public Boolean success;
        public Id stagingCustomerId;
        public String stagingCustomerNumber;
        public String shopifyCustomerId;
        public String message;
    }

    /** The answer to a call that carried several customers. */
    public class BulkResponse {
        public Boolean success;
        public Integer total;
        public Integer stored = 0;
        public Integer failed = 0;
        public String errorCode;
        public String message;
        public List<BulkResult> results;
    }

    /** One customer of the list: what a single call would have answered, with its position. */
    public class BulkResult {
        public Integer index;
        public Boolean success = false;
        public Id stagingCustomerId;
        public String stagingCustomerNumber;
        public String shopifyCustomerId;
        public String errorCode;
        public String message;
        public String field;
        public Integer httpStatus;

        public void reject(String errorCode, Integer httpStatus, String jsonField, String message) {
            this.success = false;
            this.stagingCustomerId = null;
            this.errorCode = errorCode;
            this.httpStatus = httpStatus == null ? 500 : httpStatus;
            this.field = jsonField;
            this.message = message;
        }
    }

    public class ApiException extends Exception {
        public String errorCode;
        public Integer httpStatus;
        public String jsonField;
    }
}
