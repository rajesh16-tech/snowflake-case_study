-- =============================================================================
-- 10_curated_tables.sql
-- CURATED layer: the final, trusted table analysts and BI tools query.
-- Only complete trades that passed every check are published here (by script 11).
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- Column precision matches stg.trades_resolved exactly so that Snowflake does
-- not silently truncate on INSERT. Previously quantity NUMBER(20,4) would round
-- 0.123456 to 0.1235, breaking the quantity x price = trade_value_local invariant.
CREATE TABLE IF NOT EXISTS curated.trades (
  batch_date        DATE          NOT NULL,
  trade_id          VARCHAR       NOT NULL,
  isin              VARCHAR,
  cusip             VARCHAR,
  sedol             VARCHAR,
  ticker            VARCHAR,
  security_name     VARCHAR,
  asset_type        VARCHAR,
  country           VARCHAR,
  exchange          VARCHAR,
  side              VARCHAR,
  quantity          NUMBER(24,6),   -- was NUMBER(20,4): widened to match staging
  price             NUMBER(24,8),   -- was NUMBER(20,6): widened to match staging
  currency          VARCHAR,
  trade_date        DATE,
  trade_value_local NUMBER(24,2),
  fx_rate_to_usd    NUMBER(18,8),   -- was NUMBER(12,6): widened to match staging
  trade_value_usd   NUMBER(24,2),
  published_at      TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
-- Note: Snowflake does not enforce keys; (batch_date, trade_id) uniqueness is
-- guaranteed by the duplicate check in script 08 and verified in tests/.

-- Convenience view for analysts / dashboards
CREATE OR REPLACE VIEW curated.v_volume_by_exchange AS
SELECT batch_date, exchange, side,
       COUNT(*)                  AS trades,
       SUM(trade_value_usd)      AS notional_usd
FROM curated.trades
GROUP BY batch_date, exchange, side;

-- ---- Export the result as CSV (optional) ------------------------------------
-- Writes one file to the stage; then download it with SnowSQL.
--
-- COPY INTO @raw.stg_eod/export/processed_trades.csv
-- FROM (SELECT * FROM curated.trades WHERE batch_date = '2026-11-25' ORDER BY trade_id)
-- FILE_FORMAT = (TYPE = CSV FIELD_OPTIONALLY_ENCLOSED_BY = '"' COMPRESSION = NONE)
-- HEADER = TRUE SINGLE = TRUE OVERWRITE = TRUE;
--
-- GET @raw.stg_eod/export/processed_trades.csv file://output/;
