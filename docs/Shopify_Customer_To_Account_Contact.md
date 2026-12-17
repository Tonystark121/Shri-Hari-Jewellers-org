# Shopify Customer → Account and Contact

How a Shopify customer received by Salesforce becomes an Account and a Contact, scenario by scenario.

| | |
|---|---|
| Source | Staging Customer (`Staging_Customer__c`), filled by the customer API `POST /shreehari/v1/customers` |
| Result | Account + Contact |
| Processed by | Apex batch `ShopifyCustomerSyncBatch` |
| Last updated | 2026-12-09 |
| State | Built and validated against UAT with 29 automated tests. Not deployed. Not yet tested end to end in UAT. |

Related documents: [Product](Shopify_Product_To_Product2_PriceBook.md), [Order](Shopify_Order_To_Order_OrderItem.md).

**How to read the Status column:** *Built* means the rule is in the code and has an automated test. *Not handled* means nothing is done for that case today.

---

## 1. The process in short

1. Shopify sends a customer. Salesforce saves it as a Staging Customer record with Processing Status **New**. Every call creates a new staging record, so the staging object is a full history of what was sent.
2. A scheduled job picks up the records that are **New**, oldest first.
3. For each record the job looks for the customer in Salesforce, in this order:
   1. a Contact that already has this Shopify customer id;
   2. an Account whose phone or email matches;
   3. a Contact without an Account whose phone or email matches;
   4. no match: a new customer.
4. The record ends as **Processed** or **Failed**.
   - Processed: the Account and Contact are linked on the staging record.
   - Failed: **Processing Error** gives the reason. Nothing is created or changed for that customer.
5. To retry a Failed record, correct the cause and set Processing Status back to **New**. The next run picks it up.

Loading order agreed for the first load and for daily running: customers first, then products, then orders.

---

## 2. Decisions and assumptions

### 2.1 Decisions taken

| # | Decision | Date |
|---|---|---|
| A1 | A customer with no orders (`orders_count` 0) is created as Account + Contact, like any other. A rule to stop customers with zero orders may be added later; it is not built. | 2026-11-24 |
| A2 | An open Lead with the same phone or email is left as it is. The Account and Contact are still created. The Lead is not converted. | 2026-11-24 |
| A3 | New Accounts and Contacts are owned by the user the job runs as: the user who started or scheduled it. Owner and Created By are the same user. (Until 2026-12-09 the owner was ShreeHari Admin.) | 2026-12-09 |
| A4 | A customer with no phone and no email is not created. The record fails. | 2026-11-24 |
| A5 | The phone is saved exactly as Shopify sends it (for example `+919830012345`). For matching it is first normalized to a 10-digit number (section 3.1). | 2026-11-24, 2026-11-27 |
| A6 | Date of birth, anniversary date and preferred store are read from the customer's metafields. | 2026-11-24 |
| A7 | Of the customer's addresses, one is saved as Billing and one as Shipping. | 2026-11-24 |
| A8 | "Same person" uses the looser rule in section 4.2. | 2026-11-24 |
| A9 | When the Shopify customer id is already on a Contact, Shopify's name, email, phone and address replace the Contact's. | 2026-11-24 |
| A10 | When phone and email point to different Accounts, the record fails with a clear reason. No Account is picked automatically. | 2026-11-24 |
| A11 | A new family member is added to the family Account's name. | 2026-11-24 |
| A12 | Email Opt In always takes the latest value Shopify sent. | 2026-11-24 |
| A13 | The managed package `HIC_ShopifySync` is not used. | 2026-11-17 |
| A14 | The reason for a failure is written to Processing Error on the staging record. There is no separate note field and no Integration Log record. | 2026-11-24 |
| A16 | A customer with no first and no last name is named by the phone number. No other value is used as a name. | 2026-11-27 |
| A15 | A customer marked B2B is always a business customer (Business Type B2B). Without a company name, the customer's own name is used as the company. | 2026-11-27 |

### 2.2 Assumptions

These were not decided explicitly. They are how the process behaves today; each can be changed.

