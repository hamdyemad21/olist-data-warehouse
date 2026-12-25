/* =====================================================================
   Olist Data Warehouse Project - Script 06
   Reporting views (mart schema).

   Every view reads dw tables only. They report BUSINESS data, so they
   filter IsTestData = 0; the LAB test records are read straight from dw in
   script 10 with IsTestData = 1, so synthetic rows never reach a business
   total.

   Measures used here (see README data dictionary):
     Sales        = SUM(ItemSalesAmount)          - merchandise value, BRL
     Freight      = SUM(FreightAmount)            - recorded freight charge, BRL
     Items        = SUM(Quantity)                 - one per item row
     Orders       = COUNT(DISTINCT OrderID)       - never count fact rows
     AvgOrderValue= Sales / Orders for the same population
   ===================================================================== */

USE OlistDW_Project;
GO

/* Monthly sales. One row per purchase month. */
CREATE OR ALTER VIEW mart.vwSalesByMonth
AS
SELECT d.[Year]                                AS [Year],
       d.[Month]                               AS [Month],
       d.MonthStartDate                        AS MonthStartDate,
       SUM(f.ItemSalesAmount)                  AS SalesAmount,
       SUM(f.FreightAmount)                    AS FreightAmount,
       SUM(f.Quantity)                         AS ItemCount,
       COUNT(DISTINCT f.OrderID)               AS OrderCount,
       CAST(SUM(f.ItemSalesAmount) / NULLIF(COUNT(DISTINCT f.OrderID), 0) AS DECIMAL(18,2)) AS AvgOrderValue
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0
GROUP BY d.[Year], d.[Month], d.MonthStartDate;
GO

/* Category sales, through the star (label lives in DimProduct). */
CREATE OR ALTER VIEW mart.vwSalesByCategory
AS
SELECT p.CategoryCode                      AS CategoryCode,
       p.CategoryEnglish                   AS CategoryEnglish,
       SUM(f.ItemSalesAmount)              AS SalesAmount,
       SUM(f.FreightAmount)                AS FreightAmount,
       SUM(f.Quantity)                     AS ItemCount,
       COUNT(DISTINCT f.OrderID)           AS OrderCount,
       CAST(SUM(f.ItemSalesAmount) / NULLIF(COUNT(DISTINCT f.OrderID), 0) AS DECIMAL(18,2)) AS AvgOrderValue
FROM dw.FactSales  AS f
JOIN dw.DimProduct AS p ON p.ProductKey = f.ProductKey
WHERE f.IsTestData = 0
GROUP BY p.CategoryCode, p.CategoryEnglish;
GO

/* Sales by the delivery location recorded on the order. */
CREATE OR ALTER VIEW mart.vwSalesByState
AS
SELECT dl.State                            AS State,
       SUM(f.ItemSalesAmount)              AS SalesAmount,
       SUM(f.FreightAmount)                AS FreightAmount,
       SUM(f.Quantity)                     AS ItemCount,
       COUNT(DISTINCT f.OrderID)           AS OrderCount,
       COUNT(DISTINCT f.CustomerKey)       AS CustomerCount,
       CAST(SUM(f.ItemSalesAmount) / NULLIF(COUNT(DISTINCT f.OrderID), 0) AS DECIMAL(18,2)) AS AvgOrderValue
FROM dw.FactSales           AS f
JOIN dw.DimDeliveryLocation AS dl ON dl.DeliveryLocationKey = f.DeliveryLocationKey
WHERE f.IsTestData = 0
GROUP BY dl.State;
GO

/* Seller performance with the seller version each sale used.
   SellerKey counts versions, not sellers: use COUNT(DISTINCT s.SellerID)
   when the question is about sellers. */
CREATE OR ALTER VIEW mart.vwSellerSales
AS
SELECT s.SellerID                          AS SellerID,
       s.City                              AS SellerCity,
       s.State                             AS SellerState,
       s.OriginalSellerState               AS OriginalSellerState,
       s.SellerKey                         AS SellerKey,
       s.ValidFrom                         AS SellerValidFrom,
       s.ValidTo                           AS SellerValidTo,
       SUM(f.ItemSalesAmount)              AS SalesAmount,
       SUM(f.FreightAmount)                AS FreightAmount,
       SUM(f.Quantity)                     AS ItemCount,
       COUNT(DISTINCT f.OrderID)           AS OrderCount
FROM dw.FactSales AS f
JOIN dw.DimSeller AS s ON s.SellerKey = f.SellerKey
WHERE f.IsTestData = 0
GROUP BY s.SellerID, s.City, s.State, s.OriginalSellerState, s.SellerKey, s.ValidFrom, s.ValidTo;
GO

PRINT 'Script 06 done: mart views created.';
GO
