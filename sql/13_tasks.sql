-- =============================================================================
-- 13_tasks.sql
-- ORCHESTRATION: the master procedure that runs all steps in order, and the
-- Snowflake Tasks that run it on a schedule.
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- p_force = FALSE: skip if this date already succeeded (what the scheduler uses,
--                  so retries are harmless).
-- p_force = TRUE : reprocess even if it already succeeded (manual reruns/demo).
--
-- Late or missed days: pass the date explicitly rather than relying on the task.
--   CALL ctrl.sp_run_eod_batch('2026-11-24'::DATE, TRUE);
CREATE OR REPLACE PROCEDURE ctrl.sp_run_eod_batch(p_batch_date DATE, p_force BOOLEAN)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  v_done        NUMBER;
  v_files       NUMBER;
  v_trades_file VARCHAR;
  v_sec_file    VARCHAR;
  v_attempt     NUMBER;
  v_result      VARCHAR;
BEGIN
  -- 0. Already done? Then there is nothing to do (idempotent scheduling).
  SELECT COUNT(*) INTO :v_done FROM ctrl.batch_control
  WHERE batch_date = :p_batch_date AND status = 'SUCCESS';
  IF (v_done > 0 AND NOT p_force) THEN
    RETURN 'SKIPPED: batch already processed';
  END IF;

  -- 1. Have BOTH files arrived? If not, record WAITING and exit without
  --    failing: the task will retry every 15 minutes.
  v_trades_file := TO_VARCHAR(p_batch_date) || '/trades.xml';
  v_sec_file    := TO_VARCHAR(p_batch_date) || '/securities.csv';
  ALTER STAGE raw.stg_eod REFRESH;
  SELECT COUNT(*) INTO :v_files
  FROM DIRECTORY(@raw.stg_eod)
  WHERE relative_path IN (:v_trades_file, :v_sec_file);

  IF (v_files < 2) THEN
    -- Insert a new attempt row (does not overwrite earlier history).
    CALL ctrl.sp_start_attempt(:p_batch_date, 'WAITING_FOR_FILES',
                               'expected ' || v_trades_file || ' and ' || v_sec_file)
    INTO :v_attempt;
    RETURN 'WAITING_FOR_FILES';
  END IF;

  -- 2. Open a new attempt row and run all steps in order.
  --    Any unexpected error is recorded with a P1 alert and re-raised, so the
  --    task shows FAILED and the batch is never half-published.
  CALL ctrl.sp_start_attempt(:p_batch_date, 'RUNNING', NULL) INTO :v_attempt;

  CALL ctrl.sp_ingest(:p_batch_date);                                   -- 06 files -> RAW
  CALL ctrl.sp_parse_xml(:p_batch_date);                                -- 07 XML -> rows
  CALL ctrl.sp_validate_rows(:p_batch_date);                            -- 08 row-level DQ
  CALL ctrl.sp_enrich(:p_batch_date);                                   -- 09 join + referential DQ + USD
  CALL ctrl.sp_gate_and_publish(:p_batch_date, :v_attempt) INTO :v_result; -- 11 gate + publish
  RETURN v_result;

EXCEPTION
  WHEN OTHER THEN
    -- Record the failure with the step message so on-call engineers know
    -- exactly which step raised the error without digging through query history.
    UPDATE ctrl.batch_control
    SET status     = 'FAILED',
        message    = :SQLERRM,
        finished_at = CURRENT_TIMESTAMP()
    WHERE batch_date     = :p_batch_date
      AND attempt_number = :v_attempt;

    -- Raise a P1 alert immediately; do not wait for the 23:55 watchdog.
    INSERT INTO ctrl.alerts (batch_date, severity, message)
    VALUES (:p_batch_date, 'P1',
            'sp_run_eod_batch [attempt ' || TO_VARCHAR(:v_attempt) || ']: '
            || :SQLERRM);

    RAISE;
END;
$$;

-- ---- Scheduling --------------------------------------------------------------
-- Every 15 minutes between 22:00 and 23:45 New York time on weekdays. The first
-- run after both files arrive does the work; earlier runs report
-- WAITING_FOR_FILES; later runs SKIP (idempotent).
-- Adjust the time zone / hours to match your delivery SLA.
--
-- TASK_AUTO_RETRY_ATTEMPTS = 2: Snowflake will automatically retry the task
-- up to 2 times on transient infrastructure failures (network blip, warehouse
-- startup timeout, etc.) before marking it FAILED. This is separate from the
-- 15-minute file-wait retries handled inside sp_run_eod_batch.
CREATE OR REPLACE TASK ctrl.task_eod_batch
  WAREHOUSE               = eod_wh
  SCHEDULE                = 'USING CRON */15 22-23 * * MON-FRI America/New_York'
  TASK_AUTO_RETRY_ATTEMPTS = 2
AS
  CALL ctrl.sp_run_eod_batch(
    TO_DATE(CONVERT_TIMEZONE('America/New_York', CURRENT_TIMESTAMP())),
    FALSE
  );

-- Deadline watchdog: if the batch is still not SUCCESS at 23:55, raise a P1 alert.
-- This catches the case where every 15-minute attempt reported WAITING_FOR_FILES
-- (files genuinely never arrived) — a scenario the per-step alerts in
-- sp_run_eod_batch do not cover because no step ran.
-- Hook ctrl.alerts to e-mail/PagerDuty via a notification integration or
-- SYSTEM$SEND_EMAIL. See DESIGN.md.
CREATE OR REPLACE TASK ctrl.task_eod_deadline_check
  WAREHOUSE = eod_wh
  SCHEDULE  = 'USING CRON 55 23 * * MON-FRI America/New_York'
AS
  INSERT INTO ctrl.alerts (batch_date, severity, message)
  SELECT d.batch_date, 'P1',
         'task_eod_deadline_check: EOD batch is not SUCCESS at the 23:55 deadline'
  FROM (SELECT TO_DATE(CONVERT_TIMEZONE('America/New_York', CURRENT_TIMESTAMP())) AS batch_date) d
  WHERE NOT EXISTS (
    SELECT 1 FROM ctrl.batch_control b
    WHERE b.batch_date = d.batch_date AND b.status = 'SUCCESS');

-- Tasks are created SUSPENDED. To activate (requires EXECUTE TASK privilege
-- granted by ACCOUNTADMIN):
--   GRANT EXECUTE TASK ON ACCOUNT TO ROLE SYSADMIN;
--   ALTER TASK ctrl.task_eod_deadline_check RESUME;
--   ALTER TASK ctrl.task_eod_batch RESUME;
--
-- Run once by hand without waiting for the schedule:
--   EXECUTE TASK ctrl.task_eod_batch;
--
-- Reprocess a missed or late day manually:
--   CALL ctrl.sp_run_eod_batch('2026-11-24'::DATE, TRUE);