| # | Assumption |
|---|---|
| S1 | The Shopify customer id is stored on the Contact, not on the Account. One Shopify customer is one person; a family Account can hold several. |
| S2 | Shopify always sends `accepts_marketing`. If it is left out, the staging record holds "false" and Email Opt In is set to false. |
| S3 | Metafields arrive under `metafields.custom` with the keys `date_of_birth`, `anniversary_date` and `preferred_store`, and dates are in the form `YYYY-MM-DD`. Other keys are ignored. |
| S4 | Billing is the default address. Shipping is the first other address in `addresses`. With only one address, it is used for both. |
| S5 | Primary Store is a lookup to Store Location. A blank Primary Store is filled with the Store Location that has the preferred store's name (case and spacing aside); when there is none, it is created with that name and the next Store Code `SHOPIFY-0001`, `SHOPIFY-0002`, ... A Primary Store already set is never replaced, and no Store Location is created for it. Symbols alone or a Shopify reference (`gid://...`) are not a store name and are ignored. |
| S6 | Customers are processed one after another in the order they were received. The payload has no "last updated" time, so if Shopify sent two changes out of order, the older one would be applied last. |
| S7 | The first name, last name and email of the family's other members, the Account owner, Account Source and Business Type of an existing Account are never changed. |
| S8 | A blank value from Shopify never clears a value in Salesforce. Tags are the exception: they always mirror Shopify. |
| S9 | SMS Opt In and WhatsApp Opt In are not touched. `accepts_marketing` is treated as email consent only. |
| S10 | Marital Status is not set from the anniversary date. |
| S11 | No enquiry Case is raised when a Shopify customer matches an existing customer. |
| S12 | When a value is left out but the record is still Processed (cases C-10a, C-13 to C-16, C-22), nothing is written on the staging record. The result is visible on the Account and Contact only. |
| S13 | A scheduled job runs as the user who scheduled it, so that user owns the customers it creates. |

---

## 3. A new customer

A customer is new when no Contact has its Shopify customer id and its phone and email match nothing in Salesforce.

| ID | Scenario | What happens | Status |
|---|---|---|---|
| C-01 | New customer with phone or email | A new Account and a new Contact are created. The staging record is Processed. | Built |
| C-02 | No phone and no email | The record is Failed: "No phone and no email". Nothing is created. | Built |
| C-03 | No orders yet (`orders_count` 0) | Created like any other customer (decision A1). | Built |
| C-04 | An open Lead has the same phone or email | The Account and Contact are created. The Lead is not changed and not converted. | Built |
| C-05 | Ordinary customer (not B2B) | Account name is `<Surname> Family (<First name>)`, for example `Sharma Family (Ananya)`. Business Type is B2C. | Built |
| C-06 | B2B customer with a company name | Account name is the company name. Business Type is B2B. | Built |
| C-07 | Marked B2B but no company name | A business customer: Business Type is B2B and the Account name is the customer's own name, for example `Vikram Sen` (decision A15). | Built |
| C-08 | Only a first name | It is used as the Last Name. | Built |
| C-09 | No first or last name | The phone number, as sent, is the Last Name. The `name` value, the name on the address and the email are not used. | Built |
| C-09a | No first or last name and no phone (email only) | The record is Failed: "No first name, no last name and no phone". Nothing is created. | Built |
| C-09b | First name, last name or company name holds no letter and no digit (only spaces or symbols: `.`, `-`, `&`) | Treated as blank, so C-08, C-09 or C-09a applies: `Smriti` + `.` gives Contact `Smriti` and Account `Smriti Family`. An Account named `. Family (Smriti)` by an earlier run is corrected when the customer is sent again. | Built |
| C-10 | Phone is not written as a 10-digit number (for example `09830012345`, `+91 (0) 98300-12345`, `0091 98300 12345`) | Saved as sent. Normalized to 10 digits (section 3.1) and matched with existing customers on that number. | Built |
| C-10a | Phone cannot be normalized to 10 digits (a foreign number such as `+14155550123`, or two numbers in one field) | Saved as sent. Not used for matching; the customer is matched on email only. | Built |
| C-11 | Only one address | Used for both Billing and Shipping on the Account. | Built |
| C-12 | Two or more addresses | Default address → Billing. First other address → Shipping. Any further addresses stay on the staging record only. | Built |
| C-13 | The address state is not known to Salesforce | The address is saved without the state. The record is still Processed. | Built |
| C-14 | The address country is not known to Salesforce | The address is saved without state and country. The record is still Processed. | Built |
| C-15 | Date of birth or anniversary is not a valid date | That date is not saved. The record is still Processed. | Built |
| C-16 | Preferred store does not match a Store Location name | The Store Location is created and set as Primary Store. If the customer then fails, the new Store Location is undone too. | Built |
| C-17 | A value Salesforce refuses (for example an email that is not an email address) | The record is Failed with Salesforce's reason. Nothing is left half created. | Built |
| C-18 | Loyalty Record | Created automatically for the new Account by the existing Account automation, with zero balance. | Existing |

