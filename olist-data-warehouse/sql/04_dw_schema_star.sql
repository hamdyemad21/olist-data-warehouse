/* =====================================================================
   Olist Data Warehouse Project - Script 04
   The warehouse model: Star schema (dw schema).

     dw.DimDate              one row per calendar date (+ unknown member 0)
     dw.DimProduct           one row per ProductID
     dw.DimCustomer          one row per customer_unique_id
     dw.DimSeller            one row per seller VERSION (SCD Type 2)
     dw.DimDeliveryLocation  one row per normalized (City, State)
     dw.FactSales            one row per item in a delivered order

   Keys
     Surrogate keys are warehouse-generated integers (IDENTITY).
     Key 0 in every dimension is the unknown member, used when a fact row
     has a valid measure but a missing descriptive attribute.
     DateKey is YYYYMMDD (integer), so 0 is not a real date: the unknown
     date member is DateKey 0 = 1900-01-01 and is documented as such.
   ===================================================================== */

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   4.1 Text normalisation helper
   Used for city / state / category values so that the same value written
   with different case or spacing matches one warehouse member.
   City names are lowercased and trimmed; state codes are uppercased. The
   default case-insensitive collation then matches them regardless of how
   the source file capitalised them.
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION etl.fnNormalizeText (@Value NVARCHAR(200))
RETURNS NVARCHAR(200)
AS
BEGIN
    DECLARE @v NVARCHAR(200) = LOWER(LTRIM(RTRIM(@Value)));

    WHILE CHARINDEX(N'  ', @v) > 0
        SET @v = REPLACE(@v, N'  ', N' ');

    IF @v = N'' SET @v = NULL;
    RETURN @v;
END
GO

