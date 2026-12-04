-- =============================================================================
-- 12_error_handling.sql
-- Where bad data and alerts go.
--
-- QUARANTINE: every rejected trade, with the stage that caught it, a reason
-- code and a readable detail. Nothing is silently dropped and nothing crashes
-- the run. To fix a day: correct the cause (e.g. add the missing security or
-- FX rate), then rerun the batch with force = TRUE (see README).
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

CREATE TABLE IF NOT EXISTS ctrl.quarantine (
  batch_date     DATE,
  trade_id       VARCHAR,
  isin           VARCHAR,
  quantity       VARCHAR,          -- raw values exactly as received
  price          VARCHAR,
  side           VARCHAR,
  trade_date     VARCHAR,
  stage          VARCHAR,          -- ROW_DQ or REFERENTIAL_DQ
  reason_code    VARCHAR,
  reason_detail  VARCHAR,
  quarantined_at TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Alerts raised by the scheduler (e.g. file missing at the deadline).
CREATE TABLE IF NOT EXISTS ctrl.alerts (
  alert_ts   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP(),
  batch_date DATE,
  severity   VARCHAR,
  message    VARCHAR
);

-- How many rejects of each kind, per day (a dashboard / monitoring query)
CREATE OR REPLACE VIEW ctrl.v_quarantine_summary AS
SELECT batch_date, stage, reason_code, COUNT(*) AS trades
FROM ctrl.quarantine
GROUP BY batch_date, stage, reason_code;

-- Run history, newest first
CREATE OR REPLACE VIEW ctrl.v_batch_history AS
SELECT * FROM ctrl.batch_control ORDER BY batch_date DESC;
