/* =====================================================================
   Olist Data Warehouse Project - Script 08  (part 1 of 3)
   ETL procedures.

     etl.usp_ValidateBatch   step 2: types, duplicates, required fields
     etl.usp_LoadDimensions  step 3: dimensions, SCD 0/1/2
     etl.usp_LoadFacts       steps 4-5: key resolution and fact load
     etl.usp_CheckBatch      step 6: reconciliation and counts
     etl.usp_LoadBatch       the driver: transaction, logging, retry

   Run one batch at a time, in order: B1, B2, B3.
   A batch that already succeeded is a safe no-op; pass
   @ReprocessSuccessful = 1 only when you want to prove idempotency.
   ===================================================================== */

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   STEP 2 - Validate and transform
   Rejected rows stay in staging with a reason; they are copied to
   etl.RejectLog. Nothing is deleted, so the same input can be inspected
   after the run.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_ValidateBatch
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AttemptNo INT = (SELECT AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID);

    /* The reject audit is re-derived from staging on every attempt, so a
       retried batch does not accumulate the same reject twice. */
    DELETE FROM etl.RejectLog WHERE BatchID = @BatchID;

    /* Orders ---------------------------------------------------------- */
    UPDATE stg.Orders
    SET IsRejected = 1, RejectReason = N'Missing OrderID'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (OrderID IS NULL OR LTRIM(RTRIM(OrderID)) = N'');

    UPDATE stg.Orders
    SET IsRejected = 1, RejectReason = N'Unparseable order_purchase_timestamp'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND TRY_CONVERT(DATETIME2(0), OrderPurchaseTimestamp) IS NULL;

    /* Duplicate OrderID. Documented rule: the highest ChangeSeq wins (the
       latest change). An identical repeat is logged as an exact duplicate,
       a repeat with different values as a conflicting duplicate, so the
       decision is visible in etl.RejectLog. */
    ;WITH dup AS
    (
        SELECT ChangeSeq, OrderID,
               ROW_NUMBER() OVER (PARTITION BY OrderID ORDER BY ChangeSeq DESC) AS rn
        FROM stg.Orders
        WHERE BatchID = @BatchID AND IsRejected = 0
    )
    UPDATE o
    SET IsRejected = 1,
        RejectReason = CASE WHEN EXISTS (SELECT 1
                                         FROM dup AS k
                                         JOIN stg.Orders AS ko ON ko.ChangeSeq = k.ChangeSeq
                                         WHERE k.OrderID = o.OrderID AND k.rn = 1
                                           AND ISNULL(ko.OrderStatus, N'') = ISNULL(o.OrderStatus, N'')
                                           AND ISNULL(ko.OrderPurchaseTimestamp, N'') = ISNULL(o.OrderPurchaseTimestamp, N''))
                            THEN N'Exact duplicate OrderID (identical values) - kept the highest ChangeSeq'
                            ELSE N'Conflicting duplicate OrderID - kept the highest ChangeSeq' END
    FROM stg.Orders AS o
    JOIN dup AS d ON d.ChangeSeq = o.ChangeSeq
    WHERE o.BatchID = @BatchID AND d.rn > 1;

    /* Order items ----------------------------------------------------- */
    UPDATE stg.OrderItems
    SET IsRejected = 1, RejectReason = N'Missing OrderID or OrderItemID'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (OrderID IS NULL OR LTRIM(RTRIM(OrderID)) = N''
           OR TRY_CONVERT(INT, OrderItemID) IS NULL);

    UPDATE stg.OrderItems
    SET IsRejected = 1, RejectReason = N'Missing or invalid price'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (TRY_CONVERT(DECIMAL(18,2), Price) IS NULL OR TRY_CONVERT(DECIMAL(18,2), Price) < 0);

    UPDATE stg.OrderItems
    SET IsRejected = 1, RejectReason = N'Missing or invalid freight_value'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (TRY_CONVERT(DECIMAL(18,2), FreightValue) IS NULL OR TRY_CONVERT(DECIMAL(18,2), FreightValue) < 0);

    UPDATE i
    SET IsRejected = 1, RejectReason = N'No identifiable parent order in this batch'
    FROM stg.OrderItems AS i
    WHERE i.BatchID = @BatchID AND i.IsRejected = 0
      AND NOT EXISTS (SELECT 1 FROM stg.Orders AS o
                      WHERE o.BatchID = @BatchID AND o.OrderID = i.OrderID AND o.IsRejected = 0);

    ;WITH dup AS
    (
        SELECT ChangeSeq, OrderID, OrderItemID,
               ROW_NUMBER() OVER (PARTITION BY OrderID, OrderItemID ORDER BY ChangeSeq DESC) AS rn
        FROM stg.OrderItems
        WHERE BatchID = @BatchID AND IsRejected = 0
    )
    UPDATE i
    SET IsRejected = 1,
        RejectReason = CASE WHEN EXISTS (SELECT 1
                                         FROM dup AS k
                                         JOIN stg.OrderItems AS ki ON ki.ChangeSeq = k.ChangeSeq
                                         WHERE k.OrderID = i.OrderID AND k.OrderItemID = i.OrderItemID AND k.rn = 1
                                           AND ISNULL(ki.Price, N'') = ISNULL(i.Price, N'')
                                           AND ISNULL(ki.FreightValue, N'') = ISNULL(i.FreightValue, N''))
                            THEN N'Exact duplicate (OrderID, OrderItemID) - kept the highest ChangeSeq'
                            ELSE N'Conflicting duplicate (OrderID, OrderItemID) - kept the highest ChangeSeq' END
    FROM stg.OrderItems AS i
    JOIN dup AS d ON d.ChangeSeq = i.ChangeSeq
    WHERE i.BatchID = @BatchID AND d.rn > 1;

    /* Products -------------------------------------------------------- */
    UPDATE stg.Products
    SET IsRejected = 1, RejectReason = N'Missing ProductID'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (ProductID IS NULL OR LTRIM(RTRIM(ProductID)) = N'');

    ;WITH dup AS
    (
        SELECT ChangeSeq,
               ROW_NUMBER() OVER (PARTITION BY ProductID ORDER BY ChangeSeq DESC) AS rn
        FROM stg.Products
        WHERE BatchID = @BatchID AND IsRejected = 0
    )
    UPDATE p
    SET IsRejected = 1, RejectReason = N'Duplicate ProductID - kept the highest ChangeSeq'
    FROM stg.Products AS p
    JOIN dup AS d ON d.ChangeSeq = p.ChangeSeq
    WHERE p.BatchID = @BatchID AND d.rn > 1;

    /* Customers ------------------------------------------------------- */
    UPDATE stg.Customers
    SET IsRejected = 1, RejectReason = N'Missing customer_id or customer_unique_id'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (CustomerID IS NULL OR LTRIM(RTRIM(CustomerID)) = N''
           OR CustomerUniqueID IS NULL OR LTRIM(RTRIM(CustomerUniqueID)) = N'');

    ;WITH dup AS
    (
        SELECT ChangeSeq,
               ROW_NUMBER() OVER (PARTITION BY CustomerID ORDER BY ChangeSeq DESC) AS rn
        FROM stg.Customers
        WHERE BatchID = @BatchID AND IsRejected = 0
    )
    UPDATE c
    SET IsRejected = 1, RejectReason = N'Duplicate customer_id - kept the highest ChangeSeq'
    FROM stg.Customers AS c
    JOIN dup AS d ON d.ChangeSeq = c.ChangeSeq
    WHERE c.BatchID = @BatchID AND d.rn > 1;

    /* Sellers --------------------------------------------------------- */
    UPDATE stg.Sellers
    SET IsRejected = 1, RejectReason = N'Missing SellerID'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (SellerID IS NULL OR LTRIM(RTRIM(SellerID)) = N'');

    ;WITH dup AS
    (
        SELECT ChangeSeq,
               ROW_NUMBER() OVER (PARTITION BY SellerID ORDER BY ChangeSeq DESC) AS rn
        FROM stg.Sellers
        WHERE BatchID = @BatchID AND IsRejected = 0
    )
    UPDATE s
    SET IsRejected = 1, RejectReason = N'Duplicate SellerID - kept the highest ChangeSeq'
    FROM stg.Sellers AS s
    JOIN dup AS d ON d.ChangeSeq = s.ChangeSeq
    WHERE s.BatchID = @BatchID AND d.rn > 1;

    /* Category translation -------------------------------------------- */
    UPDATE stg.CategoryTranslation
    SET IsRejected = 1, RejectReason = N'Missing category code'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (CategoryCode IS NULL OR LTRIM(RTRIM(CategoryCode)) = N'');

    /* Payments and reviews (used for reconciliation and by track facts) */
    UPDATE stg.Payments
    SET IsRejected = 1, RejectReason = N'Missing OrderID or invalid payment_value'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (OrderID IS NULL OR TRY_CONVERT(DECIMAL(18,2), PaymentValue) IS NULL);

    UPDATE stg.Reviews
    SET IsRejected = 1, RejectReason = N'Missing review_id / order_id or score outside 1-5'
    WHERE BatchID = @BatchID AND IsRejected = 0
      AND (ReviewID IS NULL OR OrderID IS NULL
           OR TRY_CONVERT(INT, ReviewScore) IS NULL
           OR TRY_CONVERT(INT, ReviewScore) NOT BETWEEN 1 AND 5);

    /* Copy every rejected row to the audit table ---------------------- */
    INSERT INTO etl.RejectLog (BatchID, TableName, SourceKey, Reason, RawRow, RunID)
    SELECT @BatchID, t.TableName, t.SourceKey, t.Reason, t.RawRow, @RunID
    FROM (
        SELECT 'stg.Orders' AS TableName, o.OrderID AS SourceKey, o.RejectReason AS Reason,
               CONCAT(o.OrderID, N' | ', o.CustomerID, N' | ', o.OrderStatus, N' | ', o.OrderPurchaseTimestamp) AS RawRow
        FROM stg.Orders o WHERE o.BatchID = @BatchID AND o.IsRejected = 1
        UNION ALL
        SELECT 'stg.OrderItems', CONCAT(i.OrderID, N'|', i.OrderItemID), i.RejectReason,
               CONCAT(i.OrderID, N' | ', i.OrderItemID, N' | ', i.ProductID, N' | ', i.Price, N' | ', i.FreightValue)
        FROM stg.OrderItems i WHERE i.BatchID = @BatchID AND i.IsRejected = 1
        UNION ALL
        SELECT 'stg.Customers', c.CustomerID, c.RejectReason,
               CONCAT(c.CustomerID, N' | ', c.CustomerUniqueID, N' | ', c.CustomerCity, N' | ', c.CustomerState)
        FROM stg.Customers c WHERE c.BatchID = @BatchID AND c.IsRejected = 1
        UNION ALL
        SELECT 'stg.Products', p.ProductID, p.RejectReason,
               CONCAT(p.ProductID, N' | ', p.ProductCategoryName)
        FROM stg.Products p WHERE p.BatchID = @BatchID AND p.IsRejected = 1
        UNION ALL
        SELECT 'stg.Sellers', s.SellerID, s.RejectReason,
               CONCAT(s.SellerID, N' | ', s.SellerCity, N' | ', s.SellerState)
        FROM stg.Sellers s WHERE s.BatchID = @BatchID AND s.IsRejected = 1
        UNION ALL
        SELECT 'stg.CategoryTranslation', t2.CategoryCode, t2.RejectReason, t2.CategoryEnglish
        FROM stg.CategoryTranslation t2 WHERE t2.BatchID = @BatchID AND t2.IsRejected = 1
        UNION ALL
        SELECT 'stg.Payments', CONCAT(p2.OrderID, N'|', p2.PaymentSequential), p2.RejectReason,
               CONCAT(p2.OrderID, N' | ', p2.PaymentSequential, N' | ', p2.PaymentValue)
        FROM stg.Payments p2 WHERE p2.BatchID = @BatchID AND p2.IsRejected = 1
        UNION ALL
        SELECT 'stg.Reviews', r.ReviewID, r.RejectReason,
               CONCAT(r.ReviewID, N' | ', r.OrderID, N' | ', r.ReviewScore)
        FROM stg.Reviews r WHERE r.BatchID = @BatchID AND r.IsRejected = 1
    ) AS t;

    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsRead, RowsRejected, Status, Message)
    SELECT @BatchID, @RunID, @AttemptNo, N'02_VALIDATE', N'stg.*', COUNT(*), SUM(CAST(IsRejected AS INT)), 'OK',
           CONCAT('Staged rows validated; ', SUM(CAST(IsRejected AS INT)), ' rejected and kept in stg + etl.RejectLog')
    FROM (
        SELECT IsRejected FROM stg.Orders WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.OrderItems WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.Customers WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.Products WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.Sellers WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.CategoryTranslation WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.Payments WHERE BatchID = @BatchID
        UNION ALL SELECT IsRejected FROM stg.Reviews WHERE BatchID = @BatchID
    ) AS all_rows;
