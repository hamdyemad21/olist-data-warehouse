/* =====================================================================
   Olist Data Warehouse Project - Script 09
   TRACK A - Sales trends (objects only)

   Extra warehouse object : dw.FactDailySales
                            grain = one calendar date + one IsTestData value
   Load step              : etl.usp_LoadFactDailySales, called by
                            etl.usp_LoadBatch after the facts, so the summary
                            is always part of the same load process.
   Reporting views        : mart.vwMonthlySales, mart.vwQuarterlySales
   Change test            : X1 - staged by etl.usp_PrepareX1 and checked by
                            etl.usp_CheckX1; executed in script 10, section 10.9.

   This script only creates objects, so it runs before the first load.
   Business queries for the track are in script 10 (section 10.8).

   Why a daily summary: a manager needs daily, monthly and quarterly numbers
   that always agree. Monthly and quarterly totals are rolled up from the
   daily rows, and a daily row is recomputed from FactSales whenever a fact
   of that date is inserted or corrected - never by adding a delta on top of
   the old total.

   Correct aggregation rules used here
     ItemCount          = SUM(Quantity)
     DistinctOrderCount = COUNT(DISTINCT OrderID) inside one date. An order
                          has exactly one purchase timestamp, so summing this
                          column over disjoint dates counts each order once;
                          it must never be summed over overlapping ranges.
     Average order value = SalesAmount / DistinctOrderCount, recomputed from
                          the totals, never an average of daily averages.
   ===================================================================== */

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   9.1 Daily sales summary
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dw.FactDailySales', N'U') IS NULL
CREATE TABLE dw.FactDailySales
(
    DateKey            INT           NOT NULL,
    IsTestData         BIT           NOT NULL,
    SalesAmount        DECIMAL(18,2) NOT NULL,
    FreightAmount      DECIMAL(18,2) NOT NULL,
    ItemCount          INT           NOT NULL,
    DistinctOrderCount INT           NOT NULL,
    LoadedAt           DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_FactDailySales_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID      VARCHAR(10)   NULL,
    CONSTRAINT PK_dw_FactDailySales PRIMARY KEY (DateKey, IsTestData),
    CONSTRAINT CK_dw_FactDailySales_Counts CHECK (ItemCount >= 0 AND DistinctOrderCount >= 0),
    CONSTRAINT CK_dw_FactDailySales_Amounts CHECK (SalesAmount >= 0 AND FreightAmount >= 0),
    CONSTRAINT FK_dw_FactDailySales_DimDate FOREIGN KEY (DateKey) REFERENCES dw.DimDate (DateKey)
);
GO

/* ---------------------------------------------------------------------
   9.2 Snapshot table used by the X1 test to record before and after
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'etl.TestSnapshot', N'U') IS NULL
CREATE TABLE etl.TestSnapshot
(
    SnapshotID         INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_TestSnapshot PRIMARY KEY,
    TestID             VARCHAR(20)   NOT NULL,
    Stage              VARCHAR(20)   NOT NULL,   -- BEFORE / AFTER / AFTER_REPLAY / AFTER_FORCED
    DateKey            INT           NULL,
    IsTestData         BIT           NULL,
    SalesAmount        DECIMAL(18,2) NULL,
    ItemCount          INT           NULL,
    DistinctOrderCount INT           NULL,
    CapturedAt         DATETIME2(0)  NOT NULL CONSTRAINT DF_etl_TestSnapshot_CapturedAt DEFAULT SYSDATETIME(),
    Note               NVARCHAR(200) NULL
);
GO

/* ---------------------------------------------------------------------
   9.3 Register the X1 change test as a batch, so it uses the same
   validation, fact load, logging and replay machinery as B1-B3.
   --------------------------------------------------------------------- */
MERGE etl.BatchStatus AS tgt
USING (VALUES ('X1', N'Track A change test X1 - LAB_ORDER_01 price 110 -> 120, payment 130', 'PENDING'))
       AS src (BatchID, BatchName, Status)
   ON tgt.BatchID = src.BatchID
WHEN MATCHED THEN UPDATE SET BatchName = src.BatchName
WHEN NOT MATCHED BY TARGET THEN INSERT (BatchID, BatchName, Status)
                               VALUES (src.BatchID, src.BatchName, src.Status);
GO

