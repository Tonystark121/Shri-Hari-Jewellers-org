/**
 * Tests for ShopifyCustomerSyncBatch: one test per scenario in
 * docs/Shopify_Customer_To_Account_Contact.md.
 *
 * Staging records are created the way the customer API stores them, the
 * batch's work is run on the records waiting, and the Accounts, Contacts and
 * staging results are checked.
 */
@IsTest
private class ShopifyCustomerSyncBatchTest {

    private static final String ADDRESS_HOME = '{"id":1,"name":"Ananya Sharma","address1":"12/1 Lake View Road","address2":"Flat 4B",'
        + '"city":"Kolkata","province":"West Bengal","province_code":"WB","country":{"name":"India","iso_code":"IN"},'
        + '"country_code":"IN","zip":"700029"}';
    private static final String ADDRESS_OFFICE = '{"id":2,"address1":"Godrej Waterside, Tower 2","address2":"Sector V, Salt Lake",'
        + '"city":"Kolkata","province_code":"WB","country_code":"IN","zip":"700091"}';

    // =====================================================================
    // Helpers
    // =====================================================================

    private static Staging_Customer__c staged(String shopifyId, String firstName, String lastName, String email, String phone) {
        return new Staging_Customer__c(
            Id__c = shopifyId, First_Name__c = firstName, Last_Name__c = lastName, Email__c = email, Phone__c = phone,
            Processing_Status__c = 'New'
        );
    }

    private static Staging_Customer__c send(Staging_Customer__c row) {
        insert as system row;
        return row;
    }

    /** Processes every staging record that is waiting, as one batch execution does. */
    private static void process() {
        List<Staging_Customer__c> waiting = (List<Staging_Customer__c>) Database.query(
            ShopifyCustomerSyncBatch.pendingQuery(), AccessLevel.SYSTEM_MODE
        );
        new ShopifyCustomerSyncBatch().execute((Database.BatchableContext) null, waiting);
    }

    private static Staging_Customer__c result(Id rowId) {
        return [
            SELECT Processing_Status__c, Processing_Error__c, Account__c, Contact__c, Processed_At__c
            FROM Staging_Customer__c WHERE Id = :rowId WITH SYSTEM_MODE
        ];
    }

    private static void save(SObject record) {
        Database.DMLOptions options = new Database.DMLOptions();
        options.DuplicateRuleHeader.allowSave = true;
        Database.insert(new List<SObject>{ record }, options, AccessLevel.SYSTEM_MODE);
    }

    private static Account existingAccount(String name, String businessType, String phone, String email) {
        Account record = new Account(Name = name, Business_Type__c = businessType, Phone = phone, Email__c = email);
        save(record);
        return record;
    }

    private static Contact existingContact(Id accountId, String firstName, String lastName, String phone, String email) {
        Contact record = new Contact(
            AccountId = accountId, FirstName = firstName, LastName = lastName, Phone = phone, Email = email
        );
        save(record);
        return record;
    }

    private static List<Contact> contacts() {
        return [
            SELECT Id, AccountId, FirstName, LastName, Email, Phone, LeadSource, Birthdate, Anniversary_Date__c,
                   Shopify_Customer_Id__c, Shopify_Tags__c, MailingStreet, MailingCity, MailingPostalCode,
                   MailingStateCode, MailingCountryCode, OtherStreet, OwnerId
            FROM Contact WITH SYSTEM_MODE ORDER BY CreatedDate, Id
        ];
    }

    private static Account account(Id accountId) {
        return [
            SELECT Id, Name, Business_Type__c, AccountSource, Phone, Email__c, Email_Opt_In__c, OwnerId,
                   BillingStreet, BillingCity, BillingPostalCode, BillingStateCode, BillingCountryCode,
                   ShippingStreet, ShippingPostalCode, Date_of_Birth__c, Anniversary_Date__c,
                   Primary_Store__c
            FROM Account WHERE Id = :accountId WITH SYSTEM_MODE
        ];
    }

    private static Staging_Customer__c withStore(Staging_Customer__c row, String storeName) {
        row.Metafields__c = JSON.serialize(new Map<String, Object>{
            'custom' => new Map<String, Object>{ 'preferred_store' => storeName }
        });
        return row;
    }

    private static Map<String, Store_Location__c> storeLocations() {
        Map<String, Store_Location__c> byName = new Map<String, Store_Location__c>();
        for (Store_Location__c store : [SELECT Id, Name, Store_Code__c FROM Store_Location__c WITH SYSTEM_MODE]) {
            byName.put(store.Name, store);
        }
        return byName;
    }

    private static Integer accountCount() {
        return [SELECT COUNT() FROM Account WITH SYSTEM_MODE];
    }

    // =====================================================================
    // New customer
    // =====================================================================

    @IsTest
    static void newCustomerBecomesAccountAndContact() {
        Store_Location__c store = new Store_Location__c(Name = 'Kolkata - Gariahat', Store_Code__c = 'TGAR01');
        insert as system store;

        Staging_Customer__c row = staged('7364019208385', 'Ananya', 'Sharma', 'ananya.sharma@example.com', '+919830012345');
        row.Accepts_Marketing__c = true;
        row.Orders_Count__c = 0;
        row.Default_Address__c = ADDRESS_HOME;
        row.Addresses__c = '[' + ADDRESS_HOME + ',' + ADDRESS_OFFICE + ']';
        row.Metafields__c = '{"custom":{"date_of_birth":"1992-08-25","anniversary_date":{"type":"date","value":"2018-02-14"},'
            + '"preferred_store":"kolkata - gariahat"}}';
        row.Tags__c = '["bridal","newsletter","vip"]';
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c);
        Assert.isNotNull(done.Processed_At__c);

