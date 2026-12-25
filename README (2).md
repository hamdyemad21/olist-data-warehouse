# Olist Data Warehouse - SQL Server

A data warehouse for the Olist Brazilian e-commerce dataset, built for the
Business Intelligence data warehouse project: a source area, a staging area,
a Star schema with `FactSales` and five dimensions, a Snowflake alternative,
ETL with SCD Types 0/1/2, incremental loading with replay safety, the five
OLAP operations, and **Track A - Sales trends**.

The SQL is written for SQL Server and SSMS. Everything is run manually
through the numbered scripts; no SSIS, Agent job or SSAS is required.

> **Status of the results.** The full run order was executed end to end on
> 25 December 2026 against SQL Server 2022 (16.0.1280.4) on the local instance
> `DESKTOP-M81MDT8\Dell`, in SSMS, database `OlistDW_Project`. Every script
> completed without error and every printed check returned PASS, SUCCESS or
> NO-OP. The numbers in section 12 are observed outputs from that run.

---

## 1. Repository layout

```
README.md                     this document
docs/architecture.png         source -> staging -> warehouse -> mart flow
docs/star_schema.png          the Star schema (dw)
docs/snowflake.png            the Snowflake alternative (sf)
docs/*.dot                    Graphviz sources of the three diagrams
sql/01_create_database.sql    database and the six schemas
sql/02_src_schema_and_import.sql  source tables, dataset record, CSV import
sql/03_etl_control_and_staging.sql  control tables and staging tables
sql/04_dw_schema_star.sql     dimensions, FactSales, keys, calendar
sql/05_sf_snowflake.sql       snowflake alternative and its refresh
sql/06_mart_views.sql         common reporting views
sql/07_batch_preparation.sql  builds the staged input of B1, B2, B3
sql/08_etl_load.sql           validation, dimensions, facts, checks, driver
sql/09_track_A.sql            Track A: FactDailySales, daily load, 2 views, X1 procedures
sql/10_test_evidence.sql      runs B1-B3, replay, checks, Track A queries, X1
sql/11_olap_examples.sql      roll-up, drill-down, slice, dice, pivot
```

Scripts 01-09 create objects only. Script 10 loads the warehouse and produces
the evidence. Script 11 demonstrates OLAP on the loaded warehouse.

## 2. Prerequisites

* SQL Server 2016 SP1 or later (the scripts use `CREATE OR ALTER`,
  `TRY_CONVERT`, `THROW`, filtered indexes).
* SSMS 18 or later.
* The eight Olist CSV files, in one folder that the SQL Server service
  account can read. Dataset: *Brazilian E-Commerce Public Dataset by Olist*
  (Kaggle). Files used: customers, orders, order items, products, sellers,
  category translation, payments, reviews. Geolocation is optional and not
  imported.
* No credentials are stored in this repository.

## 3. Architecture

![Source to mart flow](docs/architecture.png)

| Layer | Schema | What it holds |
| --- | --- | --- |
| Source | `src` | An unchanged copy of the CSV extract: every column as text, no keys, no constraints. Duplicates and bad rows survive here by design. |
| Staging | `stg` | The records of one batch, including changes and the LAB test records. Each row carries `BatchID`, `ChangeSeq`, `ReceivedAt`, `IsRejected` and `RejectReason`. |
| ETL | `etl` | Procedures, plus control tables: `BatchStatus`, `LoadLog`, `ProcessedChange`, `RejectLog`, `ChangeLog`, `BatchManifest`, `Watermark`. |
| Warehouse | `dw` | Dimensions, `FactSales`, `FactDailySales` (Track A), and the test-evidence table for X1. |
| Snowflake | `sf` | `DimCategory`, `DimProduct` and the `vwFactSales` view. |
| Data marts | `mart` | Reporting views built only from `dw` tables. |

The warehouse is a database: `OlistDW_Project` holds all six schemas. The
source area is an extract, not a live transaction system, so the difference
between OLTP (many small, current-state transactions) and OLAP (large,
historical, read-mostly queries) is visible here: `src` keeps current rows as
delivered, while `dw` keeps history (seller versions) and pre-joined keys for
reporting.