/* ---------------------------------------------------------------------
   9.4 Load step: recompute the affected daily partitions

   Affected = every date that has a fact inserted or corrected by this
   batch (FactSales.LoadedBatchID = @BatchID). Those partitions are deleted
   and rebuilt from FactSales; nothing else is touched, so a correction to
   an old date or a late-arriving order updates exactly one day.

   Zero-activity dates: the declared reporting period is
   2017-01-01 .. 2018-08-31 (the order population of the project). Business
   dates in that period with no sales get a row of zeros, so a report can
   show a real zero instead of a missing day. LAB (IsTestData = 1) rows are
   created only where LAB activity exists: the test records are evidence,
   not a reporting period.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_LoadFactDailySales
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AttemptNo INT = ISNULL((SELECT AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID), 0);
    DECLARE @ReportingStart DATE = CAST('2017-01-01' AS DATE);
    DECLARE @ReportingEnd   DATE = CAST('2018-08-31' AS DATE);
    DECLARE @Deleted INT = 0, @Inserted INT = 0, @ZeroDays INT = 0;

    /* Dates touched by this batch */
    IF OBJECT_ID('tempdb..#affectedDate') IS NOT NULL DROP TABLE #affectedDate;
    SELECT DISTINCT f.PurchaseDateKey AS DateKey, f.IsTestData
    INTO #affectedDate
    FROM dw.FactSales AS f
    WHERE f.LoadedBatchID = @BatchID;

    /* Replace the affected partitions */
    DELETE d
    FROM dw.FactDailySales AS d
    JOIN #affectedDate AS a ON a.DateKey = d.DateKey AND a.IsTestData = d.IsTestData;
    SET @Deleted = @@ROWCOUNT;

    INSERT INTO dw.FactDailySales (DateKey, IsTestData, SalesAmount, FreightAmount,
                                   ItemCount, DistinctOrderCount, LoadedAt, LoadedBatchID)
    SELECT f.PurchaseDateKey,
           f.IsTestData,
           SUM(f.ItemSalesAmount),
           SUM(f.FreightAmount),
           SUM(f.Quantity),
           COUNT(DISTINCT f.OrderID),
           SYSDATETIME(),
           @BatchID
    FROM dw.FactSales AS f
    JOIN #affectedDate AS a ON a.DateKey = f.PurchaseDateKey AND a.IsTestData = f.IsTestData
    GROUP BY f.PurchaseDateKey, f.IsTestData;
    SET @Inserted = @@ROWCOUNT;

    /* Zero-activity business dates in the reporting period */
    INSERT INTO dw.FactDailySales (DateKey, IsTestData, SalesAmount, FreightAmount,
                                   ItemCount, DistinctOrderCount, LoadedAt, LoadedBatchID)
    SELECT d.DateKey, CAST(0 AS BIT), 0, 0, 0, 0, SYSDATETIME(), @BatchID
    FROM dw.DimDate AS d
    WHERE d.DateValue BETWEEN @ReportingStart AND @ReportingEnd
      AND NOT EXISTS (SELECT 1 FROM dw.FactDailySales AS x
                      WHERE x.DateKey = d.DateKey AND x.IsTestData = 0);
    SET @ZeroDays = @@ROWCOUNT;

    IF @RunID IS NOT NULL
        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsInserted, RowsUpdated, Status, Message)
        VALUES (@BatchID, @RunID, @AttemptNo, N'04b_TRACK_A_DAILY', N'dw.FactDailySales', @Inserted, @Deleted, 'OK',
                CONCAT('Daily summary: ', @Deleted, ' affected partition rows replaced, ', @Inserted,
                       ' rebuilt, ', @ZeroDays, ' zero-activity dates added'));
END
GO