        Account created = account(done.Account__c);
        Assert.areEqual('Sharma Family (Ananya)', created.Name);
        Assert.areEqual('B2C', created.Business_Type__c);
        Assert.areEqual('Shopify', created.AccountSource);
        Assert.areEqual('+919830012345', created.Phone, 'Phone is saved as sent');
        Assert.areEqual('ananya.sharma@example.com', created.Email__c);
        Assert.isTrue(created.Email_Opt_In__c);
        Assert.areEqual(UserInfo.getUserId(), created.OwnerId, 'Owned by the user running the job');
        Assert.areEqual(created.OwnerId, [SELECT OwnerId FROM Contact WHERE AccountId = :created.Id WITH SYSTEM_MODE].OwnerId);
        Assert.areEqual('12/1 Lake View Road, Flat 4B', created.BillingStreet);
        Assert.areEqual('Kolkata', created.BillingCity);
        Assert.areEqual('700029', created.BillingPostalCode);
        Assert.areEqual('WB', created.BillingStateCode);
        Assert.areEqual('IN', created.BillingCountryCode);
        Assert.areEqual('Godrej Waterside, Tower 2, Sector V, Salt Lake', created.ShippingStreet, 'Second address is Shipping');
        Assert.areEqual(Date.newInstance(1992, 8, 25), created.Date_of_Birth__c);
        Assert.areEqual(Date.newInstance(2018, 2, 14), created.Anniversary_Date__c);
        Assert.areEqual(store.Id, created.Primary_Store__c, 'Store Location with the same name');

