/**
 * @description
 * Customer and bill handling: a Lead becomes a customer only when it buys.
 *
 * Convert a Lead with its first bill (Convert button on Lead):
 *   1. find the customer - the Account staff picked on the screen, or a new
 *      one when they chose to create it. Without either (the POS API,
 *      later), an Account that already has the Lead's phone, WhatsApp number
 *      or email (or a Contact under it that has) is used. A new Account
 *      carries the Lead's phone, WhatsApp number, email, WA / SMS / Email
 *      opt-ins and personal details
 *      (name: the Company when a user typed it (B2B), else "<Name> Family"
 *      (B2C), e.g. Asha Mehta Family). An existing Account keeps every value
 *      it has; its blank Email, WhatsApp Number and Business Type ("Unknown"
 *      counts as blank) are filled from the Lead, and an opt-in the Lead has
 *      is ticked on it (an opt-in is never unticked), and the Lead's Description
 *      (the product description) is added to
 *      the Account's on a new line. The Lead's name is added to the
 *      Account's name when both have the same Business Type: a B2C Lead to a
 *      B2C family Account - "Mehta Family (Asha)" + Rohit Mehta becomes
 *      "Mehta Family (Asha, Rohit)" (familyAccountNameWith) - and a B2B Lead
 *      to a B2B Account - "test user" + Rakesh Jain becomes "test user &
 *      Rakesh Jain" (businessAccountNameWith). Across types, or when the
 *      Account's Business Type is blank or Unknown, the name is kept,
 *   2. save the bill on that Account as an Order with one Order Product
 *      per product bought (priced from the Standard Price Book) and
 *      activate it - an Activated Order is a completed, paid sale. Its
 *      billing and shipping address are the Lead's, else the Account's
 *      (fillAddresses),
 *   3. convert the Lead into that Account with Salesforce's own conversion,
 *      which creates a new Contact on the Account from the Lead's details -
 *      or, when a Contact there already has the Lead's name, phone and
 *      email, merges into it - keeps the Lead history and creates no
 *      Opportunity. A new Contact also gets the Lead's Date of Birth
 *      (Birthdate), Anniversary Date and Marital Status; a merged one is
 *      left as it is.
 * Staff have already compared the matches, so the platform's duplicate
 * alerts do not stop the new Account or Contact.
 * The three steps succeed or fail together for each Lead.
 *
 * Leads cannot be converted any other way: LeadTriggerHandler rejects a
 * conversion unless isConverting() is true, which only this class sets.
 *
 * This class does NOT call LeadTriggerHandler. The matching and naming helpers
 * it needs are private copies in the "Own copies" sections below, so the two
 * classes no longer depend on each other in both directions.
 *
 * The methods take lists so bulk callers (the POS bill API, later) can use
 * them. When one Lead fails, the whole attempt is rolled back and the rest
 * are saved again without it.
 *
 * Runs without sharing and writes in system mode: an existing customer must
 * be found even when the user cannot see it, and the screen is the gate.
 */
public class LeadConversionTransactionService {

    // Database.convertLead accepts at most 200 Leads per call.
    private static final Integer CONVERT_CHUNK_SIZE = 200;
    private static final Integer ACCOUNT_NAME_MAX_LENGTH = 255;
    /** The Account default: a placeholder, so it is replaced like a blank. */
    private static final String BUSINESS_TYPE_UNKNOWN = 'Unknown';
    private static final String BUSINESS_TYPE_B2B = 'B2B';
    private static final String BUSINESS_TYPE_B2C = 'B2C';
    private static final String FAMILY_SUFFIX = ' Family';
    private static final String MEMBER_SEPARATOR = ' & ';
    private static final String ORDER_STATUS_DRAFT = 'Draft';
    private static final String ORDER_STATUS_ACTIVATED = 'Activated';
    private static final String CHANNEL_STORE = 'Store';
    private static final String PAYMENT_STATUS_PAID = 'paid';

    /** True only while this class converts Leads; see LeadTriggerHandler. */
    private static Boolean converting = false;

    public static Boolean isConverting() {
        return converting;
    }

    // =====================================================================
    // Invocable action (Convert flow)
    // =====================================================================

    public class ConvertRequest {
        @InvocableVariable(label='Lead Id' description='The Lead that bought.' required=true)
        public Id leadId;

        @InvocableVariable(label='Account Name' description='Name for a new Account. Leave blank for "<Name> Family" (B2C) or the company (B2B). Not used when the Lead is an existing customer.')
        public String accountName;

        // Text, not Id: a screen with nothing picked sends an empty value, which an Id input rejects.
        @InvocableVariable(label='Existing Account Id' description='The existing customer Account picked on the screen. The bill is added to it and the Lead converted into it. Blank when none was picked.')
        public String accountId;

        @InvocableVariable(label='Create New Account' description='True to create a new Account even when the phone or email matches an existing customer. Existing Account Id is then ignored.')
        public Boolean createNewAccount;

        @InvocableVariable(label='Order' description='Unsaved Order with the bill details (Bill Number, Bill Amount, Purchase Date, redemption). Account, status, price book and channel are filled in by the service.' required=true)
        public Order orderRecord;

        @InvocableVariable(label='Order Products' description='One unsaved Order Product per product bought, with Product2Id and Quantity. Unit Price comes from the Standard Price Book. At least one is required.' required=true)
        public List<OrderItem> lines;
    }

    public class ConvertResult {
        @InvocableVariable(label='Is Success' description='True when the Account, the bill and the conversion were all saved.')
        public Boolean isSuccess;

        @InvocableVariable(label='Error Message' description='Why nothing was saved. Blank on success.')
        public String errorMessage;

        @InvocableVariable(label='Is Existing Customer' description='True when the bill was added to an Account that already existed.')
        public Boolean isExistingCustomer;

        @InvocableVariable(label='Account Id')
        public Id accountId;

        @InvocableVariable(label='Account Name')
        public String accountName;

        @InvocableVariable(label='Contact Id')
        public Id contactId;

        @InvocableVariable(label='Order Id')
        public Id orderId;
    }