## 4. Dimensional model

![Star schema](docs/star_schema.png)

| Table | Grain - what one row is | Key | Notes |
| --- | --- | --- | --- |
| `dw.FactSales` | one item row of a delivered order | `SalesKey`; unique `(OrderID, OrderItemID)` | `Quantity` is 1 per item row. |
| `dw.DimDate` | one calendar date | `DateKey` = YYYYMMDD | 2016-01-01 .. 2019-12-31 covers purchase, delivery and review dates. |
| `dw.DimProduct` | one row per `ProductID` | `ProductKey` | Category code and English label are stored here. |
| `dw.DimCustomer` | one row per `customer_unique_id` | `CustomerKey` | `customer_id` is the order handle, never the person. |
| `dw.DimSeller` | one row per seller **version** | `SellerKey` | `(SellerID, ValidFrom, ValidTo)`, one current row per seller. |
| `dw.DimDeliveryLocation` | one row per normalized `(City, State)` | `DeliveryLocationKey` | The location recorded on that order. |
| `dw.FactDailySales` | one calendar date + one `IsTestData` value | `(DateKey, IsTestData)` | Track A summary. |

**Keys.** Every entity dimension has a warehouse-generated integer surrogate
key, and keeps the source business key beside it (`ProductID`, `SellerID`,
`BusinessCustomerID`, `OrderID`) for matching. `DateKey` is the integer
`YYYYMMDD`. `FactSales` has primary, foreign and unique constraints: FKs to
all five dimensions and a unique constraint on the source pair
`(OrderID, OrderItemID)`.

**Unknown members.** Key `0` exists in every dimension (`ProductID`,
`BusinessCustomerID`, `SellerID` = `'UNKNOWN'`; `City/State` = `'unknown'/'UN'`;
`DateKey 0` = 1900-01-01). A valid sale with a missing descriptive attribute
keeps its measures and points at key 0. An item with no identifiable parent
order, or without a valid price or freight, is rejected instead and reported
in `etl.RejectLog`.

**Measures and valid aggregation.**

| Measure | Calculation | Caution |
| --- | --- | --- |
| Sales | `SUM(ItemSalesAmount)` | Merchandise value in BRL, excludes freight, not profit. |
| Freight | `SUM(FreightAmount)` | The recorded charge, not the actual shipping cost. |
| Items | `SUM(Quantity)` | One per item row; `order_item_id` is a sequence. |
| Orders | `COUNT(DISTINCT OrderID)` | Never count fact rows as orders. |
| Customers / sellers | `COUNT(DISTINCT BusinessCustomerID / SellerID)` | `SellerKey` counts versions, not sellers. |
| Average order value | Sales / distinct delivered orders | Same population; never an average of averages. |
| Rates | Keep numerator and denominator, divide after aggregation | Guard zero denominators; state the coverage. |

## 5. Snowflake alternative

![Snowflake alternative](docs/snowflake.png)

`sf.DimCategory` holds one row per category; `sf.DimProduct` points at it with
`CategoryKey`; `sf.vwFactSales` exposes the same sales rows through those keys.

* **Key mapping:** `sf.DimProduct.ProductKey` **reuses** `dw.DimProduct.ProductKey`
  - same number, same product. The category is the only attribute that moves
  out, so the two models can be compared row for row without a mapping table.
* **Joins:** the star needs one join (fact to product) and reads the label
  from the product row. The snowflake needs two joins (fact to product to
  category). The shared dimensions (date, customer, seller, location) are the
  same objects in both.
* **Repeated attributes:** the star repeats the category code and label on
  every product row; the snowflake stores the label once per category.
* **Update steps:** a Type 1 label correction in the star updates one row per
  product (`UPDATE ... FROM DimProduct p JOIN <corrected categories>`). In the
  snowflake it updates a single category row, but the load must still keep
  `sf.DimProduct` in step with `dw.DimProduct`; `sf.usp_Refresh` does both in
  the same transaction as the star load.
* **No performance claim.** The project does not measure a difference, and a
  different schema does not automatically run faster.