        List<Contact> people = contacts();
        Assert.areEqual(1, people.size());
        Assert.areEqual(done.Contact__c, people[0].Id);
        Assert.areEqual(created.Id, people[0].AccountId);
        Assert.areEqual('Ananya', people[0].FirstName);
        Assert.areEqual('Sharma', people[0].LastName);
        Assert.areEqual('ananya.sharma@example.com', people[0].Email);
        Assert.areEqual('+919830012345', people[0].Phone);
        Assert.areEqual('Shopify', people[0].LeadSource);
        Assert.areEqual('7364019208385', people[0].Shopify_Customer_Id__c);
        Assert.areEqual('bridal, newsletter, vip', people[0].Shopify_Tags__c);
        Assert.areEqual(Date.newInstance(1992, 8, 25), people[0].Birthdate);
        Assert.areEqual(Date.newInstance(2018, 2, 14), people[0].Anniversary_Date__c);
        Assert.areEqual('12/1 Lake View Road, Flat 4B', people[0].MailingStreet);
        Assert.areEqual('WB', people[0].MailingStateCode);
        Assert.areEqual('Godrej Waterside, Tower 2, Sector V, Salt Lake', people[0].OtherStreet);
    }

    @IsTest
    static void oneAddressIsBillingAndShipping() {
        Staging_Customer__c row = staged('101', 'Meera', 'Das', 'meera.das@example.com', null);
        row.Default_Address__c = ADDRESS_HOME;
        send(row);

        process();

        Account created = account(result(row.Id).Account__c);
        Assert.areEqual('12/1 Lake View Road, Flat 4B', created.BillingStreet);
        Assert.areEqual(created.BillingStreet, created.ShippingStreet);
        Assert.isNull(contacts()[0].OtherStreet, 'No second address');
    }

    @IsTest
    static void noPhoneAndNoEmailFails() {
        Staging_Customer__c row = send(staged('102', 'Rakesh', 'Agarwal', null, null));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.startsWith('No phone and no email'), 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Account__c);
        Assert.areEqual(0, accountCount());
        Assert.areEqual(0, contacts().size());
    }

    @IsTest
    static void missingNamesFallBack() {
        Staging_Customer__c onlyFirst = send(staged('103', 'Madhu', null, 'madhu@example.com', null));
        Staging_Customer__c fromPhone = send(staged('105', null, null, 'x105@example.com', '+919998347899'));
        Staging_Customer__c emailOnly = send(staged('104', null, null, 'suresh.iyer@example.com', null));
        Staging_Customer__c nameProperty = staged('106', null, null, 'x106@example.com', null);
        nameProperty.Name__c = 'Tanvi Das';
        nameProperty.Default_Address__c = '{"id":1,"name":"Tanvi Das","address1":"12/1 Lake View Road","city":"Kolkata",'
            + '"province_code":"WB","country_code":"IN","zip":"700029"}';
        send(nameProperty);

        process();

        Map<String, Contact> byShopifyId = new Map<String, Contact>();
        for (Contact person : contacts()) {
            byShopifyId.put(person.Shopify_Customer_Id__c, person);
        }
        Assert.areEqual('Madhu', byShopifyId.get('103').LastName, 'A first name alone is the Last Name');
        Assert.isNull(byShopifyId.get('103').FirstName);
        Assert.areEqual('+919998347899', byShopifyId.get('105').LastName, 'No names: the phone number');
        Assert.areEqual('Processed', result(onlyFirst.Id).Processing_Status__c);
        Assert.areEqual('Processed', result(fromPhone.Id).Processing_Status__c);

        // No names and no phone: neither the email nor the name property nor the address name is used.
        for (Staging_Customer__c row : new List<Staging_Customer__c>{ emailOnly, nameProperty }) {
            Staging_Customer__c done = result(row.Id);
            Assert.areEqual('Failed', done.Processing_Status__c);
            Assert.isTrue(done.Processing_Error__c.startsWith('No first name, no last name and no phone'), done.Processing_Error__c);
            Assert.isNull(done.Account__c);
        }
        Assert.isFalse(byShopifyId.containsKey('104'));
        Assert.isFalse(byShopifyId.containsKey('106'));
    }

    @IsTest
    static void b2bCustomerIsNamedAfterTheCompany() {
        Staging_Customer__c business = staged('107', 'Rakesh', 'Agarwal', 'rakesh@agarwaljewels.example.com', null);
        business.B2B__c = true;
        business.Current_Company__c = '{"id":55,"name":"Agarwal Jewels"}';
        send(business);
        Staging_Customer__c noCompany = staged('108', 'Vikram', 'Sen', 'vikram@example.com', null);
        noCompany.B2B__c = true;
        send(noCompany);

        process();

        Account company = account(result(business.Id).Account__c);
        Assert.areEqual('Agarwal Jewels', company.Name);
        Assert.areEqual('B2B', company.Business_Type__c);

        Staging_Customer__c done = result(noCompany.Id);
        Account named = account(done.Account__c);
        Assert.areEqual('Vikram Sen', named.Name, 'Marked B2B without a company: the person\'s name is the company');
        Assert.areEqual('B2B', named.Business_Type__c);
    }

    @IsTest
    static void phoneIsNormalizedBeforeMatching() {
        Assert.areEqual('9830055555', ShopifyCustomerSyncBatch.matchForm('+919830055555'));
        Assert.areEqual('9830055555', ShopifyCustomerSyncBatch.matchForm('09830055555'));
        Assert.areEqual('9830055555', ShopifyCustomerSyncBatch.matchForm('+91 (0) 98300-55555'));
        Assert.areEqual('9830055555', ShopifyCustomerSyncBatch.matchForm('0091 98300 55555'));
        Assert.areEqual('9830055555', ShopifyCustomerSyncBatch.matchForm('98300 55555 (M)'));
        Assert.areEqual('9198300555', ShopifyCustomerSyncBatch.matchForm('9198300555'), 'Ten digits are kept, even starting with 91');
        Assert.isNull(ShopifyCustomerSyncBatch.matchForm('+14155550123'), 'A foreign number has no 10-digit form');
        Assert.isNull(ShopifyCustomerSyncBatch.matchForm('9830055555 / 9830055556'), 'Two numbers in one field');
        Assert.isNull(ShopifyCustomerSyncBatch.matchForm('  '));

        Account known = existingAccount('Bose Family (Ira)', 'B2C', '9830055555', null);
        Contact ira = new Contact(AccountId = known.Id, FirstName = 'Ira', LastName = 'Bose', Phone = '9830055555');
        save(ira);

        Staging_Customer__c row = send(staged('120', 'Ira', 'Bose', 'ira.bose@example.com', '+91 (0) 98300-55555'));
        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(known.Id, done.Account__c, 'Matched on the normalized phone');
        Assert.areEqual(ira.Id, done.Contact__c, 'The same person, not a new Contact');
        Assert.areEqual(1, [SELECT COUNT() FROM Account WITH SYSTEM_MODE]);
    }

    @IsTest
    static void whatSalesforceCannotStoreIsLeftOut() {
        Staging_Customer__c row = staged('109', 'John', 'Miller', 'john.miller@example.com', '+14155550123');
        row.Default_Address__c = '{"address1":"1 High Street","city":"Kolkata","province_code":"ZZ","country_code":"IN","zip":"700001"}';
        row.Metafields__c = '{"custom":{"date_of_birth":"25/08/1992"}}';
        row.Tags__c = 'vip, newsletter';
        send(row);

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);

        Account created = account(done.Account__c);
        Assert.areEqual('+14155550123', created.Phone, 'Saved as sent');
        Assert.areEqual('1 High Street', created.BillingStreet);
        Assert.areEqual('IN', created.BillingCountryCode);
        Assert.isNull(created.BillingStateCode);
        Assert.isNull(created.Date_of_Birth__c);
        Assert.areEqual('vip, newsletter', contacts()[0].Shopify_Tags__c, 'Tags sent as text are kept');
    }

    @IsTest
    static void unknownCountryDropsStateAndCountry() {
        Staging_Customer__c row = staged('110', 'Ira', 'Bose', 'ira.bose@example.com', null);
        row.Default_Address__c = '{"address1":"5 Park Lane","city":"Atlantis","province":"West Bengal","country":"Nowhere Land","zip":"1"}';
        send(row);

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Account created = account(done.Account__c);
        Assert.areEqual('5 Park Lane', created.BillingStreet);
        Assert.isNull(created.BillingCountryCode);
        Assert.isNull(created.BillingStateCode);
    }

    @IsTest
    static void stateAndCountryAreFoundByName() {
        Staging_Customer__c row = staged('111', 'Lata', 'Rao', 'lata.rao@example.com', null);
        row.Default_Address__c = '{"address1":"9 MG Road","city":"Kolkata","province":"West Bengal","country":"India","zip":"700001"}';
        send(row);

        process();

        Account created = account(result(row.Id).Account__c);
        Assert.areEqual('IN', created.BillingCountryCode);
        Assert.areEqual('WB', created.BillingStateCode);
    }

    @IsTest
    static void openLeadIsLeftAlone() {
        Lead open = new Lead(FirstName = 'Asha', LastName = 'Mehta', Phone = '9830011111');
        insert as system open;
        Staging_Customer__c row = send(staged('112', 'Asha', 'Mehta', null, '+919830011111'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNotNull(done.Account__c);
        Lead after = [SELECT IsConverted, Status FROM Lead WHERE Id = :open.Id WITH SYSTEM_MODE];
        Assert.isFalse(after.IsConverted, 'The Lead is not converted');
    }

    // =====================================================================
    // The same Shopify customer again
    // =====================================================================

    @IsTest
    static void sameCustomerAgainUpdatesTheContactOnly() {
        Staging_Customer__c first = staged('201', 'Ananya', 'Sharma', 'ananya@example.com', '+919830012345');
        first.Accepts_Marketing__c = true;
        first.Default_Address__c = ADDRESS_HOME;
        send(first);
        process();
        Id accountId = result(first.Id).Account__c;

        Staging_Customer__c second = staged('gid://shopify/Customer/201', 'Ananya', 'Roy', 'ananya.roy@example.com', '+919830099999');
        second.Accepts_Marketing__c = false;
        second.Default_Address__c = ADDRESS_OFFICE;
        second.Tags__c = '["vip"]';
        send(second);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Customer__c done = result(second.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(accountId, done.Account__c);

        List<Contact> people = contacts();
        Assert.areEqual(1, people.size(), 'No second Contact');
        Assert.areEqual('Roy', people[0].LastName);
        Assert.areEqual('ananya.roy@example.com', people[0].Email);
        Assert.areEqual('+919830099999', people[0].Phone);
        Assert.areEqual('Godrej Waterside, Tower 2, Sector V, Salt Lake', people[0].MailingStreet);
        Assert.areEqual('vip', people[0].Shopify_Tags__c);
        Assert.areEqual('201', people[0].Shopify_Customer_Id__c);

        Account kept = account(accountId);
        Assert.areEqual(1, accountCount());
        Assert.areEqual('Sharma Family (Ananya)', kept.Name, 'Account name is not changed');
        Assert.areEqual('+919830012345', kept.Phone, 'Account phone is not overwritten');
        Assert.areEqual('ananya@example.com', kept.Email__c, 'Account email is not overwritten');
        Assert.areEqual('12/1 Lake View Road, Flat 4B', kept.BillingStreet, 'Account address is not overwritten');
        Assert.isFalse(kept.Email_Opt_In__c, 'The latest Shopify value wins');
    }

    @IsTest
    static void twoRecordsForOneCustomerInOneRun() {
        send(staged('202', 'Rakesh', 'Agarwal', 'rakesh@example.com', '+919007712345'));
        send(staged('202', 'Rakesh', 'Agarwal', 'rakesh.new@example.com', '+919007712345'));

        process();

        List<Contact> people = contacts();
        Assert.areEqual(1, people.size());
        Assert.areEqual(1, accountCount());
        Assert.areEqual('rakesh.new@example.com', people[0].Email, 'The newer record is applied last');
        Assert.areEqual(2, [SELECT COUNT() FROM Staging_Customer__c WHERE Processing_Status__c = 'Processed' WITH SYSTEM_MODE]);
    }

    @IsTest
    static void changedPhoneOfAnotherCustomerIsNotTaken() {
        send(staged('203', 'Ananya', 'Sharma', 'ananya@example.com', '+919830012345'));
        process();
        Account other = existingAccount('Mehta Family (Asha)', 'B2C', '9830077777', 'asha@example.com');

        Staging_Customer__c change = send(staged('203', 'Ananya', 'Sharma', 'asha@example.com', '+919830077777'));
        process();

        Staging_Customer__c done = result(change.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Contact person = [SELECT Phone, Email FROM Contact WHERE Shopify_Customer_Id__c = '203' WITH SYSTEM_MODE];
        Assert.areEqual('+919830012345', person.Phone);
        Assert.areEqual('ananya@example.com', person.Email);
    }

    // =====================================================================
    // Existing customer found by phone or email
    // =====================================================================

    @IsTest
    static void samePersonIsLinkedAndBlanksFilled() {
        Store_Location__c store = new Store_Location__c(Name = 'Kolkata - Gariahat', Store_Code__c = 'TGAR01');
        insert as system store;
        Account family = existingAccount('Sharma Family (Ananya)', 'B2C', '9830012345', null);
        Contact person = existingContact(family.Id, 'Ananya', 'Sharma', '98300 12345', null);

        Staging_Customer__c row = staged('301', 'ananya', 'SHARMA', 'ananya@example.com', '+919830012345');
        row.Accepts_Marketing__c = true;
        row.Default_Address__c = ADDRESS_HOME;
        row.Metafields__c = '{"custom":{"date_of_birth":"1992-08-25","preferred_store":"Kolkata - Gariahat"}}';
        send(row);

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(family.Id, done.Account__c);
        Assert.areEqual(person.Id, done.Contact__c);

        List<Contact> people = contacts();
        Assert.areEqual(1, people.size(), 'The store Contact is the same person');
        Assert.areEqual('301', people[0].Shopify_Customer_Id__c);
        Assert.areEqual('Ananya', people[0].FirstName, 'Existing name is kept');
        Assert.areEqual('98300 12345', people[0].Phone, 'Existing phone is kept');
        Assert.areEqual('ananya@example.com', people[0].Email, 'Blank email is filled');
        Assert.areEqual('12/1 Lake View Road, Flat 4B', people[0].MailingStreet);
        Assert.areEqual(Date.newInstance(1992, 8, 25), people[0].Birthdate);

        Account after = account(family.Id);
        Assert.areEqual('Sharma Family (Ananya)', after.Name);
        Assert.areEqual('9830012345', after.Phone, 'Existing phone is kept');
        Assert.areEqual('ananya@example.com', after.Email__c, 'Blank email is filled');
        Assert.areEqual('12/1 Lake View Road, Flat 4B', after.BillingStreet);
        Assert.isTrue(after.Email_Opt_In__c);
        Assert.areEqual(store.Id, after.Primary_Store__c, 'Blank Primary Store is filled');
        Assert.areNotEqual('Shopify', after.AccountSource, 'Source of an existing Account is not changed');
    }

    /** A Primary Store already set is kept, and no Store Location is created for a store that is not used. */
    @IsTest
    static void aPrimaryStoreAlreadySetIsKept() {
        Store_Location__c home = new Store_Location__c(Name = 'Howrah - G.T. Road', Store_Code__c = 'THOW01');
        insert as system home;
        Account family = existingAccount('Das Family (Meera)', 'B2C', '9830077777', null);
        update as system new Account(Id = family.Id, Primary_Store__c = home.Id);
        existingContact(family.Id, 'Meera', 'Das', '9830077777', null);

        Staging_Customer__c row = send(withStore(staged('501', 'Meera', 'Das', null, '+919830077777'), 'Kolkata - Gariahat'));

        Test.startTest();
        process();
        Test.stopTest();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(family.Id, done.Account__c);
        Assert.areEqual(home.Id, account(family.Id).Primary_Store__c, 'An existing Primary Store is not replaced');
        Assert.areEqual(1, storeLocations().size(), 'No Store Location is created for it');
    }

    /** A store Salesforce does not have is created once and used by every customer of it, new or existing. */
    @IsTest
    static void aMissingStoreIsCreatedOnce() {
        insert as system new Store_Location__c(Name = 'Rashbehari', Store_Code__c = 'SHOPIFY-0007');
        Account family = existingAccount('Das Family (Meera)', 'B2C', '9830077777', null);
        existingContact(family.Id, 'Meera', 'Das', '9830077777', null);

        Staging_Customer__c first = send(withStore(staged('511', 'Ravi', 'Sen', null, '+919830088881'), 'Siliguri - Hill Cart Road'));
        Staging_Customer__c second = send(withStore(staged('512', 'Meera', 'Das', null, '+919830077777'), '  siliguri -  hill cart road '));
        Staging_Customer__c third = send(withStore(staged('513', 'Ira', 'Bose', null, '+919830088883'), 'Howrah - G.T. Road'));

        Test.startTest();
        process();
        Test.stopTest();

        Map<String, Store_Location__c> created = storeLocations();
        Assert.areEqual(3, created.size(), 'The one there was and the two that were missing');
        Store_Location__c siliguri = created.get('Siliguri - Hill Cart Road');
        Assert.areEqual('SHOPIFY-0008', siliguri.Store_Code__c, 'The next free code');
        Assert.areEqual('SHOPIFY-0009', created.get('Howrah - G.T. Road').Store_Code__c);
        Assert.areEqual(siliguri.Id, account(result(first.Id).Account__c).Primary_Store__c, 'A new Account');
        Assert.areEqual(siliguri.Id, account(family.Id).Primary_Store__c, 'An existing Account with a blank Primary Store');
        Assert.areEqual(created.get('Howrah - G.T. Road').Id, account(result(third.Id).Account__c).Primary_Store__c);
    }

    /** A store created for a customer that then fails is undone with it; the next customer still gets the store. */
    @IsTest
    static void aStoreCreatedForAFailedCustomerIsUndone() {
        Staging_Customer__c refused = send(withStore(staged('521', 'Ravi', 'Sen', 'not an email', '+919830088881'), 'Howrah - G.T. Road'));
        Staging_Customer__c next = send(withStore(staged('522', 'Ira', 'Bose', null, '+919830088882'), 'Howrah - G.T. Road'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Failed', result(refused.Id).Processing_Status__c);
        Staging_Customer__c done = result(next.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(1, storeLocations().size());
        Assert.areEqual(storeLocations().get('Howrah - G.T. Road').Id, account(done.Account__c).Primary_Store__c);
    }

    /** Symbols alone and a Shopify reference are no store name: nothing is created and Primary Store stays blank. */
    @IsTest
    static void whatIsNoStoreNameCreatesNoStore() {
        List<Staging_Customer__c> rows = new List<Staging_Customer__c>{
            send(withStore(staged('531', 'Ravi', 'Sen', null, '+919830088881'), ' - ')),
            send(withStore(staged('532', 'Ira', 'Bose', null, '+919830088882'), 'gid://shopify/Metaobject/123')),
            send(withStore(staged('533', 'Tara', 'Bhat', null, '+919830088883'), ''))
        };

        Test.startTest();
        process();
        Test.stopTest();

        for (Staging_Customer__c row : rows) {
            Staging_Customer__c done = result(row.Id);
            Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
            Assert.isNull(account(done.Account__c).Primary_Store__c);
        }
        Assert.areEqual(0, storeLocations().size());
    }

    @IsTest
    static void familyMemberWithTheSamePhoneBecomesANewContact() {
        Account family = existingAccount('Sharma Family (Ananya)', 'B2C', '9830012345', null);
        existingContact(family.Id, 'Ananya', 'Sharma', '9830012345', 'ananya@example.com');

        Staging_Customer__c row = send(staged('302', 'Rohit', 'Sharma', 'rohit@example.com', '+919830012345'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(family.Id, done.Account__c);
        List<Contact> people = contacts();
        Assert.areEqual(2, people.size());
        Assert.areEqual(1, accountCount());
        Contact added = [SELECT AccountId, FirstName FROM Contact WHERE Shopify_Customer_Id__c = '302' WITH SYSTEM_MODE];
        Assert.areEqual(family.Id, added.AccountId);
        Assert.areEqual(done.Contact__c, added.Id);
        Assert.areEqual('Sharma Family (Ananya, Rohit)', account(family.Id).Name, 'The member is added to the name');
    }

    @IsTest
    static void sameNameButAnotherEmailIsAnotherPerson() {
        Account family = existingAccount('Sharma Family (Ananya)', 'B2C', '9830012345', null);
        existingContact(family.Id, 'Ananya', 'Sharma', '9830012345', 'first@example.com');

        send(staged('303', 'Ananya', 'Sharma', 'second@example.com', '+919830012345'));
        process();

        Assert.areEqual(2, contacts().size(), 'A different email is a different person');
    }

    @IsTest
    static void b2cCustomerOnABusinessAccountKeepsItsName() {
        Account business = existingAccount('Agarwal Jewels', 'B2B', '9007712345', null);

        Staging_Customer__c row = send(staged('304', 'Rakesh', 'Agarwal', null, '+919007712345'));
        process();

        Assert.areEqual(business.Id, result(row.Id).Account__c);
        Assert.areEqual('Agarwal Jewels', account(business.Id).Name);
        Assert.areEqual(1, contacts().size(), 'A Contact is created under the Account');
    }

    @IsTest
    static void twoMatchingAccountsFailWithBothNamed() {
        Account byPhone = existingAccount('Sharma Family (Ananya)', 'B2C', '9830012345', null);
        Account byEmail = existingAccount('Mehta Family (Asha)', 'B2C', null, 'shared@example.com');

        Staging_Customer__c row = send(staged('305', 'Ananya', 'Sharma', 'shared@example.com', '+919830012345'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.startsWith('More than one Account matches'), 'Error: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Sharma Family (Ananya)'), 'Error: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Mehta Family (Asha)'), 'Error: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains(byPhone.Id), 'Error: ' + done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains(byEmail.Id), 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Account__c);
        Assert.areEqual(0, contacts().size(), 'Nothing is created');
        Assert.areEqual(2, accountCount());
    }

    @IsTest
    static void failedRecordIsProcessedAgainOnceSetBackToNew() {
        Staging_Customer__c row = send(staged('306', 'Rakesh', 'Agarwal', null, null));
        process();
        Assert.areEqual('Failed', result(row.Id).Processing_Status__c);

        update as system new Staging_Customer__c(Id = row.Id, Email__c = 'rakesh@example.com', Processing_Status__c = 'New');
        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.isNull(done.Processing_Error__c, 'The old reason is cleared');
    }

    // =====================================================================
    // A Contact that has no Account
    // =====================================================================

    @IsTest
    static void contactWithoutAccountGetsAnAccount() {
        Contact loose = existingContact(null, 'Suresh', 'Iyer', null, 'suresh@example.com');

        Staging_Customer__c row = send(staged('401', 'Suresh', 'Iyer', 'suresh@example.com', '+919998347899'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(loose.Id, done.Contact__c);
        List<Contact> people = contacts();
        Assert.areEqual(1, people.size());
        Assert.areEqual(done.Account__c, people[0].AccountId, 'The Contact is moved under the new Account');
        Assert.areEqual('401', people[0].Shopify_Customer_Id__c);
        Assert.areEqual('+919998347899', people[0].Phone, 'Blank phone is filled');
        Assert.areEqual('Iyer Family (Suresh)', account(done.Account__c).Name);
    }

    @IsTest
    static void contactWithoutAccountWhoIsSomeoneElse() {
        Contact loose = existingContact(null, 'Kamala', 'Iyer', '9998347899', null);

        Staging_Customer__c row = send(staged('402', 'Suresh', 'Iyer', null, '+919998347899'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areNotEqual(loose.Id, done.Contact__c);
        List<Contact> people = contacts();
        Assert.areEqual(2, people.size());
        Assert.areEqual(done.Account__c, people[0].AccountId);
        Assert.areEqual(done.Account__c, people[1].AccountId);
        Assert.areEqual('Iyer Family (Suresh, Kamala)', account(done.Account__c).Name);
    }

    @IsTest
    static void phoneAndEmailOnDifferentContactsWithoutAccountFail() {
        existingContact(null, 'Kamala', 'Iyer', '9998347899', null);
        existingContact(null, 'Suresh', 'Iyer', null, 'suresh@example.com');

        Staging_Customer__c row = send(staged('403', 'Suresh', 'Iyer', 'suresh@example.com', '+919998347899'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('different Contacts that have no Account'), done.Processing_Error__c);
        Assert.isTrue(done.Processing_Error__c.contains('Kamala Iyer'), done.Processing_Error__c);
        Assert.areEqual(0, accountCount(), 'Nothing is created');
    }

    @IsTest
    static void valueSalesforceRefusesFailsTheRecordAndLeavesNothingBehind() {
        Staging_Customer__c row = send(staged('404', 'Bad', 'Email', 'not-an-email', '+919998347800'));

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Failed', done.Processing_Status__c);
        Assert.isTrue(done.Processing_Error__c.contains('could not be created'), done.Processing_Error__c);
        Assert.areEqual(0, accountCount());
        Assert.areEqual(0, contacts().size());
    }

    @IsTest
    static void linkedContactWithoutAccountGetsOne() {
        Contact loose = new Contact(LastName = 'Bose', FirstName = 'Ira', Shopify_Customer_Id__c = '405');
        save(loose);

        Staging_Customer__c row = staged('405', 'Ira', 'Bose', 'ira@example.com', null);
        row.Default_Address__c = ADDRESS_HOME;
        row.Addresses__c = '[' + ADDRESS_HOME + ',' + ADDRESS_OFFICE + ']';
        row.Metafields__c = '{"custom":{"date_of_birth":"1990-01-02","anniversary_date":"2015-03-04"}}';
        send(row);

        process();

        Staging_Customer__c done = result(row.Id);
        Assert.areEqual('Processed', done.Processing_Status__c, 'Error: ' + done.Processing_Error__c);
        Assert.areEqual(loose.Id, done.Contact__c);
        Contact after = contacts()[0];
        Assert.areEqual(done.Account__c, after.AccountId);
        Assert.areEqual(Date.newInstance(1990, 1, 2), after.Birthdate);
        Assert.areEqual(Date.newInstance(2015, 3, 4), after.Anniversary_Date__c);
        Assert.areEqual('Godrej Waterside, Tower 2, Sector V, Salt Lake', after.OtherStreet);
        Assert.areEqual('Bose Family (Ira)', account(done.Account__c).Name);
    }

    // =====================================================================
    // Account names and phone numbers
    // =====================================================================

    @IsTest
    static void accountNamedByPhoneTakesTheNameOnceShopifySendsIt() {
        send(staged('701', null, null, null, '+919830012345'));
        process();
        Account before = account(contacts()[0].AccountId);
        Assert.areEqual('+919830012345 Family', before.Name, 'No name was sent yet');

        Staging_Customer__c named = send(staged('701', 'Asha', 'Mehta', 'asha@example.com', '+919830012345'));
        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Processed', result(named.Id).Processing_Status__c, 'Error: ' + result(named.Id).Processing_Error__c);
        Assert.areEqual(1, contacts().size());
        Assert.areEqual('Mehta', contacts()[0].LastName);
        Assert.areEqual('Mehta Family (Asha)', account(before.Id).Name);
    }

    @IsTest
    static void accountLeftNamedByPhoneIsCorrectedWhenTheCustomerIsSentAgain() {
        // How earlier runs left it: the Contact has the name, the Account still has the phone number.
        Account left = existingAccount('+919830012345 Family', 'B2C', '+919830012345', null);
        Contact person = existingContact(left.Id, 'Asha', 'Mehta', '+919830012345', null);
        update as system new Contact(Id = person.Id, Shopify_Customer_Id__c = '702');
        send(staged('702', 'Asha', 'Mehta', null, '+919830012345'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Mehta Family (Asha)', account(left.Id).Name);
    }

    @IsTest
    static void customerWithoutANameIsNotAddedToTheAccountName() {
        Account family = existingAccount('Ghosh Family (Ankita)', 'B2C', '+919830012345', null);
        existingContact(family.Id, 'Ankita', 'Ghosh', '+919830012345', null);
        Account business = existingAccount('Agarwal Jewels', 'B2B', '+919830054321', null);
        send(staged('703', null, null, null, '+919830012345'));
        Staging_Customer__c buyer = staged('704', null, null, null, '+919830054321');
        buyer.B2B__c = true;
        send(buyer);

        Test.startTest();
        process();
        Assert.areEqual('Ghosh Family (Ankita)', account(family.Id).Name);
        Assert.areEqual('Agarwal Jewels', account(business.Id).Name);

        // Once Shopify sends the name, the person joins the family's name.
        send(staged('703', 'Rohit', 'Ghosh', null, '+919830012345'));
        process();
        Test.stopTest();

        Assert.areEqual('Ghosh Family (Ankita, Rohit)', account(family.Id).Name);
    }

    @IsTest
    static void phoneNumberAddedByAnEarlierRunIsTakenOut() {
        Account family = existingAccount('Ghosh Family (Ankita, +919830012345)', 'B2C', '+919830012345', null);
        Contact noName = existingContact(family.Id, null, '+919830012345', '+919830012345', null);
        Account single = existingAccount('Roy Family (+919830011111)', 'B2C', '+919830011111', null);
        Contact noNameEither = existingContact(single.Id, null, '+919830011111', '+919830011111', null);
        update as system new List<Contact>{
            new Contact(Id = noName.Id, Shopify_Customer_Id__c = '705'),
            new Contact(Id = noNameEither.Id, Shopify_Customer_Id__c = '706')
        };
        send(staged('705', null, null, null, '+919830012345'));
        send(staged('706', null, null, null, '+919830011111'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Ghosh Family (Ankita)', account(family.Id).Name);
        Assert.areEqual('Roy Family', account(single.Id).Name);
    }

    @IsTest
    static void namedPersonJoiningAnAccountNamedByPhoneGivesItTheirName() {
        Account left = existingAccount('+919830012345 Family', 'B2C', '+919830012345', null);
        existingContact(left.Id, null, '+919830012345', '+919830012345', null);
        Account foreign = existingAccount('+14155550123 Family (Neha Kapoor)', 'B2C', null, 'neha@example.com');
        send(staged('707', 'Asha', 'Mehta', null, '+919830012345'));
        send(staged('708', 'Dev', 'Kapoor', 'neha@example.com', null));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Mehta Family (Asha)', account(left.Id).Name);
        Assert.areEqual('Kapoor Family (Neha, Dev)', account(foreign.Id).Name);
    }

    @IsTest
    static void namesWithoutAPhoneNumberAreLeftAlone() {
        Map<String, String> nameByShopifyId = new Map<String, String>{
            '711' => 'Mehta Family (Asha)',
            '712' => 'Asha Mehta Family (000123)',
            '713' => 'Asha Boutique',
            '714' => 'Mehta Family'
        };
        Map<String, Id> accountIds = new Map<String, Id>();
        for (String shopifyId : nameByShopifyId.keySet()) {
            Account record = existingAccount(nameByShopifyId.get(shopifyId), 'B2C', '+919830000' + shopifyId, null);
            Contact person = existingContact(record.Id, 'Asha', 'Mehta', '+919830000' + shopifyId, null);
            update as system new Contact(Id = person.Id, Shopify_Customer_Id__c = shopifyId);
            accountIds.put(shopifyId, record.Id);
            send(staged(shopifyId, 'Aasha', 'Mehta', null, '+919830000' + shopifyId));
        }

        Test.startTest();
        process();
        Test.stopTest();

        for (String shopifyId : accountIds.keySet()) {
            Assert.areEqual(nameByShopifyId.get(shopifyId), account(accountIds.get(shopifyId)).Name);
        }
    }

    @IsTest
    static void phoneNumberTypedAsFirstOrLastNameStaysOutOfTheAccountName() {
        Staging_Customer__c asLast = send(staged('715', 'Samar', '9830012345', null, '+919830012345'));
        Staging_Customer__c asFirst = send(staged('716', '9830054321', 'Asha Mehta', null, '+919830054321'));

        Test.startTest();
        process();
        Assert.areEqual('Samar Family', account(result(asLast.Id).Account__c).Name);
        Assert.areEqual('Mehta Family (Asha)', account(result(asFirst.Id).Account__c).Name);

        // Sent again: the names stay as they are.
        send(staged('715', 'Samar', '9830012345', null, '+919830012345'));
        process();
        Test.stopTest();

        Assert.areEqual('Samar Family', account(result(asLast.Id).Account__c).Name);
    }

    @IsTest
    static void nameOfOnlySpacesOrSymbolsIsTreatedAsBlank() {
        Map<String, String> symbolsByShopifyId = new Map<String, String>{
            '721' => '.', '722' => ' - ', '723' => '...', '724' => '&', '725' => '_*#', '726' => '\u00A0.\u200B'
        };
        Map<String, Id> rowIds = new Map<String, Id>();
        for (String shopifyId : symbolsByShopifyId.keySet()) {
            rowIds.put(shopifyId, send(staged(
                shopifyId, 'Smriti', symbolsByShopifyId.get(shopifyId), null, '+919830000' + shopifyId
            )).Id);
        }
        Staging_Customer__c symbolFirst = send(staged('727', '.', 'Mehta', null, '+919830000727'));
        Staging_Customer__c noName = send(staged('728', '-', '.', null, '+919830000728'));
        Staging_Customer__c nothing = send(staged('729', null, '.', 'dot@example.com', null));

        Test.startTest();
        process();
        Test.stopTest();

        for (String shopifyId : rowIds.keySet()) {
            Staging_Customer__c done = result(rowIds.get(shopifyId));
            Assert.areEqual('Smriti Family', account(done.Account__c).Name, 'Sent: ' + symbolsByShopifyId.get(shopifyId));
            Contact person = [SELECT FirstName, LastName FROM Contact WHERE Id = :done.Contact__c WITH SYSTEM_MODE];
            Assert.isNull(person.FirstName);
            Assert.areEqual('Smriti', person.LastName);
        }
        Assert.areEqual('Mehta Family', account(result(symbolFirst.Id).Account__c).Name);
        Assert.areEqual('+919830000728 Family', account(result(noName.Id).Account__c).Name);
        Assert.areEqual('Failed', result(nothing.Id).Processing_Status__c, 'Email only: nothing to name the customer by');
    }

    @IsTest
    static void namesWithSymbolsInThemAreKept() {
        Staging_Customer__c initial = send(staged('731', 'K.', 'D\'Souza-Roy', null, '+919830000731'));
        Staging_Customer__c bengali = send(staged('732', '\u0986\u09B6\u09BE', '\u09B0\u09BE\u09AF\u09BC', null, '+919830000732'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('D\'Souza-Roy Family (K.)', account(result(initial.Id).Account__c).Name);
        Assert.areEqual(
            '\u09B0\u09BE\u09AF\u09BC Family (\u0986\u09B6\u09BE)', account(result(bengali.Id).Account__c).Name
        );
    }

    @IsTest
    static void accountNamedByASymbolIsCorrectedWhenTheCustomerIsSentAgain() {
        // How earlier runs left them
        Account withFirst = existingAccount('. Family (Smriti)', 'B2C', '+919830000741', null);
        Contact smriti = existingContact(withFirst.Id, 'Smriti', '.', '+919830000741', null);
        Account onlySymbol = existingAccount('. Family', 'B2C', '+919830000742', null);
        Contact unknown = existingContact(onlySymbol.Id, null, '.', '+919830000742', null);
        Account twoWords = existingAccount('. Family (Asha Rani)', 'B2C', '+919830000743', null);
        Contact asha = existingContact(twoWords.Id, 'Asha Rani', '.', '+919830000743', null);
        update as system new List<Contact>{
            new Contact(Id = smriti.Id, Shopify_Customer_Id__c = '741'),
            new Contact(Id = unknown.Id, Shopify_Customer_Id__c = '742'),
            new Contact(Id = asha.Id, Shopify_Customer_Id__c = '743')
        };

        Test.startTest();
        // Twice: a corrected name stays as it is.
        for (Integer i = 0; i < 2; i++) {
            send(staged('741', 'Smriti', '.', null, '+919830000741'));
            send(staged('742', null, '.', null, '+919830000742'));
            send(staged('743', 'Asha Rani', '.', null, '+919830000743'));
            process();
            Assert.areEqual('Smriti Family', account(withFirst.Id).Name);
            Assert.areEqual('+919830000742 Family', account(onlySymbol.Id).Name);
            Assert.areEqual('Rani Family (Asha)', account(twoWords.Id).Name);
        }
        Test.stopTest();
        Assert.areEqual(3, contacts().size());
    }

    @IsTest
    static void customerWithoutANameTakesInANamedContact() {
        existingContact(null, 'Kamala', 'Iyer', '+919830012345', null);
        Staging_Customer__c row = send(staged('709', null, null, null, '+919830012345'));

        Test.startTest();
        process();
        Test.stopTest();

        Assert.areEqual('Iyer Family (Kamala)', account(result(row.Id).Account__c).Name);
    }

    // =====================================================================
    // Batch and schedule
    // =====================================================================

    @IsTest
    static void batchProcessesWaitingRecords() {
        Staging_Customer__c waiting = send(staged('501', 'Meera', 'Das', 'meera@example.com', null));
        Staging_Customer__c alreadyDone = staged('502', 'Old', 'Record', 'old@example.com', null);
        alreadyDone.Processing_Status__c = 'Processed';
        send(alreadyDone);

        Test.startTest();
        Id jobId = ShopifyCustomerSyncBatch.run();
        Test.stopTest();

        Assert.isNotNull(jobId);
        Assert.areEqual('Processed', result(waiting.Id).Processing_Status__c);
        Assert.areEqual(1, contacts().size(), 'Only the record that was New is processed');
    }

    @IsTest
    static void scheduledRunStartsTheBatch() {
        Staging_Customer__c waiting = send(staged('503', 'Meera', 'Das', 'meera@example.com', null));

        Test.startTest();
        new ShopifyCustomerSyncBatch().execute((SchedulableContext) null);
        Test.stopTest();

        Assert.areEqual('Processed', result(waiting.Id).Processing_Status__c);
    }

    @IsTest
    static void scheduleEvery15MinutesCreatesFourJobs() {
        // The org may already have these jobs; the test's own transaction is never saved.
        for (CronTrigger scheduled : [
            SELECT Id FROM CronTrigger WHERE CronJobDetail.Name LIKE 'Shopify Customer Sync :%' WITH SYSTEM_MODE
        ]) {
            System.abortJob(scheduled.Id);
        }
        Test.startTest();
        ShopifyCustomerSyncBatch.scheduleEvery15Minutes();
        Test.stopTest();

        Assert.areEqual(4, [
            SELECT COUNT() FROM CronTrigger WHERE CronJobDetail.Name LIKE 'Shopify Customer Sync :%' WITH SYSTEM_MODE
        ]);
    }

    @IsTest
    static void ownerIsTheUserRunningTheJob() {
        Assert.areEqual(UserInfo.getUserId(), ShopifyCustomerSyncBatch.defaultOwnerId());
    }

    @IsTest
    static void shopifyIdForms() {
        Assert.areEqual('999', ShopifyCustomerSyncBatch.shopifyIdOf('gid://shopify/Customer/999'));
        Assert.areEqual('999', ShopifyCustomerSyncBatch.shopifyIdOf(' 999 '));
        Assert.isNull(ShopifyCustomerSyncBatch.shopifyIdOf(' '));
    }
}