    @InvocableMethod(
        label='Convert Lead with Bill'
        description='Finds or creates the customer Account, saves the bill on it and converts the Lead into it. All or nothing per Lead.'
        category='Lead'
    )
    public static List<ConvertResult> convertWithBill(List<ConvertRequest> requests) {
        List<ConvertResult> results = new List<ConvertResult>();
        for (ConvertRequest request : requests) {
            ConvertResult result = new ConvertResult();
            result.isSuccess = false;
            result.isExistingCustomer = false;
            results.add(result);
        }

        // 1. Requests that can be attempted ----------------------------------
        Map<Id, Lead> leadsById = lockLeads(requests);
        Map<Id, Account> pickedAccounts = pickedAccounts(requests);
        List<Integer> pending = new List<Integer>();
        Set<Id> leadsSeen = new Set<Id>();

        for (Integer i = 0; i < requests.size(); i++) {
            ConvertRequest request = requests[i];
            Lead leadRecord = request.leadId == null ? null : leadsById.get(request.leadId);

            if (leadRecord == null) {
                results[i].errorMessage = 'The Lead could not be found. It may have been deleted.';
            } else if (leadRecord.IsConverted) {
                results[i].errorMessage = 'This Lead is already converted.';
            } else if (leadsSeen.contains(leadRecord.Id)) {
                results[i].errorMessage = 'This Lead was sent more than once.';
            } else if (request.orderRecord == null) {
                results[i].errorMessage = 'Bill details are required to convert a Lead.';
            } else if (request.lines == null || request.lines.isEmpty()) {
                results[i].errorMessage = 'At least one product is required to convert a Lead.';
            } else if (lineWithoutProduct(request.lines)) {
                results[i].errorMessage = 'Every product of the bill needs a Product.';
            } else if (isPicked(request) && !pickedAccounts.containsKey(pickedAccountId(request))) {
                results[i].errorMessage = 'The selected customer Account could not be found. It may have been deleted.';
            } else if (accountNameFor(request, leadRecord).length() > ACCOUNT_NAME_MAX_LENGTH) {
                results[i].errorMessage = 'Account Name can be at most ' + ACCOUNT_NAME_MAX_LENGTH + ' characters.';
            } else {
                leadsSeen.add(leadRecord.Id);
                pending.add(i);
            }
        }

        // 2. Existing customers ----------------------------------------------
        Map<Integer, Customer> customerByRequest =
            existingCustomers(pending, requests, leadsById, pickedAccounts);

        // 3. Save; on any failure roll back and retry without the failed Leads
        while (!pending.isEmpty()) {
            Savepoint beforeAttempt = Database.setSavepoint();
            Map<Integer, String> failures = attempt(pending, requests, leadsById, customerByRequest, results);

            if (failures.isEmpty()) {
                break;
            }

            Database.rollback(beforeAttempt);

            List<Integer> stillPending = new List<Integer>();
            for (Integer i : pending) {
                ConvertResult result = results[i];
                result.isSuccess = false;
                result.accountId = null;
                result.accountName = null;
                result.contactId = null;
                result.orderId = null;
                if (failures.containsKey(i)) {
                    result.errorMessage = failures.get(i);
                } else {
                    stillPending.add(i);
                }
            }
            pending = stillPending;
        }

        return results;
    }

    // =====================================================================
    // Save
    // =====================================================================

    /**
     * Account (new customers only), then the Order with its Order Products,
     * then conversion. Returns the
     * requests that failed with their reason; stops at the first step with a
     * failure because the caller rolls the attempt back anyway.
     */
    private static Map<Integer, String> attempt(
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById,
        Map<Integer, Customer> customerByRequest,
        List<ConvertResult> results
    ) {
        Map<Integer, String> failures = new Map<Integer, String>();
        Map<Integer, Id> accountIdByRequest = new Map<Integer, Id>();
        Map<Integer, String> accountNameByRequest = new Map<Integer, String>();

        // Account ------------------------------------------------------------
        List<Integer> newCustomers = new List<Integer>();
        List<Account> accounts = new List<Account>();
        for (Integer i : pending) {
            Customer customer = customerByRequest.get(i);
            if (customer != null) {
                accountIdByRequest.put(i, customer.accountId);
                accountNameByRequest.put(i, customer.accountName);
            } else {
                newCustomers.add(i);
                accounts.add(newAccountFor(requests[i], leadsById.get(requests[i].leadId)));
            }
        }

        if (!accounts.isEmpty()) {
            List<Database.SaveResult> saves = Database.insert(accounts, saveDespiteDuplicates(), AccessLevel.SYSTEM_MODE);
            for (Integer position = 0; position < saves.size(); position++) {
                Integer i = newCustomers[position];
                if (saves[position].isSuccess()) {
                    accountIdByRequest.put(i, saves[position].getId());
                    accountNameByRequest.put(i, accounts[position].Name);
                } else {
                    failures.put(i, 'The Account could not be created: ' + messageFrom(saves[position].getErrors()));
                }
            }
            if (!failures.isEmpty()) {
                return failures;
            }
        }

        // Existing customers: their blank details and family name -----------
        Map<Id, String> customerNames = new Map<Id, String>();
        failures = fillBlankDetails(pending, requests, leadsById, customerByRequest, customerNames);
        if (!failures.isEmpty()) {
            return failures;
        }
        for (Integer i : pending) {
            Customer customer = customerByRequest.get(i);
            if (customer != null && customerNames.containsKey(customer.accountId)) {
                accountNameByRequest.put(i, customerNames.get(customer.accountId));
            }
        }

        // The bill: an Order with its Order Products ------------------------
        Map<Id, PricebookEntry> standardPrices = standardPrices(pending, requests, failures);
        if (!failures.isEmpty()) {
            return failures;
        }

        List<Order> orders = new List<Order>();
        for (Integer i : pending) {
            // A copy, so a rolled-back attempt leaves no Id on the caller's record.
            Order orderRecord = requests[i].orderRecord.clone(false, true);
            orderRecord.AccountId = accountIdByRequest.get(i);
            orderRecord.Status = ORDER_STATUS_DRAFT;
            orderRecord.Pricebook2Id = standardPriceBookId();
            if (orderRecordTypeId() != null) {
                orderRecord.RecordTypeId = orderRecordTypeId();
            }
            if (String.isBlank(orderRecord.Channel__c)) {
                orderRecord.Channel__c = CHANNEL_STORE;
            }
            if (String.isBlank(orderRecord.Payment_Status__c)) {
                // A bill exists because the customer paid.
                orderRecord.Payment_Status__c = PAYMENT_STATUS_PAID;
            }
            if (orderRecord.EffectiveDate == null) {
                orderRecord.EffectiveDate = orderRecord.Purchase_Date__c == null
                    ? Date.today()
                    : orderRecord.Purchase_Date__c.date();
            }
            orders.add(orderRecord);
        }
        fillAddresses(orders, pending, requests, leadsById, customerByRequest);

        List<Database.SaveResult> orderSaves = Database.insert(orders, false, AccessLevel.SYSTEM_MODE);
        for (Integer position = 0; position < orderSaves.size(); position++) {
            if (!orderSaves[position].isSuccess()) {
                failures.put(pending[position], orderMessageFrom(orders[position], orderSaves[position].getErrors()));
            }
        }
        if (!failures.isEmpty()) {
            return failures;
        }

        // One Order Product per product bought, priced from the Standard Price Book
        List<OrderItem> lines = new List<OrderItem>();
        List<Integer> requestOfLine = new List<Integer>();
        for (Integer position = 0; position < pending.size(); position++) {
            Integer i = pending[position];
            for (OrderItem sent : requests[i].lines) {
                PricebookEntry price = standardPrices.get(sent.Product2Id);
                lines.add(new OrderItem(
                    OrderId = orders[position].Id,
                    PricebookEntryId = price.Id,
                    Quantity = sent.Quantity,
                    UnitPrice = sent.UnitPrice == null ? price.UnitPrice : sent.UnitPrice,
                    Description = sent.Description
                ));
                requestOfLine.add(i);
            }
        }

        List<Database.SaveResult> lineSaves = Database.insert(lines, false, AccessLevel.SYSTEM_MODE);
        for (Integer position = 0; position < lineSaves.size(); position++) {
            if (!lineSaves[position].isSuccess() && !failures.containsKey(requestOfLine[position])) {
                failures.put(
                    requestOfLine[position],
                    'A product of the bill could not be saved: ' + messageFrom(lineSaves[position].getErrors())
                );
            }
        }
        if (!failures.isEmpty()) {
            return failures;
        }

        // A saved bill is a completed sale: the Order is Activated
        List<Order> activations = new List<Order>();
        for (Order saved : orders) {
            activations.add(new Order(Id = saved.Id, Status = ORDER_STATUS_ACTIVATED));
        }
        List<Database.SaveResult> activationSaves = Database.update(activations, false, AccessLevel.SYSTEM_MODE);
        for (Integer position = 0; position < activationSaves.size(); position++) {
            if (!activationSaves[position].isSuccess()) {
                failures.put(pending[position], 'The bill could not be saved: ' + messageFrom(activationSaves[position].getErrors()));
            }
        }
        if (!failures.isEmpty()) {
            return failures;
        }

        // Conversion -----------------------------------------------------------
        String convertedStatus = convertedStatus();
        List<Database.LeadConvertResult> conversions = new List<Database.LeadConvertResult>();
        List<Database.LeadConvert> chunk = new List<Database.LeadConvert>();

        converting = true;
        try {
            for (Integer position = 0; position < pending.size(); position++) {
                Integer i = pending[position];
                Lead leadRecord = leadsById.get(requests[i].leadId);
                Customer customer = customerByRequest.get(i);

                Database.LeadConvert conversion = new Database.LeadConvert();
                conversion.setLeadId(leadRecord.Id);
                conversion.setAccountId(accountIdByRequest.get(i));
                if (customer != null && customer.contactId != null) {
                    conversion.setContactId(customer.contactId);
                }
                conversion.setDoNotCreateOpportunity(true);
                conversion.setConvertedStatus(convertedStatus);
                if (!isOwnedByUser(leadRecord)) {
                    // A queue cannot own the Contact.
                    conversion.setOwnerId(UserInfo.getUserId());
                }
                chunk.add(conversion);

                if (chunk.size() == CONVERT_CHUNK_SIZE || position == pending.size() - 1) {
                    conversions.addAll(Database.convertLead(chunk, saveDespiteDuplicates()));
                    chunk = new List<Database.LeadConvert>();
                }
            }
        } finally {
            converting = false;
        }

        for (Integer position = 0; position < pending.size(); position++) {
            Integer i = pending[position];
            Database.LeadConvertResult conversion = conversions[position];
            if (!conversion.isSuccess()) {
                failures.put(i, 'The Lead could not be converted: ' + messageFrom(conversion.getErrors()));
                continue;
            }

            ConvertResult result = results[i];
            result.isSuccess = true;
            result.errorMessage = null;
            result.isExistingCustomer = customerByRequest.containsKey(i);
            result.accountId = accountIdByRequest.get(i);
            result.accountName = accountNameByRequest.get(i);
            result.contactId = conversion.getContactId();
            result.orderId = orders[position].Id;
        }
        if (!failures.isEmpty()) {
            return failures;
        }

        // New Contacts: the Lead's personal details --------------------------
        return fillPersonalDetails(pending, requests, leadsById, customerByRequest, results);
    }

