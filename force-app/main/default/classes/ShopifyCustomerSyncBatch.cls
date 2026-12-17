/**
 * Turns Shopify customers held in Staging_Customer__c into Accounts and
 * Contacts. Every rule is listed, with its scenario number, in
 * docs/Shopify_Customer_To_Account_Contact.md.
 *
 * Picks up staging records with Processing Status "New", oldest first, and
 * for each one:
 *
 *   1. A Contact already carries the Shopify customer id: the same person
 *      was sent again. The Contact is updated from Shopify; the Account only
 *      has its blanks filled. An Account named by a phone number gets the
 *      customer's name once Shopify sends it.
 *   2. No Contact has the id, but the phone or email belongs to exactly one
 *      Account (LeadTriggerHandler matching, the same as Leads): the person
 *      is linked to the Contact that is the same person, or added as a new
 *      Contact of that Account.
 *   3. The phone or email belongs to a Contact that has no Account: an
 *      Account is created and the Contact moved under it.
 *   4. Nothing matches: a new Account and Contact.
 *
 * The record ends as Processed (Account and Contact filled in) or Failed (Processing Error says why; nothing is created or changed
 * for it). A Failed record is processed again once its Processing Status is
 * set back to New.
 *
 * Schedulable: each run starts one batch, unless one is still running.
 * Runs in system mode, so it does not depend on the access of the user who
 * scheduled it.
 */