END
GO

/* ---------------------------------------------------------------------
   STEP 3 - Load dimensions
   Order: customer, product (Type 1 label), seller (Type 0/2), delivery
   location. Dimensions are loaded before facts so that key resolution in
   step 4 always finds a member.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_LoadDimensions
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AttemptNo INT = (SELECT AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID);
    DECLARE @InsCustomer INT = 0, @InsProduct INT = 0, @UpdProduct INT = 0,
            @InsSeller INT = 0, @NewSellerVersion INT = 0, @InsLocation INT = 0;

    /* 3.1 Customers: one row per customer_unique_id (the person).
           customer_id is the order-level handle and is only used to resolve. */
    IF OBJECT_ID('tempdb..#effCustomer') IS NOT NULL DROP TABLE #effCustomer;
    SELECT CustomerID, CustomerUniqueID
    INTO #effCustomer
    FROM (SELECT CustomerID, CustomerUniqueID,
                 ROW_NUMBER() OVER (PARTITION BY CustomerID ORDER BY ChangeSeq DESC) AS rn
          FROM stg.Customers
          WHERE BatchID = @BatchID AND IsRejected = 0) AS x
    WHERE rn = 1;

    INSERT INTO dw.DimCustomer (BusinessCustomerID, LoadedAt, LoadedBatchID)
    SELECT DISTINCT c.CustomerUniqueID, SYSDATETIME(), @BatchID
    FROM #effCustomer AS c
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimCustomer AS d
                      WHERE d.BusinessCustomerID = c.CustomerUniqueID);
    SET @InsCustomer = @@ROWCOUNT;

    /* 3.2 Products and the category label (SCD Type 1) */
    IF OBJECT_ID('tempdb..#cat') IS NOT NULL DROP TABLE #cat;
    SELECT CategoryCode, CategoryEnglish
    INTO #cat
    FROM (SELECT CategoryCode, CategoryEnglish,
                 ROW_NUMBER() OVER (PARTITION BY CategoryCode ORDER BY ChangeSeq DESC) AS rn
          FROM stg.CategoryTranslation
          WHERE BatchID = @BatchID AND IsRejected = 0) AS x
    WHERE rn = 1;

    IF OBJECT_ID('tempdb..#effProduct') IS NOT NULL DROP TABLE #effProduct;
    SELECT ProductID, CategoryCode, WeightG, LengthCm, HeightCm, WidthCm
    INTO #effProduct
    FROM (SELECT ProductID,
                 etl.fnNormalizeText(ProductCategoryName) AS CategoryCode,
                 TRY_CONVERT(INT, ProductWeightG)   AS WeightG,
                 TRY_CONVERT(INT, ProductLengthCm)  AS LengthCm,
                 TRY_CONVERT(INT, ProductHeightCm)  AS HeightCm,
                 TRY_CONVERT(INT, ProductWidthCm)   AS WidthCm,
                 ROW_NUMBER() OVER (PARTITION BY ProductID ORDER BY ChangeSeq DESC) AS rn
          FROM stg.Products
          WHERE BatchID = @BatchID AND IsRejected = 0) AS x
    WHERE rn = 1;

    INSERT INTO dw.DimProduct (ProductID, CategoryCode, CategoryEnglish, ProductWeightG,
                               ProductLengthCm, ProductHeightCm, ProductWidthCm, LoadedAt, LoadedBatchID)
    SELECT p.ProductID, p.CategoryCode, c.CategoryEnglish, p.WeightG, p.LengthCm, p.HeightCm, p.WidthCm,
           SYSDATETIME(), @BatchID
    FROM #effProduct AS p
    LEFT JOIN #cat AS c ON c.CategoryCode = p.CategoryCode
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimProduct AS d WHERE d.ProductID = p.ProductID);
    SET @InsProduct = @@ROWCOUNT;

    /* Type 1: overwrite the label in place. No new ProductKey, no new fact. */
    INSERT INTO etl.ChangeLog (BatchID, TableName, SourceKey, ChangeType, AttributeName, OldValue, NewValue, Applied, RunID)
    SELECT @BatchID, 'dw.DimProduct', p.ProductID, 'TYPE1_APPLIED', 'CategoryEnglish',
           p.CategoryEnglish, c.CategoryEnglish, 1, @RunID
    FROM dw.DimProduct AS p
    JOIN #cat AS c ON c.CategoryCode = p.CategoryCode
    WHERE ISNULL(p.CategoryEnglish, N'') <> ISNULL(c.CategoryEnglish, N'');

    UPDATE p
    SET CategoryEnglish = c.CategoryEnglish,
        LastUpdatedAt   = SYSDATETIME()
    FROM dw.DimProduct AS p
    JOIN #cat AS c ON c.CategoryCode = p.CategoryCode
    WHERE ISNULL(p.CategoryEnglish, N'') <> ISNULL(c.CategoryEnglish, N'');
    SET @UpdProduct = @@ROWCOUNT;

    /* 3.3 Sellers: SCD Type 0 (OriginalSellerState) and Type 2 (City/State).
           The highest ChangeSeq per SellerID is the effective incoming state,
           so an explicit relocation record beats a baseline row. */
    IF OBJECT_ID('tempdb..#effSeller') IS NOT NULL DROP TABLE #effSeller;
    SELECT SellerID, City, State, OriginalSellerState, EffectiveFrom
    INTO #effSeller
    FROM (SELECT SellerID,
                 etl.fnNormalizeText(SellerCity)          AS City,
                 UPPER(etl.fnNormalizeText(SellerState))  AS State,
                 UPPER(etl.fnNormalizeText(OriginalSellerState)) AS OriginalSellerState,
                 ISNULL(EffectiveFrom, CAST('2017-01-01T00:00:00' AS DATETIME2(0))) AS EffectiveFrom,
                 ROW_NUMBER() OVER (PARTITION BY SellerID ORDER BY ChangeSeq DESC) AS rn
          FROM stg.Sellers
          WHERE BatchID = @BatchID AND IsRejected = 0) AS x
    WHERE rn = 1;

    /* Type 0: keep the first loaded state, log the ignored attempt */
    INSERT INTO etl.ChangeLog (BatchID, TableName, SourceKey, ChangeType, AttributeName, OldValue, NewValue, Applied, RunID)
    SELECT @BatchID, 'dw.DimSeller', i.SellerID, 'TYPE0_IGNORED', 'OriginalSellerState',
           c.OriginalSellerState, i.OriginalSellerState, 0, @RunID
    FROM #effSeller AS i
    JOIN dw.DimSeller AS c ON c.SellerID = i.SellerID AND c.IsCurrent = 1
    WHERE i.OriginalSellerState IS NOT NULL
      AND ISNULL(c.OriginalSellerState, N'') <> ISNULL(i.OriginalSellerState, N'');

    /* New sellers: the first version starts at the business-effective date */
    INSERT INTO dw.DimSeller (SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo,
                              IsCurrent, LoadedAt, LoadedBatchID)
    SELECT i.SellerID, i.City, i.State, ISNULL(i.OriginalSellerState, i.State),
           i.EffectiveFrom, CAST('9999-12-31T00:00:00' AS DATETIME2(0)), 1, SYSDATETIME(), @BatchID
    FROM #effSeller AS i
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimSeller AS d WHERE d.SellerID = i.SellerID);
    SET @InsSeller = @@ROWCOUNT;

    /* Type 2: a changed City/State expires the current row and adds a version */
    IF OBJECT_ID('tempdb..#relocate') IS NOT NULL DROP TABLE #relocate;
    SELECT d.SellerKey, d.SellerID, d.OriginalSellerState,
           d.City AS OldCity, d.State AS OldState,
           i.City AS NewCity, i.State AS NewState, i.EffectiveFrom
    INTO #relocate
    FROM dw.DimSeller AS d
    JOIN #effSeller AS i ON i.SellerID = d.SellerID
    WHERE d.IsCurrent = 1
      AND (ISNULL(d.City, N'') <> ISNULL(i.City, N'') OR ISNULL(d.State, N'') <> ISNULL(i.State, N''))
      AND i.EffectiveFrom > d.ValidFrom;

    UPDATE d
    SET ValidTo   = r.EffectiveFrom,
        IsCurrent = 0
    FROM dw.DimSeller AS d
    JOIN #relocate AS r ON r.SellerKey = d.SellerKey;

    INSERT INTO dw.DimSeller (SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo,
                              IsCurrent, LoadedAt, LoadedBatchID)
    SELECT r.SellerID, r.NewCity, r.NewState, ISNULL(r.OriginalSellerState, r.OldState),
           r.EffectiveFrom, CAST('9999-12-31T00:00:00' AS DATETIME2(0)), 1, SYSDATETIME(), @BatchID
    FROM #relocate AS r
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimSeller AS x
                      WHERE x.SellerID = r.SellerID AND x.ValidFrom = r.EffectiveFrom);
    SET @NewSellerVersion = @@ROWCOUNT;

    INSERT INTO etl.ChangeLog (BatchID, TableName, SourceKey, ChangeType, AttributeName, OldValue, NewValue, EffectiveFrom, Applied, RunID)
    SELECT @BatchID, 'dw.DimSeller', r.SellerID, 'TYPE2_NEW_VERSION', 'City/State',
           CONCAT(r.OldCity, N'/', r.OldState), CONCAT(r.NewCity, N'/', r.NewState),
           r.EffectiveFrom, 1, @RunID
    FROM #relocate AS r;

    /* A relocation dated at or before the current version is not applied */
    INSERT INTO etl.ChangeLog (BatchID, TableName, SourceKey, ChangeType, AttributeName, OldValue, NewValue, Applied, RunID)
    SELECT @BatchID, 'dw.DimSeller', i.SellerID, 'TYPE2_IGNORED', 'City/State',
           CONCAT(d.City, N'/', d.State), CONCAT(i.City, N'/', i.State), 0, @RunID
    FROM #effSeller AS i
    JOIN dw.DimSeller AS d ON d.SellerID = i.SellerID AND d.IsCurrent = 1
    WHERE (ISNULL(d.City, N'') <> ISNULL(i.City, N'') OR ISNULL(d.State, N'') <> ISNULL(i.State, N''))
      AND i.EffectiveFrom <= d.ValidFrom;

    /* 3.4 Delivery locations: one row per normalized (City, State) pair */
    INSERT INTO dw.DimDeliveryLocation (City, State, LoadedAt, LoadedBatchID)
    SELECT DISTINCT x.City, x.State, SYSDATETIME(), @BatchID
    FROM (SELECT etl.fnNormalizeText(c.CustomerCity)  AS City,
                 UPPER(etl.fnNormalizeText(c.CustomerState)) AS State,
                 ROW_NUMBER() OVER (PARTITION BY c.CustomerID ORDER BY c.ChangeSeq DESC) AS rn
          FROM stg.Customers AS c
          WHERE c.BatchID = @BatchID AND c.IsRejected = 0) AS x
    WHERE x.rn = 1
      AND (x.City IS NOT NULL OR x.State IS NOT NULL)
      AND NOT EXISTS (SELECT 1 FROM dw.DimDeliveryLocation AS d
                      WHERE ISNULL(d.City, N'')  = ISNULL(x.City, N'')
                        AND ISNULL(d.State, N'') = ISNULL(x.State, N''));
    SET @InsLocation = @@ROWCOUNT;

    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsInserted, RowsUpdated, Status, Message)
    VALUES (@BatchID, @RunID, @AttemptNo, N'03_DIMENSIONS', N'dw.DimCustomer / dw.DimProduct / dw.DimSeller / dw.DimDeliveryLocation',
            @InsCustomer + @InsProduct + @InsSeller + @InsLocation, @UpdProduct, 'OK',
            CONCAT('Customers +', @InsCustomer,
                   '; products +', @InsProduct,
                   '; seller rows +', @InsSeller,
                   '; new seller versions +', @NewSellerVersion,
                   '; locations +', @InsLocation,
                   '; category labels corrected ', @UpdProduct));
