-- =============================================================================
-- 05_raw_tables.sql
-- RAW layer: files exactly as received. Nothing is cleaned or dropped here, so
-- any day can be reprocessed from raw at any time.
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- One row per loaded XML file; the whole document sits in xml_data.
CREATE TABLE IF NOT EXISTS raw.raw_trades_xml (
  batch_date DATE,
  file_name  VARCHAR,
  load_ts    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
  xml_data   VARIANT
);

-- One row per CSV line. All columns are text on purpose.
CREATE TABLE IF NOT EXISTS raw.raw_securities (
  batch_date DATE,
  isin       VARCHAR,
  cusip      VARCHAR,
  sedol      VARCHAR,
  ticker     VARCHAR,
  name       VARCHAR,
  currency   VARCHAR,
  exchange   VARCHAR,
  asset_type VARCHAR,
  country    VARCHAR,
  file_name  VARCHAR,
  load_ts    TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
