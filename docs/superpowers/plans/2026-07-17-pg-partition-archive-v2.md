# PostgreSQL Partition Archive v2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver a tested PostgreSQL 14+ module that archives expired production RANGE partitions into a separate archive database.

**Architecture:** SQL and PL/pgSQL in source-database schema `archive` own configuration, logs, FDW setup, partition copy, verification, and detach/drop. `postgres_fdw` maps remote archive tables; `dblink` creates remote archive tables. Tests run against independent production and archive test databases.

**Tech Stack:** PostgreSQL 14+, SQL, PL/pgSQL, `postgres_fdw`, `dblink`, `psql`, optional `pg_cron`.

## Global Constraints

- The source is a production PostgreSQL database; the destination is a separate archive PostgreSQL database.
- Support only native RANGE partitioned parent tables and date-suffixed leaf partition names.
- Never implement ordinary-table row archiving.
- `dry_run` must not create an FDW server/table, copy, detach, or drop.
- Verify source and archive row counts before detach/drop.
- Use `format('%I', value)` for object identifiers and `%L` for SQL literals.
- Tests are written before implementation and require separate production and archive test databases.

---

## File Structure

- `sql/pg_partition_archive.sql`: all deployable SQL and PL/pgSQL objects.
- `tests/01_schema_test.sql`: schema, parsing, and catalog helper tests.
- `tests/02_archive_flow_test.sql`: two-database dry-run, mismatch, success, and retry tests.
- `tests/run-tests.ps1`: test runner using environment variables for both databases.
- `README.md`: install, configure, and run the module.
- `docs/design.md`: architecture and data flow.
- `docs/runbook.md`: operator procedure and recovery.
- `tests/README.md`: test prerequisites and exact commands.

### Task 1: Test Harness And Documentation Skeleton

**Files:** Create `tests/run-tests.ps1`, `tests/README.md`, `README.md`, `docs/design.md`, `docs/runbook.md`.

- [ ] Write `tests/run-tests.ps1` to require `PG_ARCHIVE_TEST_SOURCE_URL` and `PG_ARCHIVE_TEST_DEST_URL`, invoke `psql -v ON_ERROR_STOP=1` for schema and flow tests, and fail on missing values.
- [ ] Write `tests/README.md` with two-database prerequisite, environment-variable examples, and `./tests/run-tests.ps1` command.
- [ ] Write documentation skeletons that state the source/target database separation and no-password-in-repository rule.
- [ ] Run the runner without variables and verify it fails with the expected message.

### Task 2: Core Schema And Helper Tests

**Files:** Create `tests/01_schema_test.sql`; create `sql/pg_partition_archive.sql`.

- [ ] Write a failing test for `archive.parse_partition_date`, `archive.is_range_partitioned_table`, `archive.config`, `archive.run_log`, and `archive.run_detail`.
- [ ] Run `psql "$PG_ARCHIVE_TEST_SOURCE_URL" -f tests/01_schema_test.sql` and verify it fails because the module is absent.
- [ ] Implement `archive` schema, extensions, configuration/log tables, `quote_qualified`, date parser, and RANGE-parent catalog predicate.
- [ ] Re-run the schema test and verify it passes.

### Task 3: FDW And Remote Table Tests

**Files:** Modify `sql/pg_partition_archive.sql`; extend `tests/01_schema_test.sql`.

- [ ] Write failing tests for `get_arc_dsn`, `ensure_archive_server`, and `ensure_archive_table`.
- [ ] Implement connection lookup with safely quoted conninfo, non-destructive server/user-mapping setup, remote DDL through `dblink`, and foreign-table mapping through `postgres_fdw`.
- [ ] Test a remote table created in the archive test database and mapped in the source test database.
- [ ] Verify normal setup never drops `archive_server`.

### Task 4: Single-Partition Archive Flow Tests

**Files:** Modify `sql/pg_partition_archive.sql`; create `tests/02_archive_flow_test.sql`.

- [ ] Write failing fixtures for a `public.orders` RANGE parent with old and current date-suffixed partitions.
- [ ] Implement batched copy, count verification, and `archive.archive_partition`.
- [ ] Test dry-run writes a `dry_run` detail while preserving source and archive-side objects.
- [ ] Test forced count mismatch results in `verify_failed` and leaves the source partition attached.
- [ ] Test successful archive has equal counts, detaches/drops only the old source leaf, and retains the remote archive data.
- [ ] Test a rerun after a copy failure clears the remote target before retrying.

### Task 5: Configuration And Job Interface Tests

**Files:** Modify `sql/pg_partition_archive.sql`; extend `tests/02_archive_flow_test.sql`.

- [ ] Write failing tests for `archive.archive_one_config(id, dry_run)` and `archive.run_archive_job(dry_run)`.
- [ ] Implement parent validation, partition discovery, retention cutoff, configuration loop, run counters, and per-configuration error capture.
- [ ] Verify an invalid/non-RANGE configuration is logged without stopping another enabled configuration.
- [ ] Verify job-level dry-run does not call FDW setup or mutate source/archive data.

### Task 6: Complete Operator Documentation And Final Verification

**Files:** Modify `README.md`, `docs/design.md`, `docs/runbook.md`, `tests/README.md`.

- [ ] Document required extensions, source/archive privileges, FDW connection insertion, configuration insertion, dry-run, real run, optional `pg_cron`, monitoring queries, and recovery from `verify_failed`/`detached_drop_failed`.
- [ ] Run `./tests/run-tests.ps1` with both test connection variables.
- [ ] Run static scans for unsafe dynamic SQL and encoding corruption.
- [ ] Record the exact PostgreSQL versions and final test output in the delivery summary.

## Self-Review

- Test coverage maps to parser, schema, FDW, dry-run, count mismatch, successful detach/drop, retry, job continuation, and documentation requirements.
- The plan keeps source and archive databases separate in every integration test.
- No ordinary-table archive task is included.
