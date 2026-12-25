/* =====================================================================
   Olist Data Warehouse Project - Script 03
   ETL control tables (etl schema) and staging tables (stg schema).

   Control tables
     etl.BatchStatus     one row per batch: status, attempt, error text
     etl.LoadLog         one row per step per run: counts and messages
     etl.ProcessedChange every staged change that was applied (replay key)
     etl.RejectLog       rows kept in staging but excluded from the load
     etl.ChangeLog       SCD events: Type 0 ignored / Type 1 applied / Type 2
     etl.BatchManifest   what each batch contains: table, key, operation, sequence
     etl.Watermark       last successfully processed batch

   Staging tables
     One table per source table plus the audit columns:
       BatchID     which batch delivered the row
       ChangeSeq   IDENTITY: the change sequence inside the batch
                   (higher = later change, used to pick the effective row)
       ReceivedAt  when the row was staged
       IsRejected  set by the validation step; rejected rows stay here
       RejectReason
     No unique constraints on business keys: duplicates arrive as data and
     are handled (and logged) by the validation step, not by the loader.
   ===================================================================== */

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   3.1 Control tables
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'etl.BatchStatus', N'U') IS NULL
CREATE TABLE etl.BatchStatus
(
    BatchID     VARCHAR(10)      NOT NULL CONSTRAINT PK_etl_BatchStatus PRIMARY KEY,
    BatchName   NVARCHAR(100)    NOT NULL,
    Status      VARCHAR(20)      NOT NULL CONSTRAINT DF_etl_BatchStatus_Status DEFAULT 'PENDING',
    AttemptNo   INT              NOT NULL CONSTRAINT DF_etl_BatchStatus_Attempt DEFAULT 0,
    StartedAt   DATETIME2(0)     NULL,
    EndedAt     DATETIME2(0)     NULL,
    LastRunID   UNIQUEIDENTIFIER NULL,
    ErrorText   NVARCHAR(2000)   NULL,
    CONSTRAINT CK_etl_BatchStatus_Status CHECK (Status IN ('PENDING', 'RUNNING', 'SUCCESS', 'FAILED'))
);
GO

IF OBJECT_ID(N'etl.LoadLog', N'U') IS NULL
CREATE TABLE etl.LoadLog
(
    LogID        BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_LoadLog PRIMARY KEY,
    BatchID      VARCHAR(10)      NOT NULL,
    RunID        UNIQUEIDENTIFIER NOT NULL,
    AttemptNo    INT              NOT NULL,
    StepName     NVARCHAR(100)    NOT NULL,
    TableName    NVARCHAR(200)    NULL,
    RowsRead     INT              NULL,
    RowsInserted INT              NULL,
    RowsUpdated  INT              NULL,
    RowsRejected INT              NULL,
    Status       VARCHAR(20)      NOT NULL,          -- STARTED / OK / WARNING / FAILED / SKIPPED
    Message      NVARCHAR(1000)   NULL,
    LoggedAt     DATETIME2(0)     NOT NULL CONSTRAINT DF_etl_LoadLog_LoggedAt DEFAULT SYSDATETIME()
);
GO

IF OBJECT_ID(N'etl.ProcessedChange', N'U') IS NULL
CREATE TABLE etl.ProcessedChange
(
    BatchID     VARCHAR(10)      NOT NULL,
    TableName   NVARCHAR(200)    NOT NULL,
    SourceKey   NVARCHAR(200)    NOT NULL,
    ChangeSeq   INT              NOT NULL,
    Operation   VARCHAR(20)      NOT NULL,
    ProcessedAt DATETIME2(0)     NOT NULL CONSTRAINT DF_etl_ProcessedChange_ProcessedAt DEFAULT SYSDATETIME(),
    RunID       UNIQUEIDENTIFIER NULL,
    CONSTRAINT PK_etl_ProcessedChange PRIMARY KEY (BatchID, TableName, SourceKey, ChangeSeq)
);
GO

