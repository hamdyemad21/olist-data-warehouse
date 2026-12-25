/* =====================================================================
   Olist Data Warehouse Project - Script 11
   OLAP demonstrations and the star / snowflake comparison.

   Run after script 10 has loaded B1, B2 and B3. Every query reads dw or mart only
   and reports business data (IsTestData = 0).
   ===================================================================== */

USE OlistDW_Project;
GO

/* =====================================================================
   11.1 ROLL-UP - sales by year, quarter and month with subtotals
   Level of detail: purchase month. ROLLUP adds quarter, year and grand
   totals. RowType tells a subtotal apart from a real month value.
   ===================================================================== */
SELECT CASE WHEN GROUPING(d.[Year]) = 1 AND GROUPING(d.[Quarter]) = 1 AND GROUPING(d.[Month]) = 1 THEN 'Grand total'
            WHEN GROUPING(d.[Month]) = 1 AND GROUPING(d.[Quarter]) = 1 THEN 'Year subtotal'
            WHEN GROUPING(d.[Month]) = 1 THEN 'Quarter subtotal'
            ELSE 'Month detail' END            AS RowType,
       d.[Year]                                AS [Year],
       d.[Quarter]                             AS [Quarter],
       d.[Month]                               AS [Month],
       SUM(f.ItemSalesAmount)                  AS SalesAmount,
       SUM(f.FreightAmount)                    AS FreightAmount,
       SUM(f.Quantity)                         AS ItemCount,
       COUNT(DISTINCT f.OrderID)               AS OrderCount
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0
GROUP BY ROLLUP (d.[Year], d.[Quarter], d.[Month])
ORDER BY GROUPING(d.[Year]), d.[Year],
         GROUPING(d.[Quarter]), d.[Quarter],
         GROUPING(d.[Month]), d.[Month];
GO

/* Subtotals are NULL by construction. Confirm that no fact carries the
   unknown date member, so a NULL here can never mean "unknown date". */
SELECT COUNT(*) AS FactsWithUnknownPurchaseDate
FROM dw.FactSales
WHERE IsTestData = 0 AND PurchaseDateKey = 0;
GO

/* =====================================================================
   11.2 DRILL-DOWN - from the 2018 total to its quarters and months
   Three levels; the lower levels must add up to the level above.
   ===================================================================== */
/* Level 0: the year */
SELECT d.[Year]                   AS [Year],
       SUM(f.ItemSalesAmount)     AS SalesAmount,
       COUNT(DISTINCT f.OrderID)  AS OrderCount
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0 AND d.[Year] = 2018
GROUP BY d.[Year];
GO

/* Level 1: quarters of that year */
SELECT d.[Year]                   AS [Year],
       d.[Quarter]                AS [Quarter],
       SUM(f.ItemSalesAmount)     AS SalesAmount,
       SUM(f.Quantity)            AS ItemCount,
       COUNT(DISTINCT f.OrderID)  AS OrderCount
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0 AND d.[Year] = 2018
GROUP BY d.[Year], d.[Quarter]
ORDER BY d.[Quarter];
GO

/* Level 2: months of the same year */
SELECT d.[Year]                   AS [Year],
       d.[Month]                  AS [Month],
       d.MonthStartDate           AS MonthStartDate,
       SUM(f.ItemSalesAmount)     AS SalesAmount,
       SUM(f.Quantity)            AS ItemCount,
       COUNT(DISTINCT f.OrderID)  AS OrderCount
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0 AND d.[Year] = 2018
GROUP BY d.[Year], d.[Month], d.MonthStartDate
ORDER BY d.[Month];
GO

/* =====================================================================
   11.3 SLICE - one year only (2017)
   ===================================================================== */
SELECT d.[Year]                   AS [Year],
       COUNT(DISTINCT f.OrderID)  AS OrderCount,
       SUM(f.Quantity)            AS ItemCount,
       SUM(f.ItemSalesAmount)     AS SalesAmount,
       SUM(f.FreightAmount)       AS FreightAmount,
       CAST(SUM(f.ItemSalesAmount) / NULLIF(COUNT(DISTINCT f.OrderID), 0) AS DECIMAL(18,2)) AS AvgOrderValue
FROM dw.FactSales AS f
JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
WHERE f.IsTestData = 0
  AND d.[Year] = 2017
GROUP BY d.[Year];
GO

/* =====================================================================
   11.4 DICE - two years, first half of the year, selected categories
   and three delivery states
   ===================================================================== */
SELECT d.[Year]                   AS [Year],
       dl.State                   AS DeliveryState,
       p.CategoryEnglish          AS CategoryEnglish,
       SUM(f.ItemSalesAmount)     AS SalesAmount,
       SUM(f.Quantity)            AS ItemCount,
       COUNT(DISTINCT f.OrderID)  AS OrderCount
FROM dw.FactSales           AS f
JOIN dw.DimDate             AS d  ON d.DateKey = f.PurchaseDateKey
JOIN dw.DimDeliveryLocation AS dl ON dl.DeliveryLocationKey = f.DeliveryLocationKey
JOIN dw.DimProduct          AS p  ON p.ProductKey = f.ProductKey
WHERE f.IsTestData = 0
  AND d.[Year] IN (2017, 2018)
  AND d.[Month] BETWEEN 1 AND 6
  AND dl.State IN ('SP', 'RJ', 'MG')
  AND p.CategoryEnglish IN ('bed_bath_table', 'health_beauty', 'sports_leisure', 'furniture_decor')
GROUP BY d.[Year], dl.State, p.CategoryEnglish
ORDER BY d.[Year], SalesAmount DESC, dl.State;
GO