### 3.1 How a phone is normalized for matching

The phone saved on the Account and Contact is never changed. Only the copy used for matching is normalized:

1. Spaces, dashes, brackets, dots and any other character that is not a digit are removed.
2. Leading zeros are removed (`0` and `00`).
3. The country code `91` is removed, and a zero that follows it.
4. If exactly 10 digits remain, that number is used for matching.

| Sent by Shopify | Used for matching |
|---|---|
| `+919830012345` | `9830012345` |
| `09830012345` | `9830012345` |
| `+91 (0) 98300-12345` | `9830012345` |
| `0091 98300 12345` | `9830012345` |
| `+14155550123` | none (C-10a) |

---

## 4. A customer that already exists

### 4.1 The Shopify customer id is already on a Contact

This is the same person sent again, for example after a profile change in Shopify.

| ID | Scenario | What happens | Status |
|---|---|---|---|
| C-20 | Same customer sent again | No new records. The Contact's first name, last name, email, phone, address and tags are replaced with Shopify's values. | Built |
| C-21 | Account details | The Account's name (except C-28), phone, email and addresses are not overwritten. Only blank fields are filled. | Built |
| C-22 | New phone or email already belongs to a different Account | That value is not applied. The rest of the update goes through. The phone is compared in its normalized form. | Built |
| C-23 | Email consent changed | Email Opt In on the Account is set to the latest Shopify value, including a change from yes to no. | Built |
| C-24 | Date of birth, anniversary, preferred store | Filled only when blank in Salesforce. | Built |
| C-25 | The same customer is on several staging records in one run | They are applied in the order received. One Contact results, holding the newest values. | Built |
| C-26 | The id is sent as `gid://shopify/Customer/123` | Treated as `123`. Both forms are the same customer. | Built |
| C-27 | The Contact with this id has no Account | An Account is created for it and the Contact is placed under it. | Built |
| C-28 | The Account was named by a phone number and Shopify now sends the customer's name | The family Account takes the name: `+919830012345 Family` becomes `Mehta Family (Asha)`. A phone number inside a name is taken out: `Ghosh Family (Ankita, +91…)` becomes `Ghosh Family (Ankita)`. Any other Account name is left as it is. | Built |

### 4.2 No id match, but the phone or email matches an Account

Matching is the same as for Leads: the phone is compared with the Account's Phone and WhatsApp Number and with its Contacts' Phone and WhatsApp Number; the email is compared with the Account's Email and its Contacts' Email.

**Same person** means: the same full name, and neither the email nor the phone disagrees. A value that is blank on one side does not disagree. So a customer known at the store by phone only is still the same person when Shopify adds an email. A different email, or a different phone, means a different person.

| ID | Scenario | What happens | Status |
|---|---|---|---|
| C-30 | A Contact on the matched Account is the same person | That Contact gets the Shopify customer id and tags. Blank fields on the Contact and Account are filled. Nothing existing is overwritten. | Built |
| C-31 | No Contact on the Account is the same person (for example a family member sharing the phone) | A new Contact is created under that Account. | Built |
| C-32 | New family member on a family Account | The member is added to the Account name: `Sharma Family (Ananya)` becomes `Sharma Family (Ananya, Rohit)`. | Built |
| C-32a | New Contact without a first or last name | The Contact is created, named by the phone number. The Account name is not changed. Once Shopify sends the name, the person is added to it. | Built |
| C-33 | New person on a business Account, customer is B2B | The person is added to the Account name: `Agarwal Jewels & Rakesh Agarwal`. | Built |
| C-34 | B2C customer matches a B2B Account, or the reverse | A Contact is created under the Account. The Account name is not changed. | Built |
| C-35 | Phone matches one Account and email matches another, or one value is on two Accounts | The record is Failed. Processing Error names every matching Account with its record id. Nothing is created or changed. Staff merge or correct the Accounts, then set the record back to New. | Built |
| C-36 | The same-person Contact already has a different Shopify customer id | The id is replaced with the new one. | Built |
| C-37 | Email consent | Email Opt In on the Account is set to the latest Shopify value. | Built |
| C-38 | Owner of the new Contact | The Account's owner. If that user is inactive, the user running the job. | Built |

### 4.3 The phone or email matches a Contact that has no Account