IF OBJECT_ID(N'etl.RejectLog', N'U') IS NULL
CREATE TABLE etl.RejectLog
(
    RejectID  BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_RejectLog PRIMARY KEY,
    BatchID   VARCHAR(10)      NOT NULL,
    TableName NVARCHAR(200)    NOT NULL,
    SourceKey NVARCHAR(200)    NULL,
    Reason    NVARCHAR(400)    NOT NULL,
    RawRow    NVARCHAR(2000)   NULL,
    LoggedAt  DATETIME2(0)     NOT NULL CONSTRAINT DF_etl_RejectLog_LoggedAt DEFAULT SYSDATETIME(),
    RunID     UNIQUEIDENTIFIER NULL
);
GO

IF OBJECT_ID(N'etl.ChangeLog', N'U') IS NULL
CREATE TABLE etl.ChangeLog
(
    ChangeID      BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_ChangeLog PRIMARY KEY,
    BatchID       VARCHAR(10)      NOT NULL,
    TableName     NVARCHAR(100)    NOT NULL,
    SourceKey     NVARCHAR(200)    NOT NULL,
    ChangeType    VARCHAR(30)      NOT NULL,   -- TYPE0_IGNORED / TYPE1_APPLIED / TYPE2_NEW_VERSION / TYPE2_IGNORED
    AttributeName NVARCHAR(100)    NULL,
    OldValue      NVARCHAR(400)    NULL,
    NewValue      NVARCHAR(400)    NULL,
    EffectiveFrom DATETIME2(0)     NULL,
    Applied       BIT              NOT NULL,
    LoggedAt      DATETIME2(0)     NOT NULL CONSTRAINT DF_etl_ChangeLog_LoggedAt DEFAULT SYSDATETIME(),
    RunID         UNIQUEIDENTIFIER NULL
);
GO

IF OBJECT_ID(N'etl.BatchManifest', N'U') IS NULL
CREATE TABLE etl.BatchManifest
(
    ManifestID    BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_BatchManifest PRIMARY KEY,
    BatchID       VARCHAR(10)      NOT NULL,
    TableName     NVARCHAR(200)    NOT NULL,
    SourceKey     NVARCHAR(200)    NOT NULL,
    Operation     VARCHAR(20)      NOT NULL,   -- insert / update
    ChangeSeq     INT              NOT NULL,
    EffectiveFrom DATETIME2(0)     NULL,
    Note          NVARCHAR(400)    NULL,
    CONSTRAINT UQ_etl_BatchManifest UNIQUE (BatchID, TableName, SourceKey, ChangeSeq)
);
GO

IF OBJECT_ID(N'etl.Watermark', N'U') IS NULL
CREATE TABLE etl.Watermark
(
    WatermarkID          INT           NOT NULL CONSTRAINT PK_etl_Watermark PRIMARY KEY,
    LastSuccessfulBatchID VARCHAR(10)  NULL,
    UpdatedAt            DATETIME2(0)  NULL
);
GO

IF NOT EXISTS (SELECT 1 FROM etl.Watermark WHERE WatermarkID = 1)
    INSERT INTO etl.Watermark (WatermarkID, LastSuccessfulBatchID, UpdatedAt) VALUES (1, NULL, NULL);
GO

/* Batch rows for the three required batches. */
MERGE etl.BatchStatus AS tgt
USING (VALUES
        ('B1', N'Initial load - orders purchased in 2017',                     'PENDING'),
        ('B2', N'Incremental - orders purchased 2018-01-01 .. 2018-06-30',     'PENDING'),
        ('B3', N'Incremental - orders purchased 2018-07-01 .. 2018-08-31',     'PENDING')
      ) AS src (BatchID, BatchName, Status)
   ON tgt.BatchID = src.BatchID
WHEN MATCHED THEN UPDATE SET BatchName = src.BatchName
WHEN NOT MATCHED BY TARGET THEN INSERT (BatchID, BatchName, Status) VALUES (src.BatchID, src.BatchName, src.Status);
GO