END
GO

/* ---------------------------------------------------------------------
   STEPS 4-5 - Resolve keys and load the fact table
   Population: items of delivered orders in this batch. New source pairs
   are inserted; changed amounts on an existing pair are updated in place,
   so a corrected order keeps its SellerKey and its history.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_LoadFacts
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AttemptNo INT = (SELECT AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID);
    DECLARE @InsFacts INT = 0, @UpdFacts INT = 0, @NotDelivered INT = 0;
    DECLARE @ExpCount INT, @ActCount INT;
    DECLARE @ExpSales DECIMAL(18,2), @ExpFreight DECIMAL(18,2);
    DECLARE @ActSales DECIMAL(18,2), @ActFreight DECIMAL(18,2);

    /* Effective customer row of this batch (customer_id -> the person) */
    IF OBJECT_ID('tempdb..#cust') IS NOT NULL DROP TABLE #cust;
    SELECT CustomerID, CustomerUniqueID, City, State
    INTO #cust
    FROM (SELECT CustomerID, CustomerUniqueID,
                 etl.fnNormalizeText(CustomerCity)  AS City,
                 UPPER(etl.fnNormalizeText(CustomerState)) AS State,
                 ROW_NUMBER() OVER (PARTITION BY CustomerID ORDER BY ChangeSeq DESC) AS rn
          FROM stg.Customers
          WHERE BatchID = @BatchID AND IsRejected = 0) AS x
    WHERE rn = 1;

    /* Items that belong in FactSales */
    IF OBJECT_ID('tempdb..#factSource') IS NOT NULL DROP TABLE #factSource;
    SELECT i.OrderID,
           TRY_CONVERT(INT, i.OrderItemID)             AS OrderItemID,
           i.ProductID,
           i.SellerID,
           TRY_CONVERT(DECIMAL(18,2), i.Price)         AS ItemSalesAmount,
           TRY_CONVERT(DECIMAL(18,2), i.FreightValue)  AS FreightAmount,
           TRY_CONVERT(DATETIME2(0), o.OrderPurchaseTimestamp)      AS PurchaseTS,
           TRY_CONVERT(DATETIME2(0), o.OrderDeliveredCustomerDate)  AS DeliveredTS,
           TRY_CONVERT(DATETIME2(0), o.OrderEstimatedDeliveryDate)  AS EstimatedTS,
           o.IsTestData,
           cu.CustomerUniqueID,
           cu.City,
           cu.State
    INTO #factSource
    FROM stg.OrderItems AS i
    JOIN stg.Orders AS o
      ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID AND o.IsRejected = 0
    LEFT JOIN #cust AS cu
      ON cu.CustomerID = o.CustomerID
    WHERE i.BatchID = @BatchID
      AND i.IsRejected = 0
      AND o.OrderStatus = 'delivered';

    SELECT @NotDelivered = COUNT(*)
    FROM stg.OrderItems AS i
    JOIN stg.Orders AS o ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID AND o.IsRejected = 0
    WHERE i.BatchID = @BatchID AND i.IsRejected = 0 AND o.OrderStatus <> 'delivered';

    /* Resolve every key. Missing descriptive members fall back to key 0
       so a valid sale is never dropped for a missing attribute. */
    IF OBJECT_ID('tempdb..#fact') IS NOT NULL DROP TABLE #fact;
    SELECT s.OrderID,
           s.OrderItemID,
           COALESCE(dt.DateKey, 0)          AS PurchaseDateKey,
           dd.DateKey                       AS DeliveryDateKey,
           de.DateKey                       AS EstimatedDeliveryDateKey,
           COALESCE(p.ProductKey, 0)        AS ProductKey,
           COALESCE(c.CustomerKey, 0)       AS CustomerKey,
           COALESCE(sk.SellerKey, 0)        AS SellerKey,
           COALESCE(dl.DeliveryLocationKey, 0) AS DeliveryLocationKey,
           s.ItemSalesAmount,
           s.FreightAmount,
           s.IsTestData
    INTO #fact
    FROM #factSource AS s
    LEFT JOIN dw.DimDate AS dt ON dt.DateValue = CAST(s.PurchaseTS AS DATE)
    LEFT JOIN dw.DimDate AS dd ON dd.DateValue = CAST(s.DeliveredTS AS DATE)
    LEFT JOIN dw.DimDate AS de ON de.DateValue = CAST(s.EstimatedTS AS DATE)
    LEFT JOIN dw.DimProduct AS p ON p.ProductID = s.ProductID
    LEFT JOIN dw.DimCustomer AS c ON c.BusinessCustomerID = s.CustomerUniqueID
    LEFT JOIN dw.DimDeliveryLocation AS dl ON dl.City = s.City AND dl.State = s.State
    OUTER APPLY (SELECT TOP (1) sl.SellerKey
                 FROM dw.DimSeller AS sl
                 WHERE sl.SellerID = s.SellerID
                   AND s.PurchaseTS >= sl.ValidFrom
                   AND s.PurchaseTS <  sl.ValidTo
                 ORDER BY sl.ValidFrom DESC) AS sk;

    /* Existing source pair with changed amounts: update in place */
    UPDATE f
    SET ItemSalesAmount = x.ItemSalesAmount,
        FreightAmount   = x.FreightAmount,
        UpdatedAt       = SYSDATETIME(),
        LoadedBatchID   = @BatchID
    FROM dw.FactSales AS f
    JOIN #fact AS x ON x.OrderID = f.OrderID AND x.OrderItemID = f.OrderItemID
    WHERE f.ItemSalesAmount <> x.ItemSalesAmount
       OR f.FreightAmount   <> x.FreightAmount;
    SET @UpdFacts = @@ROWCOUNT;

    /* New source pairs */
    INSERT INTO dw.FactSales (OrderID, OrderItemID, PurchaseDateKey, ProductKey, CustomerKey, SellerKey,
                              DeliveryLocationKey, DeliveryDateKey, EstimatedDeliveryDateKey,
                              ItemSalesAmount, FreightAmount, Quantity, IsTestData, LoadedAt, LoadedBatchID)
    SELECT x.OrderID, x.OrderItemID, x.PurchaseDateKey, x.ProductKey, x.CustomerKey, x.SellerKey,
           x.DeliveryLocationKey, x.DeliveryDateKey, x.EstimatedDeliveryDateKey,
           x.ItemSalesAmount, x.FreightAmount, 1, x.IsTestData, SYSDATETIME(), @BatchID
    FROM #fact AS x
    WHERE NOT EXISTS (SELECT 1 FROM dw.FactSales AS f
                      WHERE f.OrderID = x.OrderID AND f.OrderItemID = x.OrderItemID);
    SET @InsFacts = @@ROWCOUNT;

    /* Record the staged changes that were applied (replay identity) */
    INSERT INTO etl.ProcessedChange (BatchID, TableName, SourceKey, ChangeSeq, Operation, RunID)
    SELECT m.BatchID, m.TableName, m.SourceKey, m.ChangeSeq, m.Operation, @RunID
    FROM etl.BatchManifest AS m
    WHERE m.BatchID = @BatchID
      AND NOT EXISTS (SELECT 1 FROM etl.ProcessedChange AS p
                      WHERE p.BatchID = m.BatchID
                        AND p.TableName = m.TableName
                        AND p.SourceKey = m.SourceKey
                        AND p.ChangeSeq = m.ChangeSeq);

    /* Reconciliation of the write: what was prepared must be what is stored */
    SELECT @ExpCount = COUNT(*), @ExpSales = SUM(ItemSalesAmount), @ExpFreight = SUM(FreightAmount)
    FROM #fact;

    SELECT @ActCount = COUNT(*), @ActSales = SUM(ItemSalesAmount), @ActFreight = SUM(FreightAmount)
    FROM dw.FactSales
    WHERE LoadedBatchID = @BatchID;

    IF @ExpCount <> @ActCount
       OR ISNULL(@ExpSales, 0) <> ISNULL(@ActSales, 0)
       OR ISNULL(@ExpFreight, 0) <> ISNULL(@ActFreight, 0)
    BEGIN
        DECLARE @msg NVARCHAR(500) = CONCAT('Fact reconciliation failed for ', @BatchID,
            ': prepared ', @ExpCount, ' rows / sales ', @ExpSales, ' / freight ', @ExpFreight,
            ' but stored ', @ActCount, ' / ', @ActSales, ' / ', @ActFreight);
        THROW 50001, @msg, 1;
    END

    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsRead, RowsInserted, RowsUpdated, Status, Message)
    VALUES (@BatchID, @RunID, @AttemptNo, N'04_FACTS', N'dw.FactSales', @ExpCount, @InsFacts, @UpdFacts, 'OK',
            CONCAT('FactSales rows inserted ', @InsFacts, ', updated ', @UpdFacts,
                   ', delivered items skipped because the order is not delivered: ', @NotDelivered,
                   '; batch sales ', @ExpSales, ', freight ', @ExpFreight));