    /**
     * Copies the Lead's Date of Birth, Anniversary Date and Marital Status to
     * the Contact the conversion created. Setup's Lead field mapping sends
     * them to the Account, and a Lead field maps to one object only, so they
     * are set here. A Contact the Lead merged into is left as it is.
     */
    private static Map<Integer, String> fillPersonalDetails(
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById,
        Map<Integer, Customer> customerByRequest,
        List<ConvertResult> results
    ) {
        Map<Integer, String> failures = new Map<Integer, String>();
        List<Contact> updates = new List<Contact>();
        List<Integer> updatedRequests = new List<Integer>();
        for (Integer i : pending) {
            Customer customer = customerByRequest.get(i);
            Lead leadRecord = leadsById.get(requests[i].leadId);
            Boolean merged = customer != null && customer.contactId != null;
            if (merged || (leadRecord.Date_of_Birth__c == null
                && leadRecord.Anniversary_Date__c == null
                && String.isBlank(leadRecord.Marital_Status__c))) {
                continue;
            }
            updates.add(new Contact(
                Id = results[i].contactId,
                Birthdate = leadRecord.Date_of_Birth__c,
                Anniversary_Date__c = leadRecord.Anniversary_Date__c,
                Marital_Status__c = leadRecord.Marital_Status__c
            ));
            updatedRequests.add(i);
        }

        if (!updates.isEmpty()) {
            List<Database.SaveResult> saves = Database.update(updates, saveDespiteDuplicates(), AccessLevel.SYSTEM_MODE);
            for (Integer position = 0; position < saves.size(); position++) {
                if (!saves[position].isSuccess()) {
                    failures.put(
                        updatedRequests[position],
                        'The Contact could not be updated: ' + messageFrom(saves[position].getErrors())
                    );
                }
            }
        }
        return failures;
    }

