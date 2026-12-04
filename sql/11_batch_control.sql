-- =============================================================================
-- 11_batch_control.sql
-- STEP 5 - RECONCILE, GATE, PUBLISH. Plus the audit tables that record every run.
--
-- batch_control keeps ONE ROW PER ATTEMPT (batch_date + attempt_number), so the
-- full history of retries is preserved. Statuses:
--   WAITING_FOR_FILES  a file has not arrived yet (the task will retry)
--   RUNNING            in progress
--   SUCCESS            published to curated
--   FAILED_GATE        too many rejects: NOT published, previous data stays
--   FAILED_EMPTY       the trades file had no trades: NOT published
--   FAILED             unexpected error (message holds the details)
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- attempt_number auto-increments per batch_date so retry history is never
-- overwritten. The previous design used MERGE ON batch_date, which silently
-- clobbered earlier attempts.
CREATE TABLE IF NOT EXISTS ctrl.batch_control (
  batch_date      DATE,
  attempt_number  NUMBER    DEFAULT 1,
  status          VARCHAR,
  rows_read       NUMBER,
  rows_passed     NUMBER,
  rows_rejected   NUMBER,
  reject_rate     NUMBER(8,4),
  max_reject_rate NUMBER(8,4),
  started_at      TIMESTAMP_NTZ,
  finished_at     TIMESTAMP_NTZ,
  message         VARCHAR
);

-- Settings live in a table so they can change without redeploying code.
CREATE TABLE IF NOT EXISTS ctrl.pipeline_config (
  config_key   VARCHAR,
  config_value VARCHAR
);

-- Default threshold is 5 %. Override for a specific run with:
--   UPDATE ctrl.pipeline_config SET config_value = '0.10'
--   WHERE config_key = 'MAX_REJECT_RATE';
MERGE INTO ctrl.pipeline_config t
USING (SELECT 'MAX_REJECT_RATE' AS config_key, '0.05' AS config_value) s
ON t.config_key = s.config_key
WHEN NOT MATCHED THEN INSERT (config_key, config_value) VALUES (s.config_key, s.config_value);

-- Inserts a NEW attempt row (never updates an existing one).
-- Returns the attempt_number assigned.
CREATE OR REPLACE PROCEDURE ctrl.sp_start_attempt(p_batch_date DATE, p_status VARCHAR, p_message VARCHAR)
RETURNS NUMBER
LANGUAGE SQL
AS
$$
DECLARE
  v_attempt NUMBER;
BEGIN
  SELECT COALESCE(MAX(attempt_number), 0) + 1
  INTO :v_attempt
  FROM ctrl.batch_control
  WHERE batch_date = :p_batch_date;

  INSERT INTO ctrl.batch_control (batch_date, attempt_number, status, message, started_at)
  VALUES (:p_batch_date, :v_attempt, :p_status, :p_message, CURRENT_TIMESTAMP());

  RETURN v_attempt;
END;
$$;

-- Updates the current attempt row identified by batch_date + attempt_number.
CREATE OR REPLACE PROCEDURE ctrl.sp_finish_attempt(
  p_batch_date    DATE,
  p_attempt       NUMBER,
  p_status        VARCHAR,
  p_message       VARCHAR,
  p_rows_read     NUMBER,
  p_rows_passed   NUMBER,
  p_rows_rejected NUMBER,
  p_reject_rate   FLOAT,
  p_max_rate      FLOAT
)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
BEGIN
  UPDATE ctrl.batch_control
  SET status          = :p_status,
      message         = :p_message,
      rows_read       = :p_rows_read,
      rows_passed     = :p_rows_passed,
      rows_rejected   = :p_rows_rejected,
      reject_rate     = :p_reject_rate,
      max_reject_rate = :p_max_rate,
      finished_at     = CURRENT_TIMESTAMP()
  WHERE batch_date     = :p_batch_date
    AND attempt_number = :p_attempt;
  RETURN :p_status;
