# Design

## Goal

Archive expired native `RANGE` partitions from a source PostgreSQL database
into a separate PostgreSQL archive database, while keeping the implementation
and operational control in the source database under schema `archive`.

## Runtime Boundary

- Source database:
  - owns the live partitioned parents
  - stores `archive.arc_connection`, `archive.config`, `archive.run_log`, and
    `archive.run_detail`
  - hosts all functions and procedures in `sql/pg_partition_archive.sql`
- Archive database:
  - stores copied historical tables created through `dblink`
  - is exposed back to the source database through `postgres_fdw`

This is intentionally a two-database design. The runner rejects source/archive
URLs only when they identify the same normalized host, effective port, and
database name. Different roles are not required, and different hosts with the
same database name are allowed.

## Main Objects

### Tables

- `archive.arc_connection`
- `archive.config`
- `archive.run_log`
- `archive.run_detail`

### Helper Functions

- `archive.quote_qualified(text, text)`
- `archive.parse_partition_date(text, text)`
- `archive.partition_period_end(text, text)`
- `archive.is_range_partitioned_table(regclass)`
- `archive.quote_libpq_value(text)`
- `archive.assert_safe_libpq_keyword(text)`
- `archive.get_arc_dsn(bigint)`
- `archive.archive_server_name(bigint)`
- `archive.ensure_archive_server(bigint)`
- `archive.ensure_archive_table(bigint, regclass, text, text)`
- `archive.copy_partition_data(regclass, text, text, integer)`
- `archive.verify_partition_count(regclass, text, text)`
- `archive.partition_lock_key(regclass)`

### Procedures

- `archive.archive_partition(bigint, bigint, regclass, date, boolean)`
- `archive.finalize_run_log(bigint, bigint, text, text)`
- `archive.archive_one_config_with_run(bigint, bigint, boolean)`
- `archive.archive_one_config(bigint, boolean)`
- `archive.run_archive_job(boolean)`

The schema tests verify that the security-sensitive routines are
`SECURITY DEFINER` with `search_path = pg_catalog, archive`.

## Configuration Contract

Each enabled `archive.config` row names one source parent table via
`parent_table regclass`. The current implementation uses these columns:

- `archive_schema_name`
- `archive_table_prefix`
- `partition_name_prefix`
- `retention_days`
- `is_enabled`
- `archive_connection_id`
- `batch_size`

Successful real runs always detach and drop the source partition after
verification. The obsolete `keep_local_partitions` column is removed by the V2
convergence migration.

`archive.arc_connection` stores source-to-archive connection metadata. The SQL
derives libpq conninfo from `host_name`, `port_number`, `database_name`,
`user_name`, and string-valued keys from `options`.

## Partition Eligibility

Partition discovery happens through `pg_partition_tree(parent_table)` and is
restricted to leaf partitions.

Partition names are accepted only when the suffix after
`partition_name_prefix` matches one of these parseable forms:

- `YYYY`
- `YYYYMM`
- `YYYYMMDD`
- `YYYY_M`
- `YYYY_MM`

Archiving uses full-period semantics, not just parsed start dates:

1. `archive.parse_partition_date(...)` resolves the period start.
2. `archive.partition_period_end(...)` resolves the exclusive period end.
3. `archive.archive_one_config_with_run(...)` archives only when
   `partition_period_end <= current_date - retention_days`.

That prevents partially retained monthly or yearly partitions from being
archived early.

## Archive Flow

Per run:

1. Insert `archive.run_log`.
2. Scan enabled configs in `config_id` order.
3. For each eligible partition, acquire a blocking advisory lock derived from
   `archive.partition_lock_key(...)`.
4. In `archive.archive_partition(...)`:
   - insert `archive.run_detail`
   - short-circuit on dry-run with status `dry_run`
   - lock the source partition in `SHARE MODE`
   - create/update `archive_server_<connection_id>` and the function owner's user mapping when
     archive-side objects are needed
   - ensure the archive-side table exists and the source-side foreign table maps
     to it
   - batch-copy rows
   - compare source/archive row counts
   - detach the partition from its immediate parent
   - drop the detached source table
5. Finalize `archive.run_log` counters and status through
   `archive.finalize_run_log(...)`.

## Status Model

Run-level statuses:

- `pending`
- `running`
- `completed`
- `completed_with_errors`
- `configuration_error`
- `failed`

Partition-level statuses:

- `pending`
- `running`
- `dry_run`
- `archived`
- `failed`
- `verify_failed`
- `detached_drop_failed`

`archive.finalize_run_log(...)` counts `failed`, `verify_failed`, and
`detached_drop_failed` as failed partitions.

## Safety Properties

- Dry-run does not create FDW objects, archive-side tables, copied rows, detach
  operations, or drops.
- The source partition is locked in `SHARE MODE` only on the real path.
- Row-count verification is required before detach/drop.
- A `verify_failed` result leaves the source partition attached.
- A `detached_drop_failed` result leaves the old source table present but
  detached from the parent.
- Retry tests confirm `archive.copy_partition_data(...)` clears stale archive
  rows before a successful retry.

## Privilege Model

The source-side owner of the `archive` schema needs privileges to:

- create `postgres_fdw` and `dblink` extensions if they are not already present
- create/alter one stable FDW server per archive connection
- create/alter a user mapping for the `SECURITY DEFINER` owner
- create schemas and foreign tables in the source database
- detach and drop source partitions

The archive-side credentials named by `archive.arc_connection` need privileges
to create schemas/tables and accept reads/writes from the FDW mapping.

The detached-drop-failure test coverage uses `CREATE EVENT TRIGGER` in the
source test database to force a `DROP TABLE` failure after detach.

## Testing Boundary

`tests/run-tests.ps1` runs both SQL files against the source database, passing
the destination URL into `psql` variables for remote checks and archive-side
fixture setup. The harness requires:

- `PG_ARCHIVE_TEST_SOURCE_URL`
- `PG_ARCHIVE_TEST_DEST_URL`
- `PG_ARCHIVE_TEST_CONFIRM=YES_I_KNOW_THIS_IS_DESTRUCTIVE`
- `psql` on `PATH`

The runner validates missing/blank URLs first, then parses URL-style PostgreSQL
connections, then rejects identical host + effective port + database targets,
and only after that looks up `psql`.
