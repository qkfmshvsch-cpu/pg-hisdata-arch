# codex-pg

`codex-pg` archives expired native `RANGE` partitions from a source PostgreSQL
database into a separate PostgreSQL archive database.

## Scope

- PostgreSQL 14+.
- Source and archive are different PostgreSQL databases.
- The implementation lives in the source database under schema `archive`.
- The module supports native `RANGE` partitioned parents only.
- Repository files must not contain real database passwords.

## Install

Run the SQL in the source database:

```powershell
psql -v ON_ERROR_STOP=1 -f .\sql\pg_partition_archive.sql "$env:PGSOURCEURL"
```

The script creates schema `archive`, the metadata tables, helper functions, and
the procedures that drive archiving.

## Required Extensions

Install these in the source database before or during deployment:

- `postgres_fdw`
- `dblink`

The SQL uses `CREATE EXTENSION IF NOT EXISTS`, so the deploying role needs the
privileges required by your PostgreSQL installation to create those extensions.

## Databases And Privileges

Source database responsibilities:

- owns the live partitioned parent tables named in `archive.config.parent_table`
- runs `archive.run_archive_job(...)` or `archive.archive_one_config(...)`
- creates and updates one `archive_server_<connection_id>` per archive connection and its owner user mapping through
  `archive.ensure_archive_server(bigint)`
- creates source-side foreign tables in the configured archive schema
- detaches and drops expired source partitions on successful archive runs

Archive database responsibilities:

- stores the copied archive tables created through `dblink_exec(...)`
- accepts FDW access from the source database role/user mapping

Operationally, the owner of the `archive` objects should be able to:

- create schema objects in the source database
- create or alter the per-connection `SERVER archive_server_<connection_id>`
- create or alter a user mapping for the `SECURITY DEFINER` function owner
- create foreign tables in the source database
- create schema/table objects in the archive database through the supplied
  connection
- `ALTER TABLE ... DETACH PARTITION` and `DROP TABLE` on archived partitions

The integration tests also include detached-drop-failure scenarios that require
privilege to `CREATE EVENT TRIGGER` in the source test database.

The installer revokes all `PUBLIC` access to the `archive` schema, its tables,
sequences, functions, and procedures. The object owner keeps implicit owner
rights. An administrator may grant only the public job entry points to an
existing operator role, without exposing the password-bearing DSN helper:

```sql
GRANT USAGE ON SCHEMA archive TO archive_operator;
GRANT EXECUTE ON PROCEDURE archive.run_archive_job(boolean) TO archive_operator;
GRANT EXECUTE ON PROCEDURE archive.archive_one_config(bigint, boolean) TO archive_operator;
```

## Metadata Tables

### `archive.arc_connection`

Columns:

- `connection_id`
- `connection_name`
- `host_name`
- `port_number`
- `database_name`
- `user_name`
- `options`
- `created_at`
- `updated_at`

`options` is `jsonb` and can carry libpq string options such as
`application_name` and `password`. Keys must match
`^[a-z_][a-z0-9_]*$`; unsafe keys are rejected by `archive.get_arc_dsn(...)`.

Example insert without a real password in the repo:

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

If you need a password, inject it outside this repository and update
`options -> 'password'` in your deployment environment.

### `archive.config`

Columns:

- `config_id`
- `parent_table`
- `archive_schema_name`
- `archive_table_prefix`
- `partition_name_prefix`
- `retention_days`
- `is_enabled`
- `archive_connection_id`
- `batch_size`
- `created_at`
- `updated_at`

Current behavioral notes:

- `parent_table` is a `regclass` reference to the source parent table.
- `partition_name_prefix` must be non-empty after `btrim(...)`.
- `retention_days` must be `> 0`.
- `batch_size` must be `> 0`.
- Successful real runs always detach and drop the archived source partition
  after verification.

Example insert/upsert:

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

## Partition Name Contract

`archive.parse_partition_date(prefix, partition_name)` accepts these suffix
formats after `partition_name_prefix`:

- `YYYY`
- `YYYYMM`
- `YYYYMMDD`
- `YYYY_M`
- `YYYY_MM`

Examples:

- `orders_2024` => `2024-01-01`
- `orders_202402` => `2024-02-01`
- `orders_20240229` => `2024-02-29`
- `orders_2024_2` => `2024-02-01`

Invalid dates or prefix mismatches return `NULL`.

## Retention Semantics

Archiving uses whole partition periods, not just the parsed start date.

`archive.partition_period_end(prefix, partition_name)` computes the exclusive
end of the partition period:

