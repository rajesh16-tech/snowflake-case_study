-- =============================================================================
-- 01_database_setup.sql
-- Creates the database, the four schemas (one per pipeline layer) and a small
-- warehouse. Safe to re-run (IF NOT EXISTS).
--
--   RAW      files loaded exactly as received (never modified)
--   STG      parsed / checked / enriched working tables
--   CURATED  the only layer analysts and BI tools read
--   CTRL     batch control, quarantine, config, procedures, tasks
-- =============================================================================
USE ROLE SYSADMIN;

CREATE DATABASE IF NOT EXISTS trade_platform;
CREATE SCHEMA IF NOT EXISTS trade_platform.raw;
CREATE SCHEMA IF NOT EXISTS trade_platform.stg;
CREATE SCHEMA IF NOT EXISTS trade_platform.curated;
CREATE SCHEMA IF NOT EXISTS trade_platform.ctrl;

CREATE WAREHOUSE IF NOT EXISTS eod_wh
  WAREHOUSE_SIZE = 'XSMALL'
  AUTO_SUSPEND   = 60          -- seconds idle before it stops costing credits
  AUTO_RESUME    = TRUE
  INITIALLY_SUSPENDED = TRUE;

USE DATABASE trade_platform;
USE WAREHOUSE eod_wh;
