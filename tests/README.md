# Tests

The test suite validates archiving from a production-like source PostgreSQL
database into a separate PostgreSQL archive database.

## Files

- `tests/01_schema_test.sql`
- `tests/02_archive_flow_test.sql`
- `tests/run-tests.ps1`

## Prerequisites

- PostgreSQL 14+ source and archive databases
- `psql` available on `PATH`
- permission to create the objects needed by the SQL under test
- for detached-drop-failure scenarios, privilege to `CREATE EVENT TRIGGER` in
  the source test database

The source database is the database that `psql` connects to for both SQL files.
The destination URL is passed into SQL variables and used for archive-side
checks and setup through `dblink`.

## Required Environment Variables

```powershell
$env:PG_ARCHIVE_TEST_SOURCE_URL = 'postgresql://user@localhost:5432/pg_archive_source_test'
$env:PG_ARCHIVE_TEST_DEST_URL = 'postgresql://user@localhost:5432/pg_archive_dest_test'
$env:PG_ARCHIVE_TEST_CONFIRM = 'YES_I_KNOW_THIS_IS_DESTRUCTIVE'
```

Both URL variables must be non-empty PostgreSQL connection URLs, and the
confirmation must match exactly.
The runner accepts URL-style PostgreSQL connections only:
`postgres://...` or `postgresql://...`.

## Runner Behavior

`tests/run-tests.ps1`:

1. reads `PG_ARCHIVE_TEST_SOURCE_URL`
2. reads `PG_ARCHIVE_TEST_DEST_URL`
3. validates that both values are URL-style PostgreSQL connection strings
4. normalizes host, effective port, and database name from both URLs
5. rejects execution unless the destructive confirmation is exact and both
   database names contain `test`; special CI names need the explicit second
   override `PG_ARCHIVE_TEST_ALLOW_NON_TEST_DATABASES=YES_I_ACCEPT_NON_TEST_DATABASE_NAMES`
6. rejects the pair when both URLs identify the same PostgreSQL database
7. verifies `psql` is present on `PATH`
8. generates a unique `archive_test_run_suffix`
9. runs `tests/01_schema_test.sql`
10. runs `tests/02_archive_flow_test.sql`

The runner passes these `psql` variables into both SQL files:

- `archive_source_url`
- `archive_dest_url`
- `archive_source_dbname`
- `archive_source_proof=runner-source-url`
- `archive_test_run_suffix`

Missing URLs, confirmation failures, unsafe database names, and same-database
targets are all rejected before `psql` lookup. Different hosts with the same
database name are allowed when the destructive guards also pass.

## Run

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\run-tests.ps1
```

## What The SQL Covers

`tests/01_schema_test.sql` covers:

- schema/object creation
- required columns and defaults
- constraint convergence for `partition_name_prefix`, `batch_size`, and
  `retention_days`
- `SECURITY DEFINER` and fixed `search_path` requirements
- accepted partition suffix parsing and period-end behavior
- explicit-config `archive.ensure_archive_table(...)` local/remote creation,
  nested-leaf, collision, and per-connection server isolation cases
- catalog assertions that `PUBLIC` has no archive object or routine privileges
- rejection of `NULL` for every public dry-run argument
- DSN quoting and libpq option-key validation

`tests/02_archive_flow_test.sql` covers:

- invalid single-config runs ending as `configuration_error`
- dry-run job behavior and counters
- successful single-config dry runs
- finalized-run and direct-procedure `detached_drop_failed` paths
- successful real archive flows
- `verify_failed` count mismatch handling
- retry safety after a failed archive copy

## Status Vocabulary Asserted By Tests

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

## Notes

- Real passwords should stay outside the repository.
- The detached-drop-failure coverage intentionally forces `DROP TABLE` failures
  with an event trigger in the source test database.
