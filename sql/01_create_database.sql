/* =====================================================================
   Olist Data Warehouse Project - Script 01
   Create the database and the five schemas.

   Run order: 01 -> 02 -> 03 -> 04 -> 05 -> 06 -> 07 -> 08 -> 09 -> 10
   Run in SSMS, connected to your instance (for example DESKTOP-M81MDT8\Dell).
   ===================================================================== */

USE master;
GO

IF DB_ID(N'OlistDW_Project') IS NULL
BEGIN
    CREATE DATABASE OlistDW_Project;
    PRINT 'Database OlistDW_Project created.';
END
ELSE
    PRINT 'Database OlistDW_Project already exists - nothing to do.';
GO

USE OlistDW_Project;
GO

/* ---------------------------------------------------------------------
   Schemas
   src  : unchanged copy of the original CSV tables
   stg  : records received in each batch (changes + LAB test records)
   dw   : dimensions, FactSales, LAB-aware warehouse tables
   mart : reporting views built from dw
   etl  : batch control, load log, rejects, change log, batch manifest
   sf   : small snowflake alternative (category out of the product)
   --------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'src')
    EXEC (N'CREATE SCHEMA src AUTHORIZATION dbo;');
GO
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'stg')
    EXEC (N'CREATE SCHEMA stg AUTHORIZATION dbo;');
GO
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'dw')
    EXEC (N'CREATE SCHEMA dw AUTHORIZATION dbo;');
GO
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'mart')
    EXEC (N'CREATE SCHEMA mart AUTHORIZATION dbo;');
GO
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'etl')
    EXEC (N'CREATE SCHEMA etl AUTHORIZATION dbo;');
GO
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'sf')
    EXEC (N'CREATE SCHEMA sf AUTHORIZATION dbo;');
GO

SELECT s.name AS SchemaName,
       COUNT(o.object_id) AS ObjectsInSchema
FROM sys.schemas s
LEFT JOIN sys.objects o ON o.schema_id = s.schema_id
WHERE s.name IN ('src', 'stg', 'dw', 'mart', 'etl', 'sf')
GROUP BY s.name
ORDER BY s.name;
GO
