-- =============================================================================
-- data_quality_tests.sql
-- Integration tests that run after sp_run_eod_batch completes (or after each
-- step procedure is called manually). Every SELECT must return 0 rows to pass.
-- Run with:  snowsql -f tests/data_quality_tests.sql
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- ---------------------------------------------------------------------------
-- 0. Helper: set the batch date under test once here.
-- ---------------------------------------------------------------------------
SET test_date = '2026-11-25';

-- ===========================================================================
-- SECTION A: stg.trades_checked  (after sp_validate_rows)
-- ===========================================================================

-- A1. Every raw trade must appear in trades_checked exactly once.
SELECT 'A1_every_raw_trade_in_checked' AS test,
       s.trade_id, s.row_seq
FROM stg.stg_trades s
WHERE s.batch_date = $test_date
  AND NOT EXISTS (
    SELECT 1 FROM stg.trades_checked c
    WHERE c.batch_date = s.batch_date AND c.row_seq = s.row_seq);

-- A2. No trade can be both valid and quarantined at the ROW_DQ stage.
SELECT 'A2_valid_and_quarantined' AS test, c.trade_id
FROM stg.trades_checked c
JOIN ctrl.quarantine q
  ON q.batch_date = c.batch_date
  AND q.trade_id  = c.trade_id
  AND q.stage     = 'ROW_DQ'
WHERE c.batch_date = $test_date
  AND c.is_valid;

-- A3. Every invalid row must be in the quarantine.
SELECT 'A3_invalid_not_quarantined' AS test, c.trade_id, c.reason_codes
FROM stg.trades_checked c
WHERE c.batch_date = $test_date
  AND NOT c.is_valid
  AND NOT EXISTS (
    SELECT 1 FROM ctrl.quarantine q
    WHERE q.batch_date = c.batch_date AND q.trade_id = c.trade_id
      AND q.stage = 'ROW_DQ');

-- A4. The duplicate-trade-ID check dedupes by FIRST row_seq (regardless of
--     validity). The second occurrence of any trade_id must be quarantined,
--     even if the FIRST occurrence was itself invalid.
--     Demonstrated by T003 (first valid, second dup) and T100 (first invalid,
--     second should still be caught as a duplicate not published).
SELECT 'A4_duplicate_later_copy_not_quarantined' AS test,
       trade_id, row_seq
FROM (
  SELECT trade_id, row_seq,
         ROW_NUMBER() OVER (PARTITION BY trade_id ORDER BY row_seq) AS rn
  FROM stg.stg_trades
  WHERE batch_date = $test_date
) ranked
WHERE rn > 1
  AND NOT EXISTS (
    SELECT 1 FROM ctrl.quarantine q
    WHERE q.batch_date = $test_date
      AND q.trade_id   = ranked.trade_id
      AND q.stage      = 'ROW_DQ'
      AND q.reason_code LIKE '%DUPLICATE%');

-- A5. When the FIRST occurrence of a trade_id is itself invalid, that first row
--     must also be quarantined (for its own error, not as a duplicate).
SELECT 'A5_invalid_first_copy_not_quarantined' AS test,
       trade_id, reason_codes
FROM stg.trades_checked
WHERE batch_date = $test_date
  AND NOT is_valid
  AND ROW_NUMBER() OVER (PARTITION BY trade_id ORDER BY row_seq) = 1
  AND NOT EXISTS (
    SELECT 1 FROM ctrl.quarantine q
    WHERE q.batch_date = $test_date
      AND q.trade_id   = stg.trades_checked.trade_id
      AND q.stage      = 'ROW_DQ');

-- ===========================================================================
-- SECTION B: stg.trades_resolved  (after sp_enrich)
-- ===========================================================================

-- B1. Every valid row from trades_checked must appear in trades_resolved.
SELECT 'B1_valid_not_resolved' AS test, c.trade_id
FROM stg.trades_checked c
WHERE c.batch_date = $test_date AND c.is_valid
  AND NOT EXISTS (
    SELECT 1 FROM stg.trades_resolved r
    WHERE r.batch_date = c.batch_date AND r.row_seq = c.row_seq);

-- B2. Referential-DQ rejects must be in the quarantine.
SELECT 'B2_referential_reject_not_quarantined' AS test, r.trade_id, r.reject_code
FROM stg.trades_resolved r
WHERE r.batch_date = $test_date
  AND r.reject_code IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM ctrl.quarantine q
    WHERE q.batch_date = r.batch_date AND q.trade_id = r.trade_id
      AND q.stage = 'REFERENTIAL_DQ');

-- B3. trade_value_local must equal quantity × price (within 1 cent).
--     This validates that curated column precision does not truncate inputs.
SELECT 'B3_value_local_mismatch' AS test,
       trade_id,
       trade_value_local,
       ROUND(quantity * price, 2) AS expected
FROM stg.trades_resolved
WHERE batch_date = $test_date
  AND reject_code IS NULL
  AND ABS(trade_value_local - ROUND(quantity * price, 2)) > 0.01;

