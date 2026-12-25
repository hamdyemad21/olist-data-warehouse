/* =====================================================================
   Olist Data Warehouse Project - Script 07
   Batch preparation: etl.usp_PrepareBatch

   Builds the staged input of one batch from the unchanged src tables plus
   the LAB test records. No separate change file is needed: re-running the
   procedure recreates the same inputs, which is what makes the load
   reproducible after a reset.

   Batches (half-open purchase-date ranges: start inclusive, next start exclusive)
     B1  [2017-01-01, 2018-01-01)   initial load
     B2  [2018-01-01, 2018-07-01)   incremental
     B3  [2018-07-01, 2018-09-01)   incremental

   Every staged row gets a BatchID and a ChangeSeq (IDENTITY). The ChangeSeq
   is the change sequence inside the batch: the highest ChangeSeq for a
   business key is the effective row, so an explicit change record always
   wins over a baseline row that arrived earlier.

   LAB records are fictional test records (IsTestData = 1). They are listed
   in the README manifest and never mix with business totals.
   ===================================================================== */

USE OlistDW_Project;
GO

CREATE OR ALTER PROCEDURE etl.usp_PrepareBatch
    @BatchID VARCHAR(10)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @BatchID NOT IN ('B1', 'B2', 'B3')
    BEGIN
        RAISERROR('Unknown batch. Use B1, B2 or B3.', 16, 1);
        RETURN;
    END

    DECLARE @From DATETIME2(0), @To DATETIME2(0);

    SELECT @From = CASE @BatchID WHEN 'B1' THEN CAST('2017-01-01T00:00:00' AS DATETIME2(0))
                                 WHEN 'B2' THEN CAST('2018-01-01T00:00:00' AS DATETIME2(0))
                                 ELSE             CAST('2018-07-01T00:00:00' AS DATETIME2(0)) END,
           @To   = CASE @BatchID WHEN 'B1' THEN CAST('2018-01-01T00:00:00' AS DATETIME2(0))
                                 WHEN 'B2' THEN CAST('2018-07-01T00:00:00' AS DATETIME2(0))
                                 ELSE             CAST('2018-09-01T00:00:00' AS DATETIME2(0)) END;

    /* -----------------------------------------------------------------
       Clear anything this batch staged before (makes preparation
       repeatable). Load history in etl.LoadLog is never deleted.
       ----------------------------------------------------------------- */
    DELETE FROM stg.Orders              WHERE BatchID = @BatchID;
    DELETE FROM stg.OrderItems          WHERE BatchID = @BatchID;
    DELETE FROM stg.Customers           WHERE BatchID = @BatchID;
    DELETE FROM stg.Products            WHERE BatchID = @BatchID;
    DELETE FROM stg.Sellers             WHERE BatchID = @BatchID;
    DELETE FROM stg.CategoryTranslation WHERE BatchID = @BatchID;
    DELETE FROM stg.Payments            WHERE BatchID = @BatchID;
    DELETE FROM stg.Reviews             WHERE BatchID = @BatchID;
    DELETE FROM etl.BatchManifest       WHERE BatchID = @BatchID;
    DELETE FROM etl.RejectLog           WHERE BatchID = @BatchID;

    BEGIN TRY
        BEGIN TRANSACTION;

        /* -------------------------------------------------------------
           1. Real Olist records for this purchase-date window
           ------------------------------------------------------------- */
        INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                OrderEstimatedDeliveryDate, IsTestData)
        SELECT @BatchID, o.order_id, o.customer_id, o.order_status, o.order_purchase_timestamp,
               o.order_approved_at, o.order_delivered_carrier_date, o.order_delivered_customer_date,
               o.order_estimated_delivery_date, 0
        FROM src.Orders AS o
        WHERE TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) >= @From
          AND TRY_CONVERT(DATETIME2(0), o.order_purchase_timestamp) <  @To;

        INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                    ShippingLimitDate, Price, FreightValue, IsTestData)
        SELECT @BatchID, i.order_id, i.order_item_id, i.product_id, i.seller_id,
               i.shipping_limit_date, i.price, i.freight_value, 0
        FROM src.OrderItems AS i
        JOIN stg.Orders AS o ON o.BatchID = @BatchID AND o.OrderID = i.order_id;

        INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                   CustomerCity, CustomerState, IsTestData)
        SELECT @BatchID, c.customer_id, c.customer_unique_id, c.customer_zip_code_prefix,
               c.customer_city, c.customer_state, 0
        FROM src.Customers AS c
        JOIN stg.Orders AS o ON o.BatchID = @BatchID AND o.CustomerID = c.customer_id;

        INSERT INTO stg.Products (BatchID, ProductID, ProductCategoryName, ProductNameLength,
                                  ProductDescriptionLength, ProductPhotosQty, ProductWeightG,
                                  ProductLengthCm, ProductHeightCm, ProductWidthCm, IsTestData)
        SELECT @BatchID, p.product_id, p.product_category_name, p.product_name_lenght,
               p.product_description_lenght, p.product_photos_qty, p.product_weight_g,
               p.product_length_cm, p.product_height_cm, p.product_width_cm, 0
        FROM src.Products AS p
        WHERE EXISTS (SELECT 1 FROM stg.OrderItems AS i
                      WHERE i.BatchID = @BatchID AND i.ProductID = p.product_id);

        /* Sellers referenced by this batch. The initial snapshot starts on
           2017-01-01 (teaching baseline); a seller first seen later starts
           at its earliest referenced purchase timestamp in this batch. */
        INSERT INTO stg.Sellers (BatchID, SellerID, SellerZipCodePrefix, SellerCity, SellerState,
                                 OriginalSellerState, EffectiveFrom, ChangeKind, IsTestData)
        SELECT @BatchID, s.seller_id, s.seller_zip_code_prefix, s.seller_city, s.seller_state,
               s.seller_state,
               CASE WHEN @BatchID = 'B1' THEN CAST('2017-01-01T00:00:00' AS DATETIME2(0))
                    ELSE ISNULL(mn.MinPurchase, CAST('2017-01-01T00:00:00' AS DATETIME2(0))) END,
               'baseline', 0
        FROM src.Sellers AS s
        LEFT JOIN (SELECT i.SellerID, MIN(TRY_CONVERT(DATETIME2(0), o.OrderPurchaseTimestamp)) AS MinPurchase
                   FROM stg.OrderItems AS i
                   JOIN stg.Orders AS o ON o.BatchID = i.BatchID AND o.OrderID = i.OrderID
                   WHERE i.BatchID = @BatchID
                   GROUP BY i.SellerID) AS mn ON mn.SellerID = s.seller_id
        WHERE EXISTS (SELECT 1 FROM stg.OrderItems AS i
                      WHERE i.BatchID = @BatchID AND i.SellerID = s.seller_id);

        /* Category labels for the categories that this batch touches. */
        INSERT INTO stg.CategoryTranslation (BatchID, CategoryCode, CategoryEnglish, ChangeKind)
        SELECT @BatchID, t.product_category_name, t.product_category_name_english, 'baseline'
        FROM src.CategoryTranslation AS t
        WHERE EXISTS (SELECT 1 FROM stg.Products AS p
                      WHERE p.BatchID = @BatchID AND p.ProductCategoryName = t.product_category_name);

        INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                  PaymentInstallments, PaymentValue, IsTestData)
        SELECT @BatchID, p.order_id, p.payment_sequential, p.payment_type,
               p.payment_installments, p.payment_value, 0
        FROM src.Payments AS p
        JOIN stg.Orders AS o ON o.BatchID = @BatchID AND o.OrderID = p.order_id;

        INSERT INTO stg.Reviews (BatchID, ReviewID, OrderID, ReviewScore, ReviewCommentTitle,
                                 ReviewCommentMessage, ReviewCreationDate, ReviewAnswerTimestamp, IsTestData)
        SELECT @BatchID, r.review_id, r.order_id, r.review_score, r.review_comment_title,
               r.review_comment_message, r.review_creation_date, r.review_answer_timestamp, 0
        FROM src.Reviews AS r
        JOIN stg.Orders AS o ON o.BatchID = @BatchID AND o.OrderID = r.order_id;

        /* -------------------------------------------------------------
           2. LAB records
           Fictional test records with known expected results.
           ------------------------------------------------------------- */
        IF @BatchID = 'B1'
        BEGIN
            INSERT INTO stg.Sellers (BatchID, SellerID, SellerZipCodePrefix, SellerCity, SellerState,
                                     OriginalSellerState, EffectiveFrom, ChangeKind, IsTestData)
            VALUES (@BatchID, 'LAB_SELLER_01', '01001', N'sao paulo', N'SP', N'SP',
                    CAST('2017-01-01T00:00:00' AS DATETIME2(0)), 'baseline', 1);

            INSERT INTO stg.Products (BatchID, ProductID, ProductCategoryName, ProductNameLength,
                                      ProductDescriptionLength, ProductPhotosQty, ProductWeightG,
                                      ProductLengthCm, ProductHeightCm, ProductWidthCm, IsTestData)
            VALUES (@BatchID, 'LAB_PRODUCT_01', 'lab_training', '20', '100', '1', '1000', '10', '10', '10', 1);

            INSERT INTO stg.CategoryTranslation (BatchID, CategoryCode, CategoryEnglish, ChangeKind)
            VALUES (@BatchID, 'lab_training', 'Traning', 'baseline');

            INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                       CustomerCity, CustomerState, IsTestData)
            VALUES (@BatchID, 'LAB_CUST_01', 'LAB_CUSTOMER_01', '01001', N'sao paulo', N'SP', 1);

            INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                    OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                    OrderEstimatedDeliveryDate, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', 'LAB_CUST_01', 'delivered',
                    '2017-06-10T10:00:00', '2017-06-10T11:00:00', '2017-06-11T10:00:00',
                    '2017-06-15T10:00:00', '2017-06-16T10:00:00', 1);

            INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                        ShippingLimitDate, Price, FreightValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', '1', 'LAB_PRODUCT_01', 'LAB_SELLER_01',
                    '2017-06-13T10:00:00', '100', '10', 1);

            INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                      PaymentInstallments, PaymentValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', '1', 'credit_card', '1', '110', 1);

            INSERT INTO stg.Reviews (BatchID, ReviewID, OrderID, ReviewScore, ReviewCommentTitle,
                                     ReviewCommentMessage, ReviewCreationDate, ReviewAnswerTimestamp, IsTestData)
            VALUES (@BatchID, 'LAB_REVIEW_01', 'LAB_ORDER_01', '4', NULL, NULL,
                    '2017-06-16T10:00:00', '2017-06-16T10:00:00', 1);
        END

        IF @BatchID = 'B2'
        BEGIN
            /* Type 2 relocation: same seller, new state, effective 2018-01-01.
               The incoming OriginalSellerState (RJ) must be ignored. */
            INSERT INTO stg.Sellers (BatchID, SellerID, SellerZipCodePrefix, SellerCity, SellerState,
                                     OriginalSellerState, EffectiveFrom, ChangeKind, IsTestData)
            VALUES (@BatchID, 'LAB_SELLER_01', '20000', N'rio de janeiro', N'RJ', N'RJ',
                    CAST('2018-01-01T00:00:00' AS DATETIME2(0)), 'relocation', 1);

            INSERT INTO stg.Products (BatchID, ProductID, ProductCategoryName, ProductNameLength,
                                      ProductDescriptionLength, ProductPhotosQty, ProductWeightG,
                                      ProductLengthCm, ProductHeightCm, ProductWidthCm, IsTestData)
            VALUES (@BatchID, 'LAB_PRODUCT_02', 'lab_training', '20', '100', '1', '2000', '10', '10', '10', 1);

            /* Type 1 correction of the English label (Traning -> Training). */
            INSERT INTO stg.CategoryTranslation (BatchID, CategoryCode, CategoryEnglish, ChangeKind)
            VALUES (@BatchID, 'lab_training', 'Training', 'correction');

            INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                       CustomerCity, CustomerState, IsTestData)
            VALUES (@BatchID, 'LAB_CUST_02', 'LAB_CUSTOMER_01', '01001', N'sao paulo', N'SP', 1);

            INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                    OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                    OrderEstimatedDeliveryDate, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_02', 'LAB_CUST_02', 'delivered',
                    '2018-02-10T10:00:00', '2018-02-10T11:00:00', '2018-02-11T10:00:00',
                    '2018-02-15T10:00:00', '2018-02-14T10:00:00', 1);

            INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                        ShippingLimitDate, Price, FreightValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_02', '1', 'LAB_PRODUCT_02', 'LAB_SELLER_01',
                    '2018-02-13T10:00:00', '200', '20', 1);

            INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                      PaymentInstallments, PaymentValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_02', '1', 'credit_card', '1', '220', 1);

            INSERT INTO stg.Reviews (BatchID, ReviewID, OrderID, ReviewScore, ReviewCommentTitle,
                                     ReviewCommentMessage, ReviewCreationDate, ReviewAnswerTimestamp, IsTestData)
            VALUES (@BatchID, 'LAB_REVIEW_02', 'LAB_ORDER_02', '2', NULL, NULL,
                    '2018-02-16T10:00:00', '2018-02-16T10:00:00', 1);
        END

        IF @BatchID = 'B3'
        BEGIN
            /* Late-arriving order: purchased 2017-11-10, received in B3.
               It must link to the SP seller version (2017), not the RJ one. */
            INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                       CustomerCity, CustomerState, IsTestData)
            VALUES (@BatchID, 'LAB_CUST_03', 'LAB_CUSTOMER_01', '01001', N'sao paulo', N'SP', 1);

            INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                    OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                    OrderEstimatedDeliveryDate, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_03', 'LAB_CUST_03', 'delivered',
                    '2017-11-10T10:00:00', '2017-11-10T11:00:00', '2017-11-11T10:00:00',
                    '2017-11-15T10:00:00', '2017-11-16T10:00:00', 1);

            INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                        ShippingLimitDate, Price, FreightValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_03', '1', 'LAB_PRODUCT_01', 'LAB_SELLER_01',
                    '2017-11-13T10:00:00', '300', '30', 1);

            INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                      PaymentInstallments, PaymentValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_03', '1', 'credit_card', '1', '330', 1);

            INSERT INTO stg.Reviews (BatchID, ReviewID, OrderID, ReviewScore, ReviewCommentTitle,
                                     ReviewCommentMessage, ReviewCreationDate, ReviewAnswerTimestamp, IsTestData)
            VALUES (@BatchID, 'LAB_REVIEW_03', 'LAB_ORDER_03', '5', NULL, NULL,
                    '2017-11-16T10:00:00', '2017-11-16T10:00:00', 1);

            /* Correction of an existing order: price 100 -> 110, payment 110 -> 120.
               Order ID, item ID, dates, customer and seller are unchanged, so the
               order row is re-sent only to give the change its purchase context. */
            INSERT INTO stg.Customers (BatchID, CustomerID, CustomerUniqueID, CustomerZipCodePrefix,
                                       CustomerCity, CustomerState, IsTestData)
            VALUES (@BatchID, 'LAB_CUST_01', 'LAB_CUSTOMER_01', '01001', N'sao paulo', N'SP', 1);

            INSERT INTO stg.Orders (BatchID, OrderID, CustomerID, OrderStatus, OrderPurchaseTimestamp,
                                    OrderApprovedAt, OrderDeliveredCarrierDate, OrderDeliveredCustomerDate,
                                    OrderEstimatedDeliveryDate, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', 'LAB_CUST_01', 'delivered',
                    '2017-06-10T10:00:00', '2017-06-10T11:00:00', '2017-06-11T10:00:00',
                    '2017-06-15T10:00:00', '2017-06-16T10:00:00', 1);

            INSERT INTO stg.OrderItems (BatchID, OrderID, OrderItemID, ProductID, SellerID,
                                        ShippingLimitDate, Price, FreightValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', '1', 'LAB_PRODUCT_01', 'LAB_SELLER_01',
                    '2017-06-13T10:00:00', '110', '10', 1);

            INSERT INTO stg.Payments (BatchID, OrderID, PaymentSequential, PaymentType,
                                      PaymentInstallments, PaymentValue, IsTestData)
            VALUES (@BatchID, 'LAB_ORDER_01', '1', 'credit_card', '1', '120', 1);
        END

        /* -------------------------------------------------------------
           3. Batch manifest: what this batch contains
           Operation is derived from the warehouse as it is BEFORE the load,
           so an incoming row for an existing member is recorded as update.
           ------------------------------------------------------------- */
        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Orders', o.OrderID,
               CASE WHEN EXISTS (SELECT 1 FROM dw.FactSales f WHERE f.OrderID = o.OrderID) THEN 'update' ELSE 'insert' END,
               o.ChangeSeq, NULL,
               CASE WHEN o.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Orders o WHERE o.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.OrderItems', CONCAT(i.OrderID, '|', i.OrderItemID),
               CASE WHEN EXISTS (SELECT 1 FROM dw.FactSales f
                                 WHERE f.OrderID = i.OrderID
                                   AND f.OrderItemID = TRY_CONVERT(INT, i.OrderItemID)) THEN 'update' ELSE 'insert' END,
               i.ChangeSeq, NULL,
               CASE WHEN i.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.OrderItems i WHERE i.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Customers', c.CustomerID,
               CASE WHEN EXISTS (SELECT 1 FROM dw.DimCustomer d WHERE d.BusinessCustomerID = c.CustomerUniqueID) THEN 'update' ELSE 'insert' END,
               c.ChangeSeq, NULL,
               CASE WHEN c.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Customers c WHERE c.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Products', p.ProductID,
               CASE WHEN EXISTS (SELECT 1 FROM dw.DimProduct d WHERE d.ProductID = p.ProductID) THEN 'update' ELSE 'insert' END,
               p.ChangeSeq, NULL,
               CASE WHEN p.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Products p WHERE p.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Sellers', s.SellerID,
               CASE WHEN EXISTS (SELECT 1 FROM dw.DimSeller d WHERE d.SellerID = s.SellerID) THEN 'update' ELSE 'insert' END,
               s.ChangeSeq, s.EffectiveFrom,
               CASE WHEN s.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Sellers s WHERE s.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.CategoryTranslation', t.CategoryCode,
               CASE WHEN EXISTS (SELECT 1 FROM dw.DimProduct d WHERE d.CategoryCode = t.CategoryCode) THEN 'update' ELSE 'insert' END,
               t.ChangeSeq, NULL,
               CASE WHEN t.ChangeKind = 'correction' THEN 'Type 1 category label correction' ELSE NULL END
        FROM stg.CategoryTranslation t WHERE t.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Payments', CONCAT(p.OrderID, '|', p.PaymentSequential),
               CASE WHEN EXISTS (SELECT 1 FROM dw.FactSales f WHERE f.OrderID = p.OrderID) THEN 'update' ELSE 'insert' END,
               p.ChangeSeq, NULL,
               CASE WHEN p.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Payments p WHERE p.BatchID = @BatchID;

        INSERT INTO etl.BatchManifest (BatchID, TableName, SourceKey, Operation, ChangeSeq, EffectiveFrom, Note)
        SELECT @BatchID, 'stg.Reviews', r.ReviewID,
               CASE WHEN EXISTS (SELECT 1 FROM dw.FactSales f WHERE f.OrderID = r.OrderID) THEN 'update' ELSE 'insert' END,
               r.ChangeSeq, NULL,
               CASE WHEN r.IsTestData = 1 THEN 'LAB record' ELSE NULL END
        FROM stg.Reviews r WHERE r.BatchID = @BatchID;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    /* Staging summary for the batch */
    SELECT 'stg.Orders'              AS StagedTable, COUNT(*) AS RowsStaged, SUM(CAST(IsTestData AS INT)) AS LabRows FROM stg.Orders              WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.OrderItems',          COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.OrderItems          WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.Customers',           COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.Customers           WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.Products',            COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.Products            WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.Sellers',             COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.Sellers             WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.CategoryTranslation', COUNT(*), 0                           FROM stg.CategoryTranslation WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.Payments',            COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.Payments            WHERE BatchID = @BatchID
    UNION ALL SELECT 'stg.Reviews',             COUNT(*), SUM(CAST(IsTestData AS INT)) FROM stg.Reviews             WHERE BatchID = @BatchID;
END
GO

PRINT 'Script 07 done: etl.usp_PrepareBatch created. Run it for B1, B2, B3 before each load.';
GO