/* ---------------------------------------------------------------------
   4.2 Dimensions
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dw.DimDate', N'U') IS NULL
CREATE TABLE dw.DimDate
(
    DateKey        INT          NOT NULL CONSTRAINT PK_dw_DimDate PRIMARY KEY,
    DateValue      DATE         NOT NULL,
    [Day]          TINYINT      NOT NULL,
    [Month]        TINYINT      NOT NULL,
    [Quarter]      TINYINT      NOT NULL,
    [Year]         SMALLINT     NOT NULL,
    MonthName      VARCHAR(20)  NOT NULL,
    DayName        VARCHAR(20)  NOT NULL,
    MonthStartDate DATE         NOT NULL,
    IsWeekend      BIT          NOT NULL,
    IsUnknown      BIT          NOT NULL CONSTRAINT DF_dw_DimDate_IsUnknown DEFAULT 0,
    CONSTRAINT UQ_dw_DimDate_DateValue UNIQUE (DateValue)
);
GO

IF OBJECT_ID(N'dw.DimProduct', N'U') IS NULL
CREATE TABLE dw.DimProduct
(
    ProductKey        INT           IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimProduct PRIMARY KEY,
    ProductID         VARCHAR(64)   NOT NULL,
    CategoryCode      NVARCHAR(100) NULL,
    CategoryEnglish   NVARCHAR(100) NULL,   -- Type 1 attribute
    ProductWeightG    INT           NULL,
    ProductLengthCm   INT           NULL,
    ProductHeightCm   INT           NULL,
    ProductWidthCm    INT           NULL,
    LoadedAt          DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_DimProduct_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID     VARCHAR(10)   NULL,
    LastUpdatedAt     DATETIME2(0)  NULL,
    CONSTRAINT UQ_dw_DimProduct_ProductID UNIQUE (ProductID)
);
GO

IF OBJECT_ID(N'dw.DimCustomer', N'U') IS NULL
CREATE TABLE dw.DimCustomer
(
    CustomerKey       INT           IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimCustomer PRIMARY KEY,
    BusinessCustomerID VARCHAR(64)  NOT NULL,          -- customer_unique_id (the person)
    LoadedAt          DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_DimCustomer_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID     VARCHAR(10)   NULL,
    CONSTRAINT UQ_dw_DimCustomer_BusinessCustomerID UNIQUE (BusinessCustomerID)
);
GO

IF OBJECT_ID(N'dw.DimSeller', N'U') IS NULL
CREATE TABLE dw.DimSeller
(
    SellerKey           INT           IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimSeller PRIMARY KEY,
    SellerID            VARCHAR(64)   NOT NULL,
    City                NVARCHAR(100) NULL,
    State               NVARCHAR(10)  NULL,
    OriginalSellerState NVARCHAR(10)  NULL,  -- SCD Type 0
    ValidFrom           DATETIME2(0)  NOT NULL,   -- inclusive
    ValidTo             DATETIME2(0)  NOT NULL,   -- exclusive; 9999-12-31 for the current row
    IsCurrent           BIT           NOT NULL,
    LoadedAt            DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_DimSeller_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID       VARCHAR(10)   NULL,
    CONSTRAINT CK_dw_DimSeller_Period CHECK (ValidFrom < ValidTo)
);
GO
/* Exactly one current row per seller, but a seller may have many versions. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UX_dw_DimSeller_Current' AND object_id = OBJECT_ID(N'dw.DimSeller'))
    CREATE UNIQUE INDEX UX_dw_DimSeller_Current ON dw.DimSeller (SellerID) WHERE IsCurrent = 1;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dw_DimSeller_SellerPeriod' AND object_id = OBJECT_ID(N'dw.DimSeller'))
    CREATE INDEX IX_dw_DimSeller_SellerPeriod ON dw.DimSeller (SellerID, ValidFrom, ValidTo) INCLUDE (SellerKey, City, State);
GO

IF OBJECT_ID(N'dw.DimDeliveryLocation', N'U') IS NULL
CREATE TABLE dw.DimDeliveryLocation
(
    DeliveryLocationKey INT           IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimDeliveryLocation PRIMARY KEY,
    City                NVARCHAR(100) NULL,
    State               NVARCHAR(10)  NULL,
    LoadedAt            DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_DimDeliveryLocation_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID       VARCHAR(10)   NULL,
    CONSTRAINT UQ_dw_DimDeliveryLocation_CityState UNIQUE (City, State)
);
GO

/* ---------------------------------------------------------------------
   4.3 Fact table
   Grain: one row per order item (OrderID, OrderItemID) of a delivered order.
   Quantity is 1 per item row: order_item_id is a sequence, not a quantity.
   DeliveryDateKey / EstimatedDeliveryDateKey are order-level attributes
   carried on the item row (one delivery per order), so they never break the
   grain; they let DimDate cover delivery dates without a second fact table.
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dw.FactSales', N'U') IS NULL
CREATE TABLE dw.FactSales
(
    SalesKey                 BIGINT        IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactSales PRIMARY KEY,
    OrderID                  VARCHAR(64)   NOT NULL,
    OrderItemID              INT           NOT NULL,
    PurchaseDateKey          INT           NOT NULL,
    ProductKey               INT           NOT NULL,
    CustomerKey              INT           NOT NULL,
    SellerKey                INT           NOT NULL,
    DeliveryLocationKey      INT           NOT NULL,
    DeliveryDateKey          INT           NULL,
    EstimatedDeliveryDateKey INT           NULL,
    ItemSalesAmount          DECIMAL(18,2) NOT NULL,
    FreightAmount            DECIMAL(18,2) NOT NULL,
    Quantity                 INT           NOT NULL CONSTRAINT DF_dw_FactSales_Quantity DEFAULT 1,
    IsTestData               BIT           NOT NULL CONSTRAINT DF_dw_FactSales_IsTestData DEFAULT 0,
    LoadedAt                 DATETIME2(0)  NOT NULL CONSTRAINT DF_dw_FactSales_LoadedAt DEFAULT SYSDATETIME(),
    LoadedBatchID            VARCHAR(10)   NOT NULL,
    UpdatedAt                DATETIME2(0)  NULL,
    CONSTRAINT UQ_dw_FactSales_SourcePair UNIQUE (OrderID, OrderItemID),
    CONSTRAINT CK_dw_FactSales_Quantity CHECK (Quantity = 1),
    CONSTRAINT CK_dw_FactSales_Amounts CHECK (ItemSalesAmount >= 0 AND FreightAmount >= 0),
    CONSTRAINT FK_dw_FactSales_DimDate FOREIGN KEY (PurchaseDateKey) REFERENCES dw.DimDate (DateKey),
    CONSTRAINT FK_dw_FactSales_DimDateDelivery FOREIGN KEY (DeliveryDateKey) REFERENCES dw.DimDate (DateKey),
    CONSTRAINT FK_dw_FactSales_DimDateEstimated FOREIGN KEY (EstimatedDeliveryDateKey) REFERENCES dw.DimDate (DateKey),
    CONSTRAINT FK_dw_FactSales_DimProduct FOREIGN KEY (ProductKey) REFERENCES dw.DimProduct (ProductKey),
    CONSTRAINT FK_dw_FactSales_DimCustomer FOREIGN KEY (CustomerKey) REFERENCES dw.DimCustomer (CustomerKey),
    CONSTRAINT FK_dw_FactSales_DimSeller FOREIGN KEY (SellerKey) REFERENCES dw.DimSeller (SellerKey),
    CONSTRAINT FK_dw_FactSales_DimDeliveryLocation FOREIGN KEY (DeliveryLocationKey) REFERENCES dw.DimDeliveryLocation (DeliveryLocationKey)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dw_FactSales_PurchaseDateKey' AND object_id = OBJECT_ID(N'dw.FactSales'))
    CREATE INDEX IX_dw_FactSales_PurchaseDateKey ON dw.FactSales (PurchaseDateKey) INCLUDE (ItemSalesAmount, FreightAmount, OrderID);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dw_FactSales_ProductKey' AND object_id = OBJECT_ID(N'dw.FactSales'))
    CREATE INDEX IX_dw_FactSales_ProductKey ON dw.FactSales (ProductKey);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_dw_FactSales_SellerKey' AND object_id = OBJECT_ID(N'dw.FactSales'))
    CREATE INDEX IX_dw_FactSales_SellerKey ON dw.FactSales (SellerKey);
GO

/* ---------------------------------------------------------------------
   4.4 Calendar population 2016-01-01 .. 2019-12-31
   Covers every purchase date in scope (2017-01-01 .. 2018-08-31) and every
   later delivery / review date carried by the facts.
   --------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM dw.DimDate WHERE DateKey = 0)
    INSERT INTO dw.DimDate (DateKey, DateValue, [Day], [Month], [Quarter], [Year], MonthName, DayName, MonthStartDate, IsWeekend, IsUnknown)
    VALUES (0, CAST('1900-01-01' AS DATE), 1, 1, 1, 1900, 'Unknown', 'Unknown', CAST('1900-01-01' AS DATE), 0, 1);
GO

IF NOT EXISTS (SELECT 1 FROM dw.DimDate WHERE DateKey <> 0)
BEGIN
    ;WITH Calendar AS
    (
        SELECT CAST('2016-01-01' AS DATE) AS DateValue
        UNION ALL
        SELECT DATEADD(DAY, 1, DateValue)
        FROM Calendar
        WHERE DateValue < CAST('2019-12-31' AS DATE)
    )
    INSERT INTO dw.DimDate (DateKey, DateValue, [Day], [Month], [Quarter], [Year], MonthName, DayName, MonthStartDate, IsWeekend, IsUnknown)
    SELECT CONVERT(INT, CONVERT(CHAR(8), DateValue, 112)),
           DateValue,
           DATEPART(DAY, DateValue),
           DATEPART(MONTH, DateValue),
           DATEPART(QUARTER, DateValue),
           DATEPART(YEAR, DateValue),
           DATENAME(MONTH, DateValue),
           DATENAME(WEEKDAY, DateValue),
           DATEADD(MONTH, DATEDIFF(MONTH, 0, DateValue), 0),
           CASE WHEN DATEPART(WEEKDAY, DateValue) IN (1, 7) THEN 1 ELSE 0 END,
           0
    FROM Calendar
    OPTION (MAXRECURSION 0);
END
GO

/* ---------------------------------------------------------------------
   4.5 Unknown members (key 0)
   A fact row whose parent product / seller / customer / city is missing
   keeps its measures and points at key 0 instead of being dropped.
   --------------------------------------------------------------------- */
