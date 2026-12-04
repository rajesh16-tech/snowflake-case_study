-- =============================================================================
-- 06_ingestion.sql
-- STEP 1 - INGEST: COPY the two files for one batch date from the stage into
-- the RAW tables.
--
-- Rerun-safe: the batch's old raw rows are deleted first and FORCE = TRUE makes
-- COPY reload a file it has already loaded (COPY normally skips known files).
-- =============================================================================
USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;

CREATE OR REPLACE PROCEDURE ctrl.sp_ingest(p_batch_date DATE)
RETURNS VARCHAR
LANGUAGE SQL
AS
$$
DECLARE
  v_folder VARCHAR;
  v_sql    VARCHAR;
BEGIN
  v_folder := '@raw.stg_eod/' || TO_VARCHAR(p_batch_date) || '/';

  -- Remove earlier loads of this batch (and any half-loaded rows with no date).
  DELETE FROM raw.raw_trades_xml WHERE batch_date = :p_batch_date OR batch_date IS NULL;
  DELETE FROM raw.raw_securities WHERE batch_date = :p_batch_date OR batch_date IS NULL;

  -- trades.xml -> one VARIANT row
  v_sql := 'COPY INTO raw.raw_trades_xml (file_name, xml_data) '
        || 'FROM (SELECT METADATA$FILENAME, $1 FROM ' || v_folder || 'trades.xml) '
        || 'FILE_FORMAT = (FORMAT_NAME = ''raw.ff_trades_xml'') '
        || 'FORCE = TRUE ON_ERROR = ABORT_STATEMENT';
  EXECUTE IMMEDIATE :v_sql;

  -- securities.csv -> one row per security
  v_sql := 'COPY INTO raw.raw_securities '
        || '(isin, cusip, sedol, ticker, name, currency, exchange, asset_type, country, file_name) '
        || 'FROM (SELECT $1,$2,$3,$4,$5,$6,$7,$8,$9, METADATA$FILENAME FROM ' || v_folder || 'securities.csv) '
        || 'FILE_FORMAT = (FORMAT_NAME = ''raw.ff_securities_csv'') '
        || 'FORCE = TRUE ON_ERROR = ABORT_STATEMENT';
  EXECUTE IMMEDIATE :v_sql;

  -- Stamp the rows we just loaded with their batch date.
  UPDATE raw.raw_trades_xml SET batch_date = :p_batch_date WHERE batch_date IS NULL;
  UPDATE raw.raw_securities SET batch_date = :p_batch_date WHERE batch_date IS NULL;

  RETURN 'ingested batch ' || TO_VARCHAR(p_batch_date);
END;
$$;
