# Trade Data Platform – EOD trade pipeline on Snowflake

Loads the daily OMS file `trades.xml` and the security master `securities.csv` into
Snowflake, validates the trades, enriches them with security data, converts trade values to
USD, and publishes a curated table. Bad trades are quarantined with a reason, never dropped.
Production design: [DESIGN.md](DESIGN.md).

```
S3 / stage (trades.xml, securities.csv)
   -> RAW_TRADES_XML, RAW_SECURITIES
   -> row-level DQ ---invalid--> QUARANTINE
   -> join SECURITIES + FX_RATES (referential DQ) ---invalid--> QUARANTINE
   -> USD conversion
   -> reject-rate gate ---fail--> P1 alert, no publish
   -> CURATED.TRADES + BATCH_CONTROL (one row per attempt)
```

> **Status:** these scripts were written for Snowflake but could not be executed against a live
> account while authoring. Run the steps below once and check that `tests/data_quality_tests.sql`
> returns 0 rows on every query. The numbers in `output/` are the expected result for the sample data.

## Requirements
* A Snowflake account (a free trial is enough) and [SnowSQL](https://docs.snowflake.com/en/user-guide/snowsql)
  (needed for `PUT`, which uploads local files to a stage).
* Roles: `SYSADMIN` for everything (scheduling the tasks additionally needs an `ACCOUNTADMIN` grant, see script 13).

## Run it

**1. Set your role once, then create everything** (run the scripts in order; each is safe to re-run):
```bash
# Set the role for the whole session so every script runs under the same identity.
snowsql -q "USE ROLE SYSADMIN;"

for f in sql/0{1..9}_*.sql sql/1{0..3}_*.sql; do
  snowsql -f "$f" || { echo "FAILED: $f"; break; }
done
```
(Or paste each file into a Snowsight worksheet and "Run all", in numeric order. Script 03 is
optional and fully commented out.)

**2. Upload the sample files** into a folder named after the batch date:
```sql
PUT file://sample_data/trades.xml     @trade_platform.raw.stg_eod/2026-11-25/ AUTO_COMPRESS=FALSE OVERWRITE=TRUE;
PUT file://sample_data/securities.csv @trade_platform.raw.stg_eod/2026-11-25/ AUTO_COMPRESS=FALSE OVERWRITE=TRUE;
```
`AUTO_COMPRESS=FALSE` matters; otherwise the files are stored as `.gz` and reported as missing.

**3. Run the batch:**
```sql
USE DATABASE trade_platform; USE WAREHOUSE eod_wh;
CALL ctrl.sp_run_eod_batch('2026-11-25'::DATE, TRUE);
-- Expected with default threshold (5%): FAILED_GATE: reject rate 29.2% exceeds threshold 5.0%
-- See "Sample data and the gate demo" below for the full breakdown.
```

**4. Look at the results:**
```sql
SELECT * FROM ctrl.batch_control ORDER BY started_at;         -- one row per attempt
SELECT * FROM ctrl.alerts;                                    -- P1 raised immediately on gate failure
SELECT * FROM ctrl.quarantine ORDER BY trade_id;              -- 7 rejects and why
SELECT * FROM ctrl.v_quarantine_summary;                      -- grouped reject counts
-- curated.trades will be EMPTY after a FAILED_GATE run (intentional: analysts keep last good data)
```

**5. Run the tests** – every query must return 0 rows to pass:
```bash
snowsql -f tests/data_quality_tests.sql
```

**6. See a SUCCESS run** (raise the threshold above the sample's 29.2% reject rate):
```sql
UPDATE ctrl.pipeline_config SET config_value = '0.40' WHERE config_key = 'MAX_REJECT_RATE';
CALL ctrl.sp_run_eod_batch('2026-11-25'::DATE, TRUE);
-- Expected: SUCCESS: published
SELECT * FROM curated.trades ORDER BY trade_id;               -- 15 published trades
SELECT * FROM curated.v_volume_by_exchange;                   -- USD volume per exchange
```

**7. Export the result as CSV** (optional): see the commented `COPY INTO` / `GET` at the end of
`sql/10_curated_tables.sql`.

`output/processed_trades.csv` — the 17 trades that passed all checks and would be written to
`curated.trades`. **Note:** with the default 5% threshold the gate fires (29.2% reject rate), so
`curated.trades` stays empty on a standard demo run. This file shows what would be published if
you raise the threshold first (see step 6 above).

`output/quarantine_trades.csv` — the 7 rejected trades with their stage, reason code and detail.
These are written to `ctrl.quarantine` regardless of whether the gate passes or fails.

## What each script does

| Script | Step | What happens |
|---|---|---|
| `01_database_setup` | Setup | Database `trade_platform`; schemas `RAW`, `STG`, `CURATED`, `CTRL`; XS warehouse that auto-suspends. |
| `02_file_formats` | Setup | How to read the files. XML keeps the root element and keeps values as text; CSV is read as text so leading zeros in CUSIP/SEDOL survive. |
| `03_storage_integration` | Optional | Production S3 access through an IAM role (commented out; the demo does not need it). |
| `04_stages` | Setup | Landing area `@raw.stg_eod/<batch_date>/`, with a directory table so the pipeline can see which files arrived. Contains the `PUT` commands. |
| `05_raw_tables` | Setup | RAW tables: the XML as one `VARIANT`, the CSV as text columns. Raw is never modified. |
| `06_ingestion` | **1. Ingest** | `sp_ingest`: `COPY INTO` the raw tables for one batch date. Reload-safe. |
| `07_xml_parsing` | **2. Parse** | `sp_parse_xml`: checks the date inside the XML equals the batch date, then flattens the XML into one row per trade (`FLATTEN` + `XMLGET`). Cleans the security text columns. |
| `08_data_validation` | **3. Row-level DQ** | `sp_validate_rows`: missing fields, ISIN check digit, quantity/price > 0, side BUY/SELL, valid and not-future date, duplicate trade IDs. The duplicate check uses the first `row_seq` regardless of whether that first row is itself valid, preventing a valid later copy from being silently published. Failures go to quarantine with all reasons. |
| `09_currency_conversion` | **4. Enrich + USD** | `sp_enrich`: dedupes identical security-master rows before joining (a repeated CSV line is not an ambiguity), then joins to securities (unknown/conflicting security, missing currency, no FX rate → quarantine) and computes local and USD values from `curated.fx_rates`. |
| `10_curated_tables` | Output | `curated.trades` (final table with column precision matching staging), an analyst view and the CSV export recipe. |
| `11_batch_control` | **5. Gate + publish** | `sp_gate_and_publish`: checks read = passed + rejected, then the reject-rate gate. Publishes in one transaction (with `ROLLBACK` on error) only if the gate passes. Raises a P1 alert immediately on `FAILED_GATE` or `FAILED_EMPTY`. Writes the audit row to `ctrl.batch_control`. |
| `12_error_handling` | Output | `ctrl.quarantine`, `ctrl.alerts`, and views to inspect rejects and run history. |
| `13_tasks` | Orchestration | `sp_run_eod_batch` runs steps 1–5 in order, records any failure, and raises a P1 alert immediately (not just at the 23:55 deadline) with the failing step name. `TASK_AUTO_RETRY_ATTEMPTS = 2` handles transient infrastructure failures. Two tasks: the batch (every 15 min in the delivery window) and a deadline watchdog. `batch_control` keeps one row per attempt so retry history is never overwritten. |

## Data quality rules

| Stage | Code | Rule |
|---|---|---|
| Row | `MISSING_FIELD` | a required field is empty |
| Row | `INVALID_ISIN` | wrong format or check digit |
| Row | `INVALID_QUANTITY` / `INVALID_PRICE` | not a number, or not > 0 |
| Row | `INVALID_SIDE` | not BUY/SELL (case and spaces are tolerated) |
| Row | `INVALID_DATE` / `FUTURE_DATE` | not YYYY-MM-DD / later than the batch date |
| Row | `DUPLICATE_TRADE_ID` | same ID seen earlier in the file; first row_seq wins regardless of validity |
| Referential | `UNKNOWN_SECURITY` | **required check**: ISIN not in the security master |
| Referential | `AMBIGUOUS_SECURITY` | ISIN has conflicting rows in the security master (exact duplicates are deduped first and are not an error) |
| Referential | `MISSING_CURRENCY` / `NO_FX_RATE` | cannot convert to USD |
| Batch | reconciliation | read = passed + rejected, otherwise the run fails |
| Batch | gate | empty file, or reject rate above `MAX_REJECT_RATE` (default 5%), blocks publishing and raises a P1 alert |

## Sample data and the gate demo

I did not have the real files, so `sample_data/` is synthetic. If the real files differ, change the
field names in `07_xml_parsing.sql` (and the column list in `06_ingestion.sql` for the CSV).

> **Join key assumption:** trades reference securities by **ISIN** only. If the real `trades.xml`
> uses CUSIP, SEDOL or ticker instead, the join in `09_currency_conversion.sql` needs extending.

* `trades.xml`: root `<trades batch_date="YYYY-MM-DD">`; each `<trade id="...">` has
  `isin, quantity, price, side, trade_date`.
* `securities.csv`: `isin,cusip,sedol,ticker,name,currency,exchange,asset_type,country`.
* Price is in the security's currency; trade value = quantity × price.
* FX rates in `curated.fx_rates`: EUR 1.1, GBP 1.25, JPY 0.007, USD 1. CHF is deliberately absent.

The sample has **24 trades**; with the default 5% threshold **the gate fires** (29.2% reject rate):

| Trade | Problem | Code | Stage |
|---|---|---|---|
| T011 | quantity -50 | `INVALID_QUANTITY` | Row |
| T014 | side `HOLD` | `INVALID_SIDE` | Row |
| T003 (2nd occurrence, row_seq 20) | trade ID already used | `DUPLICATE_TRADE_ID` | Row |
| T100 (1st occurrence, row_seq 21) | ISIN is empty | `MISSING_FIELD` | Row |
| T100 (2nd occurrence, row_seq 22) | trade ID already used | `DUPLICATE_TRADE_ID` | Row |
| T008 | Tesla not in `securities.csv` | `UNKNOWN_SECURITY` | Referential |
| T017 | Nestlé is CHF, no CHF rate | `NO_FX_RATE` | Referential |

**7 / 24 = 29.2%** exceeds the 5% default → `FAILED_GATE`, `curated.trades` is untouched, P1 alert raised.

T012 has side `" buy "` — normalised to `BUY` and accepted (passes).
T100 also demonstrates the invalid-first-duplicate scenario: the first copy fails its own check
(`MISSING_FIELD`) and the second valid-looking copy is still caught as `DUPLICATE_TRADE_ID`.
Neither copy is published.

To see a SUCCESS run, raise the threshold: `UPDATE ctrl.pipeline_config SET config_value = '0.40' WHERE config_key = 'MAX_REJECT_RATE';`

## Operations cheat sheet
* **Reprocess a missed or late day:** `CALL ctrl.sp_run_eod_batch('<date>'::DATE, TRUE);`
* **Run history (all attempts):** `SELECT * FROM ctrl.batch_control ORDER BY batch_date, attempt_number;`
* **Reject summary:** `SELECT * FROM ctrl.v_quarantine_summary;`
* **Active alerts:** `SELECT * FROM ctrl.alerts ORDER BY alert_ts DESC;`
* **Turn on the schedule:** see the end of `sql/13_tasks.sql`.
* All procedures take the batch date as a parameter, and every step deletes and rewrites only that
  date's rows, so reruns never duplicate data.
* Always run with `USE DATABASE trade_platform;` as the current database.

## Known limitations
* The XML is loaded as one `VARIANT` per file, which Snowflake limits to 16 MB. Very large files must
  be split upstream (see DESIGN.md, scalability).
* No handling of trade amendments/cancels (would need a version/status field from the OMS).
* Snowflake does not enforce primary keys; uniqueness is enforced by the checks and tested.
* The task only processes the current date automatically. To reprocess a missed day, call
  `sp_run_eod_batch` manually with the target date and `p_force = TRUE`.