/* ---------------------------------------------------------------------
   3.2 Staging tables
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'stg.Orders', N'U') IS NULL
CREATE TABLE stg.Orders
(
    BatchID                  VARCHAR(10)   NOT NULL,
    ChangeSeq                INT           IDENTITY(1,1) NOT NULL,
    OrderID                  NVARCHAR(64)  NULL,
    CustomerID               NVARCHAR(64)  NULL,
    OrderStatus              NVARCHAR(30)  NULL,
    OrderPurchaseTimestamp   NVARCHAR(40)  NULL,
    OrderApprovedAt          NVARCHAR(40)  NULL,
    OrderDeliveredCarrierDate NVARCHAR(40) NULL,
    OrderDeliveredCustomerDate NVARCHAR(40) NULL,
    OrderEstimatedDeliveryDate NVARCHAR(40) NULL,
    IsTestData               BIT           NOT NULL CONSTRAINT DF_stg_Orders_IsTestData DEFAULT 0,
    ReceivedAt               DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Orders_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected               BIT           NOT NULL CONSTRAINT DF_stg_Orders_IsRejected DEFAULT 0,
    RejectReason             NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Orders PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Orders_OrderID ON stg.Orders (BatchID, OrderID);
GO

IF OBJECT_ID(N'stg.OrderItems', N'U') IS NULL
CREATE TABLE stg.OrderItems
(
    BatchID            VARCHAR(10)   NOT NULL,
    ChangeSeq          INT           IDENTITY(1,1) NOT NULL,
    OrderID            NVARCHAR(64)  NULL,
    OrderItemID        NVARCHAR(10)  NULL,
    ProductID          NVARCHAR(64)  NULL,
    SellerID           NVARCHAR(64)  NULL,
    ShippingLimitDate  NVARCHAR(40)  NULL,
    Price              NVARCHAR(30)  NULL,
    FreightValue       NVARCHAR(30)  NULL,
    IsTestData         BIT           NOT NULL CONSTRAINT DF_stg_OrderItems_IsTestData DEFAULT 0,
    ReceivedAt         DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_OrderItems_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected         BIT           NOT NULL CONSTRAINT DF_stg_OrderItems_IsRejected DEFAULT 0,
    RejectReason       NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_OrderItems PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_OrderItems_OrderID ON stg.OrderItems (BatchID, OrderID, OrderItemID);
GO

IF OBJECT_ID(N'stg.Customers', N'U') IS NULL
CREATE TABLE stg.Customers
(
    BatchID               VARCHAR(10)   NOT NULL,
    ChangeSeq             INT           IDENTITY(1,1) NOT NULL,
    CustomerID            NVARCHAR(64)  NULL,
    CustomerUniqueID      NVARCHAR(64)  NULL,
    CustomerZipCodePrefix NVARCHAR(20)  NULL,
    CustomerCity          NVARCHAR(100) NULL,
    CustomerState         NVARCHAR(10)  NULL,
    IsTestData            BIT           NOT NULL CONSTRAINT DF_stg_Customers_IsTestData DEFAULT 0,
    ReceivedAt            DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Customers_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected            BIT           NOT NULL CONSTRAINT DF_stg_Customers_IsRejected DEFAULT 0,
    RejectReason          NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Customers PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Customers_CustomerID ON stg.Customers (BatchID, CustomerID);
GO

IF OBJECT_ID(N'stg.Products', N'U') IS NULL
CREATE TABLE stg.Products
(
    BatchID                  VARCHAR(10)   NOT NULL,
    ChangeSeq                INT           IDENTITY(1,1) NOT NULL,
    ProductID                NVARCHAR(64)  NULL,
    ProductCategoryName      NVARCHAR(100) NULL,
    ProductNameLength        NVARCHAR(20)  NULL,
    ProductDescriptionLength NVARCHAR(20)  NULL,
    ProductPhotosQty         NVARCHAR(20)  NULL,
    ProductWeightG           NVARCHAR(20)  NULL,
    ProductLengthCm          NVARCHAR(20)  NULL,
    ProductHeightCm          NVARCHAR(20)  NULL,
    ProductWidthCm           NVARCHAR(20)  NULL,
    IsTestData               BIT           NOT NULL CONSTRAINT DF_stg_Products_IsTestData DEFAULT 0,
    ReceivedAt               DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Products_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected               BIT           NOT NULL CONSTRAINT DF_stg_Products_IsRejected DEFAULT 0,
    RejectReason             NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Products PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Products_ProductID ON stg.Products (BatchID, ProductID);
GO

IF OBJECT_ID(N'stg.Sellers', N'U') IS NULL
CREATE TABLE stg.Sellers
(
    BatchID               VARCHAR(10)   NOT NULL,
    ChangeSeq             INT           IDENTITY(1,1) NOT NULL,
    SellerID              NVARCHAR(64)  NULL,
    SellerZipCodePrefix   NVARCHAR(20)  NULL,
    SellerCity            NVARCHAR(100) NULL,
    SellerState           NVARCHAR(10)  NULL,
    OriginalSellerState   NVARCHAR(10)  NULL,   -- Type 0 seed; an incoming change is ignored
    EffectiveFrom         DATETIME2(0)  NULL,   -- business-effective date for this state
    ChangeKind            VARCHAR(20)   NULL,   -- baseline / relocation
    IsTestData            BIT           NOT NULL CONSTRAINT DF_stg_Sellers_IsTestData DEFAULT 0,
    ReceivedAt            DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Sellers_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected            BIT           NOT NULL CONSTRAINT DF_stg_Sellers_IsRejected DEFAULT 0,
    RejectReason          NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Sellers PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Sellers_SellerID ON stg.Sellers (BatchID, SellerID);
GO

IF OBJECT_ID(N'stg.CategoryTranslation', N'U') IS NULL
CREATE TABLE stg.CategoryTranslation
(
    BatchID         VARCHAR(10)   NOT NULL,
    ChangeSeq       INT           IDENTITY(1,1) NOT NULL,
    CategoryCode    NVARCHAR(100) NULL,
    CategoryEnglish NVARCHAR(100) NULL,
    ChangeKind      VARCHAR(20)   NULL,   -- baseline / correction
    ReceivedAt      DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_CategoryTranslation_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected      BIT           NOT NULL CONSTRAINT DF_stg_CategoryTranslation_IsRejected DEFAULT 0,
    RejectReason    NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_CategoryTranslation PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_CategoryTranslation_Code ON stg.CategoryTranslation (BatchID, CategoryCode);
GO

IF OBJECT_ID(N'stg.Payments', N'U') IS NULL
CREATE TABLE stg.Payments
(
    BatchID             VARCHAR(10)   NOT NULL,
    ChangeSeq           INT           IDENTITY(1,1) NOT NULL,
    OrderID             NVARCHAR(64)  NULL,
    PaymentSequential   NVARCHAR(10)  NULL,
    PaymentType         NVARCHAR(30)  NULL,
    PaymentInstallments NVARCHAR(10)  NULL,
    PaymentValue        NVARCHAR(30)  NULL,
    IsTestData          BIT           NOT NULL CONSTRAINT DF_stg_Payments_IsTestData DEFAULT 0,
    ReceivedAt          DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Payments_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected          BIT           NOT NULL CONSTRAINT DF_stg_Payments_IsRejected DEFAULT 0,
    RejectReason        NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Payments PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Payments_OrderID ON stg.Payments (BatchID, OrderID);
GO

IF OBJECT_ID(N'stg.Reviews', N'U') IS NULL
CREATE TABLE stg.Reviews
(
    BatchID               VARCHAR(10)   NOT NULL,
    ChangeSeq             INT           IDENTITY(1,1) NOT NULL,
    ReviewID              NVARCHAR(64)  NULL,
    OrderID               NVARCHAR(64)  NULL,
    ReviewScore           NVARCHAR(10)  NULL,
    ReviewCommentTitle    NVARCHAR(200) NULL,
    ReviewCommentMessage  NVARCHAR(400) NULL,
    ReviewCreationDate    NVARCHAR(40)  NULL,
    ReviewAnswerTimestamp NVARCHAR(40)  NULL,
    IsTestData            BIT           NOT NULL CONSTRAINT DF_stg_Reviews_IsTestData DEFAULT 0,
    ReceivedAt            DATETIME2(0)  NOT NULL CONSTRAINT DF_stg_Reviews_ReceivedAt DEFAULT SYSDATETIME(),
    IsRejected            BIT           NOT NULL CONSTRAINT DF_stg_Reviews_IsRejected DEFAULT 0,
    RejectReason          NVARCHAR(400) NULL,
    CONSTRAINT PK_stg_Reviews PRIMARY KEY (BatchID, ChangeSeq)
);
GO
CREATE INDEX IX_stg_Reviews_OrderID ON stg.Reviews (BatchID, OrderID);
GO

PRINT 'Script 03 done: etl control tables and stg staging tables are in place.';
GO