SET IDENTITY_INSERT dw.DimProduct ON;
IF NOT EXISTS (SELECT 1 FROM dw.DimProduct WHERE ProductKey = 0)
    INSERT INTO dw.DimProduct (ProductKey, ProductID, CategoryCode, CategoryEnglish, LoadedAt, LoadedBatchID)
    VALUES (0, 'UNKNOWN', N'unknown', N'Unknown', SYSDATETIME(), NULL);
SET IDENTITY_INSERT dw.DimProduct OFF;
GO

SET IDENTITY_INSERT dw.DimCustomer ON;
IF NOT EXISTS (SELECT 1 FROM dw.DimCustomer WHERE CustomerKey = 0)
    INSERT INTO dw.DimCustomer (CustomerKey, BusinessCustomerID, LoadedAt, LoadedBatchID)
    VALUES (0, 'UNKNOWN', SYSDATETIME(), NULL);
SET IDENTITY_INSERT dw.DimCustomer OFF;
GO

SET IDENTITY_INSERT dw.DimSeller ON;
IF NOT EXISTS (SELECT 1 FROM dw.DimSeller WHERE SellerKey = 0)
    INSERT INTO dw.DimSeller (SellerKey, SellerID, City, State, OriginalSellerState, ValidFrom, ValidTo, IsCurrent, LoadedAt, LoadedBatchID)
    VALUES (0, 'UNKNOWN', N'unknown', N'UN', N'UN', CAST('1900-01-01' AS DATETIME2(0)), CAST('9999-12-31' AS DATETIME2(0)), 1, SYSDATETIME(), NULL);
