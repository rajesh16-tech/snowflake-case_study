-- =============================================================================
-- 02_file_formats.sql
-- How Snowflake should read the two input files.
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- trades.xml: the whole document is loaded as ONE VARIANT value.
--   STRIP_OUTER_ELEMENT = FALSE  keep the root <trades batch_date="..."> element
--                                so we can read and verify its batch_date.
--   DISABLE_AUTO_CONVERT = TRUE  keep every value as text. Otherwise "190.00"
--                                would silently become the number 190 and
--                                IDs such as "007" could lose their zeros.
CREATE OR REPLACE FILE FORMAT raw.ff_trades_xml
  TYPE = XML
  STRIP_OUTER_ELEMENT = FALSE
  DISABLE_AUTO_CONVERT = TRUE
  PRESERVE_SPACE = FALSE;

-- securities.csv: loaded into text columns, so leading zeros in CUSIP/SEDOL
-- (e.g. 0540528) survive. A wrong column count fails the load (schema check).
CREATE OR REPLACE FILE FORMAT raw.ff_securities_csv
  TYPE = CSV
  FIELD_DELIMITER = ','
  SKIP_HEADER = 1
  FIELD_OPTIONALLY_ENCLOSED_BY = '"'
  TRIM_SPACE = TRUE
  EMPTY_FIELD_AS_NULL = TRUE
  NULL_IF = ('')
  ERROR_ON_COLUMN_COUNT_MISMATCH = TRUE
  ENCODING = 'UTF8';