END
GO

/* ---------------------------------------------------------------------
   STEP 6 - Check the batch before it is marked successful
   Source-to-warehouse counts for the same delivered-order population,
   unknown-member usage, and the LAB expected results for this batch.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_CheckBatch
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @AttemptNo INT = (SELECT AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID);
    DECLARE @From DATETIME2(0) = CASE @BatchID WHEN 'B1' THEN CAST('2017-01-01T00:00:00' AS DATETIME2(0))
                                               WHEN 'B2' THEN CAST('2018-01-01T00:00:00' AS DATETIME2(0))
                                               ELSE             CAST('2018-07-01T00:00:00' AS DATETIME2(0)) END;
    DECLARE @To   DATETIME2(0) = CASE @BatchID WHEN 'B1' THEN CAST('2018-01-01T00:00:00' AS DATETIME2(0))
                                               WHEN 'B2' THEN CAST('2018-07-01T00:00:00' AS DATETIME2(0))
                                               ELSE             CAST('2018-09-01T00:00:00' AS DATETIME2(0)) END;

    DECLARE @SrcItems INT, @DwFacts INT, @RejectedItems INT;
    DECLARE @UnknownProduct INT, @UnknownSeller INT, @UnknownCustomer INT, @UnknownLocation INT;
    DECLARE @LabRows INT, @LabSales DECIMAL(18,2), @LabFreight DECIMAL(18,2);
    DECLARE @ExpRows INT, @ExpSales DECIMAL(18,2), @ExpFreight DECIMAL(18,2);
    DECLARE @Msg NVARCHAR(1000);

    /* The source-window reconciliation and the LAB expectations belong to
       B1-B3. The track A change test (X1) has its own check in script 11. */
    IF @BatchID NOT IN ('B1', 'B2', 'B3')
    BEGIN
        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, Status, Message)
        VALUES (@BatchID, @RunID, @AttemptNo, N'05_RECONCILE', 'SKIPPED',
                N'Source-window reconciliation applies to B1-B3 only; the track A X1 check runs in script 11.');
        RETURN;
    END

    /* Real population: delivered items in the batch window, from the source */
    SELECT @SrcItems = COUNT(*)
    FROM src.OrderItems AS i
    JOIN src.Orders AS o ON o.order_id = i.order_id
    WHERE o.order_status = 'delivered'
      AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= @From
      AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  @To;

    SELECT @RejectedItems = COUNT(*)
    FROM etl.RejectLog
    WHERE BatchID = @BatchID AND TableName = 'stg.OrderItems';

    SELECT @DwFacts = COUNT(*)
    FROM dw.FactSales
    WHERE LoadedBatchID = @BatchID AND IsTestData = 0;

    SET @Msg = CONCAT('Source delivered items in window: ', @SrcItems,
                      '; rejected staged items: ', @RejectedItems,
                      '; real facts stored for this batch: ', @DwFacts,
                      '; difference explained by rejected rows and items whose order is not delivered');
    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsRead, Status, Message)
    VALUES (@BatchID, @RunID, @AttemptNo, N'05_RECONCILE', N'src.OrderItems -> dw.FactSales', @SrcItems,
            CASE WHEN @DwFacts <= @SrcItems THEN 'OK' ELSE 'WARNING' END, @Msg);

    /* Unknown-member usage: a valid fact with a missing attribute, never a drop */
    SELECT @UnknownProduct  = COUNT(*) FROM dw.FactSales WHERE LoadedBatchID = @BatchID AND ProductKey = 0;
    SELECT @UnknownSeller   = COUNT(*) FROM dw.FactSales WHERE LoadedBatchID = @BatchID AND SellerKey = 0;
    SELECT @UnknownCustomer = COUNT(*) FROM dw.FactSales WHERE LoadedBatchID = @BatchID AND CustomerKey = 0;
    SELECT @UnknownLocation = COUNT(*) FROM dw.FactSales WHERE LoadedBatchID = @BatchID AND DeliveryLocationKey = 0;

    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, Status, Message)
    VALUES (@BatchID, @RunID, @AttemptNo, N'05_UNKNOWN_MEMBERS', N'dw.FactSales', 'OK',
            CONCAT('Facts pointing at key 0 - product ', @UnknownProduct, ', seller ', @UnknownSeller,
                   ', customer ', @UnknownCustomer, ', location ', @UnknownLocation));

    /* LAB expected results for this batch (synthetic rows only) */
    SELECT @ExpRows = CASE @BatchID WHEN 'B1' THEN 1 WHEN 'B2' THEN 2 ELSE 3 END,
           @ExpSales = CASE @BatchID WHEN 'B1' THEN 100.00 WHEN 'B2' THEN 300.00 ELSE 610.00 END,
           @ExpFreight = CASE @BatchID WHEN 'B1' THEN 10.00 WHEN 'B2' THEN 30.00 ELSE 60.00 END;

    SELECT @LabRows = COUNT(*), @LabSales = ISNULL(SUM(ItemSalesAmount), 0), @LabFreight = ISNULL(SUM(FreightAmount), 0)
    FROM dw.FactSales
    WHERE IsTestData = 1;

    SET @Msg = CONCAT('LAB facts after ', @BatchID, ': rows ', @LabRows, ' (expected ', @ExpRows,
                      '), sales ', @LabSales, ' (expected ', @ExpSales,
                      '), freight ', @LabFreight, ' (expected ', @ExpFreight, ')');
    INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, Status, Message)
    VALUES (@BatchID, @RunID, @AttemptNo, N'05_LAB_CHECK', N'dw.FactSales',
            CASE WHEN @LabRows = @ExpRows AND @LabSales = @ExpSales AND @LabFreight = @ExpFreight THEN 'OK' ELSE 'WARNING' END,
            @Msg);
