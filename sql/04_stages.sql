-- =============================================================================
-- 04_stages.sql
-- A stage is the "landing area" Snowflake loads files from.
--
-- Demo: an INTERNAL stage. You upload the sample files into it with PUT.
-- Files live in one folder per batch date:  @raw.stg_eod/2026-11-25/trades.xml
--
-- DIRECTORY = (ENABLE = TRUE) lets the pipeline LIST which files have arrived,
-- which is how it detects missing/late files.
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

CREATE STAGE IF NOT EXISTS raw.stg_eod
  DIRECTORY = (ENABLE = TRUE)
  COMMENT = 'EOD landing area: <batch_date>/trades.xml and <batch_date>/securities.csv';

-- ---- PRODUCTION alternative (needs script 03). Use the SAME stage name so the
-- ---- stored procedures do not change:
-- CREATE OR REPLACE STAGE raw.stg_eod
--   URL = 's3://<YOUR_BUCKET>/eod/landing/'
--   STORAGE_INTEGRATION = s3_eod_int
--   DIRECTORY = (ENABLE = TRUE AUTO_REFRESH = TRUE);  -- needs S3 event notifications

-- ---- Upload the sample files (run from SnowSQL, in the repo root) -----------
-- AUTO_COMPRESS=FALSE is important: otherwise Snowflake stores trades.xml.gz
-- and the pipeline will report the file as missing.
--
-- PUT file://sample_data/trades.xml     @raw.stg_eod/2026-11-25/ AUTO_COMPRESS=FALSE OVERWRITE=TRUE;
-- PUT file://sample_data/securities.csv @raw.stg_eod/2026-11-25/ AUTO_COMPRESS=FALSE OVERWRITE=TRUE;
-- LIST @raw.stg_eod;