SET IDENTITY_INSERT dw.DimSeller OFF;
GO

SET IDENTITY_INSERT dw.DimDeliveryLocation ON;
IF NOT EXISTS (SELECT 1 FROM dw.DimDeliveryLocation WHERE DeliveryLocationKey = 0)
    INSERT INTO dw.DimDeliveryLocation (DeliveryLocationKey, City, State, LoadedAt, LoadedBatchID)
    VALUES (0, N'unknown', N'UN', SYSDATETIME(), NULL);
SET IDENTITY_INSERT dw.DimDeliveryLocation OFF;
GO

/* ---------------------------------------------------------------------
   4.6 Model summary - keep this output as evidence for the report
   --------------------------------------------------------------------- */
SELECT 'dw.DimDate'             AS TableName, COUNT(*) AS RowCount FROM dw.DimDate
UNION ALL SELECT 'dw.DimProduct',            COUNT(*) FROM dw.DimProduct
UNION ALL SELECT 'dw.DimCustomer',           COUNT(*) FROM dw.DimCustomer
UNION ALL SELECT 'dw.DimSeller',             COUNT(*) FROM dw.DimSeller
UNION ALL SELECT 'dw.DimDeliveryLocation',   COUNT(*) FROM dw.DimDeliveryLocation
UNION ALL SELECT 'dw.FactSales',             COUNT(*) FROM dw.FactSales;
GO

PRINT 'Script 04 done: star schema created and the calendar is populated.';
GO
