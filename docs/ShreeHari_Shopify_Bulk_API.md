# Shopify APIs: sending records as a list

Summary of the request and answer format of the Product, Customer and Order APIs. The full specification of each API is in its own document (`ShreeHari_Shopify_Product_REST_API.html`, `..._Customer_...`, `..._Order_...`). The field structure of a product, customer or order is not changed.

| | |
|---|---|
| Date | 2026-11-30 |
| Applies to | `POST /services/apexrest/shreehari/v1/products`, `/customers`, `/orders` |
| Does not apply to | `/abandoned-checkouts` (one event per call, unchanged) |
| State | In UAT since 2026-11-30 (123 automated tests; every sample file sent to the live endpoints). Not in production. |

---

## 1. The request format

The body is always a JSON array of records:

```json
[ { ... }, { ... }, { ... } ]
```

One record is sent as an array with one entry: `[ { ... } ]`.

## 2. Rules for a list

| Rule | Detail |
|---|---|
| Most records per call | 100. A call with more is rejected and nothing is saved. |
| Products: most rows per call | 9,900 products and variants together. A call with more is rejected and nothing is saved. Send fewer products per call. |
| Each record is on its own | A valid record is stored. A rejected record is reported with the reason. One rejected record does not stop the others. |
| Product and its variants | A product is stored with all of its variants, or not at all. |
| Order of the answer | The same order as sent. Each result has `index`, counted from 0. |
| Same record twice in one list | Both are stored, as two calls would be. |
| Size of the call | Salesforce accepts about 6 MB per call. |
| Field rules | Unchanged: required `id`, value sets, number, true/false and timestamp formats, field lengths. |

## 3. Answer for a list

| HTTP status | Meaning |
|---|---|
| `201` | Every record stored |
| `207` | Some stored, some rejected |
| `400` | None stored |
| `500` | None stored, and at least one could not be saved by Salesforce |

```json
{
  "success": false,
  "total": 3,
  "stored": 2,
  "failed": 1,
  "errorCode": "RECORDS_REJECTED",
  "message": "2 of 3 orders stored. 1 rejected: see results.",
  "results": [
    {
      "index": 0,
      "success": true,
      "stagingOrderId": "a0fh20000003Xz9AAE",
      "stagingOrderNumber": "SO-25",
      "shopifyOrderId": "6105283944449",
      "message": "Order received and stored as SO-25."
    },
    {
      "index": 1,
      "success": false,
      "shopifyOrderId": "6105283944450",
      "errorCode": "INVALID_VALUE",
      "message": "financial_status must be one of: authorized, expired, paid, partially_paid, partially_refunded, pending, refunded, unpaid, voided; but \"settled\" was sent.",
      "field": "financial_status",
      "httpStatus": 400
    },
    {
      "index": 2,
      "success": true,
      "stagingOrderId": "a0fh20000003XzAAAU",
      "stagingOrderNumber": "SO-26",
      "shopifyOrderId": "6105283944451",
      "message": "Order received and stored as SO-26."
    }
  ]
}
```

| Key | Present | Meaning |
|---|---|---|
| `success` | always | `true` only when every record was stored |
| `total`, `stored`, `failed` | always | Counts |
| `errorCode` | when `failed` > 0 | Always `RECORDS_REJECTED` |
| `results[].index` | always | Position in the list sent, from 0 |
| `results[].success` | always | Result of that record |
| `results[].staging…Id`, `staging…Number` | stored records | The staging record created |
| `results[].shopify…Id` | when the record had an `id` | The `id` sent |
| `results[].variantCount` | stored products | Number of variants stored |
| `results[].errorCode`, `message`, `field`, `httpStatus` | rejected records | Why that record was rejected; `field` names the property at fault |

Key names per API: `stagingOrderId`, `stagingOrderNumber`, `shopifyOrderId`; `stagingCustomerId`, `stagingCustomerNumber`, `shopifyCustomerId`; `stagingProductId`, `stagingProductNumber`, `shopifyProductId`.

**What the sender should do:** on `207`, `400` or `500`, read `results`, correct the records with `success: false` and send only those again. Records with `success: true` are already stored; sending them again creates a second staging record.

## 4. When the whole call is rejected

Nothing is saved. The answer is the usual error body `{ success, errorCode, message, httpStatus }`.

| Case | Status | errorCode |
|---|---|---|
| Body empty or not valid JSON | 400 | `INVALID_JSON` |
| List is empty | 400 | `INVALID_JSON` |
| More than 100 records | 400 | `TOO_MANY_RECORDS` |
| Products: more than 9,900 products and variants together | 400 | `TOO_MANY_RECORDS` |

## 5. Samples

Every sample file is a JSON array and can be sent as it is. Per object, in `docs/samples/order`, `docs/samples/customer`, `docs/samples/product`:

| File | Content | Expected answer |
|---|---|---|
| `…_Sample_Minimal.json` | One record with few properties | 201 |
| `…_Sample_Recommended.json` (order, product) | One record in the suggested form | 201 |
| `…_Sample_Full.json` | One record with every property | 201 |
| `…_Sample_Bulk.json` | Three records | 201 |
| `…_Sample_Bulk_With_Error.json` | Records of which one is invalid | 207 |

## 6. Logging

A list call with at least one rejected record writes one Integration Log record for the call, with Error Code `RECORDS_REJECTED`, the call's answer and the reason of each rejected record. A call where everything is stored writes no log.
