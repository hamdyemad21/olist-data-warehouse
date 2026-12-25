/* =====================================================================
   Olist Data Warehouse Project - Script 05
   Snowflake alternative (sf schema): the category is taken out of the
   product and stored once, in its own table.

     sf.DimCategory   one row per category code
     sf.DimProduct    one row per product, with CategoryKey (no label text)
     sf.vwFactSales   the same sales rows, reached through sf product keys

   Key mapping (documented answer to the brief's question):
     sf.DimProduct.ProductKey REUSES dw.DimProduct.ProductKey - same number,
     same product. The category is the only thing that moves out, so the two
     models can be compared row for row without a mapping table.
   Other dimensions (date, customer, seller, location) are shared with the
   star; this is a variation, not a second warehouse.
   ===================================================================== */

USE OlistDW_Project;
GO

IF OBJECT_ID(N'sf.DimCategory', N'U') IS NULL
CREATE TABLE sf.DimCategory
(
    CategoryKey     INT           IDENTITY(1,1) NOT NULL CONSTRAINT PK_sf_DimCategory PRIMARY KEY,
    CategoryCode    NVARCHAR(100) NOT NULL,
    CategoryEnglish NVARCHAR(100) NULL,   -- Type 1 attribute
    LoadedAt        DATETIME2(0)  NOT NULL CONSTRAINT DF_sf_DimCategory_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID   VARCHAR(10)   NULL,
    LastUpdatedAt   DATETIME2(0)  NULL,
    CONSTRAINT UQ_sf_DimCategory_Code UNIQUE (CategoryCode)
);
GO

IF OBJECT_ID(N'sf.DimProduct', N'U') IS NULL
CREATE TABLE sf.DimProduct
(
    ProductKey      INT          NOT NULL CONSTRAINT PK_sf_DimProduct PRIMARY KEY,   -- reuses dw.DimProduct.ProductKey
    ProductID       VARCHAR(64)  NOT NULL,
    CategoryKey     INT          NOT NULL,
    ProductWeightG  INT          NULL,
    ProductLengthCm INT          NULL,
    ProductHeightCm INT          NULL,
    ProductWidthCm  INT          NULL,
    CONSTRAINT UQ_sf_DimProduct_ProductID UNIQUE (ProductID),
    CONSTRAINT FK_sf_DimProduct_DimCategory FOREIGN KEY (CategoryKey) REFERENCES sf.DimCategory (CategoryKey)
);
GO

SET IDENTITY_INSERT sf.DimCategory ON;
IF NOT EXISTS (SELECT 1 FROM sf.DimCategory WHERE CategoryKey = 0)
    INSERT INTO sf.DimCategory (CategoryKey, CategoryCode, CategoryEnglish, LoadedAt, LoadedBatchID)
    VALUES (0, N'unknown', N'Unknown', SYSDATETIME(), NULL);
SET IDENTITY_INSERT sf.DimCategory OFF;
GO

/* The unknown product member, so sf.vwFactSales keeps the same sales rows as
   dw.FactSales even when a fact points at ProductKey 0. */
IF NOT EXISTS (SELECT 1 FROM sf.DimProduct WHERE ProductKey = 0)
    INSERT INTO sf.DimProduct (ProductKey, ProductID, CategoryKey, ProductWeightG,
                               ProductLengthCm, ProductHeightCm, ProductWidthCm)
    VALUES (0, 'UNKNOWN', 0, NULL, NULL, NULL, NULL);
GO

/* The snowflake sales view: same rows and measures as dw.FactSales. */
CREATE OR ALTER VIEW sf.vwFactSales
AS
SELECT f.SalesKey,
       f.OrderID,
       f.OrderItemID,
       f.PurchaseDateKey,
       sp.ProductKey,
       sp.CategoryKey,
       c.CategoryCode,
       c.CategoryEnglish,
       f.CustomerKey,
       f.SellerKey,
       f.DeliveryLocationKey,
       f.DeliveryDateKey,
       f.EstimatedDeliveryDateKey,
       f.ItemSalesAmount,
       f.FreightAmount,
       f.Quantity,
       f.IsTestData,
       f.LoadedBatchID
