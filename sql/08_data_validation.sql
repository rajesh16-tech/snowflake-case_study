-- =============================================================================
-- 08_data_validation.sql
-- STEP 3 - ROW-LEVEL DATA QUALITY. Checks that need no reference data.
--
--   MISSING_FIELD      a required field is empty
--   INVALID_ISIN       wrong format or failed check digit (Luhn)
--   INVALID_QUANTITY   not a number, or not > 0
--   INVALID_PRICE      not a number, or not > 0
--   INVALID_SIDE       not BUY / SELL (case and spaces are tolerated)
--   INVALID_DATE       not YYYY-MM-DD
--   FUTURE_DATE        trade date later than the batch date
--   DUPLICATE_TRADE_ID same trade id seen earlier in the file (first one wins,
--                      regardless of whether the first occurrence is itself valid)
--
-- Every trade is kept in stg.trades_checked with a verdict. Invalid ones are
-- copied to ctrl.quarantine with ALL their failure reasons; valid ones go on.
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- ISIN = 2 letters + 9 alphanumerics + 1 check digit. Letters become numbers
-- (A=10 ... Z=35), then the standard Luhn checksum must be divisible by 10.
CREATE OR REPLACE FUNCTION ctrl.fn_is_valid_isin(isin VARCHAR)
RETURNS BOOLEAN
LANGUAGE JAVASCRIPT
AS
$$
  if (ISIN === null || ISIN === undefined) { return false; }
  if (!/^[A-Z]{2}[A-Z0-9]{9}[0-9]$/.test(ISIN)) { return false; }
  var digits = "";
  for (var i = 0; i < ISIN.length; i++) {
    digits += parseInt(ISIN.charAt(i), 36).toString();
  }
  var total = 0;
  for (var j = 0; j < digits.length; j++) {
    var d = parseInt(digits.charAt(digits.length - 1 - j), 10);
    if (j % 2 === 1) { d = d * 2; if (d > 9) { d = d - 9; } }
    total += d;
  }
  return total % 10 === 0;
$$;

CREATE TABLE IF NOT EXISTS stg.trades_checked (
  batch_date     DATE,
  row_seq        NUMBER,
  trade_id       VARCHAR,
  isin           VARCHAR,
  quantity       VARCHAR,          -- raw text, kept for the quarantine record
  price          VARCHAR,
  side           VARCHAR,
  trade_date     VARCHAR,
  qty_n          NUMBER(24,6),     -- typed values (NULL when invalid)
  price_n        NUMBER(24,8),
  side_u         VARCHAR,
  date_d         DATE,
  is_valid       BOOLEAN,
  reason_codes   VARCHAR,
  reason_details VARCHAR
);

