-- =============================================================================
-- 09_currency_conversion.sql
-- STEP 4 - REFERENTIAL DQ + ENRICHMENT + USD CONVERSION.
--
-- Valid trades are joined to the security master on ISIN, then converted:
--     trade_value_local = quantity x price           (in the security's currency)
--     trade_value_usd   = trade_value_local x rate   (rate = USD per 1 unit)
--
-- Trades that cannot be completed are quarantined (stage REFERENTIAL_DQ):
--   UNKNOWN_SECURITY    ISIN not in securities.csv        <- the required check
--   AMBIGUOUS_SECURITY  ISIN has conflicting rows in securities.csv (a plain
--                       join would silently duplicate the trade). Note: exact
--                       duplicate rows (all columns identical) are deduped
--                       first; only genuinely conflicting rows are ambiguous.
--   MISSING_CURRENCY    security has no currency
--   NO_FX_RATE          no USD rate for that currency
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

-- FX rates are DATA, not code: to change a rate or plug in a live feed you
-- change this table. valid_from lets rates be dated; the latest one on or
-- before the batch date is used.
CREATE TABLE IF NOT EXISTS curated.fx_rates (
  currency    VARCHAR,
  rate_to_usd NUMBER(18,8),
  valid_from  DATE
);

MERGE INTO curated.fx_rates t
USING (
  SELECT * FROM VALUES
    ('USD', 1.0,   '2000-01-01'::DATE),
    ('EUR', 1.1,   '2000-01-01'::DATE),
    ('GBP', 1.25,  '2000-01-01'::DATE),
    ('JPY', 0.007, '2000-01-01'::DATE)
    AS v(currency, rate_to_usd, valid_from)
) s
ON t.currency = s.currency AND t.valid_from = s.valid_from
WHEN NOT MATCHED THEN INSERT (currency, rate_to_usd, valid_from)
  VALUES (s.currency, s.rate_to_usd, s.valid_from);
-- CHF is intentionally absent: the sample CHF trade must be quarantined.

CREATE TABLE IF NOT EXISTS stg.trades_resolved (
  batch_date        DATE,
  row_seq           NUMBER,
  trade_id          VARCHAR,
  isin              VARCHAR,
  quantity          NUMBER(24,6),
  price             NUMBER(24,8),
  side              VARCHAR,
  trade_date        DATE,
  cusip             VARCHAR,
  sedol             VARCHAR,
  ticker            VARCHAR,
  security_name     VARCHAR,
  asset_type        VARCHAR,
  country           VARCHAR,
  exchange          VARCHAR,
  currency          VARCHAR,
  fx_rate_to_usd    NUMBER(18,8),
  trade_value_local NUMBER(24,2),
  trade_value_usd   NUMBER(24,2),
  reject_code       VARCHAR,       -- NULL = trade is complete and can be published
  reject_detail     VARCHAR
);

CREATE OR REPLACE PROCEDURE ctrl.sp_enrich(p_batch_date DATE)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
BEGIN
  DELETE FROM stg.trades_resolved WHERE batch_date = :p_batch_date;
  DELETE FROM ctrl.quarantine     WHERE batch_date = :p_batch_date AND stage = 'REFERENTIAL_DQ';

  INSERT INTO stg.trades_resolved
    (batch_date, row_seq, trade_id, isin, quantity, price, side, trade_date,
     cusip, sedol, ticker, security_name, asset_type, country, exchange, currency,
     fx_rate_to_usd, trade_value_local, trade_value_usd, reject_code, reject_detail)
  SELECT
    c.batch_date, c.row_seq, c.trade_id, c.isin, c.qty_n, c.price_n, c.side_u, c.date_d,
    s.cusip, s.sedol, s.ticker, s.name, s.asset_type, s.country, s.exchange, s.currency,
    fx.rate_to_usd,
    ROUND(c.qty_n * c.price_n, 2),
    ROUND(c.qty_n * c.price_n * fx.rate_to_usd, 2),
    CASE
      WHEN s.n_rows > 1             THEN 'AMBIGUOUS_SECURITY'
      WHEN s.isin IS NULL           THEN 'UNKNOWN_SECURITY'
      WHEN s.currency IS NULL       THEN 'MISSING_CURRENCY'
      WHEN fx.rate_to_usd IS NULL   THEN 'NO_FX_RATE'
    END,
    CASE
      WHEN s.n_rows > 1             THEN c.isin || ' has conflicting rows in securities reference data'
      WHEN s.isin IS NULL           THEN c.isin || ' not found in securities reference data'
      WHEN s.currency IS NULL       THEN 'security ' || c.isin || ' has no currency'
      WHEN fx.rate_to_usd IS NULL   THEN 'no USD rate configured for ' || s.currency
    END
  FROM stg.trades_checked c
  -- Dedupe the security master before joining:
  --   Step 1: strip exact duplicate rows (all columns identical -> keep one).
  --   Step 2: count the remaining distinct rows per ISIN. n_rows > 1 means the
  --           ISIN has genuinely conflicting data (e.g. different currency on
  --           two rows), which is ambiguous and must be quarantined.
  --   A single harmless duplicate row in the CSV now counts as 1, not 2.
  LEFT JOIN (
    SELECT isin,
           COUNT(*) AS n_rows,
           MIN(cusip)      AS cusip,
           MIN(sedol)      AS sedol,
           MIN(ticker)     AS ticker,
           MIN(name)       AS name,
           MIN(asset_type) AS asset_type,
           MIN(country)    AS country,
           MIN(exchange)   AS exchange,
           MIN(currency)   AS currency
    FROM (
      -- Dedupe identical rows first so a repeated CSV line is not treated
      -- as a conflict.
      SELECT DISTINCT isin, cusip, sedol, ticker, name,
                      asset_type, country, exchange, currency
      FROM stg.stg_securities
      WHERE batch_date = :p_batch_date AND isin IS NOT NULL
    ) deduped
    GROUP BY isin
  ) s ON s.isin = c.isin
  -- latest rate on or before the batch date, one per currency
  LEFT JOIN (
    SELECT currency, rate_to_usd
    FROM curated.fx_rates
    WHERE valid_from <= :p_batch_date
    QUALIFY ROW_NUMBER() OVER (PARTITION BY currency ORDER BY valid_from DESC) = 1
  ) fx ON fx.currency = s.currency
  WHERE c.batch_date = :p_batch_date AND c.is_valid;

  -- trades that could not be completed -> quarantine (raw values from the checked table)
  INSERT INTO ctrl.quarantine
    (batch_date, trade_id, isin, quantity, price, side, trade_date, stage, reason_code, reason_detail)
  SELECT c.batch_date, c.trade_id, c.isin, c.quantity, c.price, c.side, c.trade_date,
         'REFERENTIAL_DQ', r.reject_code, r.reject_detail
  FROM stg.trades_resolved r
  JOIN stg.trades_checked c
    ON c.batch_date = r.batch_date AND c.row_seq = r.row_seq
  WHERE r.batch_date = :p_batch_date AND r.reject_code IS NOT NULL;

  RETURN 'enriched batch ' || TO_VARCHAR(p_batch_date);
END;
$$;
