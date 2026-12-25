/* =====================================================================
   Olist Data Warehouse Project - Script 10
   Test evidence: full load B1 -> B2 -> B3, the LAB expected results,
   the SCD checks, the replay, the no-orphan / no-duplicate checks, the
   three track A business queries, and the track A X1 change test.

   Run this script once on an empty warehouse. To start again:
       EXEC etl.usp_ResetAll;
   then run this script from the top.
   ===================================================================== */

USE OlistDW_Project;
GO

/* Optional clean start - uncomment when you want to rerun everything.
EXEC etl.usp_ResetAll;
*/
GO

/* Table that collects the LAB result after each batch, to compare with
   the brief's expected results at the end. */
IF OBJECT_ID('tempdb..#LabActual') IS NOT NULL DROP TABLE #LabActual;
CREATE TABLE #LabActual
(
    Stage          VARCHAR(10)   NOT NULL,
    FactRows       INT           NOT NULL,
    SalesAmount    DECIMAL(18,2) NOT NULL,
    FreightAmount  DECIMAL(18,2) NOT NULL,
    SellerVersions INT           NOT NULL
);

/* =====================================================================
   10.1 BATCH B1 - initial load
   ===================================================================== */
PRINT '=== B1: initial load ===';
EXEC etl.usp_PrepareBatch @BatchID = 'B1';
EXEC etl.usp_LoadBatch    @BatchID = 'B1';

INSERT INTO #LabActual (Stage, FactRows, SalesAmount, FreightAmount, SellerVersions)
SELECT 'B1', COUNT(*), ISNULL(SUM(ItemSalesAmount), 0), ISNULL(SUM(FreightAmount), 0),
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01')
FROM dw.FactSales WHERE IsTestData = 1;

SELECT 'After B1' AS Stage,
       (SELECT COUNT(*) FROM dw.FactSales WHERE IsTestData = 1) AS LabFacts,
       (SELECT SUM(ItemSalesAmount) FROM dw.FactSales WHERE IsTestData = 1) AS LabSales,
       (SELECT SUM(FreightAmount) FROM dw.FactSales WHERE IsTestData = 1) AS LabFreight,
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01') AS LabSellerVersions;
GO

/* =====================================================================
   10.2 BATCH B2 - incremental, Type 1 label, Type 2 relocation, Type 0 attempt
   ===================================================================== */
PRINT '=== B2: incremental load with the SCD changes ===';
EXEC etl.usp_PrepareBatch @BatchID = 'B2';
EXEC etl.usp_LoadBatch    @BatchID = 'B2';

INSERT INTO #LabActual (Stage, FactRows, SalesAmount, FreightAmount, SellerVersions)
SELECT 'B2', COUNT(*), ISNULL(SUM(ItemSalesAmount), 0), ISNULL(SUM(FreightAmount), 0),
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01')
FROM dw.FactSales WHERE IsTestData = 1;

/* The seller now has two versions, and the old one still holds the old state */
SELECT SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent
FROM dw.DimSeller
WHERE SellerID = 'LAB_SELLER_01'
ORDER BY ValidFrom;
GO

/* Type 1: both LAB products carry the corrected label, and no ProductKey was added */
SELECT p.ProductKey, p.ProductID, p.CategoryCode, p.CategoryEnglish, p.ProductWeightG
FROM dw.DimProduct AS p
WHERE p.CategoryCode = 'lab_training'
ORDER BY p.ProductKey;
GO

/* What the SCD rules did, including the ignored Type 0 attempt */
SELECT ChangeID, BatchID, TableName, SourceKey, ChangeType, AttributeName, OldValue, NewValue, EffectiveFrom, Applied
FROM etl.ChangeLog
ORDER BY ChangeID;
GO

/* =====================================================================
   10.3 BATCH B3 - late-arriving order and a correction to an old order
   ===================================================================== */
PRINT '=== B3: incremental load with a late order and a correction ===';
EXEC etl.usp_PrepareBatch @BatchID = 'B3';
EXEC etl.usp_LoadBatch    @BatchID = 'B3';

