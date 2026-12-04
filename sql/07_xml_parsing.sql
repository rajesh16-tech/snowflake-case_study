-- =============================================================================
-- 07_xml_parsing.sql
-- STEP 2 - PARSE: turn the XML document (one VARIANT) into a normal table with
-- one row per trade, and tidy the securities text columns.
--
-- How Snowflake represents XML in a VARIANT:
--   element     ->  { "@": "<tag name>", "$": <content>, "@<attr>": <attr value> }
--   <trades batch_date="2026-11-25">  ->  xml:"@batch_date"
--   <trade id="T001">                 ->  trade:"@id"
--   <isin>US...</isin>                ->  XMLGET(trade,'isin'):"$"
--
-- All parsed columns stay TEXT here. Typing happens in the validation step, so
-- a bad value becomes a quarantined row rather than a failed load.
-- Empty strings become NULL (= "missing").
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

CREATE TABLE IF NOT EXISTS stg.stg_trades (
  batch_date DATE,
  row_seq    NUMBER,      -- position of the trade in the file (used for duplicate handling)
  trade_id   VARCHAR,
  isin       VARCHAR,
  quantity   VARCHAR,
  price      VARCHAR,
  side       VARCHAR,
  trade_date VARCHAR
);

CREATE TABLE IF NOT EXISTS stg.stg_securities (
  batch_date DATE,
  isin       VARCHAR,
  cusip      VARCHAR,
  sedol      VARCHAR,
  ticker     VARCHAR,
  name       VARCHAR,
  currency   VARCHAR,
  exchange   VARCHAR,
  asset_type VARCHAR,
  country    VARCHAR
);

CREATE OR REPLACE PROCEDURE ctrl.sp_parse_xml(p_batch_date DATE)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  v_xml_date DATE;
  batch_date_mismatch EXCEPTION (-20002, 'batch_date inside trades.xml is missing or differs from the requested batch date');
BEGIN
  -- Guard against a wrong/stale file: the date inside the XML must match.
  SELECT MAX(xml_data:"@batch_date"::DATE) INTO :v_xml_date
  FROM raw.raw_trades_xml
  WHERE batch_date = :p_batch_date;

  IF (v_xml_date IS NULL OR v_xml_date <> p_batch_date) THEN
    RAISE batch_date_mismatch;
  END IF;

  -- ---- trades --------------------------------------------------------------
  DELETE FROM stg.stg_trades WHERE batch_date = :p_batch_date;

  INSERT INTO stg.stg_trades (batch_date, row_seq, trade_id, isin, quantity, price, side, trade_date)
  SELECT
    :p_batch_date,
    f.index,
    NULLIF(TRIM(f.value:"@id"::VARCHAR), ''),
    NULLIF(UPPER(TRIM(XMLGET(f.value, 'isin'):"$"::VARCHAR)), ''),
    NULLIF(TRIM(XMLGET(f.value, 'quantity'):"$"::VARCHAR), ''),
    NULLIF(TRIM(XMLGET(f.value, 'price'):"$"::VARCHAR), ''),
    NULLIF(TRIM(XMLGET(f.value, 'side'):"$"::VARCHAR), ''),
    NULLIF(TRIM(XMLGET(f.value, 'trade_date'):"$"::VARCHAR), '')
  FROM raw.raw_trades_xml r,
       -- "$" is an array when the root has several children, a single object when it has one
       LATERAL FLATTEN(INPUT => IFF(IS_ARRAY(r.xml_data:"$"), r.xml_data:"$", ARRAY_CONSTRUCT(r.xml_data:"$"))) f
  WHERE r.batch_date = :p_batch_date
    AND f.value:"@"::VARCHAR = 'trade';

  -- ---- securities ----------------------------------------------------------
  DELETE FROM stg.stg_securities WHERE batch_date = :p_batch_date;

  INSERT INTO stg.stg_securities
    (batch_date, isin, cusip, sedol, ticker, name, currency, exchange, asset_type, country)
  SELECT
    batch_date,
    NULLIF(UPPER(TRIM(isin)), ''),
    NULLIF(TRIM(cusip), ''),
    NULLIF(TRIM(sedol), ''),
    NULLIF(TRIM(ticker), ''),
    NULLIF(TRIM(name), ''),
    NULLIF(UPPER(TRIM(currency)), ''),
    NULLIF(TRIM(exchange), ''),
    NULLIF(TRIM(asset_type), ''),
    NULLIF(TRIM(country), '')
  FROM raw.raw_securities
  WHERE batch_date = :p_batch_date;

  RETURN 'parsed batch ' || TO_VARCHAR(p_batch_date);
END;
$$;