END;
$$;

CREATE OR REPLACE PROCEDURE ctrl.sp_gate_and_publish(p_batch_date DATE, p_attempt NUMBER)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  v_read     NUMBER;
  v_passed   NUMBER;
  v_rejected NUMBER;
  v_rate     FLOAT;
  v_max      FLOAT;
  v_status   VARCHAR;
  v_msg      VARCHAR;
  reconciliation_failed EXCEPTION (-20003, 'Reconciliation failed: rows read <> rows passed + rows rejected');
BEGIN
  SELECT COUNT(*) INTO :v_read     FROM stg.stg_trades        WHERE batch_date = :p_batch_date;
  SELECT COUNT(*) INTO :v_passed   FROM stg.trades_resolved    WHERE batch_date = :p_batch_date AND reject_code IS NULL;
  SELECT COUNT(*) INTO :v_rejected FROM ctrl.quarantine        WHERE batch_date = :p_batch_date;

  -- Nothing may vanish: every trade read is either passed or quarantined.
  IF (v_read <> v_passed + v_rejected) THEN
    RAISE reconciliation_failed;
  END IF;

  SELECT TO_NUMBER(config_value, 10, 4) INTO :v_max
  FROM ctrl.pipeline_config WHERE config_key = 'MAX_REJECT_RATE';
  v_rate := IFF(v_read = 0, 0, v_rejected / v_read);

  IF (v_read = 0) THEN
    v_status := 'FAILED_EMPTY';
    v_msg    := 'trades file contains no trades';
  ELSEIF (v_rate > v_max) THEN
    v_status := 'FAILED_GATE';
    v_msg    := 'reject rate ' || TO_VARCHAR(ROUND(v_rate * 100, 1))
                || '% exceeds threshold '
                || TO_VARCHAR(ROUND(v_max * 100, 1)) || '%';
  ELSE
    v_status := 'SUCCESS';
    v_msg    := 'published';
  END IF;

  -- Raise a P1 alert immediately when the gate blocks a batch, so on-call
  -- engineers are notified without waiting for the 23:55 watchdog.
  -- The alert message names the failing step and the reason so the responder
  -- knows what to investigate.
  IF (v_status IN ('FAILED_GATE', 'FAILED_EMPTY')) THEN
    INSERT INTO ctrl.alerts (batch_date, severity, message)
    VALUES (:p_batch_date, 'P1',
            'sp_gate_and_publish [attempt ' || TO_VARCHAR(:p_attempt) || ']: '
            || v_msg);
  END IF;

  -- Publish: all-or-nothing, and only when the gate passed. If the gate fails
  -- the curated table is left untouched, so analysts keep the last good data.
  IF (v_status = 'SUCCESS') THEN
    BEGIN TRANSACTION;
      DELETE FROM curated.trades WHERE batch_date = :p_batch_date;
      INSERT INTO curated.trades
        (batch_date, trade_id, isin, cusip, sedol, ticker, security_name, asset_type, country,
         exchange, side, quantity, price, currency, trade_date,
         trade_value_local, fx_rate_to_usd, trade_value_usd)
      SELECT batch_date, trade_id, isin, cusip, sedol, ticker, security_name, asset_type, country,
             exchange, side, quantity, price, currency, trade_date,
             trade_value_local, fx_rate_to_usd, trade_value_usd
      FROM stg.trades_resolved
      WHERE batch_date = :p_batch_date AND reject_code IS NULL;
    COMMIT;
  END IF;

  CALL ctrl.sp_finish_attempt(
    :p_batch_date, :p_attempt, :v_status, :v_msg,
    :v_read, :v_passed, :v_rejected, :v_rate, :v_max
  );

  RETURN v_status || ': ' || v_msg;

EXCEPTION
  WHEN OTHER THEN
    ROLLBACK;
    RAISE;
END;
$$;
