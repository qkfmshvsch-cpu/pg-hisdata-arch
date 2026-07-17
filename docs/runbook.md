# Runbook

## Preconditions

- PostgreSQL 14+ on both source and archive sides.
- Two databases:
  - source database with the live partitioned parents
  - separate archive database for copied historical tables
- `postgres_fdw` and `dblink` available in the source database.
- No real passwords stored in this repository.

## Deployment

Run the SQL against the source database:

```powershell
psql -v ON_ERROR_STOP=1 -f .\sql\pg_partition_archive.sql "$env:PGSOURCEURL"
```

That creates schema `archive` and all required tables/functions/procedures.

## Connection Metadata

Insert or upsert one row in `archive.arc_connection` for each archive target.
This example intentionally omits a real password:

```sql
INSERT INTO archive.arc_connection (
    connection_name,
    host_name,
    port_number,
    database_name,
    user_name,
    options
)
VALUES (
    'archive_primary',
    'archive-db.internal',
    5432,
    'archive_db',
    'archive_user',
    '{"application_name":"pg_partition_archive"}'::jsonb
)
ON CONFLICT (connection_name) DO UPDATE
SET host_name = EXCLUDED.host_name,
    port_number = EXCLUDED.port_number,
    database_name = EXCLUDED.database_name,
    user_name = EXCLUDED.user_name,
    options = EXCLUDED.options,
    updated_at = now();
```

Notes:

- `archive.ensure_archive_server(bigint)` requires `host_name`, `port_number`,
  `database_name`, and `user_name` to be non-null.
- `options` may include string-valued libpq options such as
  `application_name` or `password`.
- Unsafe option keys are rejected by `archive.get_arc_dsn(bigint)`.
- Each connection owns a stable FDW server named
  `archive_server_<connection_id>`; names contain no host, database, user, or
  password data.

## Config Metadata

Insert or upsert one row in `archive.config` per source parent table:

```sql
INSERT INTO archive.config (
    parent_table,
    archive_schema_name,
    archive_table_prefix,
    partition_name_prefix,
    retention_days,
    is_enabled,
    archive_connection_id,
    batch_size
)
VALUES (
    'public.orders'::regclass,
    'orders_archive',
    'arc_',
    'orders_',
    90,
    true,
    (
        SELECT connection_id
        FROM archive.arc_connection
        WHERE connection_name = 'archive_primary'
    ),
    50000
)
ON CONFLICT (parent_table) DO UPDATE
SET archive_schema_name = EXCLUDED.archive_schema_name,
    archive_table_prefix = EXCLUDED.archive_table_prefix,
    partition_name_prefix = EXCLUDED.partition_name_prefix,
    retention_days = EXCLUDED.retention_days,
    is_enabled = EXCLUDED.is_enabled,
    archive_connection_id = EXCLUDED.archive_connection_id,
    batch_size = EXCLUDED.batch_size,
    updated_at = now();
```

Operational meaning:

- `parent_table` must be a native `RANGE` partitioned parent.
- `partition_name_prefix` must be non-empty after trimming.
- `retention_days` and `batch_size` must be positive integers.
- A successful real run always detaches and drops the source partition after
  verification.

## Accepted Partition Suffixes

After `partition_name_prefix`, the SQL accepts:

- `YYYY`
- `YYYYMM`
- `YYYYMMDD`
- `YYYY_M`
- `YYYY_MM`

Anything else, or any invalid date, is skipped because
`archive.parse_partition_date(...)` / `archive.partition_period_end(...)`
return `NULL`.

## Retention Behavior

The current implementation archives only fully expired partition periods.

Examples:

- `orders_2024` ages out after `2025-01-01`
- `orders_202402` ages out after `2024-03-01`
- `orders_20240229` ages out after `2024-03-01`
- `orders_2024_2` ages out after `2024-03-01`

A partition is considered eligible only when its computed period end is on or
before `current_date - retention_days`.

## Dry-Run

Run:

```sql
CALL archive.run_archive_job(TRUE);
```

Expected behavior from the current tests:

- `archive.run_log` row is created and finalized
- candidate partitions are recorded in `archive.run_detail` with status
  `dry_run`
- source partitions remain attached and present
- no per-connection archive server
- no source-side foreign table
- no archive-side table
- no copied rows

## Real Run

Run one config:

```sql
CALL archive.archive_one_config(42, FALSE);
```

Run all enabled configs:

```sql
CALL archive.run_archive_job(FALSE);
```

Real-run flow:

1. Return immediately on dry-run after writing a `dry_run` detail row.
2. Lock the source leaf partition in `SHARE MODE`.
3. Create/update `archive_server_<connection_id>` and a user mapping for the
   `SECURITY DEFINER` owner. The operator role does not receive archive credentials.