INSERT INTO #LabActual (Stage, FactRows, SalesAmount, FreightAmount, SellerVersions)
SELECT 'B3', COUNT(*), ISNULL(SUM(ItemSalesAmount), 0), ISNULL(SUM(FreightAmount), 0),
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01')
FROM dw.FactSales WHERE IsTestData = 1;

/* LAB facts after B3, with the seller version each one uses */
SELECT f.OrderID, f.OrderItemID, s.SellerKey, s.State AS SellerStateAtPurchase,
       s.OriginalSellerState, f.ItemSalesAmount, f.FreightAmount, f.LoadedBatchID, f.UpdatedAt
FROM dw.FactSales AS f
JOIN dw.DimSeller AS s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 1
ORDER BY f.OrderID;
GO

/* Sales by purchase-time seller state: expected SP = 410, RJ = 200 */
SELECT s.State AS SellerStateAtPurchase,
       COUNT(*) AS LabFacts,
       SUM(f.ItemSalesAmount) AS LabSales,
       SUM(f.FreightAmount)   AS LabFreight
FROM dw.FactSales AS f
JOIN dw.DimSeller AS s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 1
GROUP BY s.State;
GO

/* The three LAB payments, latest change per order: expected 670 */
SELECT SUM(v.PaymentValue) AS LabPaymentTotal, COUNT(*) AS LabPaymentRows
FROM (SELECT TRY_CONVERT(DECIMAL(18,2), p.PaymentValue) AS PaymentValue,
             ROW_NUMBER() OVER (PARTITION BY p.OrderID, p.PaymentSequential ORDER BY p.ChangeSeq DESC) AS rn
      FROM stg.Payments AS p
      WHERE p.IsTestData = 1 AND p.IsRejected = 0) AS v
WHERE v.rn = 1;
GO

/* =====================================================================
   10.4 REPLAY B3 - must be a safe no-op
   ===================================================================== */
PRINT '=== B3 replay: same counts, same totals, no extra seller version ===';
EXEC etl.usp_LoadBatch @BatchID = 'B3';

INSERT INTO #LabActual (Stage, FactRows, SalesAmount, FreightAmount, SellerVersions)
SELECT 'B3 replay', COUNT(*), ISNULL(SUM(ItemSalesAmount), 0), ISNULL(SUM(FreightAmount), 0),
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01')
FROM dw.FactSales WHERE IsTestData = 1;

/* Also force a real re-run of the whole batch (not just the guard) to prove
   that the load itself is idempotent, not only the guard. */
PRINT '=== B3 forced re-run: the load itself must not duplicate anything ===';
EXEC etl.usp_LoadBatch @BatchID = 'B3', @ReprocessSuccessful = 1;

INSERT INTO #LabActual (Stage, FactRows, SalesAmount, FreightAmount, SellerVersions)
SELECT 'B3 forced', COUNT(*), ISNULL(SUM(ItemSalesAmount), 0), ISNULL(SUM(FreightAmount), 0),
       (SELECT COUNT(*) FROM dw.DimSeller WHERE SellerID = 'LAB_SELLER_01')
FROM dw.FactSales WHERE IsTestData = 1;
GO

/* =====================================================================
   10.5 LAB expected versus actual
   ===================================================================== */
SELECT e.Stage,
       e.ExpectedFacts, a.FactRows       AS ActualFacts,
       e.ExpectedSales, a.SalesAmount    AS ActualSales,
       e.ExpectedFreight, a.FreightAmount AS ActualFreight,
       e.ExpectedSellerVersions, a.SellerVersions AS ActualSellerVersions,
       CASE WHEN e.ExpectedFacts = a.FactRows
                 AND e.ExpectedSales = a.SalesAmount
                 AND e.ExpectedFreight = a.FreightAmount
                 AND e.ExpectedSellerVersions = a.SellerVersions
            THEN 'PASS' ELSE 'FAIL' END AS Result