    /**
     * Fills an existing customer's blank Email and Business Type from the
     * Lead, and adds the Lead's Description (the product description) to the
     * Account's on a new line, so nothing is lost. Other values already on
     * the Account are kept; Business Type "Unknown" (the Account default)
     * counts as blank. A blank Primary Store is filled too (storeOf).
     * Salesforce's own conversion fills the other blank mapped fields.
     *
     * Each Lead's name is also added to the Account's name when both are of
     * the same Business Type (see businessTypeOf): a B2C Lead into a B2C
     * family Account (familyAccountNameWith), a B2B Lead into a B2B Account
     * (businessAccountNameWith). A B2C Lead into a B2B Account, a B2B Lead
     * into a B2C Account, or an Account whose Business Type is blank or
     * Unknown, leaves the name as it is. The resulting name of every
     * existing customer Account is put in accountNames.
     */
    private static Map<Integer, String> fillBlankDetails(
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById,
        Map<Integer, Customer> customerByRequest,
        Map<Id, String> accountNames
    ) {
        Map<Integer, String> failures = new Map<Integer, String>();
        // The first Lead for an Account fills its blanks; later ones find
        // nothing blank. Every Lead's Description is added, in order.
        Map<Id, Integer> requestByAccount = new Map<Id, Integer>();
        Map<Id, List<String>> descriptionsByAccount = new Map<Id, List<String>>();
        Map<Id, List<Lead>> membersByAccount = new Map<Id, List<Lead>>();
        Map<Id, Id> storeByAccount = new Map<Id, Id>();
        for (Integer i : pending) {
            Customer customer = customerByRequest.get(i);
            if (customer == null) {
                continue;
            }
            if (!requestByAccount.containsKey(customer.accountId)) {
                requestByAccount.put(customer.accountId, i);
                descriptionsByAccount.put(customer.accountId, new List<String>());
                membersByAccount.put(customer.accountId, new List<Lead>());
            }
            Lead leadRecord = leadsById.get(requests[i].leadId);
            String description = leadRecord.Description;
            if (String.isNotBlank(description)) {
                descriptionsByAccount.get(customer.accountId).add(description.trim());
            }
            membersByAccount.get(customer.accountId).add(leadRecord);
            if (storeByAccount.get(customer.accountId) == null) {
                storeByAccount.put(customer.accountId, storeOf(requests[i], leadRecord));
            }
        }
        if (requestByAccount.isEmpty()) {
            return failures;
        }

        Set<Id> accountIds = requestByAccount.keySet();
        List<Account> updates = new List<Account>();
        List<Integer> updatedRequests = new List<Integer>();
        for (Account accountRecord : [
            SELECT Id, Name, Email__c, WhatsApp_Number__c, Business_Type__c, Description,AccountSource,
                   Primary_Store__c, WA_Opt_In__c, SMS_Opt_In__c, Email_Opt_In__c
            FROM Account
            WHERE Id IN :accountIds
            WITH SYSTEM_MODE
        ]) {
            Integer i = requestByAccount.get(accountRecord.Id);
            Lead leadRecord = leadsById.get(requests[i].leadId);
            Account changes = new Account(Id = accountRecord.Id);
            Boolean changed = false;

            // The Account's Business Type as it was before this conversion.
            String accountType = accountRecord.Business_Type__c;
            String name = accountRecord.Name;
            for (Lead member : membersByAccount.get(accountRecord.Id)) {
                String leadType = businessTypeOf(member);
                String withMember;
                if (leadType == BUSINESS_TYPE_B2C && accountType == BUSINESS_TYPE_B2C) {
                    withMember = familyAccountNameWith(name, member.FirstName, member.LastName);
                } else if (leadType == BUSINESS_TYPE_B2B && accountType == BUSINESS_TYPE_B2B) {
                    withMember = businessAccountNameWith(name, personName(member));
                }
                if (withMember != null) {
                    name = withMember;
                }
            }
            if (!name.equals(accountRecord.Name)) {
                changes.Name = name;
                changed = true;
            }
            accountNames.put(accountRecord.Id, name);

            if (String.isBlank(accountRecord.Email__c) && String.isNotBlank(leadRecord.Email)) {
                changes.Email__c = leadRecord.Email;
                changed = true;
            }
            if (String.isBlank(accountRecord.AccountSource ) && String.isNotBlank(leadRecord.LeadSource)) {
                changes.AccountSource = leadRecord.LeadSource;
                changed = true;
            }
            if (String.isBlank(accountRecord.WhatsApp_Number__c) && String.isNotBlank(leadRecord.MobilePhone)) {
                changes.WhatsApp_Number__c = leadRecord.MobilePhone;
                changed = true;
            }
            if (accountRecord.Primary_Store__c == null && storeByAccount.get(accountRecord.Id) != null) {
                changes.Primary_Store__c = storeByAccount.get(accountRecord.Id);
                changed = true;
            }
            // Opt-ins: a Lead's consent is added; consent on the Account is never removed.
            if (leadRecord.WA_Opt_In__c && !accountRecord.WA_Opt_In__c) {
                changes.WA_Opt_In__c = true;
                changed = true;
            }
            if (leadRecord.SMS_Opt_In__c && !accountRecord.SMS_Opt_In__c) {
                changes.SMS_Opt_In__c = true;
                changed = true;
            }
            if (leadRecord.Email_Opt_In__c && !accountRecord.Email_Opt_In__c) {
                changes.Email_Opt_In__c = true;
                changed = true;
            }
            if ((String.isBlank(accountRecord.Business_Type__c) || accountRecord.Business_Type__c == BUSINESS_TYPE_UNKNOWN)
                && String.isNotBlank(leadRecord.Business_Type__c) && leadRecord.Business_Type__c != BUSINESS_TYPE_UNKNOWN) {
                changes.Business_Type__c = leadRecord.Business_Type__c;
                changed = true;
            }
            List<String> descriptions = descriptionsByAccount.get(accountRecord.Id);
            if (!descriptions.isEmpty()) {
                if (String.isNotBlank(accountRecord.Description)) {
                    descriptions.add(0, accountRecord.Description);
                }
                changes.Description = String.join(descriptions, '\n');
                changed = true;
            }
            if (changed) {
                updates.add(changes);
                updatedRequests.add(i);
            }
        }

        if (!updates.isEmpty()) {
            List<Database.SaveResult> saves = Database.update(updates, saveDespiteDuplicates(), AccessLevel.SYSTEM_MODE);
            for (Integer position = 0; position < saves.size(); position++) {
                if (!saves[position].isSuccess()) {
                    failures.put(
                        updatedRequests[position],
                        'The customer Account could not be updated: ' + messageFrom(saves[position].getErrors())
                    );
                }
            }
        }
        return failures;
    }

    /** The customer's store: the Lead's Store Association, else the Store of the bill. */
    private static Id storeOf(ConvertRequest request, Lead leadRecord) {
        return leadRecord.Store_Association__c != null ? leadRecord.Store_Association__c : request.orderRecord.Store__c;
    }

    /** A new customer Account carrying the Lead's contact and personal details. */
    private static Account newAccountFor(ConvertRequest request, Lead leadRecord) {
        Account accountRecord = new Account(
            Name = accountNameFor(request, leadRecord),
            Phone = leadRecord.Phone,
            WhatsApp_Number__c = leadRecord.MobilePhone,
            Email__c = leadRecord.Email,
            Business_Type__c = leadRecord.Business_Type__c,
            Date_of_Birth__c = leadRecord.Date_of_Birth__c,
            Anniversary_Date__c = leadRecord.Anniversary_Date__c,
            Marital_Status__c = leadRecord.Marital_Status__c,
            Primary_Store__c = storeOf(request, leadRecord),
            Campaign_Attribution__c = leadRecord.Campaign_Attribution__c,
            WA_Opt_In__c = leadRecord.WA_Opt_In__c,
            SMS_Opt_In__c = leadRecord.SMS_Opt_In__c,
            Email_Opt_In__c = leadRecord.Email_Opt_In__c,
            Description = leadRecord.Description,
            AccountSource = leadRecord.LeadSource
        );
        if (isOwnedByUser(leadRecord)) {
            accountRecord.OwnerId = leadRecord.OwnerId;
        }
        return accountRecord;
    }

    // =====================================================================
    // Existing customers
    // =====================================================================

    /**
     * The existing customer Account for each request: the one picked on the
     * screen, else (unless a new Account was asked for) the one the Lead's
     * phone, WhatsApp number or email already belongs to. Each comes with the Contact the Lead
     * merges into, when that Account already has the same person.
     */
    private static Map<Integer, Customer> existingCustomers(
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById,
        Map<Id, Account> pickedAccounts
    ) {
        Map<Integer, Customer> byRequest = new Map<Integer, Customer>();
        List<Integer> toMatch = new List<Integer>();
        for (Integer i : pending) {
            if (isPicked(requests[i])) {
                Account accountRecord = pickedAccounts.get(pickedAccountId(requests[i]));
                byRequest.put(i, customerFor(accountRecord.Id, accountRecord.Name));
            } else if (requests[i].createNewAccount != true) {
                toMatch.add(i);
            }
        }

        byRequest.putAll(matchedCustomers(toMatch, requests, leadsById));
        findSamePerson(byRequest, requests, leadsById);
        return byRequest;
    }