FROM dw.FactSales AS f
JOIN sf.DimProduct AS sp ON sp.ProductKey = f.ProductKey
JOIN sf.DimCategory AS c ON c.CategoryKey = sp.CategoryKey;
GO

/* ---------------------------------------------------------------------
   sf.usp_Refresh
   Keeps the snowflake copy in step with the star. Called by
   etl.usp_LoadBatch after the dimensions are loaded, so a Type 1 category
   correction lands in both models in the same transaction.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE sf.usp_Refresh
    @BatchID VARCHAR(10),
    @RunID   UNIQUEIDENTIFIER = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @InsCat INT = 0, @UpdCat INT = 0, @InsProd INT = 0;

    /* 1. new categories */
    INSERT INTO sf.DimCategory (CategoryCode, CategoryEnglish, LoadedAt, LoadedBatchID)
    SELECT src.CategoryCode, src.CategoryEnglish, SYSDATETIME(), @BatchID
    FROM (SELECT p.CategoryCode, MAX(p.CategoryEnglish) AS CategoryEnglish
          FROM dw.DimProduct p
          WHERE p.ProductKey <> 0 AND p.CategoryCode IS NOT NULL
          GROUP BY p.CategoryCode) AS src
    WHERE NOT EXISTS (SELECT 1 FROM sf.DimCategory c WHERE c.CategoryCode = src.CategoryCode);
    SET @InsCat = @@ROWCOUNT;

    /* 2. Type 1 category-label correction, applied to the normalized copy */
    UPDATE c
    SET CategoryEnglish = src.CategoryEnglish,
        LastUpdatedAt   = SYSDATETIME()
    FROM sf.DimCategory c
    JOIN (SELECT p.CategoryCode, MAX(p.CategoryEnglish) AS CategoryEnglish
          FROM dw.DimProduct p
          WHERE p.ProductKey <> 0 AND p.CategoryCode IS NOT NULL
          GROUP BY p.CategoryCode) AS src ON src.CategoryCode = c.CategoryCode
    WHERE ISNULL(c.CategoryEnglish, N'') <> ISNULL(src.CategoryEnglish, N'');
    SET @UpdCat = @@ROWCOUNT;

    /* 3. new products, pointed at their category */
    INSERT INTO sf.DimProduct (ProductKey, ProductID, CategoryKey, ProductWeightG, ProductLengthCm, ProductHeightCm, ProductWidthCm)
    SELECT p.ProductKey, p.ProductID, COALESCE(c.CategoryKey, 0),
           p.ProductWeightG, p.ProductLengthCm, p.ProductHeightCm, p.ProductWidthCm
    FROM dw.DimProduct p
    LEFT JOIN sf.DimCategory c ON c.CategoryCode = p.CategoryCode
    WHERE p.ProductKey <> 0
      AND NOT EXISTS (SELECT 1 FROM sf.DimProduct s WHERE s.ProductKey = p.ProductKey);
    SET @InsProd = @@ROWCOUNT;

    IF @RunID IS NOT NULL
        INSERT INTO etl.LoadLog (BatchID, RunID, AttemptNo, StepName, TableName, RowsRead, RowsInserted, RowsUpdated, RowsRejected, Status, Message)
        SELECT @BatchID, @RunID, ISNULL(AttemptNo, 1), N'03b_SNOWFLAKE', N'sf.DimCategory / sf.DimProduct',
               NULL, @InsCat + @InsProd, @UpdCat, 0, 'OK',
               CONCAT('Snowflake refresh: categories inserted ', @InsCat, ', labels corrected ', @UpdCat, ', products inserted ', @InsProd)
        FROM etl.BatchStatus WHERE BatchID = @BatchID;
END
GO

PRINT 'Script 05 done: snowflake alternative (sf schema) created.';
GO