FROM (VALUES
        ('B1',          1, CAST(100.00 AS DECIMAL(18,2)), CAST(10.00 AS DECIMAL(18,2)), 1),
        ('B2',          2, CAST(300.00 AS DECIMAL(18,2)), CAST(30.00 AS DECIMAL(18,2)), 2),
        ('B3',          3, CAST(610.00 AS DECIMAL(18,2)), CAST(60.00 AS DECIMAL(18,2)), 2),
        ('B3 replay',   3, CAST(610.00 AS DECIMAL(18,2)), CAST(60.00 AS DECIMAL(18,2)), 2),
        ('B3 forced',   3, CAST(610.00 AS DECIMAL(18,2)), CAST(60.00 AS DECIMAL(18,2)), 2)
     ) AS e (Stage, ExpectedFacts, ExpectedSales, ExpectedFreight, ExpectedSellerVersions)
JOIN #LabActual AS a ON a.Stage = e.Stage
ORDER BY CASE e.Stage WHEN 'B1' THEN 1 WHEN 'B2' THEN 2 WHEN 'B3' THEN 3 WHEN 'B3 replay' THEN 4 ELSE 5 END;
GO

/* =====================================================================
   10.6 SCD checks
   ===================================================================== */
/* Exactly one current row per seller: must return no rows */
SELECT SellerID, COUNT(*) AS CurrentRows
FROM dw.DimSeller
WHERE IsCurrent = 1
GROUP BY SellerID
HAVING COUNT(*) > 1;
GO

/* No overlapping effective periods for the same seller: must return no rows */
SELECT a.SellerID, a.SellerKey AS KeyA, b.SellerKey AS KeyB, a.ValidFrom, a.ValidTo, b.ValidFrom, b.ValidTo
FROM dw.DimSeller AS a
JOIN dw.DimSeller AS b
  ON b.SellerID = a.SellerID
 AND b.SellerKey > a.SellerKey
 AND a.ValidFrom < b.ValidTo
 AND b.ValidFrom < a.ValidTo;
GO

/* Type 0: OriginalSellerState is still SP on every version of the seller */
SELECT SellerID, COUNT(*) AS Versions,
       COUNT(DISTINCT OriginalSellerState) AS DistinctOriginalStates,
       MIN(OriginalSellerState) AS OriginalState
FROM dw.DimSeller
WHERE SellerID = 'LAB_SELLER_01'
GROUP BY SellerID;
GO

/* Type 1: one product key per product, label corrected, no extra rows */
SELECT COUNT(*) AS LabProducts, COUNT(DISTINCT ProductID) AS DistinctProductIDs,
       MIN(CategoryEnglish) AS Label, MAX(CategoryEnglish) AS Label2
FROM dw.DimProduct
WHERE CategoryCode = 'lab_training';
GO

/* The old fact kept its SellerKey after the relocation */
SELECT f.OrderID, f.SellerKey, s.State AS SellerStateAtPurchase, f.ItemSalesAmount
FROM dw.FactSales AS f
JOIN dw.DimSeller AS s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 1 AND s.SellerID = 'LAB_SELLER_01'
ORDER BY f.OrderID;
GO

/* =====================================================================
   10.7 No-orphan, no-duplicate and reconciliation checks
   ===================================================================== */
/* Orphan dimension references: must return 0 */
SELECT
    (SELECT COUNT(*) FROM dw.FactSales f WHERE NOT EXISTS (SELECT 1 FROM dw.DimProduct  d WHERE d.ProductKey  = f.ProductKey))  AS OrphanProduct,
    (SELECT COUNT(*) FROM dw.FactSales f WHERE NOT EXISTS (SELECT 1 FROM dw.DimCustomer d WHERE d.CustomerKey = f.CustomerKey)) AS OrphanCustomer,
    (SELECT COUNT(*) FROM dw.FactSales f WHERE NOT EXISTS (SELECT 1 FROM dw.DimSeller   d WHERE d.SellerKey   = f.SellerKey))   AS OrphanSeller,
    (SELECT COUNT(*) FROM dw.FactSales f WHERE NOT EXISTS (SELECT 1 FROM dw.DimDate     d WHERE d.DateKey     = f.PurchaseDateKey)) AS OrphanDate,
    (SELECT COUNT(*) FROM dw.FactSales f WHERE NOT EXISTS (SELECT 1 FROM dw.DimDeliveryLocation d WHERE d.DeliveryLocationKey = f.DeliveryLocationKey)) AS OrphanLocation;