| ID | Scenario | What happens | Status |
|---|---|---|---|
| C-40 | The Contact is the same person | An Account is created, the Contact is moved under it and gets the Shopify customer id. Blank fields are filled. | Built |
| C-41 | The Contact is a different person | An Account is created and named for both people. The existing Contact is moved under it and a new Contact is created for the Shopify customer. | Built |
| C-42 | Phone matches one such Contact and email matches another | The record is Failed, naming both Contacts. | Built |

---

## 5. Where each Shopify value goes

| Shopify value | Account | Contact |
|---|---|---|
| `id` | – | Shopify Customer Id |
| `first_name`, `last_name` | Account Name (new Accounts only) | First Name, Last Name |
| `email` | Email | Email |
| `phone` | Phone | Phone |
| `accepts_marketing` | Email Opt In | – |
| `b2b?`, `current_company` | Business Type, Account Name | – |
| `default_address` | Billing Address | Mailing Address |
| second address in `addresses` | Shipping Address | Other Address |
| `metafields.custom.date_of_birth` | Date of Birth | Birthdate |
| `metafields.custom.anniversary_date` | Anniversary Date | Anniversary Date |
| `metafields.custom.preferred_store` | Primary Store (Store Location of that name, created when missing) | – |
| `tags` | – | Shopify Tags (comma separated, first 255 characters) |
| – | Account Source = Shopify (new Accounts only) | Lead Source = Shopify (new Contacts only) |

**Not copied.** These stay readable on the Staging Customer record: `orders`, `last_order`, `orders_count`, `total_spent`, addresses beyond the second, `payment_methods`, `store_credit_account`, `has_account`, `has_avatar?`, `tax_exempt`, `company_available_locations`, `current_location`.

`orders` and `last_order` are a snapshot inside the customer payload and go out of date. The real orders arrive through the order process and appear as Orders under the Account.

---

## 6. Not handled today

| ID | Case | Note |
|---|---|---|
| C-50 | Customer deleted or anonymised in Shopify | The API has no such call. Nothing happens in Salesforce. |
| C-51 | Stopping customers with zero orders | Planned for later (decision A1). |
| C-52 | Converting a matching Lead | Not done here (decision A2). To be decided with orders. |
| C-53 | Two changes for one customer sent out of order | See assumption S6. Needs a "last updated" time in the payload to solve. |
| C-54 | Two records for the same new customer processed at the same moment | Cannot happen with one scheduled job; a second job is not started while one is running. |

---

## 7. Components

| Type | Name |
|---|---|
| Apex class | `ShopifyCustomerSyncBatch` (batch and schedulable) |
| Apex test | `ShopifyCustomerSyncBatchTest` (44 tests) |
| Contact fields | `Shopify_Customer_Id__c` (unique), `Shopify_Tags__c` |
| Staging Customer fields | `Account__c`, `Contact__c`, `Processed_At__c` |
| Layout | Staging Customer Layout: the three fields above added to the Processing section |

Existing code reused: customer matching and phone clean-up from `LeadTriggerHandler`; family and business Account naming from `LeadConversionTransactionService`.

**Running it**

- Once, by hand: `ShopifyCustomerSyncBatch.run();`
- Every 15 minutes: `ShopifyCustomerSyncBatch.scheduleEvery15Minutes();` (creates four scheduled jobs named "Shopify Customer Sync").

---

## 8. Change log

| Date | Change |
|---|---|
| 2026-11-24 | First version. Customer rules decided and built. |
| 2026-11-24 | Owner changed from the integration user to ShreeHari Admin (A3). Processing Note field removed; failure reasons go to Processing Error only (A14). |
| 2026-11-27 | A customer marked B2B without a company name is now a B2B customer named after the person (A15, C-07). The phone is normalized before matching (A5, C-10, C-10a, section 3.1). |
| 2026-11-27 | A customer without first and last name takes the phone number as Last Name; `name`, address name and email are no longer used (A16, C-09). Without a phone as well, the record fails (C-09a). |
| 2026-12-09 | Owner of new Accounts and Contacts changed from ShreeHari Admin to the user running the job (A3, S13, C-38). |
| 2026-12-17 | A phone number no longer stays in, or is added to, a family Account name once a real name is known (C-28, C-32a). Found in the UAT full run of 2026-12-16. A phone number typed as the first or last name is left out of the Account name too. Deployed to UAT on 2026-12-17. |
| 2026-12-17 | A name of only spaces or symbols is treated as blank (C-09b). |