/* ---------------------------------------------------------------------
   9.5 Reporting views
   Monthly and quarterly numbers are rolled up from dw.FactDailySales, so
   every level of the report agrees with the daily detail.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW mart.vwMonthlySales
AS
WITH Monthly AS
(
    SELECT d.[Year]                 AS [Year],
           d.[Month]                AS [Month],
           d.MonthStartDate         AS MonthStartDate,
           SUM(f.SalesAmount)       AS SalesAmount,
           SUM(f.FreightAmount)     AS FreightAmount,
           SUM(f.ItemCount)         AS ItemCount,
           SUM(f.DistinctOrderCount) AS OrderCount
    FROM dw.FactDailySales AS f
    JOIN dw.DimDate        AS d ON d.DateKey = f.DateKey
    WHERE f.IsTestData = 0
    GROUP BY d.[Year], d.[Month], d.MonthStartDate
)
SELECT [Year],
       [Month],
       MonthStartDate,
       SalesAmount,
       FreightAmount,
       ItemCount,
       OrderCount,
       CAST(SalesAmount / NULLIF(OrderCount, 0) AS DECIMAL(18,2)) AS AvgOrderValue,
       LAG(SalesAmount) OVER (ORDER BY MonthStartDate)            AS PreviousMonthSales,
       SalesAmount - LAG(SalesAmount) OVER (ORDER BY MonthStartDate) AS SalesChange,
       CAST((SalesAmount - LAG(SalesAmount) OVER (ORDER BY MonthStartDate)) * 100.0
            / NULLIF(LAG(SalesAmount) OVER (ORDER BY MonthStartDate), 0) AS DECIMAL(18,2)) AS SalesChangePct
FROM Monthly;
GO

CREATE OR ALTER VIEW mart.vwQuarterlySales
AS
WITH Quarterly AS
(
    SELECT d.[Year]                  AS [Year],
           d.[Quarter]               AS [Quarter],
           MIN(d.MonthStartDate)     AS FirstMonthStart,
           SUM(f.SalesAmount)        AS SalesAmount,
           SUM(f.FreightAmount)      AS FreightAmount,
           SUM(f.ItemCount)          AS ItemCount,
           SUM(f.DistinctOrderCount) AS OrderCount
    FROM dw.FactDailySales AS f
    JOIN dw.DimDate        AS d ON d.DateKey = f.DateKey
    WHERE f.IsTestData = 0
    GROUP BY d.[Year], d.[Quarter]
)
SELECT y.[Year],
       y.[Quarter],
       y.FirstMonthStart,
       y.SalesAmount,
       y.FreightAmount,
       y.ItemCount,
       y.OrderCount,
       CAST(y.SalesAmount / NULLIF(y.OrderCount, 0) AS DECIMAL(18,2)) AS AvgOrderValue,
       p.SalesAmount                                                  AS SameQuarterPreviousYearSales,
       y.SalesAmount - p.SalesAmount                                  AS SalesChange,
       CAST((y.SalesAmount - p.SalesAmount) * 100.0 / NULLIF(p.SalesAmount, 0) AS DECIMAL(18,2)) AS SalesChangePct
FROM Quarterly AS y
LEFT JOIN Quarterly AS p
       ON p.[Quarter] = y.[Quarter]
      AND p.[Year]    = y.[Year] - 1;
GO

PRINT 'Script 09: dw.FactDailySales, the daily load step and the two track A views created.';
GO

/* ---------------------------------------------------------------------
   9.6 X1 - the change test procedures

   The brief's X1 change: LAB_ORDER_01 price 110 -> 120 and payment
   130, sent through the same staging path as a normal batch.
   Expected: the 2017-06-10 LAB daily total rises by 10.00 and the daily
   order and item counts do not change. Replaying X1 must not add more.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_PrepareX1
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DELETE FROM stg.Orders    WHERE BatchID = 'X1';
    DELETE FROM stg.OrderItems WHERE BatchID = 'X1';
    DELETE FROM stg.Customers WHERE BatchID = 'X1';
    DELETE FROM stg.Payments  WHERE BatchID = 'X1';
    DELETE FROM etl.BatchManifest WHERE BatchID = 'X1';
    DELETE FROM etl.RejectLog     WHERE BatchID = 'X1';
    DELETE FROM etl.TestSnapshot  WHERE TestID = 'X1';

    BEGIN TRY
        BEGIN TRANSACTION;

        /* Context: the order and its customer travel with the change */
        INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                   CustomerCity, CustomerState, IsTestData)
        VALUES ('X1', 'LAB_CUST_01', 'LAB_CUSTOMER_01', '01001', N'sao paulo', N'SP', 1);

        INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                OrderEstimatedDeliveryDate, IsTestData)
        VALUES ('X1', 'LAB_ORDER_01', 'LAB_CUST_01', 'delivered',
                '2017-06-10T10:00:00', '2017-06-10T11:00:00', '2017-06-11T10:00:00',
                '2017-06-15T10:00:00', '2017-06-16T10:00:00', 1);

        /* The change itself: price 110 -> 120 */
        INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                    ShippingLimitDate, Price, FreightValue, IsTestData)
        VALUES ('X1', 'LAB_ORDER_01', '1', 'LAB_PRODUCT_01', 'LAB_SELLER_01',
                '2017-06-13T10:00:00', '120', '10', 1);

        /* and payment 120 -> 130 */
        INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                  PaymentInstallments, PaymentValue, IsTestData)
        VALUES ('X1', 'LAB_ORDER_01', '1', 'credit_card', '1', '130', 1);

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT 'X1', 'stg.Orders', o.OrderID, 'update', o.ChangeSeq, NULL, 'X1 context record'
        FROM stg.Orders o WHERE o.BatchID = 'X1';

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT 'X1', 'stg.OrderItems', CONCAT(i.OrderID, '|', i.OrderItemID), 'update', i.ChangeSeq, NULL, 'X1 price 110 -> 120'
        FROM stg.OrderItems i WHERE i.BatchID = 'X1';

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT 'X1', 'stg.Payments', CONCAT(p.OrderID, '|', p.PaymentSequential), 'update', p.ChangeSeq, NULL, 'X1 payment 120 -> 130'
        FROM stg.Payments p WHERE p.BatchID = 'X1';

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT 'X1', 'stg.Customers', c.CustomerID, 'update', c.ChangeSeq, NULL, 'X1 context record'
        FROM stg.Customers c WHERE c.BatchID = 'X1';

        /* Before the change: the daily summary of the affected date */
        INSERT INTO etl.TestSnapshot (TestID, Stage, DateKey, IsTestData, SalesAmount, ItemCount, DistinctOrderCount, Note)
        SELECT 'X1', 'BEFORE', f.DateKey, f.IsTestData, f.SalesAmount, f.ItemCount, f.DistinctOrderCount,
               N'2017-06-10 LAB daily summary before the X1 change'
        FROM dw.FactDailySales AS f
        WHERE f.DateKey = 20170610 AND f.IsTestData = 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT 'X1 staged' AS Stage, COUNT(*) AS StagedRows FROM stg.OrderItems WHERE BatchID = 'X1'
    UNION ALL SELECT 'X1 manifest rows', COUNT(*) FROM etl.BatchManifest WHERE BatchID = 'X1'
    UNION ALL SELECT 'snapshot BEFORE', COUNT(*) FROM etl.TestSnapshot WHERE TestID = 'X1' AND Stage = 'BEFORE';
