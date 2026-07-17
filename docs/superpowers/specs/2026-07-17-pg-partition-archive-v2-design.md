# PostgreSQL Partition Archive v2 Design

## Goal

Build a PostgreSQL 14+ archive module that moves expired production RANGE
partition tables into a separate PostgreSQL archive database.

## Scope

- Core implementation uses SQL and PL/pgSQL.
- Only native RANGE partitioned parent tables are supported.
- Only leaf partitions whose names contain a date suffix are eligible.
- Accepted suffixes are `YYYY`, `YYYYMM`, `YYYYMMDD`, and `YYYY_M`.
- The source is a production database. The destination is an independent
  archive database.
- Ordinary non-partition tables and row-level retention are out of scope.

## Architecture

The production database owns an `archive` schema with configuration, run
logs, helper functions, and archive procedures. `postgres_fdw` exposes each
remote archive table as a source-side foreign table. `dblink` creates the
remote archive schema and table before it is mapped through the FDW.

The configuration records the parent table, partition name prefix, retention
period, archive schema, and copy batch size. A job scans enabled configurations
and processes eligible leaf partitions one at a time.

## Archive Flow

1. Confirm the configured parent is a native RANGE partitioned table.
2. Find its leaf partitions and parse the date suffix after the configured
   prefix.
3. Select partitions only when the complete partition period has ended:
   `partition_period_end <= current_date - retention_days`.
4. In dry-run mode, record the intended operation only.
5. In real mode, create the remote archive table when needed and map it as a
   foreign table in the production database.
6. Clear the target foreign table, copy the source partition in batches, and
   count both sides.
7. Only when counts match, detach the source partition from its parent and
   then drop the detached table.
8. Record `archived`, `verify_failed`, `detached_drop_failed`, or `failed`
   in the partition-level log.

## Safety Rules

- `dry_run` must not create a remote table, create an FDW server, copy data,
  detach a partition, or drop a table.
- Dynamic object names use `format('%I', value)`; SQL literals use `%L`.
- A count mismatch leaves the source partition attached and intact.
- A failed partition is logged and does not stop processing of other enabled
  configurations.
- The FDW server is never dropped as part of a normal archive run.
- Setup is non-destructive: it uses `CREATE ... IF NOT EXISTS` and does not
  erase existing configuration or audit records.

## Public SQL Interface

```sql
CALL archive.run_archive_job(false);
CALL archive.run_archive_job(true);
CALL archive.archive_one_config(1, false);

SELECT archive.parse_partition_date('orders_', 'orders_202401');
SELECT archive.is_range_partitioned_table('public', 'orders');
```

## Test Strategy

The repository includes executable psql tests, written before implementation:

- helper parsing and RANGE parent validation;
- configuration and log-table contract checks;
- dry-run leaves source partitions and archive-side objects unchanged;
- count mismatch prevents detach/drop;
- successful archive creates matching archive data and removes the source leaf;
- rerunning a partially failed archive is safe;
- invalid configuration and FDW errors are captured in run logs.

Tests use two PostgreSQL databases: a production test database and a separate
archive test database. The test runner accepts their connection settings from
environment variables so no password is committed to the repository.

## Documentation Deliverables

- `README.md`: quick start, requirements, install, configuration, and calls.
- `docs/design.md`: this architecture and safety model in operational form.
- `docs/runbook.md`: preflight checks, dry-run, scheduling, recovery, and
  troubleshooting.
- `tests/README.md`: test prerequisites and exact commands.
