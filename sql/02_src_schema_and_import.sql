/* =====================================================================
   Olist Data Warehouse Project - Script 02
   Source area: one table per CSV file, exactly as delivered, plus a
   dataset-version record and a repeatable import script.

   The src tables keep every column as NVARCHAR (no keys, no constraints):
   they are an unchanged copy of the CSV extract, so bad or duplicate rows
   survive here and are handled later in stg/dw.
   ===================================================================== */

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   2.1 Source tables (CSV shape, all text)
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'src.Customers', N'U') IS NULL
CREATE TABLE src.Customers
(
    customer_id              NVARCHAR(64)  NULL,
    customer_unique_id       NVARCHAR(64)  NULL,
    customer_zip_code_prefix NVARCHAR(20)  NULL,
    customer_city            NVARCHAR(100) NULL,
    customer_state           NVARCHAR(10)  NULL
);
GO

IF OBJECT_ID(N'src.Orders', N'U') IS NULL
CREATE TABLE src.Orders
(
    order_id                      NVARCHAR(64) NULL,
    customer_id                   NVARCHAR(64) NULL,
    order_status                  NVARCHAR(30) NULL,
    order_purchase_timestamp      NVARCHAR(40) NULL,
    order_approved_at             NVARCHAR(40) NULL,
    order_delivered_carrier_date  NVARCHAR(40) NULL,
    order_delivered_customer_date NVARCHAR(40) NULL,
    order_estimated_delivery_date NVARCHAR(40) NULL
);
GO

IF OBJECT_ID(N'src.OrderItems', N'U') IS NULL
CREATE TABLE src.OrderItems
(
    order_id            NVARCHAR(64)  NULL,
    order_item_id       NVARCHAR(10)  NULL,
    product_id          NVARCHAR(64)  NULL,
    seller_id           NVARCHAR(64)  NULL,
    shipping_limit_date NVARCHAR(40)  NULL,
    price               NVARCHAR(30)  NULL,
    freight_value       NVARCHAR(30)  NULL
);
GO

IF OBJECT_ID(N'src.Products', N'U') IS NULL
CREATE TABLE src.Products
(
    product_id                 NVARCHAR(64)  NULL,
    product_category_name      NVARCHAR(100) NULL,
    product_name_lenght        NVARCHAR(20)  NULL,   -- spelling kept from the CSV
    product_description_lenght NVARCHAR(20)  NULL,   -- spelling kept from the CSV
    product_photos_qty         NVARCHAR(20)  NULL,
    product_weight_g           NVARCHAR(20)  NULL,
    product_length_cm          NVARCHAR(20)  NULL,
    product_height_cm          NVARCHAR(20)  NULL,
    product_width_cm           NVARCHAR(20)  NULL
);
GO

IF OBJECT_ID(N'src.Sellers', N'U') IS NULL
CREATE TABLE src.Sellers
(
    seller_id              NVARCHAR(64)  NULL,
    seller_zip_code_prefix NVARCHAR(20)  NULL,
    seller_city            NVARCHAR(100) NULL,
    seller_state           NVARCHAR(10)  NULL
);
GO

IF OBJECT_ID(N'src.CategoryTranslation', N'U') IS NULL
CREATE TABLE src.CategoryTranslation
(
    product_category_name         NVARCHAR(100) NULL,
    product_category_name_english NVARCHAR(100) NULL
);
GO

IF OBJECT_ID(N'src.Payments', N'U') IS NULL
CREATE TABLE src.Payments
(
    order_id             NVARCHAR(64) NULL,
    payment_sequential   NVARCHAR(10) NULL,
    payment_type         NVARCHAR(30) NULL,
    payment_installments NVARCHAR(10) NULL,
    payment_value        NVARCHAR(30) NULL
);
GO

IF OBJECT_ID(N'src.Reviews', N'U') IS NULL
CREATE TABLE src.Reviews
(
    review_id               NVARCHAR(64)  NULL,
    order_id                NVARCHAR(64)  NULL,
    review_score            NVARCHAR(10)  NULL,
    review_comment_title    NVARCHAR(200) NULL,
    review_comment_message  NVARCHAR(400) NULL,
    review_creation_date    NVARCHAR(40)  NULL,
    review_answer_timestamp NVARCHAR(40)  NULL
);
GO

/* Dataset version / import settings record (required by the brief) */
IF OBJECT_ID(N'src.DatasetInfo', N'U') IS NULL
CREATE TABLE src.DatasetInfo
(
    DatasetInfoID  INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_src_DatasetInfo PRIMARY KEY,
    DatasetVersion NVARCHAR(100) NOT NULL,
    DownloadedOn   DATE          NOT NULL,
    SourceUrl      NVARCHAR(300) NOT NULL,
    ImportedAt     DATETIME2(0)  NOT NULL CONSTRAINT DF_src_DatasetInfo_ImportedAt DEFAULT SYSDATETIME(),
    ImportSettings NVARCHAR(400) NULL
);
GO