public without sharing class ShopifyCustomerSyncBatch implements Database.Batchable<SObject>, Schedulable {

    public static final String STATUS_NEW = 'New';
    public static final String STATUS_PROCESSED = 'Processed';
    public static final String STATUS_FAILED = 'Failed';

    /** Records per batch execution; each one needs several queries and saves. */
    public static final Integer SCOPE_SIZE = 10;

    private static final String SOURCE_SHOPIFY = 'Shopify';
    private static final String BUSINESS_TYPE_B2B = 'B2B';
    private static final String BUSINESS_TYPE_B2C = 'B2C';
    private static final String HOW_TO_RETRY = ' After correcting it, set Processing Status back to New to process this record again.';

    // =====================================================================
    // Scheduling
    // =====================================================================

    public void execute(SchedulableContext context) {
        run();
    }

    /** Starts a batch, unless one is already queued or running. Returns the job id, or null. */
    public static Id run() {
        Integer active = [
            SELECT COUNT()
            FROM AsyncApexJob
            WHERE JobType = 'BatchApex'
              AND ApexClass.Name = 'ShopifyCustomerSyncBatch'
              AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
            WITH SYSTEM_MODE
        ];
        return active > 0 ? null : Database.executeBatch(new ShopifyCustomerSyncBatch(), SCOPE_SIZE);
    }

    /**
     * Schedules a run every 15 minutes (four hourly jobs, at :00, :15, :30
     * and :45). Run once from Anonymous Apex:
     *   ShopifyCustomerSyncBatch.scheduleEvery15Minutes();
     */
    public static void scheduleEvery15Minutes() {
        for (String minute : new List<String>{ '0', '15', '30', '45' }) {
            System.schedule(
                'Shopify Customer Sync :' + minute.leftPad(2, '0'),
                '0 ' + minute + ' * * * ?',
                new ShopifyCustomerSyncBatch()
            );
        }
    }

    // =====================================================================
    // Batch
    // =====================================================================

    public Database.QueryLocator start(Database.BatchableContext context) {
        return Database.getQueryLocator(pendingQuery(), AccessLevel.SYSTEM_MODE);
    }

    /** The staging records waiting to be processed, oldest first. */
    @TestVisible
    private static String pendingQuery() {
        return 'SELECT Id, Name, Id__c, First_Name__c, Last_Name__c, Name__c, Email__c, Phone__c, '
            + 'Accepts_Marketing__c, B2B__c, Current_Company__c, Default_Address__c, Addresses__c, '
            + 'Metafields__c, Tags__c '
            + 'FROM Staging_Customer__c '
            + 'WHERE Processing_Status__c = \'' + STATUS_NEW + '\' '
            + 'ORDER BY CreatedDate, Id';
    }

    public void execute(Database.BatchableContext context, List<Staging_Customer__c> rows) {
        List<Staging_Customer__c> results = new List<Staging_Customer__c>();

        for (Staging_Customer__c row : rows) {
            Staging_Customer__c result = new Staging_Customer__c(Id = row.Id, Processed_At__c = System.now());
            Savepoint beforeRow = Database.setSavepoint();
            try {
                Outcome outcome = process(row);
                result.Processing_Status__c = STATUS_PROCESSED;
                result.Processing_Error__c = null;
                result.Account__c = outcome.accountId;
                result.Contact__c = outcome.contactId;
            } catch (SyncException e) {
                Database.rollback(beforeRow);
                forgetStores();
                markFailed(result, e.getMessage());
            } catch (Exception e) {
                Database.rollback(beforeRow);
                forgetStores();
                markFailed(result, 'Unexpected error: ' + e.getTypeName() + ': ' + e.getMessage() + '\n' + e.getStackTraceString());
            }
            results.add(result);
        }

        Database.update(results, false, AccessLevel.SYSTEM_MODE);
    }

    public void finish(Database.BatchableContext context) {
        System.debug('ShopifyCustomerSyncBatch proceed successfully.');
    }

    private static void markFailed(Staging_Customer__c result, String reason) {
        result.Processing_Status__c = STATUS_FAILED;
        result.Processing_Error__c = reason.left(32768);
        result.Account__c = null;
        result.Contact__c = null;
    }

    // =====================================================================
    // One staging record
    // =====================================================================

    private static Outcome process(Staging_Customer__c row) {
        Person person = new Person(row);

        if (String.isBlank(person.shopifyId)) {
            throw new SyncException('The Shopify customer id is blank, so the customer cannot be identified.');
        }
        checkMatchable(person);

        // 1. The same Shopify customer, sent again
        Contact linked = contactWithShopifyId(person.shopifyId);
        if (linked != null) {
            return updateLinkedContact(person, linked);
        }

        // 2. An existing customer, by phone or email
        Map<String, List<Account>> accountsByKey = LeadTriggerHandler.findAccounts(person.phones(), person.emails());
        Map<Id, Account> matchedAccounts = new Map<Id, Account>();
        for (List<Account> accounts : accountsByKey.values()) {
            matchedAccounts.putAll(accounts);
        }
        if (matchedAccounts.size() > 1) {
            throw new SyncException(severalAccountsMessage(person, accountsByKey));
        }
        if (matchedAccounts.size() == 1) {
            return joinAccount(person, new List<Id>(matchedAccounts.keySet())[0]);
        }

        return adoptOrCreate(person);
    }

    /** A customer that can be neither matched nor named cannot be saved. */
    private static void checkMatchable(Person person) {
        if (String.isBlank(person.email) && String.isBlank(person.phone)) {
            throw new SyncException(
                'No phone and no email: the customer has neither, so it cannot be matched or contacted. Nothing was created.'
                + HOW_TO_RETRY
            );
        }
        if (String.isBlank(person.lastName)) {
            throw new SyncException(
                'No first name, no last name and no phone: the customer has nothing to be named by. Nothing was created.'
                + HOW_TO_RETRY
            );
        }
    }

    /** Steps 3 and 4 of the matching: a Contact without an Account is adopted, else a new customer. */
    private static Outcome adoptOrCreate(Person person) {
        // 3. A Contact that has no Account
        Map<String, LeadTriggerHandler.Customer> customers = LeadTriggerHandler.findCustomers(person.phones(), person.emails());
        Set<Id> looseContactIds = new Set<Id>();
        for (LeadTriggerHandler.Customer customer : customers.values()) {
            if (customer.accountId == null && customer.contactId != null) {
                looseContactIds.add(customer.contactId);
            }
        }
        if (looseContactIds.size() > 1) {
            throw new SyncException(severalContactsMessage(person, looseContactIds));
        }
        if (looseContactIds.size() == 1) {
            return adoptLooseContact(person, new List<Id>(looseContactIds)[0]);
        }

        // 4. A new customer
        return createCustomer(person);
    }

    /**
     * The customer an Order belongs to: found by the customer rules, created
     * when missing - a customer may well buy before ever being sent as a
     * customer record. ShopifyOrderSyncBatch calls this with the order's
     * customer details, so orders and customer records follow one set of
     * rules.
     *
     * Unlike a customer record, an order only adds what is missing: an
     * existing Account or Contact is never renamed and nothing on it is
     * overwritten, because an order says less about the person than a
     * customer record does.
     *
     *   1. A Contact carries the order's Shopify customer id: used as it is;
     *      one without an Account is given one.
     *   2. The phone or email belongs to exactly one Account: the Contact of
     *      it that is the same person is linked (given the Shopify id and
     *      its blanks), else a new Contact is added to the Account. More
     *      than one Account: refused, exactly as for a customer record.
     *   3. A Contact without an Account: an Account is created around it.
     *   4. Nothing matches: a new Account and Contact.
     */
    public static Outcome customerForOrder(Staging_Customer__c form) {
        Person person = new Person(form);
        checkMatchable(person);

        // 1. The Contact already linked to this Shopify customer
        if (String.isNotBlank(person.shopifyId)) {
            Contact linked = contactWithShopifyId(person.shopifyId);
            if (linked != null) {
                Outcome outcome = new Outcome();
                outcome.contactId = linked.Id;
                if (linked.AccountId != null) {
                    outcome.accountId = linked.AccountId;
                } else {
                    Account created = newAccount(person, defaultOwnerId());
                    save(created, true, 'Account');
                    save(new Contact(Id = linked.Id, AccountId = created.Id), false, 'Contact');
                    outcome.accountId = created.Id;
                }
                return outcome;
            }
        }

        // 2. An existing customer, by phone or email
        Map<String, List<Account>> accountsByKey = LeadTriggerHandler.findAccounts(person.phones(), person.emails());
        Map<Id, Account> matchedAccounts = new Map<Id, Account>();
        for (List<Account> accounts : accountsByKey.values()) {
            matchedAccounts.putAll(accounts);
        }
        if (matchedAccounts.size() > 1) {
            throw new SyncException(severalAccountsMessage(person, accountsByKey));
        }
        if (matchedAccounts.size() == 1) {
            Id accountId = new List<Id>(matchedAccounts.keySet())[0];
            Outcome outcome = new Outcome();
            outcome.accountId = accountId;
            Contact samePerson = null;
            for (Contact candidate : contactsOf(accountId)) {
                if (isSamePerson(candidate, person)) {
                    samePerson = candidate;
                    break;
                }
            }
            if (samePerson != null) {
                linkContact(person, samePerson, null, outcome);
            } else {
                Contact created = newContact(person, accountId, activeOwnerOf(accountById(accountId)));
                save(created, true, 'Contact');
                outcome.contactId = created.Id;
            }
            return outcome;
        }

        return adoptOrCreate(person);
    }

    // ---------------------------------------------------------------------
    // 1. Contact found by Shopify customer id
    // ---------------------------------------------------------------------

    private static Outcome updateLinkedContact(Person person, Contact existing) {
        Outcome outcome = new Outcome();
        outcome.contactId = existing.Id;

        Contact changes = new Contact(Id = existing.Id);
        changes.FirstName = person.firstName;
        changes.LastName = person.lastName;
        changes.Shopify_Tags__c = person.tags;

        // A phone or email that is another customer's is not taken over.
        if (String.isNotBlank(person.email) && !sameText(person.email, existing.Email)) {
            if (otherAccountWith(null, person.email, existing.AccountId) == null) {
                changes.Email = person.email;
            } else {
                person.email = null;
            }
        }
        if (String.isNotBlank(person.phone) && !hasPhone(existing, person)) {
            String owner = person.matchPhone == null ? null : otherAccountWith(person.matchPhone, null, existing.AccountId);
            if (owner == null) {
                changes.Phone = person.phone;
            } else {
                person.phone = null;
            }
        }
        if (person.mailing != null) {
            person.mailing.applyTo(changes, 'Mailing');
        }
        if (person.other != null) {
            person.other.applyTo(changes, 'Other');
        }
        if (existing.Birthdate == null && person.dateOfBirth != null) {
            changes.Birthdate = person.dateOfBirth;
        }
        if (existing.Anniversary_Date__c == null && person.anniversary != null) {
            changes.Anniversary_Date__c = person.anniversary;
        }

        if (existing.AccountId == null) {
            Account created = newAccount(person, defaultOwnerId());
            save(created, true, 'Account');
            changes.AccountId = created.Id;
            outcome.accountId = created.Id;
        } else {
            outcome.accountId = existing.AccountId;
            Account accountRecord = accountById(existing.AccountId);
            fillAccountBlanks(person, accountRecord, nameOnceKnown(accountRecord, existing, person), outcome);
        }
        save(changes, false, 'Contact');
        return outcome;
    }

    /** "Account "X" (id)" when the phone or email is on an Account other than the given one; else null. */
    private static String otherAccountWith(String matchPhone, String email, Id ownAccountId) {
        Set<String> phones = matchPhone == null ? new Set<String>() : new Set<String>{ matchPhone };
        Set<String> emails = email == null ? new Set<String>() : new Set<String>{ email };
        for (List<Account> accounts : LeadTriggerHandler.findAccounts(phones, emails).values()) {
            for (Account accountRecord : accounts) {
                if (accountRecord.Id != ownAccountId) {
                    return describe(accountRecord);
                }
            }
        }
        return null;
    }

    // ---------------------------------------------------------------------
    // 2. One Account found by phone or email
    // ---------------------------------------------------------------------

    private static Outcome joinAccount(Person person, Id accountId) {
        Outcome outcome = new Outcome();
        Account accountRecord = accountById(accountId);
        outcome.accountId = accountId;

        Contact samePerson = null;
        for (Contact candidate : contactsOf(accountId)) {
            if (isSamePerson(candidate, person)) {
                samePerson = candidate;
                break;
            }
        }

        String newName = null;
        if (samePerson != null) {
            linkContact(person, samePerson, null, outcome);
        } else {
            Contact created = newContact(person, accountId, activeOwnerOf(accountRecord));
            save(created, true, 'Contact');
            outcome.contactId = created.Id;
            newName = nameWithMember(accountRecord, person);
        }
        fillAccountBlanks(person, accountRecord, newName, outcome);
        return outcome;
    }

    /**
     * Same person: the same full name, and neither the email nor the phone
     * disagrees. A value blank on one side does not disagree, so a customer
     * known at the store by phone only is still the same person when Shopify
     * adds an email.
     */
    @TestVisible
    private static Boolean isSamePerson(Contact candidate, Person person) {
        if (!sameText(fullName(candidate.FirstName, candidate.LastName), fullName(person.firstName, person.lastName))) {
            return false;
        }
        if (String.isNotBlank(candidate.Email) && String.isNotBlank(person.email) && !sameText(candidate.Email, person.email)) {
            return false;
        }
        Boolean contactHasPhone = String.isNotBlank(candidate.Phone) || String.isNotBlank(candidate.MobilePhone);
        return String.isBlank(person.phone) || !contactHasPhone || hasPhone(candidate, person);
    }

    /** True when the Contact's Phone or Mobile is the person's phone (compared as cleaned numbers). */
    private static Boolean hasPhone(Contact candidate, Person person) {
        String wanted = comparablePhone(person.phone);
        return String.isNotBlank(wanted)
            && (wanted == comparablePhone(candidate.Phone) || wanted == comparablePhone(candidate.MobilePhone));
    }

    /**
     * The 10-digit form of a phone, used for matching only; the phone itself
     * is saved as Shopify sent it. First the Lead rule (spaces, dashes,
     * brackets and dots removed, +91 or 91 dropped). A phone that is still
     * not 10 digits is cleaned further: everything that is not a digit is
     * removed, then leading zeros (0 or 00), then the country code 91 and a
     * zero after it. Null when 10 digits do not remain, for example a foreign
     * number or two numbers typed in one field.
     */
    public static String matchForm(String phone) {
        if (String.isBlank(phone)) {
            return null;
        }
        String normalized = LeadTriggerHandler.normalizePhone(phone);
        if (LeadTriggerHandler.isValidPhone(normalized)) {
            return normalized;
        }
        String digits = phone.replaceAll('[^0-9]', '').replaceFirst('^0+', '');
        if (digits.length() > 10 && digits.startsWith('91')) {
            digits = digits.substring(2).replaceFirst('^0+', '');
        }
        return digits.length() == 10 ? digits : null;
    }

    /** matchForm() of a phone; a phone that has none is compared as a cleaned number. */
    private static String comparablePhone(String phone) {
        String form = matchForm(phone);
        return form != null ? form : LeadTriggerHandler.normalizePhone(phone);
    }

    /** Gives an existing Contact the Shopify id and fills its blanks; existing values are kept. */
    private static void linkContact(Person person, Contact existing, Id newAccountId, Outcome outcome) {
        outcome.contactId = existing.Id;
        Contact changes = new Contact(Id = existing.Id);
        if (newAccountId != null) {
            changes.AccountId = newAccountId;
        }
        changes.Shopify_Customer_Id__c = person.shopifyId;
        changes.Shopify_Tags__c = person.tags;
        if (String.isBlank(existing.Email) && String.isNotBlank(person.email)) {
            changes.Email = person.email;
        }
        if (String.isBlank(existing.Phone) && String.isBlank(existing.MobilePhone) && String.isNotBlank(person.phone)) {
            changes.Phone = person.phone;
        }
        if (person.mailing != null && isBlankAddress(existing, 'Mailing')) {
            person.mailing.applyTo(changes, 'Mailing');
        }
        if (person.other != null && isBlankAddress(existing, 'Other')) {
            person.other.applyTo(changes, 'Other');
        }
        if (existing.Birthdate == null && person.dateOfBirth != null) {
            changes.Birthdate = person.dateOfBirth;
        }
        if (existing.Anniversary_Date__c == null && person.anniversary != null) {
            changes.Anniversary_Date__c = person.anniversary;
        }
        save(changes, false, 'Contact');
    }

    /** The Account's name with this person added, or null to keep it (see LeadConversionTransactionService). */
    private static String nameWithMember(Account accountRecord, Person person) {
        if (accountRecord.Business_Type__c == BUSINESS_TYPE_B2C && person.businessType == BUSINESS_TYPE_B2C) {
            return familyNameWith(accountRecord.Name, person.firstName, person.lastName);
        }
        if (accountRecord.Business_Type__c == BUSINESS_TYPE_B2B && person.businessType == BUSINESS_TYPE_B2B
            && !isNamedByPhone(person.firstName, person.lastName)) {
            return LeadConversionTransactionService.businessAccountNameWith(
                accountRecord.Name, fullName(person.firstName, person.lastName)
            );
        }
        return null;
    }

    /**
     * The family Account's name for a customer sent again, or null to keep
     * it. It changes only when a phone number or symbol stands in it as a
     * name, or when the
     * Contact was named by the phone number until now and so was never in
     * the Account's name. A name of real names only is otherwise
     * left alone, also when the person's own name changes.
     */
    private static String nameOnceKnown(Account accountRecord, Contact before, Person person) {
        if (accountRecord.Business_Type__c != BUSINESS_TYPE_B2C || person.businessType != BUSINESS_TYPE_B2C) {
            return null;
        }
        String realNames = realNamesIn(accountRecord.Name);
        if (realNames == null && isNoName(fullName(person.firstName, person.lastName))
            && hasNoLetterOrDigit(accountRecord.Name.normalizeSpace().removeEndIgnoreCase(' Family'))) {
            // ". Family" of a customer who still has no name: named by the phone number, like any other.
            return person.accountName();
        }
        return realNames != accountRecord.Name || isNamedByPhone(before.FirstName, before.LastName)
            ? familyNameWith(accountRecord.Name, person.firstName, person.lastName)
            : null;
    }

    /**
     * The family Account's name with this person added and without any phone
     * number or symbol standing as a name: "+919830012345 Family" + Asha Mehta = "Mehta Family (Asha)".
     * A phone number or symbol given as the first or last name is left out, and a
     * person with nothing else is not added. Null - keep the name as it is -
     * when nothing changes or no real name is known yet.
     */
    private static String familyNameWith(String accountName, String firstName, String lastName) {
        String name = realNamesIn(accountName);
        String first = isNoName(firstName) ? null : firstName;
        String last = isNoName(lastName) ? null : lastName;
        if (String.isBlank(last)) {
            last = first;
            first = null;
        }
        if (String.isNotBlank(last)) {
            String withPerson = LeadConversionTransactionService.familyAccountNameWith(name, first, last);
            name = withPerson == null ? name : withPerson;
        }
        return name == accountName ? null : name;
    }

    private static final Pattern FAMILY_NAME = Pattern.compile('(?i)(.+?) Family(?: \\((.*)\\))?');

    /**
     * A family Account's name without what is no name in it (isNoName):
     * "Ghosh Family (Ankita, +919830012345)" = "Ghosh Family (Ankita)" and
     * ". Family (Smriti)" = "Smriti Family".
     * Null when no real name stands in it; a name without any, or one
     * that is not a family name, comes back exactly as it is.
     */
    private static String realNamesIn(String accountName) {
        Matcher family = FAMILY_NAME.matcher(accountName == null ? '' : accountName.normalizeSpace());
        if (!family.matches()) {
            return accountName;
        }
        String surname = family.group(1);
        List<String> listed = family.group(2) == null ? new List<String>() : family.group(2).split(', ');
        List<String> members = new List<String>();
        for (String member : listed) {
            if (!isNoName(member)) {
                members.add(member);
            }
        }
        if (isNoName(surname)) {
            // The members left carry their full names: the first one gives the family its surname.
            String name = null;
            for (String member : members) {
                String withNext = LeadConversionTransactionService.familyAccountNameWith(name, null, member);
                name = withNext == null ? name : withNext;
            }
            return name;
        }
        if (members.size() == listed.size()) {
            return accountName;
        }
        return surname + ' Family' + (members.isEmpty() ? '' : ' (' + String.join(members, ', ') + ')');
    }

    /** True when the person has no name of their own: the phone number is the Last Name (Person.readNames). */
    private static Boolean isNamedByPhone(String firstName, String lastName) {
        return String.isBlank(firstName) && isPhoneNumber(lastName);
    }

    /** True for what is no name: a phone number, or only spaces and symbols. */
    private static Boolean isNoName(String value) {
        return hasNoLetterOrDigit(value) || isPhoneNumber(value);
    }

    /** True for a phone number: no letters, and 10 digits to match on or a number with its country code. */
    private static Boolean isPhoneNumber(String value) {
        return String.isNotBlank(value)
            && Pattern.matches('[+]?[0-9 ().-]+', value.trim())
            && (matchForm(value) != null || Pattern.matches('[+][0-9 ().-]{7,}', value.trim()));
    }

    /**
     * Fills what is blank on an existing Account; nothing already there is
     * replaced. Email Opt In is the exception: the latest Shopify value wins.
     */
    private static void fillAccountBlanks(Person person, Account existing, String newName, Outcome outcome) {
        Account changes = new Account(Id = existing.Id);
        Boolean changed = false;

        if (newName != null) {
            changes.Name = newName;
            changed = true;
        }
        if (String.isBlank(existing.Phone) && String.isNotBlank(person.phone)) {
            changes.Phone = person.phone;
            changed = true;
        }
        if (String.isBlank(existing.Email__c) && String.isNotBlank(person.email)) {
            changes.Email__c = person.email;
            changed = true;
        }
        if (person.mailing != null && isBlankAddress(existing, 'Billing')) {
            person.mailing.applyTo(changes, 'Billing');
            changed = true;
        }
        if (person.shipping() != null && isBlankAddress(existing, 'Shipping')) {
            person.shipping().applyTo(changes, 'Shipping');
            changed = true;
        }
        if (existing.Date_of_Birth__c == null && person.dateOfBirth != null) {
            changes.Date_of_Birth__c = person.dateOfBirth;
            changed = true;
        }
        if (existing.Anniversary_Date__c == null && person.anniversary != null) {
            changes.Anniversary_Date__c = person.anniversary;
            changed = true;
        }
        if (existing.Primary_Store__c == null && person.preferredStore != null) {
            changes.Primary_Store__c = storeIdFor(person.preferredStore);
            changed = true;
        }
        if (existing.Email_Opt_In__c != person.acceptsMarketing) {
            changes.Email_Opt_In__c = person.acceptsMarketing;
            changed = true;
        }
        if (changed) {
            save(changes, false, 'Account');
        }
    }

    // ---------------------------------------------------------------------
    // 3. A Contact without an Account
    // ---------------------------------------------------------------------

    private static Outcome adoptLooseContact(Person person, Id contactId) {
        Outcome outcome = new Outcome();
        Contact loose = contactById(contactId);
        Boolean same = isSamePerson(loose, person);

        Account created = newAccount(person, defaultOwnerId());
        if (!same && person.businessType == BUSINESS_TYPE_B2C) {
            String withBoth = familyNameWith(created.Name, loose.FirstName, loose.LastName);
            if (withBoth != null) {
                created.Name = withBoth;
            }
        }
        save(created, true, 'Account');
        outcome.accountId = created.Id;

        if (same) {
            linkContact(person, loose, created.Id, outcome);
        } else {
            save(new Contact(Id = loose.Id, AccountId = created.Id), false, 'Contact');
            Contact added = newContact(person, created.Id, created.OwnerId);
            save(added, true, 'Contact');
            outcome.contactId = added.Id;
        }
        return outcome;
    }

    // ---------------------------------------------------------------------
    // 4. A new customer
    // ---------------------------------------------------------------------

    private static Outcome createCustomer(Person person) {
        Outcome outcome = new Outcome();
        Id ownerId = defaultOwnerId();

        Account created = newAccount(person, ownerId);
        save(created, true, 'Account');
        Contact added = newContact(person, created.Id, ownerId);
        save(added, true, 'Contact');

        outcome.accountId = created.Id;
        outcome.contactId = added.Id;
        return outcome;
    }

    private static Account newAccount(Person person, Id ownerId) {
        Account record = new Account(
            Name = person.accountName(),
            Business_Type__c = person.businessType,
            AccountSource = SOURCE_SHOPIFY,
            OwnerId = ownerId,
            Phone = person.phone,
            Email__c = person.email,
            Email_Opt_In__c = person.acceptsMarketing,
            Date_of_Birth__c = person.dateOfBirth,
            Anniversary_Date__c = person.anniversary,
            Primary_Store__c = storeIdFor(person.preferredStore)
        );
        if (person.mailing != null) {
            person.mailing.applyTo(record, 'Billing');
            person.shipping().applyTo(record, 'Shipping');
        }
        return record;
    }

    private static Contact newContact(Person person, Id accountId, Id ownerId) {
        Contact record = new Contact(
            AccountId = accountId,
            OwnerId = ownerId,
            FirstName = person.firstName,
            LastName = person.lastName,
            Email = person.email,
            Phone = person.phone,
            LeadSource = SOURCE_SHOPIFY,
            Birthdate = person.dateOfBirth,
            Anniversary_Date__c = person.anniversary,
            Shopify_Customer_Id__c = person.shopifyId,
            Shopify_Tags__c = person.tags
        );
        if (person.mailing != null) {
            person.mailing.applyTo(record, 'Mailing');
        }
        if (person.other != null) {
            person.other.applyTo(record, 'Other');
        }
        return record;
    }

    /**
     * Owner of the Accounts and Contacts created here: the user the job runs
     * as (who started or scheduled it), so the owner is the same user shown
     * as Created By.
     */
    @TestVisible
    private static Id defaultOwnerId() {
        return UserInfo.getUserId();
    }

    private static Id activeOwnerOf(Account accountRecord) {
        return accountRecord.Owner.IsActive ? accountRecord.OwnerId : defaultOwnerId();
    }

    // =====================================================================
    // Queries and saves
    // =====================================================================

    private static Contact contactWithShopifyId(String shopifyId) {
        List<Contact> found = [
            SELECT Id, AccountId, FirstName, LastName, Email, Phone, MobilePhone, Birthdate,
                   Anniversary_Date__c, Shopify_Customer_Id__c
            FROM Contact
            WHERE Shopify_Customer_Id__c = :shopifyId
            WITH SYSTEM_MODE
            LIMIT 1
        ];
        return found.isEmpty() ? null : found[0];
    }

    private static Contact contactById(Id contactId) {
        return [
            SELECT Id, AccountId, FirstName, LastName, Email, Phone, MobilePhone, Birthdate,
                   Anniversary_Date__c, Shopify_Customer_Id__c,
                   MailingStreet, MailingCity, MailingPostalCode, OtherStreet, OtherCity, OtherPostalCode
            FROM Contact
            WHERE Id = :contactId
            WITH SYSTEM_MODE
        ];
    }

    private static List<Contact> contactsOf(Id accountId) {
        return [
            SELECT Id, AccountId, FirstName, LastName, Email, Phone, MobilePhone, Birthdate,
                   Anniversary_Date__c, Shopify_Customer_Id__c,
                   MailingStreet, MailingCity, MailingPostalCode, OtherStreet, OtherCity, OtherPostalCode
            FROM Contact
            WHERE AccountId = :accountId
            WITH SYSTEM_MODE
            ORDER BY LastModifiedDate DESC
        ];
    }

    private static Account accountById(Id accountId) {
        return [
            SELECT Id, Name, Phone, Email__c, Business_Type__c, OwnerId, Owner.IsActive,
                   BillingStreet, BillingCity, BillingPostalCode, ShippingStreet, ShippingCity, ShippingPostalCode,
                   Date_of_Birth__c, Anniversary_Date__c, Primary_Store__c, Email_Opt_In__c
            FROM Account
            WHERE Id = :accountId
            WITH SYSTEM_MODE
        ];
    }

    /** Saves one record past the duplicate alerts; a refusal fails the staging record with the reason. */
    private static void save(SObject record, Boolean isNew, String label) {
        Database.DMLOptions options = new Database.DMLOptions();
        options.optAllOrNone = false;
        options.DuplicateRuleHeader.allowSave = true;

        List<SObject> records = new List<SObject>{ record };
        Database.SaveResult result = isNew
            ? Database.insert(records, options, AccessLevel.SYSTEM_MODE)[0]
            : Database.update(records, options, AccessLevel.SYSTEM_MODE)[0];
        if (result.isSuccess()) {
            return;
        }
        List<String> reasons = new List<String>();
        for (Database.Error problem : result.getErrors()) {
            String fields = problem.getFields() == null || problem.getFields().isEmpty()
                ? ''
                : ' (' + String.join(problem.getFields(), ', ') + ')';
            reasons.add(problem.getMessage() + fields);
        }
        throw new SyncException(
            'The ' + label + ' could not be ' + (isNew ? 'created' : 'updated') + ': ' + String.join(reasons, '; ')
            + '. Nothing was created or changed for this customer.' + HOW_TO_RETRY
        );
    }

    // =====================================================================
    // Messages
    // =====================================================================

    private static String severalAccountsMessage(Person person, Map<String, List<Account>> accountsByKey) {
        List<String> parts = new List<String>();
        for (String key : accountsByKey.keySet()) {
            List<String> names = new List<String>();
            for (Account accountRecord : accountsByKey.get(key)) {
                names.add(describe(accountRecord));
            }
            String label = key.startsWith('phone:')
                ? 'Phone ' + person.phone
                : 'Email ' + person.email;
            parts.add(label + ' matches ' + String.join(names, ', '));
        }
        return 'More than one Account matches this customer, so it is not clear which one it belongs to. '
            + String.join(parts, '. ') + '. Nothing was created or changed. Merge or correct these Accounts.' + HOW_TO_RETRY;
    }

    private static String severalContactsMessage(Person person, Set<Id> contactIds) {
        List<String> names = new List<String>();
        for (Contact contactRecord : [
            SELECT Id, FirstName, LastName FROM Contact WHERE Id IN :contactIds WITH SYSTEM_MODE
        ]) {
            names.add('Contact "' + nameOf(contactRecord) + '" (' + contactRecord.Id + ')');
        }
        return 'The phone and the email belong to different Contacts that have no Account: ' + String.join(names, ', ')
            + '. Nothing was created or changed. Merge or correct these Contacts.' + HOW_TO_RETRY;
    }

    private static String describe(Account accountRecord) {
        return 'Account "' + accountRecord.Name + '" (' + accountRecord.Id + ')';
    }

    private static String nameOf(Contact contactRecord) {
        return fullName(contactRecord.FirstName, contactRecord.LastName);
    }

    private static String fullName(String firstName, String lastName) {
        return ((firstName == null ? '' : firstName) + ' ' + (lastName == null ? '' : lastName)).normalizeSpace();
    }

    private static Boolean sameText(String first, String second) {
        String a = String.isBlank(first) ? '' : first.normalizeSpace();
        String b = String.isBlank(second) ? '' : second.normalizeSpace();
        return a.equalsIgnoreCase(b);
    }

    private static Boolean isBlankAddress(SObject record, String prefix) {
        return String.isBlank((String) record.get(prefix + 'Street'))
            && String.isBlank((String) record.get(prefix + 'City'))
            && String.isBlank((String) record.get(prefix + 'PostalCode'));
    }

    // =====================================================================
    // The customer as sent by Shopify
    // =====================================================================

    @TestVisible
    private class Person {
        public String shopifyId;
        public String firstName;
        public String lastName;
        public String email;
        /** Exactly as sent. */
        public String phone;
        /** The 10-digit form used for matching (see matchForm); null when the phone cannot be brought to 10 digits. */
        public String matchPhone;
        public String businessType = BUSINESS_TYPE_B2C;
        public String company;
        public Boolean acceptsMarketing;
        public Address mailing;
        /** A second address, when the customer has one. */
        public Address other;
        public Date dateOfBirth;
        public Date anniversary;
        /** Name of the customer's store as Shopify sent it; null when none was sent. */
        public String preferredStore;
        public String tags;

        public Person(Staging_Customer__c row) {
            shopifyId = shopifyIdOf(row.Id__c);
            email = clean(row.Email__c);
            phone = clean(row.Phone__c);
            matchPhone = matchForm(phone);
            acceptsMarketing = row.Accepts_Marketing__c == true;

            readAddresses(row);
            readNames(row);
            readCompany(row);
            readMetafields(row);
            tags = tagsOf(row.Tags__c);
        }

        public Set<String> phones() {
            return matchPhone == null ? new Set<String>() : new Set<String>{ matchPhone };
        }

        public Set<String> emails() {
            return email == null ? new Set<String>() : new Set<String>{ email };
        }

        /** The second address when there is one, else the default address. */
        public Address shipping() {
            return other != null ? other : mailing;
        }

        public String accountName() {
            if (businessType == BUSINESS_TYPE_B2B) {
                return company.left(255);
            }
            String family = familyNameWith(null, firstName, lastName);
            return family != null ? family : (lastName + ' Family').left(255);
        }

        private void readNames(Staging_Customer__c row) {
            firstName = nameOf(row.First_Name__c);
            lastName = nameOf(row.Last_Name__c);
            if (lastName == null && firstName != null) {
                lastName = firstName;
                firstName = null;
            }
            // No first and no last name: the phone number is the Last Name.
            if (lastName == null) {
                lastName = phone;
            }
            firstName = firstName == null ? null : firstName.left(40);
            lastName = lastName == null ? null : lastName.left(80);
        }

        private void readCompany(Staging_Customer__c row) {
            if (row.B2B__c != true) {
                return;
            }
            Object parsed = parse(row.Current_Company__c);
            String name = parsed instanceof Map<String, Object>
                ? text(((Map<String, Object>) parsed).get('name'))
                : (parsed instanceof String ? clean((String) parsed) : null);
            // Marked B2B without a company: still a business, named after the person.
            name = nameOf(name);
            company = name != null ? name : fullName(firstName, lastName);
            businessType = BUSINESS_TYPE_B2B;
        }

        private void readAddresses(Staging_Customer__c row) {
            Object defaultAddress = parse(row.Default_Address__c);
            Object sent = parse(row.Addresses__c);
            List<Object> all = sent instanceof List<Object> ? (List<Object>) sent : new List<Object>();

            Map<String, Object> first = defaultAddress instanceof Map<String, Object>
                ? (Map<String, Object>) defaultAddress
                : null;
            Map<String, Object> second = null;
            for (Object entry : all) {
                if (!(entry instanceof Map<String, Object>)) {
                    continue;
                }
                Map<String, Object> candidate = (Map<String, Object>) entry;
                if (first == null) {
                    first = candidate;
                } else if (second == null && !isSameAddress(first, candidate)) {
                    second = candidate;
                }
            }
            if (first != null) {
                mailing = new Address(first);
                mailing = mailing.isEmpty() ? null : mailing;
            }
            if (second != null && mailing != null) {
                other = new Address(second);
                other = other.isEmpty() ? null : other;
            }
        }

        private void readMetafields(Staging_Customer__c row) {
            Object parsed = parse(row.Metafields__c);
            if (!(parsed instanceof Map<String, Object>)) {
                return;
            }
            Object custom = ((Map<String, Object>) parsed).get('custom');
            if (!(custom instanceof Map<String, Object>)) {
                return;
            }
            Map<String, Object> values = (Map<String, Object>) custom;
            dateOfBirth = dateOf(values.get('date_of_birth'));
            anniversary = dateOf(values.get('anniversary_date'));
            String store = text(metafieldValue(values.get('preferred_store')));
            // Only a name: symbols alone or a Shopify reference (gid://...) must not become a Store Location.
            preferredStore = hasNoLetterOrDigit(store) || store.startsWithIgnoreCase('gid://')
                ? null
                : store.normalizeSpace().left(STORE_NAME_LENGTH).trim();
        }

        /** A metafield date (YYYY-MM-DD); null when it is not a date. */
        private Date dateOf(Object metafield) {
            String value = text(metafieldValue(metafield));
            if (value == null) {
                return null;
            }
            try {
                return Date.valueOf(value.left(10));
            } catch (Exception e) {
                return null;
            }
        }
    }

    /** A metafield is sent either as the value itself or as {"type": ..., "value": ...}. */
    private static Object metafieldValue(Object metafield) {
        if (metafield instanceof Map<String, Object> && ((Map<String, Object>) metafield).containsKey('value')) {
            return ((Map<String, Object>) metafield).get('value');
        }
        return metafield;
    }

    /** A name as sent, or null when it is only spaces or symbols (".", "-", "&"): such a value is no name. */
    private static String nameOf(String sent) {
        return hasNoLetterOrDigit(sent) ? null : clean(sent);
    }

    private static Boolean hasNoLetterOrDigit(String value) {
        return String.isBlank(value) || !Pattern.compile('[\\p{L}\\p{N}]').matcher(value).find();
    }

    /** "gid://shopify/Customer/123" and "123" are the same customer. */
    @TestVisible
    private static String shopifyIdOf(String sent) {
        String id = clean(sent);
        return id != null && id.contains('/') ? clean(id.substringAfterLast('/')) : id;
    }

    /** ["vip","bridal"] becomes "vip, bridal"; plain text is kept; at most 255 characters. */
    private static String tagsOf(String sent) {
        Object parsed = parse(sent);
        if (parsed instanceof List<Object>) {
            List<String> tags = new List<String>();
            for (Object tag : (List<Object>) parsed) {
                String value = text(tag);
                if (value != null) {
                    tags.add(value);
                }
            }
            return tags.isEmpty() ? null : String.join(tags, ', ').left(255);
        }
        String plain = clean(sent);
        return plain == null ? null : plain.left(255);
    }

    private static Boolean isSameAddress(Map<String, Object> first, Map<String, Object> second) {
        String firstId = text(first.get('id'));
        String secondId = text(second.get('id'));
        if (firstId != null && secondId != null) {
            return firstId == secondId;
        }
        return text(first.get('address1')) == text(second.get('address1'))
            && text(first.get('zip')) == text(second.get('zip'));
    }

    /** JSON text as a Map, List or value; text that is not JSON comes back as it is. */
    private static Object parse(String stored) {
        if (String.isBlank(stored)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(stored);
        } catch (Exception e) {
            return stored;
        }
    }

    private static String text(Object value) {
        return value == null || value instanceof Map<String, Object> || value instanceof List<Object>
            ? null
            : clean(String.valueOf(value));
    }

    private static String clean(String value) {
        return String.isBlank(value) ? null : value.trim();
    }

    // =====================================================================
    // Addresses
    // =====================================================================

    /**
     * One Shopify address. The state and country are kept only when
     * Salesforce knows them (the org uses State and Country picklists);
     * otherwise that part is left out and the rest of the address is saved.
     *
     * Public: ShopifyOrderSyncBatch writes the order addresses with it, so
     * every Shopify address is read by one set of rules.
     */
    public class Address {
        public String personName;
        public String street;
        public String city;
        public String postalCode;
        public String state;
        public String country;

        public Address(Map<String, Object> source) {
            personName = text(source.get('name'));
            String line1 = text(source.get('address1'));
            String line2 = text(source.get('address2'));
            street = line1 == null ? line2 : (line2 == null ? line1 : line1 + ', ' + line2);
            if (street == null) {
                street = text(source.get('street'));
            }
            street = street == null ? null : street.left(255);
            city = text(source.get('city'));
            city = city == null ? null : city.left(40);
            postalCode = text(source.get('zip'));
            postalCode = postalCode == null ? null : postalCode.left(20);

            String countryCode = text(source.get('country_code'));
            Object countryValue = source.get('country');
            String countryName = countryValue instanceof Map<String, Object>
                ? text(((Map<String, Object>) countryValue).get('name'))
                : text(countryValue);
            String stateCode = text(source.get('province_code'));
            String stateName = text(source.get('province'));

            if (!usesAddressPicklists()) {
                country = countryName != null ? countryName : countryCode;
                state = stateName != null ? stateName : stateCode;
                return;
            }
            country = knownCountry(countryCode, countryName);
            if (country != null) {
                state = knownState(country, stateCode, stateName);
            }
        }

        public Boolean isEmpty() {
            return street == null && city == null && postalCode == null && state == null && country == null;
        }

        /** Writes the address to Billing, Shipping, Mailing or Other fields. */
        public void applyTo(SObject record, String prefix) {
            record.put(prefix + 'Street', street);
            record.put(prefix + 'City', city);
            record.put(prefix + 'PostalCode', postalCode);
            String suffix = usesAddressPicklists() ? 'Code' : '';
            record.put(prefix + 'Country' + suffix, country);
            record.put(prefix + 'State' + suffix, state);
        }
    }

    private static Boolean addressPicklists;
    private static Map<String, String> countryCodesByName;
    private static Map<String, Map<String, String>> stateCodesByCountry;

    private static Boolean usesAddressPicklists() {
        if (addressPicklists == null) {
            addressPicklists = Schema.SObjectType.Account.fields.getMap().containsKey('BillingStateCode');
        }
        return addressPicklists;
    }

    /** The Salesforce country code for a Shopify code or name; null when unknown. */
    private static String knownCountry(String code, String name) {
        loadAddressValues();
        if (code != null && stateCodesByCountry.containsKey(code.toUpperCase())) {
            return code.toUpperCase();
        }
        return name == null ? null : countryCodesByName.get(name.toLowerCase());
    }

    /** The Salesforce state code within the country for a Shopify code or name; null when unknown. */
    private static String knownState(String countryCode, String code, String name) {
        loadAddressValues();
        Map<String, String> states = stateCodesByCountry.get(countryCode);
        if (code != null && states.values().contains(code.toUpperCase())) {
            return code.toUpperCase();
        }
        return name == null ? null : states.get(name.toLowerCase());
    }

    /** Reads the org's countries and, through the picklist dependency, the states of each. */
    private static void loadAddressValues() {
        if (stateCodesByCountry != null) {
            return;
        }
        countryCodesByName = new Map<String, String>();
        stateCodesByCountry = new Map<String, Map<String, String>>();
        Map<String, Schema.SObjectField> fields = Schema.SObjectType.Account.fields.getMap();

        List<String> countryCodes = new List<String>();
        for (Schema.PicklistEntry entry : fields.get('BillingCountryCode').getDescribe().getPicklistValues()) {
            countryCodes.add(entry.getValue());
            countryCodesByName.put(entry.getLabel().toLowerCase(), entry.getValue());
            stateCodesByCountry.put(entry.getValue(), new Map<String, String>());
        }

        String base64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
        List<Object> states = (List<Object>) JSON.deserializeUntyped(
            JSON.serialize(fields.get('BillingStateCode').getDescribe().getPicklistValues())
        );
        for (Object entry : states) {
            Map<String, Object> state = (Map<String, Object>) entry;
            String validFor = (String) state.get('validFor');
            if (String.isBlank(validFor)) {
                continue;
            }
            // validFor is a bit set: bit n is on when the state belongs to country n.
            for (Integer position = 0; position < validFor.length(); position++) {
                Integer bits = base64Chars.indexOf(validFor.substring(position, position + 1));
                if (bits <= 0) {
                    continue;
                }
                for (Integer bit = 0; bit < 6; bit++) {
                    Integer countryIndex = position * 6 + bit;
                    if ((bits & (32 >> bit)) != 0 && countryIndex < countryCodes.size()) {
                        stateCodesByCountry.get(countryCodes[countryIndex]).put(
                            ((String) state.get('label')).toLowerCase(), (String) state.get('value')
                        );
                    }
                }
            }
        }
    }

    // =====================================================================
    // Store Locations
    // =====================================================================

    /** Length of the Store Location name. */
    private static final Integer STORE_NAME_LENGTH = 80;
    /** Store Code of a Store Location created here: SHOPIFY-0001, SHOPIFY-0002, ... */
    private static final String STORE_CODE_PREFIX = 'SHOPIFY-';

    /** Store Locations by name (lower case). */
    private static Map<String, Id> stores;
    /** The highest number used in a SHOPIFY- Store Code. */
    private static Integer lastStoreNumber;

    /**
     * The Store Location with this name (case and spacing aside), created
     * when there is none. Call it only to fill a blank Primary Store, so no
     * Store Location is created without being used. Null for no name.
     */
    private static Id storeIdFor(String storeName) {
        if (storeName == null) {
            return null;
        }
        loadStores();
        String key = storeName.toLowerCase();
        if (!stores.containsKey(key)) {
            Store_Location__c created = new Store_Location__c(
                Name = storeName,
                Store_Code__c = STORE_CODE_PREFIX + String.valueOf(lastStoreNumber + 1).leftPad(4, '0')
            );
            save(created, true, 'Store Location');
            lastStoreNumber++;
            stores.put(key, created.Id);
        }
        return stores.get(key);
    }

    private static void loadStores() {
        if (stores != null) {
            return;
        }
        stores = new Map<String, Id>();
        lastStoreNumber = 0;
        for (Store_Location__c store : [SELECT Id, Name, Store_Code__c FROM Store_Location__c WITH SYSTEM_MODE ORDER BY CreatedDate DESC, Id DESC]) {
            // Newest first, so the oldest of two with the same name is the one used
            stores.put(store.Name.normalizeSpace().toLowerCase(), store.Id);
            String storeNumber = store.Store_Code__c.toUpperCase().removeStart(STORE_CODE_PREFIX);
            if (storeNumber != store.Store_Code__c.toUpperCase() && storeNumber.isNumeric() && storeNumber.length() < 10) {
                lastStoreNumber = Math.max(lastStoreNumber, Integer.valueOf(storeNumber));
            }
        }
    }

    /** After a rollback: a Store Location created for the failed record no longer exists. */
    private static void forgetStores() {
        stores = null;
    }

    // =====================================================================
    // Inner types
    // =====================================================================

    /** Public: ShopifyOrderSyncBatch receives the customer of an order this way. */
    public class Outcome {
        public Id accountId;
        public Id contactId;
    }

    public class SyncException extends Exception {
    }
}