    /** The Account the Lead's phone, WhatsApp number or email already belongs to, for each request that has one. */
    private static Map<Integer, Customer> matchedCustomers(
        List<Integer> toMatch,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById
    ) {
        Map<Integer, Customer> byRequest = new Map<Integer, Customer>();
        if (toMatch.isEmpty()) {
            return byRequest;
        }

        Set<String> phones = new Set<String>();
        Set<String> emails = new Set<String>();
        for (Integer i : toMatch) {
            Lead leadRecord = leadsById.get(requests[i].leadId);
            phones.addAll(phonesOf(leadRecord));
            if (String.isNotBlank(leadRecord.Email)) {
                emails.add(leadRecord.Email);
            }
        }

        Map<String, Customer> customers = findCustomers(phones, emails);
        if (customers.isEmpty()) {
            return byRequest;
        }

        for (Integer i : toMatch) {
            Lead leadRecord = leadsById.get(requests[i].leadId);
            Customer customer;
            for (String key : matchKeysOf(leadRecord)) {
                if (customer == null && customers.containsKey(key)) {
                    customer = customers.get(key);
                }
            }
            // A Contact without an Account cannot take the bill; such a
            // person is treated as a new customer.
            if (customer != null && customer.accountId != null) {
                // A copy: findSamePerson sets the Contact per Lead.
                byRequest.put(i, customerFor(customer.accountId, customer.accountName));
            }
        }
        return byRequest;
    }

    private static Customer customerFor(Id accountId, String accountName) {
        Customer customer = new Customer();
        customer.accountId = accountId;
        customer.accountName = accountName;
        return customer;
    }

    /**
     * Sets the Contact the Lead merges into: one on the customer's Account
     * with the Lead's name, phone and email. When any of them differs, the
     * contactId stays blank and the conversion creates a new Contact on the
     * Account from the Lead's details.
     */
    private static void findSamePerson(
        Map<Integer, Customer> byRequest,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById
    ) {
        Set<Id> accountIds = new Set<Id>();
        for (Customer customer : byRequest.values()) {
            accountIds.add(customer.accountId);
        }
        if (accountIds.isEmpty()) {
            return;
        }

        Map<Id, List<Contact>> contactsByAccount = new Map<Id, List<Contact>>();
        for (Contact contactRecord : [
            SELECT Id, AccountId, FirstName, LastName, Phone, MobilePhone, Email
            FROM Contact
            WHERE AccountId IN :accountIds
            WITH SYSTEM_MODE
            ORDER BY LastModifiedDate DESC
        ]) {
            if (!contactsByAccount.containsKey(contactRecord.AccountId)) {
                contactsByAccount.put(contactRecord.AccountId, new List<Contact>());
            }
            contactsByAccount.get(contactRecord.AccountId).add(contactRecord);
        }

        for (Integer i : byRequest.keySet()) {
            Customer customer = byRequest.get(i);
            Lead leadRecord = leadsById.get(requests[i].leadId);
            List<Contact> contacts = contactsByAccount.get(customer.accountId);
            if (contacts == null) {
                continue;
            }
            for (Contact contactRecord : contacts) {
                if (isSamePerson(contactRecord, leadRecord)) {
                    customer.contactId = contactRecord.Id;
                    break;
                }
            }
        }
    }

    /**
     * Same first name, last name, phone, MobilePhone and email (names and email ignoring
     * case and spaces around them, phone, MobilePhone  as 10 digits on the Contact's Phone
     * or Mobile). A value blank on both counts as the same.
     */
    @TestVisible
    private static Boolean isSamePerson(Contact contactRecord, Lead leadRecord) {
        if (!sameText(contactRecord.FirstName, leadRecord.FirstName)
            || !sameText(contactRecord.LastName, leadRecord.LastName)
            || !sameText(contactRecord.Email, leadRecord.Email)) {
            return false;
        }
        String leadPhone = normalizePhone(leadRecord.Phone);
        String leadMobile = normalizePhone(leadRecord.MobilePhone);

        String contactPhone = normalizePhone(contactRecord.Phone);
        String contactMobile = normalizePhone(contactRecord.MobilePhone);

        return leadPhone == contactPhone && leadMobile == contactMobile;
    }

    private static Boolean sameText(String first, String second) {
        String a = String.isBlank(first) ? '' : first.trim();
        String b = String.isBlank(second) ? '' : second.trim();
        return a.equalsIgnoreCase(b);
    }

    /** True when the screen picked an existing Account (and did not ask for a new one). */
    private static Boolean isPicked(ConvertRequest request) {
        return String.isNotBlank(request.accountId) && request.createNewAccount != true;
    }

    /** The picked Account's Id, or null when the text is not an Account Id (reported as not found). */
    private static Id pickedAccountId(ConvertRequest request) {
        try {
            Id accountId = Id.valueOf(request.accountId.trim());
            return accountId.getSobjectType() == Account.SObjectType ? accountId : null;
        } catch (StringException invalid) {
            return null;
        }
    }

    /** The picked Accounts. */
    private static Map<Id, Account> pickedAccounts(List<ConvertRequest> requests) {
        Set<Id> accountIds = new Set<Id>();
        for (ConvertRequest request : requests) {
            if (isPicked(request) && pickedAccountId(request) != null) {
                accountIds.add(pickedAccountId(request));
            }
        }
        if (accountIds.isEmpty()) {
            return new Map<Id, Account>();
        }
        return new Map<Id, Account>([
            SELECT Id, Name
            FROM Account
            WHERE Id IN :accountIds
            WITH SYSTEM_MODE
        ]);
    }

    // =====================================================================
    // Own copies of the matching helpers (formerly in LeadTriggerHandler)
    // =====================================================================

    /** An existing customer found by phone, WhatsApp number or email. */
    public class Customer {
        public Id accountId;
        public String accountName;
        /** Account owner, or null when the owner is inactive. */
        public Id ownerId;
        public Id contactId;
    }

    /** "<First Name> <Last Name>" */
    private static String personName(Lead leadRecord) {
        List<String> parts = new List<String>();
        if (String.isNotBlank(leadRecord.FirstName)) {
            parts.add(leadRecord.FirstName.trim());
        }
        if (String.isNotBlank(leadRecord.LastName)) {
            parts.add(leadRecord.LastName.trim());
        }
        return String.join(parts, ' ');
    }

    /**
     * True when Company was filled in by the system rather than typed by a
     * user: blank, "<Name> - B2C", "<Name> B2C (<Lead Number>)" or the
     * earlier "<Name> Family (<Lead Number>)" and "<Name> - B2C-<Lead Number>".
     */
    private static Boolean isSystemCompany(String company) {
        return String.isBlank(company)
            || Pattern.matches('(?i).* - B2[CB](-[0-9]+)?|.* (B2C|B2B|Family) [(][0-9]+[)]', company.trim());
    }