* **Agreement check.** Section 11.6 of `sql/11_olap_examples.sql` runs the same
  category-sales query against both models and returns any category whose
  totals disagree; the query must return no rows.

## 6. Slowly changing dimensions

| Type | Attribute | Rule | What proves it |
| --- | --- | --- | --- |
| 0 | `DimSeller.OriginalSellerState` | Set on the first load, never changed. An incoming different value is written to `etl.ChangeLog` as `TYPE0_IGNORED` with `Applied = 0`. | Both versions of `LAB_SELLER_01` still carry `SP`. |
| 1 | `DimProduct.CategoryEnglish` | Overwritten in place: same `ProductKey`, no new fact, old sales show the corrected label. `sf.DimCategory` is corrected in the same transaction. | `Traning` becomes `Training` with no extra product row. |
| 2 | `DimSeller` City / State | The current row is expired (`ValidTo` = effective date, `IsCurrent = 0`) and a new row is inserted with a new `SellerKey`. | `LAB_SELLER_01` has an SP row and an RJ row, one current. |

Lookup uses `ValidFrom <= PurchaseTimestamp < ValidTo`: `ValidFrom` is
inclusive, `ValidTo` exclusive. A 2017 order keeps the SP version even when it
arrives in B3, and a February 2018 order uses the RJ version.
`ValidFrom`/`ValidTo` are business-effective dates; `LoadedAt` and
`LoadedBatchID` record when the row was loaded, so load time is never mixed
with effective time. Initial seller records start on 2017-01-01 (the teaching
baseline); a seller first seen in a later batch starts at its earliest
referenced purchase timestamp in that batch. A relocation dated at or before
the current version is refused and logged as `TYPE2_IGNORED`.

Olist does not publish a seller relocation history: the relocation is a LAB
test record, not a real business event.

## 7. Batch design

Half-open purchase-date ranges, start inclusive, next start exclusive:

| Batch | Window | Content |
| --- | --- | --- |
| B1 | 2017-01-01 .. 2017-12-31 | Initial load: 2017 orders with their items, customers, sellers, products, payments and reviews, plus the first LAB records. |
| B2 | 2018-01-01 .. 2018-06-30 | Incremental: H1-2018 orders, the Type 1 label correction, the Type 2 relocation, the ignored Type 0 attempt. |
| B3 | 2018-07-01 .. 2018-08-31 | Incremental: Jul-Aug 2018 orders, a late 2017 order, and a correction to an existing order. |

LAB test records (all with `IsTestData = 1`; business reports filter 0):

| Entity | B1 | B2 | B3 |
| --- | --- | --- | --- |
| Seller | `LAB_SELLER_01`, sao paulo / SP, original state SP, effective 2017-01-01 | moves to rio de janeiro / RJ effective 2018-01-01; incoming original state RJ is ignored | - |
| Product | `LAB_PRODUCT_01`, weight 1000 g, category `lab_training`, label `Traning` | adds `LAB_PRODUCT_02`, weight 2000 g; label corrected to `Training` | - |
| Customer | one person `LAB_CUSTOMER_01` with `LAB_CUST_01` | `LAB_CUST_02`, same person | `LAB_CUST_03`, same person; `LAB_CUST_01` re-sent as context |
| Order | `LAB_ORDER_01` 2017-06-10 10:00, price 100, freight 10, review 4 | `LAB_ORDER_02` 2018-02-10 10:00, price 200, freight 20, review 2, estimate +4 days | `LAB_ORDER_03` purchased 2017-11-10 10:00, price 300, freight 30, review 5; `LAB_ORDER_01` price 100 -> 110, payment 110 -> 120 |

Dates follow the brief: approval = purchase + 1 hour, carrier handover =
purchase + 1 day, delivery = purchase + 5 days, estimate = purchase + 6 days
(LAB_ORDER_02: +4 days), review creation and answer = delivery + 1 day. One
payment per order at price + freight.

## 8. Track A - Sales trends

### Table

`dw.FactDailySales`: grain = one calendar date + one `IsTestData` value,
primary key `(DateKey, IsTestData)`.