-- B4. trade_value_usd must equal trade_value_local × fx_rate (within 1 cent).
SELECT 'B4_value_usd_mismatch' AS test,
       trade_id,
       trade_value_usd,
       ROUND(trade_value_local * fx_rate_to_usd, 2) AS expected
FROM stg.trades_resolved
WHERE batch_date = $test_date
  AND reject_code IS NULL
  AND ABS(trade_value_usd - ROUND(trade_value_local * fx_rate_to_usd, 2)) > 0.01;

-- B5. A harmless duplicate row in securities.csv must NOT cause AMBIGUOUS_SECURITY.
--     (Add an identical duplicate of any row to securities.csv to trigger this test.)
SELECT 'B5_false_ambiguous_from_exact_dup' AS test, trade_id
FROM stg.trades_resolved
WHERE batch_date = $test_date
  AND reject_code = 'AMBIGUOUS_SECURITY'
  AND EXISTS (
    -- The ISIN has only one DISTINCT set of values in the security master
    SELECT isin FROM (
      SELECT DISTINCT isin, cusip, sedol, ticker, name,
                      asset_type, country, exchange, currency
      FROM stg.stg_securities
      WHERE batch_date = $test_date
        AND isin = stg.trades_resolved.isin
    ) GROUP BY isin HAVING COUNT(*) = 1
  );

-- ===========================================================================
-- SECTION C: curated.trades  (after sp_gate_and_publish with SUCCESS)
-- ===========================================================================

-- C1. No quarantined trade may appear in curated.
SELECT 'C1_quarantined_in_curated' AS test, q.trade_id, q.reason_code
FROM ctrl.quarantine q
JOIN curated.trades t
  ON t.batch_date = q.batch_date AND t.trade_id = q.trade_id
WHERE q.batch_date = $test_date;

-- C2. (batch_date, trade_id) must be unique in curated.
SELECT 'C2_duplicate_trade_id_in_curated' AS test, trade_id, COUNT(*) AS n
FROM curated.trades
WHERE batch_date = $test_date
GROUP BY trade_id
HAVING COUNT(*) > 1;

-- C3. All curated numeric columns must be non-null and positive.
SELECT 'C3_null_or_non_positive_curated' AS test,
       trade_id, quantity, price, trade_value_local, trade_value_usd
FROM curated.trades
WHERE batch_date = $test_date
  AND (quantity          IS NULL OR quantity          <= 0
    OR price             IS NULL OR price             <= 0
    OR trade_value_local IS NULL OR trade_value_local <= 0
    OR trade_value_usd   IS NULL OR trade_value_usd   <= 0);

-- C4. curated quantity/price precision: values must survive the INSERT
--     without rounding (spot-check a known fractional-quantity trade if present).
SELECT 'C4_precision_loss_in_curated' AS test,
       c.trade_id,
       c.quantity          AS curated_qty,
       r.quantity          AS staging_qty,
       c.price             AS curated_price,
       r.price             AS staging_price,
       c.fx_rate_to_usd    AS curated_rate,
       r.fx_rate_to_usd    AS staging_rate
FROM curated.trades c
JOIN stg.trades_resolved r
  ON r.batch_date = c.batch_date AND r.trade_id = c.trade_id
WHERE c.batch_date = $test_date
  AND (c.quantity       <> r.quantity
    OR c.price          <> r.price
    OR c.fx_rate_to_usd <> r.fx_rate_to_usd);

-- ===========================================================================
-- SECTION D: ctrl.alerts  (gate-firing and exception-handler coverage)
-- ===========================================================================

-- D1. When the batch ends in FAILED_GATE or FAILED, an alert must exist.
--     (Only meaningful when such a status is recorded; query returns nothing
--      on a clean SUCCESS run.)
SELECT 'D1_no_alert_for_failed_gate' AS test, b.batch_date, b.status
FROM ctrl.batch_control b
WHERE b.batch_date = $test_date
  AND b.status IN ('FAILED_GATE', 'FAILED_EMPTY', 'FAILED')
  AND NOT EXISTS (
    SELECT 1 FROM ctrl.alerts a
    WHERE a.batch_date = b.batch_date);

-- ===========================================================================
-- SECTION E: ctrl.batch_control  (attempt history)
-- ===========================================================================

-- E1. Each (batch_date, attempt_number) pair must be unique.
SELECT 'E1_duplicate_attempt_number' AS test, batch_date, attempt_number, COUNT(*)
FROM ctrl.batch_control
WHERE batch_date = $test_date
GROUP BY batch_date, attempt_number
HAVING COUNT(*) > 1;

-- E2. Attempt numbers must be contiguous from 1.
SELECT 'E2_gap_in_attempt_numbers' AS test, batch_date, attempt_number
FROM (
  SELECT batch_date, attempt_number,
         LAG(attempt_number) OVER (PARTITION BY batch_date ORDER BY attempt_number) AS prev
  FROM ctrl.batch_control
  WHERE batch_date = $test_date
)
WHERE attempt_number <> COALESCE(prev + 1, 1);