    /**
     * The 10-digit form of a phone number: spaces, dashes, brackets and dots
     * removed, then a leading +91 or 91 dropped when 12 digits remain.
     * Anything else (letters, other country codes, wrong length) comes back
     * cleaned but not 10 digits, so isValidPhone() rejects it.
     */
    private static String normalizePhone(String phone) {
        if (String.isBlank(phone)) {
            return phone;
        }

        String cleaned = phone.replaceAll('[\\s\\-().]', '');
        Boolean hasPlus = cleaned.startsWith('+');
        String digits = hasPlus ? cleaned.substring(1) : cleaned;

        if (!digits.isNumeric()) {
            return phone.trim();
        }
        if (digits.length() == 12 && digits.startsWith('91')) {
            return digits.substring(2);
        }
        return hasPlus ? '+' + digits : digits;
    }

    /** True for a 10-digit number. */
    private static Boolean isValidPhone(String normalizedPhone) {
        return normalizedPhone != null && Pattern.matches('[0-9]{10}', normalizedPhone);
    }

    /** The Lead's Phone and WhatsApp Number (MobilePhone) as 10 digits, the valid ones only. */
    private static List<String> phonesOf(Lead leadRecord) {
        List<String> phones = new List<String>();
        for (String phone : new List<String>{ normalizePhone(leadRecord.Phone), normalizePhone(leadRecord.MobilePhone) }) {
            if (isValidPhone(phone) && !phones.contains(phone)) {
                phones.add(phone);
            }
        }
        return phones;
    }

    /** phoneKey() of the Lead's Phone and WhatsApp Number, then emailKey() of its Email. */
    private static List<String> matchKeysOf(Lead leadRecord) {
        List<String> keys = new List<String>();
        for (String phone : phonesOf(leadRecord)) {
            keys.add(phoneKey(phone));
        }
        if (String.isNotBlank(leadRecord.Email)) {
            keys.add(emailKey(leadRecord.Email));
        }
        return keys;
    }

    private static String phoneKey(String normalizedPhone) {
        return 'phone:' + normalizedPhone;
    }

    private static String emailKey(String email) {
        return 'email:' + email.trim().toLowerCase();
    }

    /** Forms a 10-digit number is commonly stored in on Accounts and Contacts. */
    private static Set<String> storedFormsOf(Set<String> normalizedPhones) {
        Set<String> forms = new Set<String>();
        for (String phone : normalizedPhones) {
            if (!isValidPhone(phone)) {
                continue;
            }
            String spaced = phone.left(5) + ' ' + phone.right(5);
            forms.addAll(new List<String>{
                phone,
                '+91' + phone,
                '91' + phone,
                '0' + phone,
                '+91-' + phone,
                '+91 ' + phone,
                '+91 ' + spaced,
                spaced
            });
        }
        return forms;
    }

    /** phoneKey() of a stored phone when it is one of the numbers searched for, else null. */
    private static String phoneMatchKey(String storedPhone, Set<String> normalizedPhones) {
        if (String.isBlank(storedPhone) || normalizedPhones == null) {
            return null;
        }
        String normalized = normalizePhone(storedPhone);
        return normalizedPhones.contains(normalized) ? phoneKey(normalized) : null;
    }

    private static void putIfAbsent(Map<String, Customer> customers, String key, Customer customer) {
        if (key != null && !customers.containsKey(key)) {
            customers.put(key, customer);
        }
    }

    private static Set<String> lowerCased(Set<String> values) {
        Set<String> lowered = new Set<String>();
        if (values == null) {
            return lowered;
        }
        for (String value : values) {
            if (String.isNotBlank(value)) {
                lowered.add(value.trim().toLowerCase());
            }
        }
        return lowered;
    }

    /**
     * Existing customers for the given phones (10-digit form) and emails,
     * keyed by phoneKey() / emailKey(). A Contact match wins over an Account
     * match, because it identifies the person as well as the household; among
     * several matches the most recently modified wins.
     */
    private static Map<String, Customer> findCustomers(Set<String> normalizedPhones, Set<String> emails) {
        Map<String, Customer> customers = new Map<String, Customer>();
        Set<String> phoneForms = storedFormsOf(normalizedPhones == null ? new Set<String>() : normalizedPhones);
        Set<String> lowerEmails = lowerCased(emails);

        if (phoneForms.isEmpty() && lowerEmails.isEmpty()) {
            return customers;
        }

        for (Contact contactRecord : [
            SELECT Id, Name, Phone, MobilePhone, Email,
                   AccountId, Account.Name, Account.OwnerId, Account.Owner.IsActive
            FROM Contact
            WHERE Phone IN :phoneForms
               OR MobilePhone IN :phoneForms
               OR Email IN :lowerEmails
            WITH SYSTEM_MODE
            ORDER BY LastModifiedDate DESC
        ]) {
            Customer customer = new Customer();
            customer.contactId = contactRecord.Id;
            customer.accountId = contactRecord.AccountId;
            customer.accountName = contactRecord.AccountId == null ? contactRecord.Name : contactRecord.Account.Name;
            customer.ownerId = contactRecord.AccountId != null && contactRecord.Account.Owner.IsActive
                ? contactRecord.Account.OwnerId
                : null;

            putIfAbsent(customers, phoneMatchKey(contactRecord.Phone, normalizedPhones), customer);
            putIfAbsent(customers, phoneMatchKey(contactRecord.MobilePhone, normalizedPhones), customer);
            if (String.isNotBlank(contactRecord.Email) && lowerEmails.contains(contactRecord.Email.toLowerCase())) {
                putIfAbsent(customers, emailKey(contactRecord.Email), customer);
            }
        }

        for (Account accountRecord : [
            SELECT Id, Name, Phone, WhatsApp_Number__c, Email__c, OwnerId, Owner.IsActive
            FROM Account
            WHERE Phone IN :phoneForms
               OR WhatsApp_Number__c IN :phoneForms
               OR Email__c IN :lowerEmails
            WITH SYSTEM_MODE
            ORDER BY LastModifiedDate DESC
        ]) {
            Customer customer = new Customer();
            customer.accountId = accountRecord.Id;
            customer.accountName = accountRecord.Name;
            customer.ownerId = accountRecord.Owner.IsActive ? accountRecord.OwnerId : null;

            putIfAbsent(customers, phoneMatchKey(accountRecord.Phone, normalizedPhones), customer);
            putIfAbsent(customers, phoneMatchKey(accountRecord.WhatsApp_Number__c, normalizedPhones), customer);
            if (String.isNotBlank(accountRecord.Email__c) && lowerEmails.contains(accountRecord.Email__c.toLowerCase())) {
                putIfAbsent(customers, emailKey(accountRecord.Email__c), customer);
            }
        }

        return customers;
    }

    // =====================================================================
    // Helpers
    // =====================================================================

    /**
     * Partial saves that go through the platform's duplicate alerts: staff
     * have already seen the matching customers on the screen.
     */
    private static Database.DMLOptions saveDespiteDuplicates() {
        Database.DMLOptions options = new Database.DMLOptions();
        options.optAllOrNone = false;
        options.DuplicateRuleHeader.allowSave = true;
        return options;
    }