/* ---------------------------------------------------------------------
   2.2 Import script

   Set @DataRoot to the folder that holds the eight CSV files.
   The SQL Server service account must be able to read that folder.
   Re-running this script empties src and reloads it from the files.

   Files expected (Kaggle: Brazilian E-Commerce Public Dataset by Olist):
     olist_customers_dataset.csv
     olist_orders_dataset.csv
     olist_order_items_dataset.csv
     olist_products_dataset.csv
     olist_sellers_dataset.csv
     product_category_name_translation.csv
     olist_order_payments_dataset.csv
     olist_order_reviews_dataset.csv

   Geolocation is optional and not imported.
   --------------------------------------------------------------------- */
DECLARE @DataRoot NVARCHAR(400) = N'C:\OlistData\';   -- <<< change this path
DECLARE @ImportSettings NVARCHAR(400) =
        N'BULK INSERT, FORMAT=CSV, FIRSTROW=2, FIELDQUOTE=", ROWTERMINATOR=0x0a, CODEPAGE=65001, TABLOCK';

DECLARE @Files TABLE
(
    Seq       INT           NOT NULL,
    TableName NVARCHAR(200) NOT NULL,
    FileName  NVARCHAR(200) NOT NULL
);

INSERT INTO @Files (Seq, TableName, FileName) VALUES
    (1, N'src.Customers',           N'olist_customers_dataset.csv'),
    (2, N'src.Orders',              N'olist_orders_dataset.csv'),
    (3, N'src.OrderItems',          N'olist_order_items_dataset.csv'),
    (4, N'src.Products',            N'olist_products_dataset.csv'),
    (5, N'src.Sellers',             N'olist_sellers_dataset.csv'),
    (6, N'src.CategoryTranslation', N'product_category_name_translation.csv'),
    (7, N'src.Payments',            N'olist_order_payments_dataset.csv'),
    (8, N'src.Reviews',             N'olist_order_reviews_dataset.csv');

DECLARE @TableName NVARCHAR(200), @FileName NVARCHAR(200), @Sql NVARCHAR(MAX);

DECLARE file_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT TableName, FileName FROM @Files ORDER BY Seq;

OPEN file_cursor;
FETCH NEXT FROM file_cursor INTO @TableName, @FileName;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @Sql = N'TRUNCATE TABLE ' + @TableName + N';';
    EXEC sys.sp_executesql @Sql;

    SET @Sql = N'BULK INSERT ' + @TableName + N' FROM N''' + @DataRoot + @FileName + N''''
             + N' WITH (FORMAT = ''CSV'', FIRSTROW = 2, FIELDQUOTE = ''"'', '
             + N'       ROWTERMINATOR = ''0x0a'', CODEPAGE = ''65001'', TABLOCK);';
    EXEC sys.sp_executesql @Sql;

    PRINT 'Imported ' + @FileName + N' into ' + @TableName;

    FETCH NEXT FROM file_cursor INTO @TableName, @FileName;
END

CLOSE file_cursor;
DEALLOCATE file_cursor;
GO

/* Line-ending cleanup.
   The import reads rows with ROWTERMINATOR = 0x0a. If a CSV uses Windows
   line endings, every last field of a row keeps a trailing carriage return,
   which would break the timestamp and amount conversions later. Removing
   CHAR(13) here is a no-op for files that already use plain LF.
   The CSV files on disk are never modified; only this copy is cleaned. */
DECLARE @CleanSql NVARCHAR(MAX) = N'';

SELECT @CleanSql = @CleanSql
                 + N'UPDATE ' + QUOTENAME(s.name) + N'.' + QUOTENAME(t.name)
                 + N' SET ' + QUOTENAME(c.name) + N' = REPLACE(' + QUOTENAME(c.name) + N', CHAR(13), N'''');'
                 + CHAR(10)
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
JOIN sys.columns AS c ON c.object_id = t.object_id
JOIN sys.types   AS ty ON ty.user_type_id = c.user_type_id
WHERE s.name = N'src'
  AND ty.name = N'nvarchar'
  AND t.name <> N'DatasetInfo';

IF LEN(@CleanSql) > 0
    EXEC sys.sp_executesql @CleanSql;

/* Record the dataset version and the import settings used. */
INSERT INTO src.DatasetInfo (DatasetVersion, DownloadedOn, SourceUrl, ImportSettings)
VALUES (N'Brazilian E-Commerce Public Dataset by Olist (2016-2018 release, CC BY-NC-SA 4.0)',
        CAST('2026-12-25' AS DATE),
        N'https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce',
        N'BULK INSERT, FORMAT=CSV, FIRSTROW=2, FIELDQUOTE=", ROWTERMINATOR=0x0a, CODEPAGE=65001');
GO

/* Row counts after the import - keep this output with your evidence. */
SELECT 'src.Customers'           AS TableName, COUNT(*) AS RowCount FROM src.Customers
UNION ALL SELECT 'src.Orders',              COUNT(*) FROM src.Orders
UNION ALL SELECT 'src.OrderItems',          COUNT(*) FROM src.OrderItems
UNION ALL SELECT 'src.Products',            COUNT(*) FROM src.Products
UNION ALL SELECT 'src.Sellers',             COUNT(*) FROM src.Sellers
UNION ALL SELECT 'src.CategoryTranslation', COUNT(*) FROM src.CategoryTranslation
UNION ALL SELECT 'src.Payments',            COUNT(*) FROM src.Payments
UNION ALL SELECT 'src.Reviews',             COUNT(*) FROM src.Reviews;
GO
