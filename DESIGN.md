# DESIGN – Production EOD Trade Pipeline

Platform: **AWS S3 + Snowflake**, orchestrated by **Snowflake Tasks** (simple, in this repo) or
**Airflow** (when the pipeline grows into many dependent jobs). The SQL in `sql/` is the
implementation of this design; this document explains how it runs in production.

## 1. Architecture

```
S3 landing (trades.xml, securities.csv)
        ↓
Snowflake stage → RAW_TRADES, RAW_SECURITIES
        ↓
Row-level DQ ──invalid──→ QUARANTINE
        ↓ valid
Join to SECURITIES + FX_RATES (referential DQ) ──invalid──→ QUARANTINE
        ↓
USD conversion
        ↓
Reject-rate gate ──fail──→ alert, no publish
        ↓ pass
CURATED_TRADES + BATCH_CONTROL update
```

| Layer | Object | Script |
|---|---|---|
| Landing | `s3://<bucket>/eod/landing/<batch_date>/` via stage `raw.stg_eod` | 03, 04 |
| Raw | `raw.raw_trades_xml` (VARIANT), `raw.raw_securities` | 05, 06 |
| Parse | `stg.stg_trades`, `stg.stg_securities` | 07 |
| Row DQ | `stg.trades_checked` -> `ctrl.quarantine` | 08 |
| Referential DQ + USD | `stg.trades_resolved`, `curated.fx_rates` | 09 |
| Gate + publish | `curated.trades`, `ctrl.batch_control` (one row per attempt, never overwritten) | 10, 11 |
| Errors / alerts | `ctrl.quarantine`, `ctrl.alerts` | 12 |
| Orchestration | `ctrl.sp_run_eod_batch`, tasks | 13 |

Principles: raw data is never modified (any day can be reprocessed); bad rows are quarantined
with a reason instead of being dropped or crashing the run; only `curated` is exposed to users;
every step is parameterised by `batch_date` and is idempotent.

## 2. Infrastructure

* **Landing:** S3 bucket with versioning, SSE-KMS encryption and a lifecycle rule that archives (does
  not delete) old files for audit/replay. The OMS and the security-master system write through separate
  IAM roles with write-only access to their prefix.
* **Snowflake access to S3:** a *storage integration* (IAM role, no keys in code) + an external stage with
  a directory table (script 03/04). `AUTO_REFRESH` with S3 event notifications keeps the file list current.
* **Compute:** an X-Small warehouse dedicated to this pipeline, `AUTO_SUSPEND = 60`, so it costs credits
  only while the batch runs. Analysts use a separate warehouse so they never slow the batch.
* **Transformations:** versioned SQL stored procedures (this repo). dbt is a good alternative if the
  team wants model lineage and built-in tests.
* **Data quality:** the rules in `08`/`09` plus `tests/data_quality_tests.sql`. Declarative frameworks
  (dbt tests, Soda, Great Expectations) can run the same checks in CI and on a schedule.
* **Environments and CI/CD:** separate dev/staging/prod databases (or accounts). GitHub Actions deploys the
  scripts with `snowsql`/Snowflake CLI on merge, and runs the SQL tests against staging first. Infrastructure
  (integration, stages, roles, warehouses) is defined with Terraform.
* **Security:** least-privilege roles (loader, transformer, analyst); analysts can read only `curated`;
  masking policies for sensitive columns if needed; secrets in AWS Secrets Manager.

## 3. Automation

* `ctrl.task_eod_batch` runs every 15 minutes in the delivery window (e.g. 22:00–23:45 on trading days,
  in the exchange time zone). Each run calls `sp_run_eod_batch(<today>, FALSE)`.
* It is **not** a blind cron job. The first thing the procedure does is check that **both** files for the
  date exist in the stage:
  * files missing -> status `WAITING_FOR_FILES`, exit cleanly, try again in 15 minutes;
  * batch already `SUCCESS` -> `SKIPPED` (so the repeated runs are harmless);
  * both present -> run steps 06 -> 07 -> 08 -> 09 -> 11.
* Holidays: a calendar table (or Airflow calendar) suppresses runs on market holidays.
* **Idempotent by `batch_date`:** each step deletes and rewrites only its own date; publish is one transaction.
  Reruns and backfills are therefore safe: `CALL ctrl.sp_run_eod_batch('<date>', TRUE)` for any date.
* Event-driven alternative: S3 event -> Snowpipe loads raw automatically, and a stream/task fires when both
  files for a date are present. The polling approach is simpler and tolerates out-of-order arrival.
* When dependencies grow (downstream marts, BI refresh, ML features), move the same procedures behind an
  Airflow DAG: `wait_for_files -> ingest -> parse -> validate -> enrich -> gate -> publish -> notify`, with
  retries and SLAs per task.

## 4. Error handling