    /** Reads and locks the Leads, so the same Lead cannot be converted twice at once. */
    private static Map<Id, Lead> lockLeads(List<ConvertRequest> requests) {
        Set<Id> leadIds = new Set<Id>();
        for (ConvertRequest request : requests) {
            if (request.leadId != null) {
                leadIds.add(request.leadId);
            }
        }
        if (leadIds.isEmpty()) {
            return new Map<Id, Lead>();
        }
        return new Map<Id, Lead>([
            SELECT Id, FirstName, LastName, Company, Lead_Number__c, Business_Type__c, Phone, MobilePhone, Email, IsConverted, OwnerId,
                   Date_of_Birth__c, Anniversary_Date__c, Marital_Status__c, Description,
                   Store_Association__c, Campaign_Attribution__c, LeadSource,
                   WA_Opt_In__c, SMS_Opt_In__c, Email_Opt_In__c,
                   Street, City, State, PostalCode, Country
            FROM Lead
            WHERE Id IN :leadIds
            WITH SYSTEM_MODE
            FOR UPDATE
        ]);
    }

    /**
     * The name entered on the screen, else the Company when a user typed it
     * (B2B), else "<Name> Family" (B2C) - whichever format the Lead's system
     * Company is in.
     */
    @TestVisible
    private static String accountNameFor(ConvertRequest request, Lead leadRecord) {
        if (String.isNotBlank(request.accountName)) {
            return request.accountName.trim();
        }
        if (businessTypeOf(leadRecord) == BUSINESS_TYPE_B2B) {
            // A typed Company is the business name; a system Company means a
            // B2B Lead with no company name, so use the person's name.
            return isSystemCompany(leadRecord.Company)
                ? personName(leadRecord) + ' B2B'
                : leadRecord.Company.trim();
        }
        return familyAccountName(leadRecord.FirstName, leadRecord.LastName);
    }

    // =====================================================================
    // Family Account names
    // =====================================================================

    /** "<Surname> Family" with an optional "(<members>)" list, any case. */
    private static final Pattern FAMILY_NAME = Pattern.compile('(?i)(.+?) Family(?: \\((.*)\\))?');

    /** "Sharma Family (Anup)": a new B2C customer's Account; "Ali Family" without a first name. */
    public static String familyAccountName(String firstName, String lastName) {
        return familyAccountNameWith(null, firstName, lastName);
    }

    /**
     * The family Account's name with one more member. The surname is said
     * once and members are listed by first name: "Sharma Family (Anup)" +
     * Suman Sharma = "Sharma Family (Anup, Suman)"; a member with another
     * surname is listed in full ("..., Neha Kapoor"). Older names - "Asha
     * Mehta & Rohit Mehta Family", "Asha Mehta Family (000123)" - are
     * rewritten in this form. Null - keep the name as it is - when it is not
     * a family name (a business, or a name given by hand), already lists the
     * person, or would go over the 255-character limit.
     */
    public static String familyAccountNameWith(String accountName, String firstName, String lastName) {
        String surname;
        List<String> members = new List<String>();
        if (accountName != null) {
            Matcher family = FAMILY_NAME.matcher(accountName.normalizeSpace());
            if (!family.matches()) {
                return null;
            }
            String listed = family.group(2);
            if (listed != null && !listed.isNumeric()) {
                surname = family.group(1);
                members.addAll(listed.split(', '));
            } else {
                for (String older : family.group(1).split(MEMBER_SEPARATOR)) {
                    surname = addFamilyMember(surname, members, null, older);
                }
            }
        }
        surname = addFamilyMember(surname, members, firstName, lastName);
        String name = surname + FAMILY_SUFFIX + (members.isEmpty() ? '' : ' (' + String.join(members, ', ') + ')');
        return name == accountName || name.length() > ACCOUNT_NAME_MAX_LENGTH ? null : name;
    }

    /**
     * Adds a person to a family's members and returns the family's surname -
     * the first person's. Without a First Name, a Last Name of several words
     * ("Anup Sharma") is split: its last word is the surname.
     */
    private static String addFamilyMember(String surname, List<String> members, String firstName, String lastName) {
        String first = firstName == null ? '' : firstName.normalizeSpace();
        String last = lastName == null ? '' : lastName.normalizeSpace();
        if (String.isBlank(first) && last.contains(' ')) {
            first = last.substringBeforeLast(' ');
            last = last.substringAfterLast(' ');
        }
        if (surname == null) {
            surname = last;
        }
        String member = last.equalsIgnoreCase(surname) ? first : (first + ' ' + last).trim();
        for (String listed : members) {
            if (listed.equalsIgnoreCase(member)) {
                return surname;
            }
        }
        if (String.isNotBlank(member)) {
            members.add(member);
        }
        return surname;
    }

    /**
     * A B2B Account's name with one more person, e.g. "test user" + Rakesh
     * Jain = "test user & Rakesh Jain". Null - keep the name as it is - when
     * the name already holds that person's name or would go over the
     * 255-character limit.
     */
    public static String businessAccountNameWith(String accountName, String personName) {
        if (String.isBlank(accountName) || String.isBlank(personName)) {
            return null;
        }
        String trimmed = accountName.trim();
        String person = personName.trim();
        for (String member : trimmed.split(MEMBER_SEPARATOR)) {
            if (member.trim().equalsIgnoreCase(person)) {
                return null;
            }
        }
        String withMember = trimmed + MEMBER_SEPARATOR + person;
        return withMember.length() > ACCOUNT_NAME_MAX_LENGTH ? null : withMember;
    }

    /**
     * The Lead's Business Type, B2B or B2C. A blank or Unknown Business Type
     * (older Leads) follows the Company: a typed Company is B2B, the
     * system's Company is B2C.
     */
    @TestVisible
    private static String businessTypeOf(Lead leadRecord) {
        if (leadRecord.Business_Type__c == BUSINESS_TYPE_B2B || leadRecord.Business_Type__c == BUSINESS_TYPE_B2C) {
            return leadRecord.Business_Type__c;
        }
        return isSystemCompany(leadRecord.Company) ? BUSINESS_TYPE_B2C : BUSINESS_TYPE_B2B;
    }

    private static Boolean isOwnedByUser(Lead leadRecord) {
        return leadRecord.OwnerId.getSobjectType() == User.SObjectType;
    }

    private static String convertedStatus() {
        return [
            SELECT ApiName
            FROM LeadStatus
            WHERE IsConverted = true
            WITH SYSTEM_MODE
            ORDER BY SortOrder
            LIMIT 1
        ].ApiName;
    }

    private static String messageFrom(List<Database.Error> errors) {
        List<String> messages = new List<String>();
        for (Database.Error error : errors) {
            messages.add(error.getMessage());
        }
        return String.join(messages, ' ');
    }