- yearly suffixes advance by one year
- monthly suffixes advance by one month
- daily suffixes advance by one day

`archive.archive_one_config_with_run(...)` archives a partition only when:

- the suffix parses successfully
- the period end is known
- `partition_period_end <= current_date - retention_days`

That means a partially retained monthly partition is skipped until the whole
month has aged past the cutoff.

## Running The Job

Dry-run:

```sql
CALL archive.run_archive_job(TRUE);
```

Real run for one config:

```sql
CALL archive.archive_one_config(42, FALSE);
```

Real run for every enabled config:

```sql
CALL archive.run_archive_job(FALSE);
```

Dry-run guarantees from the current SQL/tests:

- inserts `archive.run_log` / `archive.run_detail` rows
- uses detail status `dry_run`
- does not create any per-connection archive server
- does not create source foreign tables
- does not create archive-side tables
- does not copy rows
- does not detach or drop partitions

Real-run path:

1. Returns immediately on the dry-run path after writing the `dry_run` detail.
2. Locks the source leaf partition in `SHARE MODE`.
3. Ensures the FDW server/user mapping, archive-side table, and source-side
   foreign table exist.
4. Clears the archive-side target and copies rows in batches of
   `archive.config.batch_size`.
5. Verifies source and archive row counts.
6. Detaches the partition from its immediate parent.
7. Drops the detached source table.

The `SHARE MODE` lock blocks concurrent `INSERT` / `UPDATE` / `DELETE` writers
and rewrite-strength DDL on the source partition while copying.

## Monitoring

Run-level status lives in `archive.run_log`:

- `pending`
- `running`
- `completed`
- `completed_with_errors`
- `configuration_error`
- `failed`

Partition-level status lives in `archive.run_detail`:

- `pending`
- `running`
- `dry_run`
- `archived`
- `failed`
- `verify_failed`
- `detached_drop_failed`

Useful queries:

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

```sql
SELECT
    run_detail_id,
    run_log_id,
    config_id,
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

## Recovery

`verify_failed`

- Meaning: copy completed but source/archive row counts did not match.
- Source effect: source partition stays attached.
- Recovery: inspect `source_row_count`, `archive_row_count`, and archive-side
  contents, fix the archive destination, then rerun the config or job.

`failed`

- Meaning: copy/setup/detach path raised before a successful archive.
- Source effect: partition should remain attached unless the failure happened
  after detach and was classified as `detached_drop_failed`.
- Recovery: inspect `error_message`, fix the underlying privilege/connectivity
  or schema problem, then rerun.

`detached_drop_failed`

- Meaning: counts matched and detach succeeded, but dropping the detached source
  table failed.
- Source effect: the old partition table still exists, but it is no longer
  attached to the parent.
- Recovery: verify the archive table contents, then manually `DROP TABLE` the
  detached source table when safe. Do not reattach it unless you intentionally
  want the historical partition back in the live tree.

## Optional Scheduling

If `pg_cron` is available, schedule the real job from the source database:

```sql
SELECT cron.schedule(
    'archive-partitions-nightly',
    '0 2 * * *',
    $$CALL archive.run_archive_job(FALSE);$$
);
```

`pg_cron` is optional and not required by the SQL or tests in this repository.

## Test Harness

The test harness requires two PostgreSQL databases:

1. a source test database that represents the production side
2. a destination test database that represents the separate archive side

Set both connection URLs before running the harness:

```powershell
$env:PG_ARCHIVE_TEST_SOURCE_URL = 'postgresql://user@localhost:5432/pg_archive_source_test'
$env:PG_ARCHIVE_TEST_DEST_URL = 'postgresql://user@localhost:5432/pg_archive_dest_test'
$env:PG_ARCHIVE_TEST_CONFIRM = 'YES_I_KNOW_THIS_IS_DESTRUCTIVE'
powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
```

Both database names must contain `test`. Controlled CI using other disposable
names must also set
`PG_ARCHIVE_TEST_ALLOW_NON_TEST_DATABASES=YES_I_ACCEPT_NON_TEST_DATABASE_NAMES`.

`tests/run-tests.ps1` accepts URL-style PostgreSQL connections only
(`postgres://...` or `postgresql://...`). It stops before invoking `psql` when
either variable is missing/empty or when both URLs identify the same database
(same normalized host, effective port, and database name). Different hosts with
the same database name are allowed.

## Documentation Map

- [Design](docs/design.md)
- [Runbook](docs/runbook.md)
- [Tests](tests/README.md)
