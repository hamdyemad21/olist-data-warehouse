# Evidence folder

Put the real output of the first run here. Nothing in this folder is a
recorded result yet.

Suggested files:

```
01_create_database.txt
02_import.txt
10_test_evidence.txt        the important one: B1-B3, replay, checks, X1
11_olap_examples.txt
screenshot_lab_expected_actual.png
screenshot_seller_versions.png
screenshot_x1_evidence.png
loadlog_export.csv
```

How to capture:

1. SSMS > Query > Results To > Results to File (Ctrl+Shift+F), then run the
   script and save it here with the script number as the name.
2. For the grids that matter (LAB expected vs actual, the `DimSeller` rows,
   the X1 evidence, the reconciliation counts) save a screenshot as well.
3. Export the run log:
   `SELECT * FROM etl.BatchStatus ORDER BY BatchID;`
   `SELECT * FROM etl.LoadLog ORDER BY LogID;`
4. If a check prints FAIL or WARNING, fix the cause, run
   `EXEC etl.usp_ResetAll;` and run script 10 again from the top. Never edit
   an output file by hand.
5. When the files are here, update section 12 of the main README with the
   observed values.