    /**
     * Bill Number is the only unique field the conversion fills on the
     * Order, so a duplicate-value error is always the bill number; say so
     * plainly (the platform's message does not always name the field).
     */
    private static String orderMessageFrom(Order orderRecord, List<Database.Error> errors) {
        for (Database.Error error : errors) {
            if (error.getStatusCode() == StatusCode.DUPLICATE_VALUE) {
                return 'A bill with Bill Number ' + orderRecord.Bill_Number__c + ' already exists.';
            }
        }
        String message = messageFrom(errors);
        // The Order trigger explains its own rejections in full.
        return message.startsWith('The bill was not saved: ') ? message : 'The bill could not be saved: ' + message;
    }

    // =====================================================================
    // The bill as an Order
    // =====================================================================

    private static final String BILLING = 'Billing';
    private static final String SHIPPING = 'Shipping';
    /** The Lead's address fields have no prefix: Street, City, ... */
    private static final String LEAD_ADDRESS = '';
    private static final List<String> ADDRESS_PARTS = new List<String>{ 'Street', 'City', 'State', 'PostalCode', 'Country' };

    /**
     * Sets the billing and shipping address of each Order (orders and pending
     * run in step). Both are the Lead's address, the one given for this
     * purchase; else the existing customer Account's own, and when the
     * Account has only one of the two, that one for both. An address already
     * on the bill is kept.
     */
    private static void fillAddresses(
        List<Order> orders,
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Id, Lead> leadsById,
        Map<Integer, Customer> customerByRequest
    ) {
        Set<Id> accountIds = new Set<Id>();
        for (Integer i : pending) {
            if (customerByRequest.containsKey(i)) {
                accountIds.add(customerByRequest.get(i).accountId);
            }
        }
        Map<Id, Account> accounts = new Map<Id, Account>();
        if (!accountIds.isEmpty()) {
            accounts.putAll([
                SELECT Id, BillingStreet, BillingCity, BillingState, BillingPostalCode, BillingCountry,
                       ShippingStreet, ShippingCity, ShippingState, ShippingPostalCode, ShippingCountry
                FROM Account
                WHERE Id IN :accountIds
                WITH SYSTEM_MODE
            ]);
        }

        for (Integer position = 0; position < orders.size(); position++) {
            Integer i = pending[position];
            Map<String, Object> fromLead = addressOf(leadsById.get(requests[i].leadId), LEAD_ADDRESS);
            Customer customer = customerByRequest.get(i);
            Account accountRecord = customer == null ? null : accounts.get(customer.accountId);
            Map<String, Object> accountBilling = addressOf(accountRecord, BILLING);
            Map<String, Object> accountShipping = addressOf(accountRecord, SHIPPING);

            fillAddress(orders[position], BILLING, new List<Map<String, Object>>{ fromLead, accountBilling, accountShipping });
            fillAddress(orders[position], SHIPPING, new List<Map<String, Object>>{ fromLead, accountShipping, accountBilling });
        }
    }

    /**
     * Writes the first address that has a street, else the first that has
     * anything (a city alone does not replace a full address). Always one
     * whole address: parts of two are never mixed.
     */
    private static void fillAddress(Order orderRecord, String prefix, List<Map<String, Object>> addresses) {
        if (!addressOf(orderRecord, prefix).isEmpty()) {
            return;
        }
        Map<String, Object> chosen = new Map<String, Object>();
        for (Map<String, Object> address : addresses) {
            if (address.containsKey('Street')) {
                chosen = address;
                break;
            }
            if (chosen.isEmpty()) {
                chosen = address;
            }
        }
        for (String part : chosen.keySet()) {
            orderRecord.put(prefix + part, chosen.get(part));
        }
    }

    /** The filled parts of a record's address; empty without a record or an address. */
    private static Map<String, Object> addressOf(SObject record, String prefix) {
        Map<String, Object> address = new Map<String, Object>();
        if (record != null) {
            for (String part : ADDRESS_PARTS) {
                Object value = record.get(prefix + part);
                if (value != null) {
                    address.put(part, value);
                }
            }
        }
        return address;
    }

    /** True when a line names no product to price and save. */
    private static Boolean lineWithoutProduct(List<OrderItem> lines) {
        for (OrderItem line : lines) {
            if (line == null || line.Product2Id == null) {
                return true;
            }
        }
        return false;
    }

    /**
     * The active Standard Price Book entry of every product on the pending
     * requests' lines. A product without one fails its request, because an
     * Order Product cannot be saved without a price. Products that came from
     * Shopify always carry one (ShopifyProductSyncBatch creates it), and the
     * SKU Searcher offers only those.
     */
    private static Map<Id, PricebookEntry> standardPrices(
        List<Integer> pending,
        List<ConvertRequest> requests,
        Map<Integer, String> failures
    ) {
        Set<Id> productIds = new Set<Id>();
        for (Integer i : pending) {
            for (OrderItem line : requests[i].lines) {
                productIds.add(line.Product2Id);
            }
        }

        Map<Id, PricebookEntry> prices = new Map<Id, PricebookEntry>();
        for (PricebookEntry price : [
            SELECT Id, Product2Id, UnitPrice
            FROM PricebookEntry
            WHERE Pricebook2Id = :standardPriceBookId() AND Product2Id IN :productIds AND IsActive = true
            WITH SYSTEM_MODE
        ]) {
            prices.put(price.Product2Id, price);
        }

        Set<Id> unpriced = new Set<Id>(productIds);
        unpriced.removeAll(prices.keySet());
        if (unpriced.isEmpty()) {
            return prices;
        }

        Map<Id, Product2> names = new Map<Id, Product2>([
            SELECT Id, Name FROM Product2 WHERE Id IN :unpriced WITH SYSTEM_MODE
        ]);
        for (Integer i : pending) {
            for (OrderItem line : requests[i].lines) {
                if (!prices.containsKey(line.Product2Id)) {
                    Product2 product = names.get(line.Product2Id);
                    failures.put(i, 'The product "' + (product == null ? String.valueOf(line.Product2Id) : product.Name)
                        + '" has no price in the Standard Price Book, so it cannot be put on the bill.');
                    break;
                }
            }
        }
        return prices;
    }

    private static Id standardPriceBook;

    private static Id standardPriceBookId() {
        if (standardPriceBook == null) {
            standardPriceBook = Test.isRunningTest()
                ? Test.getStandardPricebookId()
                : [SELECT Id FROM Pricebook2 WHERE IsStandard = TRUE WITH SYSTEM_MODE LIMIT 1].Id;
        }
        return standardPriceBook;
    }

    private static Boolean orderRecordTypeRead = false;
    private static Id orderRecordType;

    /**
     * The "Order" record type, when the org has one: found by developer name,
     * so nothing depends on the package that happens to provide it (in UAT it
     * comes from HIC_ShopifySync). Null when the org has none.
     */
    private static Id orderRecordTypeId() {
        if (!orderRecordTypeRead) {
            orderRecordTypeRead = true;
            List<RecordType> types = [
                SELECT Id FROM RecordType
                WHERE SobjectType = 'Order' AND DeveloperName = 'Order_Record' AND IsActive = true
                WITH SYSTEM_MODE
                LIMIT 1
            ];
            orderRecordType = types.isEmpty() ? null : types[0].Id;
        }
        return orderRecordType;
    }
}