END
GO

/* Records the state of the affected daily row after a run and compares it
   with the X1 expectation. Stage is BEFORE / AFTER / AFTER_REPLAY / AFTER_FORCED. */
CREATE OR ALTER PROCEDURE etl.usp_CheckX1
    @Stage VARCHAR(20) = 'AFTER'
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @RunID UNIQUEIDENTIFIER, @AttemptNo INT, @Status VARCHAR(20);
    SELECT @RunID = LastRunID, @AttemptNo = AttemptNo, @Status = Status
    FROM etl.BatchStatus WHERE BatchID = 'X1';

    DECLARE @AfterSales DECIMAL(18,2), @AfterItems INT, @AfterOrders INT;
    DECLARE @BeforeSales DECIMAL(18,2), @BeforeItems INT, @BeforeOrders INT;
    DECLARE @Verdict VARCHAR(10);

    DELETE FROM etl.TestSnapshot WHERE TestID = 'X1' AND Stage = @Stage;

    INSERT INTO etl.TestSnapshot (TestID, Stage, DateKey, IsTestData, SalesAmount, ItemCount, DistinctOrderCount, Note)
    SELECT 'X1', @Stage, f.DateKey, f.IsTestData, f.SalesAmount, f.ItemCount, f.DistinctOrderCount,
           CONCAT('2017-06-10 LAB daily summary at stage ', @Stage)
    FROM dw.FactDailySales AS f
    WHERE f.DateKey = 20170610 AND f.IsTestData = 1;

    SELECT @AfterSales = SalesAmount, @AfterItems = ItemCount, @AfterOrders = DistinctOrderCount
    FROM etl.TestSnapshot WHERE TestID = 'X1' AND Stage = @Stage;

    SELECT @BeforeSales = SalesAmount, @BeforeItems = ItemCount, @BeforeOrders = DistinctOrderCount
    FROM etl.TestSnapshot WHERE TestID = 'X1' AND Stage = 'BEFORE';

    SET @Verdict = CASE
        WHEN @Stage = 'AFTER'
             AND @AfterSales = 120.00 AND @AfterItems = 1 AND @AfterOrders = 1
             AND @AfterSales - ISNULL(@BeforeSales, 0) = 10.00
             AND @AfterItems = @BeforeItems AND @AfterOrders = @BeforeOrders
        THEN 'PASS'
        WHEN @Stage IN ('AFTER_REPLAY', 'AFTER_FORCED')
             AND @AfterSales = ISNULL(@BeforeSales, 0) + 10.00
             AND @AfterItems = @BeforeItems AND @AfterOrders = @BeforeOrders
        THEN 'PASS'
        ELSE 'FAIL' END;

    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, Status, Message)
    VALUES ('X1', ISNULL(@RunID, NEWID()), ISNULL(@AttemptNo, 0), N'X1_CHECK', N'dw.FactDailySales',
            CASE WHEN @Verdict = 'PASS' THEN 'OK' ELSE 'WARNING' END,
            CONCAT('X1 ', @Stage, ': daily 2017-06-10 sales ', @AfterSales, ' (expected 120.00), items ', @AfterItems,
                   ' (expected 1), orders ', @AfterOrders, ' (expected 1), before ', @BeforeSales,
                   ' -> change ', @AfterSales - ISNULL(@BeforeSales, 0), ' (expected 10.00): ', @Verdict));

    SELECT @Stage AS Stage, @BeforeSales AS BeforeSales, @AfterSales AS AfterSales,
           @AfterSales - ISNULL(@BeforeSales, 0) AS SalesIncrease,
           @AfterItems AS ItemCount, @AfterOrders AS OrderCount, @Verdict AS Verdict;
END
GO

PRINT 'Script 09 done: track A objects, views and the X1 procedures are in place.';
GO