GO

/* Duplicate source pairs: must return no rows */
SELECT OrderID, OrderItemID, COUNT(*) AS Rows
FROM dw.FactSales
GROUP BY OrderID, OrderItemID
HAVING COUNT(*) > 1;
GO

/* Source to warehouse reconciliation for the same delivered population */
SELECT (SELECT COUNT(*)
        FROM src.OrderItems AS i
        JOIN src.Orders AS o ON o.order_id = i.order_id
        WHERE o.order_status = 'delivered'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= '2017-01-01T00:00:00'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  '2018-09-01T00:00:00') AS SourceDeliveredItems,
       (SELECT COUNT(*) FROM dw.FactSales WHERE IsTestData = 0)                                   AS WarehouseRealFacts,
       (SELECT COUNT(*) FROM etl.RejectLog WHERE TableName = 'stg.OrderItems')                     AS RejectedItems,
       (SELECT COUNT(*) FROM dw.FactSales WHERE IsTestData = 1)                                   AS LabFacts;
GO

/* Amount reconciliation: source price / freight against the warehouse */
SELECT (SELECT SUM(TRY_CONVERT(DECIMAL(18,2), i.price))
        FROM src.OrderItems AS i
        JOIN src.Orders AS o ON o.order_id = i.order_id
        WHERE o.order_status = 'delivered'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= '2017-01-01T00:00:00'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  '2018-09-01T00:00:00') AS SourceSales,
       (SELECT SUM(ItemSalesAmount) FROM dw.FactSales WHERE IsTestData = 0)                        AS WarehouseSales,
       (SELECT SUM(TRY_CONVERT(DECIMAL(18,2), i.freight_value))
        FROM src.OrderItems AS i
        JOIN src.Orders AS o ON o.order_id = i.order_id
        WHERE o.order_status = 'delivered'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= '2017-01-01T00:00:00'
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  '2018-09-01T00:00:00') AS SourceFreight,
       (SELECT SUM(FreightAmount) FROM dw.FactSales WHERE IsTestData = 0)                         AS WarehouseFreight;
GO

/* Load history for the whole demonstration */
SELECT BatchID, AttemptNo, Status, StartedAt, EndedAt, ErrorText
FROM etl.BatchStatus
ORDER BY BatchID;
GO

SELECT BatchID, StepName, TableName, RowsRead, RowsInserted, RowsUpdated, RowsRejected, Status, Message
FROM etl.LoadLog
ORDER BY LogID;
GO

/* Batch manifest: what each batch contained */
SELECT BatchID, TableName, Operation, COUNT(*) AS Changes,
       MIN(ChangeSeq) AS FirstChangeSeq, MAX(ChangeSeq) AS LastChangeSeq
FROM etl.BatchManifest
GROUP BY BatchID, TableName, Operation
ORDER BY BatchID, TableName, Operation;
GO

/* LAB manifest rows - the synthetic records, listed for the report */
SELECT BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note
FROM etl.BatchManifest
WHERE Note LIKE 'LAB%'
ORDER BY BatchID, ManifestID;
GO


/* ---------------------------------------------------------------------
   10.8 Track A - three business queries

   Q1  Which months have the highest sales and average order value?
   Q2  How much did sales change between matching months in 2017 and 2018?
   Q3  Are higher-sales periods mainly associated with more orders, or with
       larger orders?

   All three read mart.vwMonthlySales (business data only, IsTestData = 0).
   --------------------------------------------------------------------- */
PRINT '=== 10.8 Track A Q1: months with the highest sales ===';
SELECT TOP (10) [Year], [Month], MonthStartDate, SalesAmount, OrderCount, AvgOrderValue
FROM mart.vwMonthlySales
WHERE OrderCount > 0
ORDER BY SalesAmount DESC;
GO