| Problem | How it is handled |
|---|---|
| **Late or missing file** | Status `WAITING_FOR_FILES`; polling continues until the deadline. At 23:55 `task_eod_deadline_check` writes a P1 alert if the batch is not `SUCCESS`. A partial batch is never published: both files are required. |
| **Wrong / stale file** | `sp_parse_xml` raises an error if the `batch_date` inside the XML differs from the requested date. Empty files end in `FAILED_EMPTY`. |
| **Malformed XML / wrong CSV columns** | `COPY` fails (`ON_ERROR = ABORT_STATEMENT`, column-count check). The procedure records `FAILED` with the message and re-raises, so the task fails visibly and nothing is published. |
| **Bad rows** | Row and referential checks send them to `ctrl.quarantine` with stage, reason code and detail; good rows continue. Ops fix the cause (e.g. add the missing security or FX rate) and rerun the day. |
| **Systemic quality problem** | Reject-rate gate (`MAX_REJECT_RATE`, default 5%): the run is `FAILED_GATE`, curated is **not** touched, analysts keep the last good data. `sp_gate_and_publish` writes a P1 alert immediately — the 23:55 watchdog is a backstop for missing-file scenarios, not the primary alert path. A volume check against the 20-day average is the natural next gate. |
| **Unexpected failure** | `EXCEPTION` handler in `sp_run_eod_batch` writes `FAILED` + the error message to `batch_control` and inserts a P1 alert immediately, naming the failing step. Tasks auto-retry up to 2 times (`TASK_AUTO_RETRY_ATTEMPTS = 2`) on transient infrastructure failures; this is safe because every step is idempotent. |
| **Half-written output** | Publish (`DELETE` + `INSERT` into curated) is one transaction: all of a day's trades appear or none do. |
| **Lost rows** | Reconciliation `read = passed + rejected` is asserted every run (error `-20003` if it fails). |
| **Missing FX rate** | The trade is quarantined as `NO_FX_RATE`, never published with a NULL USD value. |

## 5. Monitoring and alerting

**What we track** (`ctrl.batch_control`, `ctrl.quarantine`, Snowflake `QUERY_HISTORY`/`TASK_HISTORY`/metering views):
* *Freshness:* time the batch reached `SUCCESS` vs. the SLA.
* *Volume:* rows read / passed / rejected, reject rate, and trade count vs. the trailing average.
* *Quality:* rejects by `reason_code` (`ctrl.v_quarantine_summary`); notional USD vs. history.
* *Performance and cost:* task duration, warehouse credits per run, retry count.

**Dashboard:** Snowsight dashboard or Grafana/Tableau over `batch_control` and `v_quarantine_summary`.

**Alerts**

| Severity | Condition | Route |
|---|---|---|
| P1 (page) | batch not `SUCCESS` at deadline; `FAILED`; `FAILED_GATE`; `FAILED_EMPTY`; reconciliation error | PagerDuty |
| P2 (warn) | reject rate above ~1%; runtime > 2x normal; volume off by > 30% | Slack |
| Info | daily success summary | Slack/e-mail |

`ctrl.alerts` is the single place alerts are written. A Snowflake `ALERT` object (or a task using a
notification integration / `SYSTEM$SEND_EMAIL`) reads it and forwards to e-mail, Slack or PagerDuty. Each alert carries the batch date, the failing step (e.g. `sp_gate_and_publish [attempt 1]`), and a runbook link. Consumers see "data as of" from `batch_control`.

## 6. Scalability (10,000x more trades)

1. **Ingestion.** One XML document is loaded as a single `VARIANT`, which Snowflake limits to 16 MB, so this
   is the first thing that breaks. At scale the OMS delivers many smaller files (split by time slice, desk
   or account) or, better, Parquet/JSON-lines. `COPY INTO` / Snowpipe loads files in parallel, and each file
   becomes rows in `raw`. Parsing then happens per file, in parallel.
2. **Compute.** Every transformation is set-based SQL, so a larger or multi-cluster warehouse scales it
   with no code change. (Spark/Databricks on a lakehouse is the equivalent on that stack.)
3. **Join.** The security master is small (≤ millions of rows) and FX rates are tiny, so they are broadcast
   to the large trade table. The big side never needs to be reshuffled.
4. **Storage layout.** Cluster `curated.trades` by `trade_date` (and optionally `exchange`) so queries and
   reruns prune to the relevant micro-partitions. With an open table format, use Iceberg partitioned the same way.
5. **Incremental processing.** Only the new batch date is processed; delete+insert is scoped to one date,
   so cost follows the day's size, not the history's.
6. **Quarantine at scale.** Stored as a table partitioned by date. Alerts include counts and a sample, not
   every bad row.
7. **Fresher data.** If consumers need intraday data, switch to micro-batches (Snowpipe Streaming /
   Kafka) and apply the same rules per micro-batch.
8. **Cost control.** Auto-suspend, right-sized warehouses, retention on `raw`, and a metric for credits
   per million trades.

## 7. Governance

Roles: loader (writes raw), transformer (owns stg/ctrl procedures), analyst (reads curated only).
`BATCH_CONTROL` plus Snowflake `ACCESS_HISTORY` give an audit trail. Retention for raw and curated trade
data follows regulatory requirements for trade records. Time Travel (and Fail-safe) allows recovery from a
bad publish.

## 8. Trade-offs and what I would improve next

| Topic | Now | Next |
|---|---|---|
| FX | static table (`curated.fx_rates`, dated rows) | daily feed into the same table; no code change |
| Alerts | rows in `ctrl.alerts` | notification integration to Slack/PagerDuty |
| Gate | reject rate only | + volume vs. trailing average, + price/notional outlier warnings |
| Amendments / cancels | not handled | needs a trade version/status field from the OMS and a `MERGE` strategy |
| XML size | single-document `VARIANT` | split files or Parquet upstream |
| Deployment | manual `snowsql` | CI/CD pipeline + Terraform |