END
GO

/* ---------------------------------------------------------------------
   Driver - one batch, one transaction
   Steps 2-6 run inside a transaction. A failure rolls everything back,
   records FAILED with the error text, and leaves the staging input intact,
   so the same batch can simply be run again.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_LoadBatch
    @BatchID             VARCHAR(10),
    @ReprocessSuccessful BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RunID UNIQUEIDENTIFIER = NEWID();
    DECLARE @Status VARCHAR(20);
    DECLARE @AttemptNo INT;

    IF @BatchID NOT IN ('B1', 'B2', 'B3', 'X1')
    BEGIN
        RAISERROR('Unknown batch. Use B1, B2, B3 or the track change test X1.', 16, 1);
        RETURN;
    END

    IF NOT EXISTS (SELECT 1 FROM etl.BatchStatus WHERE BatchID = @BatchID)
    BEGIN
        RAISERROR('Batch %s is not registered in etl.BatchStatus.', 16, 1, @BatchID);
        RETURN;
    END

    SELECT @Status = Status, @AttemptNo = AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID;

    /* Replay guard: a successful batch is not processed twice */
    IF @Status = 'SUCCESS' AND @ReprocessSuccessful = 0
    BEGIN
        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, Status, Message)
        VALUES (@BatchID, @RunID, @AttemptNo, N'00_REPLAY_GUARD', 'SKIPPED',
                N'Batch already processed successfully. Replay is a safe no-op: no row counts changed.');
        PRINT 'Batch ' + @BatchID + ' was already loaded successfully - replay skipped (safe no-op).';
        SELECT @BatchID AS BatchID, @Status AS BatchStatus, @RunID AS RunID, N'NO-OP' AS Result;
        RETURN 0;
    END

    IF NOT EXISTS (SELECT 1 FROM stg.Orders WHERE BatchID = @BatchID)
    BEGIN
        RAISERROR('Nothing staged for %s. Run EXEC etl.usp_PrepareBatch ''%s'' first.', 16, 1, @BatchID, @BatchID);
        RETURN;
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        UPDATE etl.BatchStatus
        SET Status     = 'RUNNING',
            AttemptNo  = AttemptNo + 1,
            StartedAt  = SYSDATETIME(),
            EndedAt    = NULL,
            LastRunID  = @RunID,
            ErrorText  = NULL
        WHERE BatchID = @BatchID;

        SELECT @AttemptNo = AttemptNo FROM etl.BatchStatus WHERE BatchID = @BatchID;

        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, Status, Message)
        VALUES (@BatchID, @RunID, @AttemptNo, N'01_START', 'STARTED', N'Batch load started inside a single transaction.');

        EXEC etl.usp_ValidateBatch  @BatchID = @BatchID, @RunID = @RunID;
        EXEC etl.usp_LoadDimensions @BatchID = @BatchID, @RunID = @RunID;
        EXEC sf.usp_Refresh         @BatchID = @BatchID, @RunID = @RunID;
        EXEC etl.usp_LoadFacts      @BatchID = @BatchID, @RunID = @RunID;

        /* Track extension summaries. Track A: dw.FactDailySales.
           Guarded so the common part also runs before script 11 is applied. */
        IF OBJECT_ID(N'etl.usp_LoadFactDailySales', N'P') IS NOT NULL
            EXEC etl.usp_LoadFactDailySales @BatchID = @BatchID, @RunID = @RunID;

        EXEC etl.usp_CheckBatch     @BatchID = @BatchID, @RunID = @RunID;

        UPDATE etl.BatchStatus
        SET Status  = 'SUCCESS',
            EndedAt = SYSDATETIME()
        WHERE BatchID = @BatchID;

        UPDATE etl.Watermark
        SET LastSuccessfulBatchID = @BatchID,
            UpdatedAt = SYSDATETIME()
        WHERE WatermarkID = 1;

        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, Status, Message)
        VALUES (@BatchID, @RunID, @AttemptNo, N'06_FINISH', 'OK', N'Batch committed and marked SUCCESS.');

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

        UPDATE etl.BatchStatus
        SET Status    = 'FAILED',
            EndedAt   = SYSDATETIME(),
            ErrorText = ERROR_MESSAGE()
        WHERE BatchID = @BatchID;

        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, Status, Message)
        VALUES (@BatchID, @RunID, ISNULL(@AttemptNo, 0), N'99_FAILED', 'FAILED', LEFT(ERROR_MESSAGE(), 990));

        THROW;
    END CATCH

    SELECT @BatchID AS BatchID, @Status AS PreviousStatus, @RunID AS RunID, @AttemptNo AS AttemptNo,
           (SELECT Status FROM etl.BatchStatus WHERE BatchID = @BatchID) AS Result;