CREATE OR REPLACE PROCEDURE ctrl.sp_validate_rows(p_batch_date DATE)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
BEGIN
  DELETE FROM stg.trades_checked WHERE batch_date = :p_batch_date;
  DELETE FROM ctrl.quarantine    WHERE batch_date = :p_batch_date AND stage = 'ROW_DQ';

  -- (a) evaluate every check for every trade
  INSERT INTO stg.trades_checked
    (batch_date, row_seq, trade_id, isin, quantity, price, side, trade_date,
     qty_n, price_n, side_u, date_d, is_valid, reason_codes, reason_details)
  SELECT
    f.batch_date, f.row_seq, f.trade_id, f.isin, f.quantity, f.price, f.side, f.trade_date,
    f.qty_n, f.price_n, f.side_u, f.date_d,
    (ARRAY_SIZE(f.missing) = 0 AND NOT f.f_isin AND NOT f.f_qty AND NOT f.f_price
       AND NOT f.f_side AND NOT f.f_date AND NOT f.f_future),
    NULLIF(ARRAY_TO_STRING(ARRAY_CONSTRUCT_COMPACT(
      IFF(ARRAY_SIZE(f.missing) > 0, 'MISSING_FIELD', NULL),
      IFF(f.f_isin,   'INVALID_ISIN',     NULL),
      IFF(f.f_qty,    'INVALID_QUANTITY', NULL),
      IFF(f.f_price,  'INVALID_PRICE',    NULL),
      IFF(f.f_side,   'INVALID_SIDE',     NULL),
      IFF(f.f_date,   'INVALID_DATE',     NULL),
      IFF(f.f_future, 'FUTURE_DATE',      NULL)), ';'), ''),
    NULLIF(ARRAY_TO_STRING(ARRAY_CONSTRUCT_COMPACT(
      IFF(ARRAY_SIZE(f.missing) > 0, 'missing: ' || ARRAY_TO_STRING(f.missing, ','), NULL),
      IFF(f.f_isin,   'ISIN fails format/check-digit validation', NULL),
      IFF(f.f_qty,    'quantity is not a number > 0',             NULL),
      IFF(f.f_price,  'price is not a number > 0',                NULL),
      IFF(f.f_side,   'side is not BUY or SELL',                  NULL),
      IFF(f.f_date,   'trade_date is not YYYY-MM-DD',             NULL),
      IFF(f.f_future, 'trade_date is after the batch date',       NULL)), '; '), '')
  FROM (
    SELECT
      b.*,
      ARRAY_CONSTRUCT_COMPACT(
        IFF(b.trade_id   IS NULL, 'trade_id',   NULL),
        IFF(b.isin       IS NULL, 'isin',       NULL),
        IFF(b.quantity   IS NULL, 'quantity',   NULL),
        IFF(b.price      IS NULL, 'price',      NULL),
        IFF(b.side       IS NULL, 'side',       NULL),
        IFF(b.trade_date IS NULL, 'trade_date', NULL)) AS missing,
      (b.isin IS NOT NULL AND NOT ctrl.fn_is_valid_isin(b.isin))              AS f_isin,
      (b.quantity IS NOT NULL AND (b.qty_n IS NULL OR b.qty_n <= 0))          AS f_qty,
      (b.price IS NOT NULL AND (b.price_n IS NULL OR b.price_n <= 0))         AS f_price,
      (b.side IS NOT NULL AND b.side_u NOT IN ('BUY', 'SELL'))                AS f_side,
      (b.trade_date IS NOT NULL AND b.date_d IS NULL)                         AS f_date,
      (b.date_d IS NOT NULL AND b.date_d > :p_batch_date)                     AS f_future
    FROM (
      SELECT
        s.*,
        TRY_TO_DECIMAL(s.quantity, 24, 6)           AS qty_n,
        TRY_TO_DECIMAL(s.price, 24, 8)              AS price_n,
        UPPER(s.side)                               AS side_u,
        TRY_TO_DATE(s.trade_date, 'YYYY-MM-DD')     AS date_d
      FROM stg.stg_trades s
      WHERE s.batch_date = :p_batch_date
    ) b
  ) f;

  -- (b) Duplicate trade IDs: mark every occurrence beyond the FIRST as a
  --     duplicate. The first occurrence is determined by the lowest row_seq
  --     regardless of whether that first row is itself valid. This prevents
  --     a later (valid) copy of a duplicate ID from being silently published
  --     when the earlier copy failed row-level checks.
  --
  --     Example: row_seq 2  = T003 (invalid: bad quantity)  -> stays invalid
  --              row_seq 19 = T003 (valid copy)             -> marked DUPLICATE
  --     Both end up in quarantine; neither is published.
  UPDATE stg.trades_checked AS c
  SET is_valid = FALSE,
      reason_codes   = CASE
                         WHEN reason_codes IS NULL OR reason_codes = ''
                           THEN 'DUPLICATE_TRADE_ID'
                         ELSE reason_codes || ';DUPLICATE_TRADE_ID'
                       END,
      reason_details = CASE
                         WHEN reason_details IS NULL OR reason_details = ''
                           THEN trade_id || ' already seen earlier in this file'
                         ELSE reason_details || '; ' || trade_id || ' already seen earlier in this file'
                       END
  FROM (
    -- every row_seq that is NOT the minimum for its trade_id
    SELECT batch_date, row_seq
    FROM stg.trades_checked
    WHERE batch_date = :p_batch_date
    QUALIFY ROW_NUMBER() OVER (PARTITION BY trade_id ORDER BY row_seq) > 1
  ) d
  WHERE c.batch_date = d.batch_date
    AND c.row_seq    = d.row_seq
    AND c.batch_date = :p_batch_date;

  -- (c) invalid rows go to quarantine, with the raw values as received
  INSERT INTO ctrl.quarantine
    (batch_date, trade_id, isin, quantity, price, side, trade_date, stage, reason_code, reason_detail)
  SELECT batch_date, trade_id, isin, quantity, price, side, trade_date,
         'ROW_DQ', reason_codes, reason_details
  FROM stg.trades_checked
  WHERE batch_date = :p_batch_date AND NOT is_valid;

  RETURN 'row-level checks done for ' || TO_VARCHAR(p_batch_date);
END;
$$;