PRINT '=== Track A Q1b: months with the highest average order value (at least 100 orders) ===';
SELECT TOP (10) [Year], [Month], MonthStartDate, AvgOrderValue, OrderCount, SalesAmount
FROM mart.vwMonthlySales
WHERE OrderCount >= 100
ORDER BY AvgOrderValue DESC;
GO

PRINT '=== Track A Q2: matching months, 2017 versus 2018 ===';
SELECT a.[Month]                              AS [Month],
       a.SalesAmount                          AS Sales2017,
       b.SalesAmount                          AS Sales2018,
       b.SalesAmount - a.SalesAmount          AS SalesChange,
       CAST((b.SalesAmount - a.SalesAmount) * 100.0 / NULLIF(a.SalesAmount, 0) AS DECIMAL(18,2)) AS SalesChangePct,
       a.OrderCount                           AS Orders2017,
       b.OrderCount                           AS Orders2018
FROM (SELECT [Month], SalesAmount, OrderCount FROM mart.vwMonthlySales WHERE [Year] = 2017) AS a
JOIN (SELECT [Month], SalesAmount, OrderCount FROM mart.vwMonthlySales WHERE [Year] = 2018) AS b
     ON b.[Month] = a.[Month]
ORDER BY a.[Month];
GO

PRINT '=== Track A Q3: more orders or larger orders? ===';
WITH MonthSales AS
(
    SELECT [Year], [Month], SalesAmount, OrderCount, AvgOrderValue
    FROM mart.vwMonthlySales
    WHERE OrderCount > 0
),
MedianSales AS
(
    SELECT DISTINCT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY SalesAmount) OVER () AS MedianSalesAmount
    FROM MonthSales
)
SELECT CASE WHEN m.SalesAmount >= d.MedianSalesAmount THEN 'High-sales months' ELSE 'Lower-sales months' END AS MonthGroup,
       COUNT(*)                                                             AS Months,
       CAST(AVG(m.SalesAmount) AS DECIMAL(18,2))                            AS AvgMonthlySales,
       CAST(AVG(CAST(m.OrderCount AS DECIMAL(18,2))) AS DECIMAL(18,2))      AS AvgMonthlyOrders,
       CAST(AVG(m.AvgOrderValue) AS DECIMAL(18,2))                          AS AvgOrderValue
FROM MonthSales AS m
CROSS JOIN MedianSales AS d
GROUP BY CASE WHEN m.SalesAmount >= d.MedianSalesAmount THEN 'High-sales months' ELSE 'Lower-sales months' END
ORDER BY AvgMonthlySales DESC;
GO


/* ---------------------------------------------------------------------
   10.9 Track A - run the X1 change test

   Run this after B1, B2 and B3. It stages the change, loads it through the
   normal batch path, checks the daily summary, then replays twice.
   --------------------------------------------------------------------- */
PRINT '=== X1: track A update test (price 110 -> 120, payment 130) ===';
EXEC etl.usp_PrepareX1;
EXEC etl.usp_LoadBatch @BatchID = 'X1';
EXEC etl.usp_CheckX1   @Stage = 'AFTER';
GO

PRINT '=== X1 replay: the guard must make it a no-op ===';
EXEC etl.usp_LoadBatch @BatchID = 'X1';
EXEC etl.usp_CheckX1   @Stage = 'AFTER_REPLAY';
GO

PRINT '=== X1 forced re-run: the load itself must not add the 10 twice ===';
EXEC etl.usp_LoadBatch @BatchID = 'X1', @ReprocessSuccessful = 1;
EXEC etl.usp_CheckX1   @Stage = 'AFTER_FORCED';
GO

/* X1 evidence: before, after, and both replays */
SELECT s.Stage,
       s.SalesAmount                    AS DailySales,
       s.ItemCount                      AS DailyItems,
       s.DistinctOrderCount             AS DailyOrders,
       s.SalesAmount - b.SalesAmount    AS IncreaseVsBefore,
       CASE WHEN s.Stage = 'BEFORE' THEN 'baseline'
            WHEN s.SalesAmount = b.SalesAmount + 10.00
             AND s.ItemCount = b.ItemCount
             AND s.DistinctOrderCount = b.DistinctOrderCount THEN 'PASS'
            ELSE 'FAIL' END             AS Verdict,
       s.CapturedAt