END
GO

/* ---------------------------------------------------------------------
   Documented reset - full reload only.
   Empties the warehouse, staging and control tables and keeps the model
   (tables, views, unknown members, calendar). After a reset, run
   etl.usp_PrepareBatch + etl.usp_LoadBatch for B1, B2, B3 in order.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE etl.usp_ResetAll
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRANSACTION;

    IF OBJECT_ID(N'dw.FactDailySales', N'U') IS NOT NULL DELETE FROM dw.FactDailySales;   -- track A summary
    IF OBJECT_ID(N'etl.TestSnapshot', N'U') IS NOT NULL DELETE FROM etl.TestSnapshot;     -- track A X1 evidence

    DELETE FROM dw.FactSales;
    DELETE FROM dw.DimSeller             WHERE SellerKey <> 0;
    DELETE FROM dw.DimProduct            WHERE ProductKey <> 0;
    DELETE FROM dw.DimCustomer           WHERE CustomerKey <> 0;
    DELETE FROM dw.DimDeliveryLocation   WHERE DeliveryLocationKey <> 0;

    DELETE FROM sf.DimProduct;
    DELETE FROM sf.DimCategory           WHERE CategoryKey <> 0;

    TRUNCATE TABLE stg.Orders;
    TRUNCATE TABLE stg.OrderItems;
    TRUNCATE TABLE stg.Customers;
    TRUNCATE TABLE stg.Products;
    TRUNCATE TABLE stg.Sellers;
    TRUNCATE TABLE stg.CategoryTranslation;
    TRUNCATE TABLE stg.Payments;
    TRUNCATE TABLE stg.Reviews;

    DELETE FROM etl.BatchManifest;
    DELETE FROM etl.ProcessedChange;
    DELETE FROM etl.ChangeLog;
    DELETE FROM etl.RejectLog;
    DELETE FROM etl.LoadLog;

    UPDATE etl.BatchStatus
    SET Status = 'PENDING', AttemptNo = 0, StartedAt = NULL, EndedAt = NULL,
        LastRunID = NULL, ErrorText = NULL;

    UPDATE etl.Watermark SET LastSuccessfulBatchID = NULL, UpdatedAt = NULL WHERE WatermarkID = 1;

    COMMIT TRANSACTION;

    PRINT 'Warehouse reset. Run etl.usp_PrepareBatch and etl.usp_LoadBatch for B1, B2, B3.';
END
GO

PRINT 'Script 08 done: ETL procedures created (validate, dimensions, facts, check, load, reset).';
GO