| Column | Meaning |
| --- | --- |
| `DateKey` | Purchase date, FK to `dw.DimDate`. |
| `IsTestData` | 0 business, 1 LAB - part of the grain, so LAB rows can never mix with business totals. |
| `SalesAmount`, `FreightAmount` | Summed from `FactSales` for that date. |
| `ItemCount` | `SUM(Quantity)`. |
| `DistinctOrderCount` | `COUNT(DISTINCT OrderID)` inside the date. An order has one purchase date, so summing this over disjoint dates counts each order once. |
| `LoadedAt`, `LoadedBatchID` | Audit. |

### Load step

`etl.usp_LoadFactDailySales` is called by `etl.usp_LoadBatch` right after the
fact load, inside the same transaction, so the summary cannot drift from the
facts.

* **Affected dates only.** The dates touched by the batch are the dates of
  facts inserted or corrected by it (`FactSales.LoadedBatchID = @BatchID`).
  Only those partitions are deleted and rebuilt from `FactSales`. A correction
  to an old date (B3's 2017-06-10) and a late arrival (2017-11-10) each refresh
  exactly one day, and no delta is ever added on top of an old total.
* **Zero-activity dates.** Every business date in the reporting period
  2017-01-01 .. 2018-08-31 with no sales gets a row of zeros, so a report can
  show a real zero instead of a missing day. LAB rows are created only where
  LAB activity exists: the test records are evidence, not a reporting period.

### Reporting views

* `mart.vwMonthlySales` - sales, freight, items, orders, average order value,
  previous month sales, change and change %.
* `mart.vwQuarterlySales` - quarterly totals with the same quarter of the
  previous year, change and change %.

Both roll up from `dw.FactDailySales` (business rows only), so daily, monthly
and quarterly numbers agree with each other.

### Business queries (script 10, section 10.8)

1. Which months have the highest sales, and which have the highest average
   order value (with a 100-order floor, so a tiny month cannot win on noise)?
2. How much did sales change between matching months in 2017 and 2018?
3. Are higher-sales periods associated with more orders or with larger
   orders? High-sales months are compared with the rest on average monthly
   order count and average order value.

### X1 update test (script 10, section 10.9)

X1 changes `LAB_ORDER_01` price from 110 to 120 and its payment to 130,
through the same staging path as a normal batch, and is registered in
`etl.BatchStatus` like any other batch.

Expected: the 2017-06-10 LAB daily total rises by 10.00 (110 -> 120) and the
daily order and item counts stay at 1. Replaying X1, including a forced
re-run of the load itself, must not add another 10. `etl.usp_CheckX1` records
a snapshot before and after each stage in `etl.TestSnapshot` and logs a
PASS/FAIL verdict in `etl.LoadLog`; the expected-versus-actual table is
printed separately from the B3 checks.

## 9. Run order

Run the scripts in this order in SSMS, connected to your instance
(for example `DESKTOP-M81MDT8\Dell`).

| Step | Script | What to expect |
| --- | --- | --- |
| 1 | `01_create_database.sql` | Creates `OlistDW_Project` and the six schemas. |
| 2 | `02_src_schema_and_import.sql` | Creates the eight `src` tables, imports the CSVs (set `@DataRoot`), prints row counts. |
| 3 | `03_etl_control_and_staging.sql` | Creates the control and staging tables and the three batch rows. |
| 4 | `04_dw_schema_star.sql` | Creates the dimensions and `FactSales`, fills the calendar, adds unknown members. |
| 5 | `05_sf_snowflake.sql` | Creates the snowflake tables, view and refresh procedure. |
| 6 | `06_mart_views.sql` | Creates the common reporting views. |
| 7 | `07_batch_preparation.sql` | Creates `etl.usp_PrepareBatch`. |
| 8 | `08_etl_load.sql` | Creates the load procedures and the reset procedure. |
| 9 | `09_track_A.sql` | Creates `dw.FactDailySales`, the daily load step, the two track views, and the X1 procedures. |
| 10 | `10_test_evidence.sql` | Loads B1, B2, B3, replays B3, prints every check, runs the track A queries and the X1 test. |
| 11 | `11_olap_examples.sql` | Roll-up, drill-down, slice, dice, pivot, star/snowflake comparison. |

Manual equivalent of step 10, if you prefer to run the batches one at a time:

```sql
EXEC etl.usp_PrepareBatch 'B1';  EXEC etl.usp_LoadBatch 'B1';
EXEC etl.usp_PrepareBatch 'B2';  EXEC etl.usp_LoadBatch 'B2';
EXEC etl.usp_PrepareBatch 'B3';  EXEC etl.usp_LoadBatch 'B3';
EXEC etl.usp_LoadBatch 'B3';                     -- replay: safe no-op
EXEC etl.usp_LoadBatch 'B3', @ReprocessSuccessful = 1;  -- forced re-run: also a no-op
```

To start again from an empty warehouse:

```sql
EXEC etl.usp_ResetAll;   -- empties warehouse, staging and logs, keeps the model
```

then repeat step 10. A batch that already succeeded is a logged no-op, so a
replay never duplicates rows.

## 10. Incremental loading and replay safety

* A batch is one transaction. Any failure rolls the whole batch back, records
  `FAILED` with the error text in `etl.BatchStatus`, and leaves the staged
  input untouched, so the batch can simply be run again.
* `etl.usp_LoadBatch` refuses to process a batch whose status is `SUCCESS`;
  the replay is a logged no-op. `@ReprocessSuccessful = 1` forces a real
  re-run and is used to prove that the load itself is idempotent, not only
  the guard.
* Staged rows carry `BatchID` and `ChangeSeq`. `etl.ProcessedChange` holds the
  applied `(BatchID, TableName, SourceKey, ChangeSeq)` combination, so a change
  can be identified across attempts.
* Facts match on `(OrderID, OrderItemID)`: a new pair is inserted, a changed
  amount is updated in place, an unchanged row is left alone.
* `etl.Watermark` holds the last successfully processed batch.
* A filter on purchase date alone cannot detect a correction to an older
  order, which is why the LAB change records and the X1 batch are explicit
  staged changes rather than date-based extracts.

## 11. Documented decisions and limitations

* **Delivered orders only.** `order_status = 'delivered'` defines the fact
  population; every other order stays in staging.
* **Rejected rows are kept, never deleted.** A row is rejected when a required
  key or amount is missing, when a timestamp cannot be read, or when it
  duplicates a business key. For duplicates the highest `ChangeSeq` wins (the
  latest change), and the reason distinguishes an exact duplicate from a
  conflicting one. Every dropped row is written to `etl.RejectLog`.
* **Delivery dates on the item row.** `DeliveryDateKey` and
  `EstimatedDeliveryDateKey` are order-level attributes carried on the item
  row (one delivery per order). They never break the item grain and let
  `DimDate` cover delivery dates without a second fact table.
* **Payments and reviews are staged, not warehoused.** The common warehouse
  does not need them in a fact; they serve the LAB payment reconciliation and
  are ready for tracks H and J. Loading them into `FactSales` would multiply
  amounts, which the brief forbids.
* **Text normalization.** City names are lowercased, trimmed and collapsed;
  state codes are uppercased. No explicit collation is used anywhere, so there
  is no collation-conflict risk on the target server. Accent variants of one
  city would create two members; Olist spells city names consistently, so this
  does not occur in the dataset.
* **`src` has no constraints** because it is the unchanged extract.
* **Not included:** the other track extensions (B-J), SSIS/Agent/SSAS
  packages, and a dashboard. All three are optional in the brief.

## 12. Results and test evidence

### 12.1 LAB results (observed on the 25 December 2026 run)

`sql/10_test_evidence.sql` prints this comparison and a PASS/FAIL column for
each stage. Every stage returned PASS:

| Stage | Fact rows | Sales (BRL) | Freight (BRL) | Seller versions |
| --- | --- | --- | --- | --- |
| B1 | 1 | 100.00 | 10.00 | 1 |
| B2 | 2 | 300.00 | 30.00 | 2 |
| B3 | 3 | 610.00 | 60.00 | 2 |
| B3 replay | 3 | 610.00 | 60.00 | 2 |
| B3 forced re-run | 3 | 610.00 | 60.00 | 2 |

Other values observed on the same run:

| Check | Expected |
| --- | --- |
| LAB sales by purchase-time seller state after B3 | SP = 410.00, RJ = 200.00 |
| LAB payment total after B3 (latest payment per order) | 670.00 |
| Current seller rows per `SellerID` | exactly 1 |
| Overlapping seller periods | none |
| Product rows for category `lab_training` | 2, one per product, label `Training` |
| Fact rows with a duplicate `(OrderID, OrderItemID)` | none |
| Orphan dimension references | 0 |
| X1 daily 2017-06-10 LAB row | 120.00 sales, 1 item, 1 order, +10.00 vs before |
| X1 replay and forced re-run | still 120.00 - no further increase |
| LAB payment total after X1 | 680.00 |

### 12.2 Reconciliation checks

* `src` delivered items in the project window vs real facts stored per batch,
  with the rejected-item count printed beside it so any difference is
  explained rather than ignored (section 10.7).
* Source `price` and `freight_value` totals for the same delivered population
  vs `dw.FactSales` totals.
* `dw.FactDailySales` vs `dw.FactSales` for every date and every `IsTestData`
  value: sales, items and distinct orders must match exactly, and every fact
  date must have a daily row (sections 10.9).
* Unknown-member usage per batch, logged in `etl.LoadLog`.

### 12.2.1 Source reconciliation on the observed run

The warehouse was loaded with the eight Olist CSV files and reconciled against
them independently:

| Measure | Source CSV (delivered orders, 2017-01-01 to 2018-08-31) | dw.FactSales (IsTestData = 0) |
| --- | --- | --- |
| Item rows | 109,880 | 109,880 |
| Sales (BRL) | 13,181,027.13 | 13,181,027.13 |
| Freight (BRL) | 2,192,092.88 | 2,192,092.88 |

Sales by purchase year from the warehouse: 2017 = 5,965,290.21 over 49,556
items, 2018 = 7,212,812.12 over 60,324 items. The small difference between the
year split and the total is the handful of items purchased in 2016 whose
delivered orders fall inside the project window, which the warehouse dates by
purchase date.

### 12.3 How to re-capture the evidence

To reproduce or re-capture the evidence after a reset:

1. In SSMS, set **Query > Results To > Results to File** (Ctrl+Shift+F) and
   run each script into `docs/evidence/NN_<script>.txt`.
2. For the key grids (LAB expected vs actual, the SCD rows, the X1 evidence,
   the reconciliation counts) also save a screenshot into `docs/evidence/`.
3. Export the run log and batch status:
   `SELECT * FROM etl.BatchStatus ORDER BY BatchID;` and
   `SELECT * FROM etl.LoadLog ORDER BY LogID;` - these are the proof of what
   ran, in what order, and with which counts.
4. If any check prints FAIL or WARNING, fix the cause, run
   `EXEC etl.usp_ResetAll;`, then re-run step 10 from the top. Do not edit the
   output files.
5. Put the captured files in the repository and reference them from this
   section, replacing the word *expected* with the observed values.

### 12.4 What the demo shows

1. `EXEC etl.usp_ResetAll;` then script 10: B1, B2, B3 in order, with the
   LAB comparison after each batch.
2. The seller version rows for `LAB_SELLER_01` and the change log, showing
   Type 0 ignored, Type 1 applied, Type 2 versioned.
3. The B3 replay: identical counts and totals.
4. The X1 test and its replay: the daily total moves once by 10.00 and stays.
5. Script 11: the five OLAP operations and the star/snowflake agreement check.

## 13. Data source and attribution

Dataset: *Brazilian E-Commerce Public Dataset by Olist*, licensed
CC BY-NC-SA 4.0. Link to the original dataset instead of committing the CSV
files. Credit Olist in any report built on it. The LAB records in this project
are fictional test data and must never be presented as business findings.