FROM etl.TestSnapshot AS s
LEFT JOIN (SELECT SalesAmount, ItemCount, DistinctOrderCount
           FROM etl.TestSnapshot
           WHERE TestID = 'X1' AND Stage = 'BEFORE') AS b ON 1 = 1
WHERE s.TestID = 'X1'
ORDER BY s.SnapshotID;
GO

/* X1 expected versus actual, kept separate from the B3 checks */
SELECT e.Stage,
       e.ExpectedSales, a.SalesAmount         AS ActualSales,
       e.ExpectedItems, a.ItemCount           AS ActualItems,
       e.ExpectedOrders, a.DistinctOrderCount AS ActualOrders,
       CASE WHEN e.ExpectedSales = a.SalesAmount
                 AND e.ExpectedItems = a.ItemCount
                 AND e.ExpectedOrders = a.DistinctOrderCount
            THEN 'PASS' ELSE 'FAIL' END       AS Result
FROM (VALUES ('AFTER',         CAST(120.00 AS DECIMAL(18,2)), 1, 1),
             ('AFTER_REPLAY',  CAST(120.00 AS DECIMAL(18,2)), 1, 1),
             ('AFTER_FORCED',  CAST(120.00 AS DECIMAL(18,2)), 1, 1)
     ) AS e (Stage, ExpectedSales, ExpectedItems, ExpectedOrders)
JOIN etl.TestSnapshot AS a ON a.TestID = 'X1' AND a.Stage = e.Stage
ORDER BY a.SnapshotID;
GO

/* The corrected fact, and the LAB payment total (670 + 10 = 680) */
SELECT OrderID, OrderItemID, ItemSalesAmount, FreightAmount, LoadedBatchID, UpdatedAt
FROM dw.FactSales
WHERE OrderID = 'LAB_ORDER_01';
GO

SELECT SUM(v.PaymentValue) AS LabPaymentTotal, COUNT(*) AS LabPaymentRows
FROM (SELECT TRY_CONVERT(DECIMAL(18,2), p.PaymentValue) AS PaymentValue,
             ROW_NUMBER() OVER (PARTITION BY p.OrderID, p.PaymentSequential ORDER BY p.ChangeSeq DESC) AS rn
      FROM stg.Payments AS p
      WHERE p.IsTestData = 1 AND p.IsRejected = 0) AS v
WHERE v.rn = 1;
GO

/* The summary agrees with the detailed fact for every date: must return no rows */
SELECT d.DateKey, d.IsTestData, d.SalesAmount AS DailySales, f.SalesAmount AS FactSales,
       d.ItemCount AS DailyItems, f.ItemCount AS FactItems,
       d.DistinctOrderCount AS DailyOrders, f.DistinctOrderCount AS FactOrders
FROM dw.FactDailySales AS d
JOIN (SELECT PurchaseDateKey, IsTestData,
             SUM(ItemSalesAmount) AS SalesAmount, SUM(Quantity) AS ItemCount,
             COUNT(DISTINCT OrderID) AS DistinctOrderCount
      FROM dw.FactSales
      GROUP BY PurchaseDateKey, IsTestData) AS f
  ON f.PurchaseDateKey = d.DateKey AND f.IsTestData = d.IsTestData
WHERE d.SalesAmount <> f.SalesAmount
   OR d.ItemCount <> f.ItemCount
   OR d.DistinctOrderCount <> f.DistinctOrderCount;
GO

/* Every fact date must have a daily row (no missing partition) */
SELECT f.PurchaseDateKey, f.IsTestData
FROM (SELECT DISTINCT PurchaseDateKey, IsTestData FROM dw.FactSales) AS f
WHERE NOT EXISTS (SELECT 1 FROM dw.FactDailySales AS d
                  WHERE d.DateKey = f.PurchaseDateKey AND d.IsTestData = f.IsTestData);
GO

PRINT 'Script 10 done: common evidence (B1-B3), track A queries and the X1 test. Copy the output into the report.';
GO