/* =====================================================================
   11.5 PIVOT - categories as rows, months as columns, year 2018
   Top 15 categories by 2018 sales; empty cells are 0, not missing.
   ===================================================================== */
;WITH TopCategory AS
(
    SELECT TOP (15) p.CategoryEnglish AS CategoryEnglish
    FROM dw.FactSales AS f
    JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
    JOIN dw.DimProduct AS p ON p.ProductKey = f.ProductKey
    WHERE f.IsTestData = 0 AND d.[Year] = 2018
    GROUP BY p.CategoryEnglish
    ORDER BY SUM(f.ItemSalesAmount) DESC
),
PivotSource AS
(
    SELECT p.CategoryEnglish AS CategoryEnglish,
           d.[Month]         AS [Month],
           f.ItemSalesAmount AS ItemSalesAmount
    FROM dw.FactSales AS f
    JOIN dw.DimDate   AS d ON d.DateKey = f.PurchaseDateKey
    JOIN dw.DimProduct AS p ON p.ProductKey = f.ProductKey
    JOIN TopCategory  AS t ON t.CategoryEnglish = p.CategoryEnglish
    WHERE f.IsTestData = 0 AND d.[Year] = 2018
)
SELECT CategoryEnglish,
       ISNULL([1], 0) AS Jan,
       ISNULL([2], 0) AS Feb,
       ISNULL([3], 0) AS Mar,
       ISNULL([4], 0) AS Apr,
       ISNULL([5], 0) AS May,
       ISNULL([6], 0) AS Jun,
       ISNULL([7], 0) AS Jul,
       ISNULL([8], 0) AS Aug,
       ISNULL([1], 0) + ISNULL([2], 0) + ISNULL([3], 0) + ISNULL([4], 0)
     + ISNULL([5], 0) + ISNULL([6], 0) + ISNULL([7], 0) + ISNULL([8], 0) AS Total2018
FROM PivotSource
PIVOT (SUM(ItemSalesAmount) FOR [Month] IN ([1], [2], [3], [4], [5], [6], [7], [8])) AS pvt
ORDER BY Total2018 DESC;
GO

/* =====================================================================
   11.6 Star versus Snowflake - the same category-sales question
   ===================================================================== */
/* Star: one join from the fact to DimProduct, label stored on the product */
SELECT p.CategoryEnglish          AS CategoryEnglish,
       SUM(f.ItemSalesAmount)     AS SalesAmount
FROM dw.FactSales  AS f
JOIN dw.DimProduct AS p ON p.ProductKey = f.ProductKey
WHERE f.IsTestData = 0
GROUP BY p.CategoryEnglish;
GO

/* Snowflake: fact -> product -> category, label stored once per category */
SELECT c.CategoryEnglish          AS CategoryEnglish,
       SUM(v.ItemSalesAmount)     AS SalesAmount
FROM sf.vwFactSales AS v
JOIN sf.DimCategory AS c ON c.CategoryKey = v.CategoryKey
WHERE v.IsTestData = 0
GROUP BY c.CategoryEnglish;
GO

/* Agreement check: this must return zero rows. */
SELECT ISNULL(a.CategoryEnglish, b.CategoryEnglish) AS CategoryEnglish,
       a.SalesAmount AS StarSales,
       b.SalesAmount AS SnowflakeSales
FROM (SELECT p.CategoryEnglish, SUM(f.ItemSalesAmount) AS SalesAmount
      FROM dw.FactSales AS f
      JOIN dw.DimProduct AS p ON p.ProductKey = f.ProductKey
      WHERE f.IsTestData = 0
      GROUP BY p.CategoryEnglish) AS a
FULL OUTER JOIN
     (SELECT c.CategoryEnglish, SUM(v.ItemSalesAmount) AS SalesAmount
      FROM sf.vwFactSales AS v
      JOIN sf.DimCategory AS c ON c.CategoryKey = v.CategoryKey
      WHERE v.IsTestData = 0
      GROUP BY c.CategoryEnglish) AS b ON b.CategoryEnglish = a.CategoryEnglish
WHERE ISNULL(a.SalesAmount, -1) <> ISNULL(b.SalesAmount, -1);
GO

/* =====================================================================
   11.7 Shared-measure checks used by the report
   ===================================================================== */
/* Orders, items and average order value from the same population */
SELECT COUNT(DISTINCT f.OrderID)                    AS DeliveredOrders,
       SUM(f.Quantity)                              AS ItemUnits,
       COUNT(*)                                     AS FactRows,
       SUM(f.ItemSalesAmount)                       AS SalesAmount,
       CAST(SUM(f.ItemSalesAmount) / NULLIF(COUNT(DISTINCT f.OrderID), 0) AS DECIMAL(18,2)) AS AvgOrderValue
FROM dw.FactSales AS f
WHERE f.IsTestData = 0;
GO

/* Late delivery rate and review-free coverage are order-level questions;
   keep the numerator and the denominator visible. */
SELECT COUNT(*)                                                            AS DeliveredOrders,
       SUM(CASE WHEN f.DeliveryDateKey IS NOT NULL AND f.DeliveryDateKey > f.EstimatedDeliveryDateKey THEN 1 ELSE 0 END) AS LateOrders,
       SUM(CASE WHEN f.DeliveryDateKey IS NULL THEN 1 ELSE 0 END)           AS OrdersWithoutDeliveryDate
FROM (SELECT DISTINCT OrderID, DeliveryDateKey, EstimatedDeliveryDateKey
      FROM dw.FactSales
      WHERE IsTestData = 0) AS f;
GO