4. Create the archive schema/table remotely if needed.
5. Create the matching foreign table locally if needed.
6. Clear and copy rows in `batch_size` chunks.
7. Verify counts with `archive.verify_partition_count(...)`.
8. Detach the partition from its immediate parent.
9. Drop the detached source table.

`SHARE MODE` blocks concurrent source writers and rewrite-strength DDL on the
leaf partition while the copy is in progress.

## Optional `pg_cron`

If `pg_cron` is installed in the source database, a typical schedule is:

```sql
SELECT cron.schedule(
    'archive-partitions-nightly',
    '0 2 * * *',
    $$CALL archive.run_archive_job(FALSE);$$
);
```

`pg_cron` is optional. The repository SQL and test harness do not require it.

## Monitoring

Check recent runs:

```sql
SELECT
    run_log_id,
    config_id,
    status,
    started_at,
    finished_at,
    configs_scanned,
    partitions_considered,
    partitions_archived,
    partitions_failed,
    error_message
FROM archive.run_log
ORDER BY run_log_id DESC
LIMIT 20;
```

Check recent partition details:

```sql
SELECT
    run_detail_id,
    run_log_id,
    config_id,
    parent_schema_name,
    parent_table_name,
    partition_schema_name,
    partition_table_name,
    archive_schema_name,
    archive_table_name,
    partition_date,
    source_row_count,
    archive_row_count,
    status,
    error_message
FROM archive.run_detail
ORDER BY run_detail_id DESC
LIMIT 50;
```

Run statuses:

- `pending`
- `running`
- `completed`
- `completed_with_errors`
- `configuration_error`
- `failed`

Detail statuses:

- `pending`
- `running`
- `dry_run`
- `archived`
- `failed`
- `verify_failed`
- `detached_drop_failed`

## Failure Recovery

### `verify_failed`

- Counts did not match after copy.
- The source partition remains attached.
- Inspect `source_row_count`, `archive_row_count`, and remote table contents.
- Fix the archive-side issue, then rerun the config or whole job.

### `failed`

- Setup/copy/detach failed before a successful archive outcome.
- Inspect `error_message` in `archive.run_detail` or `archive.run_log`.
- Resolve the privilege, connectivity, FDW, or schema issue and rerun.

### `detached_drop_failed`

- Detach succeeded, but dropping the detached source table failed.
- The old source table still exists.
- The table is no longer attached to the live partition tree.
- Verify archive-side contents first, then manually drop the detached table when
  safe:

```sql
DROP TABLE public.orders_202401;
```

The detached-drop-failure test path requires privilege to `CREATE EVENT TRIGGER`
in the source test database.

## Test Environment

The installer revokes all privileges from `PUBLIC` on the `archive` schema,
tables, sequences, functions, and procedures. The owner can operate normally.
Grant only the required entry points to an existing operator role:

```sql
GRANT USAGE ON SCHEMA archive TO archive_operator;
GRANT EXECUTE ON PROCEDURE archive.run_archive_job(boolean) TO archive_operator;
GRANT EXECUTE ON PROCEDURE archive.archive_one_config(bigint, boolean) TO archive_operator;
```

Do not grant `archive.get_arc_dsn(bigint)` to operator roles because its return
value can contain credentials.

Set the two required test URLs:

```powershell
$env:PG_ARCHIVE_TEST_SOURCE_URL = 'postgresql://user@localhost:5432/pg_archive_source_test'
$env:PG_ARCHIVE_TEST_DEST_URL = 'postgresql://user@localhost:5432/pg_archive_dest_test'
$env:PG_ARCHIVE_TEST_CONFIRM = 'YES_I_KNOW_THIS_IS_DESTRUCTIVE'
```

Run the harness:

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
```

The runner behavior is:

- throws immediately if `PG_ARCHIVE_TEST_SOURCE_URL` is missing or empty
- throws immediately if `PG_ARCHIVE_TEST_DEST_URL` is missing or empty
- throws immediately if either value is not a `postgres://` or
  `postgresql://` URL with a host and database name
- throws immediately if the two URLs identify the same PostgreSQL database by
  normalized host, effective port, and database name
- requires `PG_ARCHIVE_TEST_CONFIRM=YES_I_KNOW_THIS_IS_DESTRUCTIVE`
- requires both database names to contain `test`; controlled CI may additionally
  set `PG_ARCHIVE_TEST_ALLOW_NON_TEST_DATABASES=YES_I_ACCEPT_NON_TEST_DATABASE_NAMES`
- different hosts with the same database name are allowed
- only then checks whether `psql` is on `PATH`
- otherwise runs `tests/01_schema_test.sql` and `tests/02_archive_flow_test.sql`
  against the source database with `-v ON_ERROR_STOP=1`
