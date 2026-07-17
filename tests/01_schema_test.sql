\set ON_ERROR_STOP on
\if :{?archive_source_url}
\else
\set archive_source_url ''
\endif
\if :{?archive_dest_url}
\else
\set archive_dest_url ''
\endif
\if :{?archive_source_dbname}
\else
\set archive_source_dbname ''
\endif
\if :{?archive_source_proof}
\else
\set archive_source_proof ''
\endif
\if :{?archive_test_run_suffix}
\else
\set archive_test_run_suffix ''
\endif

DROP SCHEMA IF EXISTS archive CASCADE;

\ir ../sql/pg_partition_archive.sql

DO $$
BEGIN
    IF to_regclass('archive.config') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.config to exist';
    END IF;

    IF to_regclass('archive.run_log') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.run_log to exist';
    END IF;

    IF to_regclass('archive.run_detail') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.run_detail to exist';
    END IF;

    IF to_regprocedure('archive.parse_partition_date(text,text)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.parse_partition_date(text, text) to exist';
    END IF;

    IF to_regprocedure('archive.partition_period_end(text,text)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.partition_period_end(text, text) to exist';
    END IF;

    IF to_regprocedure('archive.is_range_partitioned_table(regclass)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.is_range_partitioned_table(regclass) to exist';
    END IF;

    IF to_regprocedure('archive.get_arc_dsn(bigint)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.get_arc_dsn(bigint) to exist';
    END IF;

    IF to_regprocedure('archive.ensure_archive_server(bigint)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) to exist';
    END IF;

    IF to_regprocedure('archive.archive_server_name(bigint)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_server_name(bigint) to exist';
    END IF;

    IF to_regprocedure('archive.ensure_archive_table(bigint,regclass,text,text)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_table(bigint, regclass, text, text) to exist';
    END IF;

    IF to_regprocedure('archive.ensure_archive_table(regclass,text,text)') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected ambiguous three-argument archive.ensure_archive_table(...) to be removed';
    END IF;

    IF to_regprocedure('archive.archive_one_config_with_run(bigint,bigint,boolean)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(bigint, bigint, boolean) to exist';
    END IF;

    IF to_regprocedure('archive.archive_one_config(bigint,boolean)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(bigint, boolean) to exist';
    END IF;

    IF to_regprocedure('archive.run_archive_job(boolean)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.run_archive_job(boolean) to exist';
    END IF;

    IF to_regprocedure('archive.finalize_run_log(bigint,bigint,text,text)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.finalize_run_log(bigint, bigint, text, text) to exist';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'config'
          AND column_name = 'partition_name_prefix'
          AND is_nullable = 'NO'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.partition_name_prefix to be NOT NULL';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'config'
          AND column_name = 'archive_connection_id'
          AND is_nullable = 'NO'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.archive_connection_id to be NOT NULL';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'config'
          AND column_name = 'batch_size'
          AND is_nullable = 'NO'
          AND position('100000' in coalesce(column_default, '')) > 0
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.batch_size to be NOT NULL with default 100000';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'config'
          AND column_name = 'retention_days'
          AND is_nullable = 'NO'
          AND position('30' in coalesce(column_default, '')) > 0
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.retention_days to be NOT NULL with default 30';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'config'
          AND column_name = 'keep_local_partitions'
    ) THEN
        RAISE EXCEPTION 'Expected obsolete archive.config.keep_local_partitions to be removed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_namespace n
        CROSS JOIN LATERAL aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) acl
        WHERE n.nspname = 'archive'
          AND acl.grantee = 0
          AND acl.privilege_type = 'USAGE'
    ) THEN
        RAISE EXCEPTION 'Expected PUBLIC to have no USAGE on archive schema';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'archive'
          AND c.relkind IN ('r', 'p', 'S')
          AND EXISTS (
              SELECT 1
              FROM aclexplode(coalesce(c.relacl, acldefault(CASE WHEN c.relkind = 'S' THEN 'S'::"char" ELSE 'r'::"char" END, c.relowner))) acl
              WHERE acl.grantee = 0
          )
    ) THEN
        RAISE EXCEPTION 'Expected PUBLIC to have no SELECT on archive tables or sequences';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'archive'
          AND EXISTS (
              SELECT 1
              FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) acl
              WHERE acl.grantee = 0
                AND acl.privilege_type = 'EXECUTE'
          )
    ) THEN
        RAISE EXCEPTION 'Expected PUBLIC to have no EXECUTE on archive functions or procedures';
    END IF;

    IF (
        SELECT count(*)
        FROM information_schema.columns
        WHERE table_schema = 'archive'
          AND table_name = 'run_log'
          AND column_name IN (
              'configs_scanned',
              'partitions_considered',
              'partitions_archived',
              'partitions_failed'
          )
          AND is_nullable = 'NO'
          AND position('0' in coalesce(column_default, '')) > 0
    ) <> 4 THEN
        RAISE EXCEPTION 'Expected archive.run_log counters to be NOT NULL with default 0';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM information_schema.table_constraints tc
        JOIN information_schema.key_column_usage kcu
            ON kcu.constraint_name = tc.constraint_name
           AND kcu.constraint_schema = tc.constraint_schema
           AND kcu.table_schema = tc.table_schema
           AND kcu.table_name = tc.table_name
        JOIN information_schema.constraint_column_usage ccu
            ON ccu.constraint_name = tc.constraint_name
           AND ccu.constraint_schema = tc.constraint_schema
        WHERE tc.constraint_type = 'FOREIGN KEY'
          AND tc.table_schema = 'archive'
          AND tc.table_name = 'config'
          AND kcu.column_name = 'archive_connection_id'
          AND ccu.table_schema = 'archive'
          AND ccu.table_name = 'arc_connection'
          AND ccu.column_name = 'connection_id'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.archive_connection_id foreign key to archive.arc_connection(connection_id)';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class rel
            ON rel.oid = con.conrelid
        JOIN pg_namespace nsp
            ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = 'archive'
          AND rel.relname = 'config'
          AND con.conname = 'config_partition_name_prefix_nonempty_check'
          AND con.contype = 'c'
          AND pg_get_constraintdef(con.oid) = 'CHECK ((btrim(partition_name_prefix) <> ''''::text))'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config.config_partition_name_prefix_nonempty_check to use trim-aware validation';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class rel
            ON rel.oid = con.conrelid
        JOIN pg_namespace nsp
            ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = 'archive'
          AND rel.relname = 'config'
          AND con.contype = 'c'
          AND pg_get_constraintdef(con.oid) = 'CHECK ((batch_size > 0))'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config batch_size check constraint';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class rel
            ON rel.oid = con.conrelid
        JOIN pg_namespace nsp
            ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = 'archive'
          AND rel.relname = 'config'
          AND con.contype = 'c'
          AND pg_get_constraintdef(con.oid) = 'CHECK ((retention_days > 0))'
    ) THEN
        RAISE EXCEPTION 'Expected archive.config retention_days check constraint';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.get_arc_dsn(bigint)'::regprocedure
          AND p.provolatile = 's'
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.get_arc_dsn(bigint) to be STABLE SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.ensure_archive_server(bigint)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.ensure_archive_table(bigint,regclass,text,text)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_table(bigint, regclass, text, text) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.copy_partition_data(regclass,text,text,integer)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.copy_partition_data(regclass, text, text, integer) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.verify_partition_count(regclass,text,text)'::regprocedure
          AND p.provolatile = 's'
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.verify_partition_count(regclass, text, text) to be STABLE SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(bigint, bigint, regclass, date, boolean) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.finalize_run_log(bigint,bigint,text,text)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.finalize_run_log(bigint, bigint, text, text) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(bigint, bigint, boolean) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.archive_one_config(bigint,boolean)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(bigint, boolean) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc p
        WHERE p.oid = 'archive.run_archive_job(boolean)'::regprocedure
          AND p.prosecdef = true
          AND EXISTS (
              SELECT 1
              FROM unnest(coalesce(p.proconfig, ARRAY[]::text[])) AS cfg(config_entry)
              WHERE cfg.config_entry = 'search_path=pg_catalog, archive'
          )
    ) THEN
        RAISE EXCEPTION 'Expected archive.run_archive_job(boolean) to be SECURITY DEFINER with fixed search_path';
    END IF;

    IF pg_get_functiondef('archive.ensure_archive_server(bigint)'::regprocedure) !~* '\mCURRENT_USER\M' THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) to create the mapping for the SECURITY DEFINER owner';
    END IF;

    IF pg_get_functiondef('archive.ensure_archive_server(bigint)'::regprocedure) ~* 'current_setting\(''role'', true\)|SESSION_USER' THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) not to create mappings for untrusted invokers';
    END IF;

    IF pg_get_functiondef('archive.ensure_archive_server(bigint)'::regprocedure) ~* 'DROP[[:space:]]+SERVER' THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) to avoid DROP SERVER';
    END IF;

    IF pg_get_functiondef('archive.ensure_archive_server(bigint)'::regprocedure) ~* '\mCASCADE\M' THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_server(bigint) to avoid CASCADE';
    END IF;

    IF pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure) !~* 'LOCK TABLE .* IN SHARE MODE' THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to lock the leaf partition in SHARE MODE before copying';
    END IF;

    IF position(
        'IF p_dry_run THEN' in pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure)
    ) = 0
       OR position(
            'LOCK TABLE' in pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure)
        ) = 0
       OR position(
            'IF p_dry_run THEN' in pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure)
        ) > position(
            'LOCK TABLE' in pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure)
        ) THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to skip locking on dry-run and lock only in the real path';
    END IF;

    IF pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure) !~* 'v_config\.batch_size' THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to use archive.config.batch_size';
    END IF;

    IF pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure) ~* 'constant integer := 100000' THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to avoid a hardcoded batch size constant';
    END IF;

    IF pg_get_functiondef('archive.finalize_run_log(bigint,bigint,text,text)'::regprocedure) !~* 'detached_drop_failed' THEN
        RAISE EXCEPTION 'Expected archive.finalize_run_log(...) to count detached_drop_failed as a failed partition outcome';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'archive\.partition_period_end' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to use archive.partition_period_end(...)';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'v_partition_period_end[[:space:]]*>[[:space:]]*v_cutoff' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to skip partitions whose period end overlaps retained data';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'pg_partition_tree' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to discover leaves through pg_partition_tree(...)';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'isleaf' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to restrict discovery to leaf partitions';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'pg_advisory_lock' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to acquire a blocking advisory lock per partition';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'pg_advisory_unlock' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to release the per-partition advisory lock';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) ~* 'pg_advisory_xact_lock' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to use explicit advisory lock lifetime instead of xact-scoped advisory locks';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'btrim\(v_config\.partition_name_prefix\)' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to explicitly validate partition_name_prefix before scanning';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'INSERT INTO archive\.run_detail' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to log vanished/pre-detail leaf failures in archive.run_detail';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config_with_run(bigint,bigint,boolean)'::regprocedure) !~* 'NOT EXISTS' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config_with_run(...) to avoid duplicate failed run_detail rows when the leaf race is caught';
    END IF;

    IF pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure) !~* 'pg_partition_tree' THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to validate descendant leaves against the configured root';
    END IF;

    IF pg_get_functiondef('archive.archive_partition(bigint,bigint,regclass,date,boolean)'::regprocedure) !~* 'inhparent' THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) to derive the immediate parent for DETACH';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config(bigint,boolean)'::regprocedure) !~* 'EXCEPTION' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(...) to catch invalid configuration errors and finalize archive.run_log';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config(bigint,boolean)'::regprocedure) !~* 'configuration_error' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(...) to mark invalid configuration runs as configuration_error';
    END IF;

    IF pg_get_functiondef('archive.archive_one_config(bigint,boolean)'::regprocedure) !~* 'archive\.finalize_run_log' THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(...) to delegate run_log finalization to archive.finalize_run_log(...)';
    END IF;

    IF pg_get_functiondef('archive.run_archive_job(boolean)'::regprocedure) !~* 'archive\.finalize_run_log' THEN
        RAISE EXCEPTION 'Expected archive.run_archive_job(...) to finalize archive.run_log even when one config raises';
    END IF;

    IF pg_get_functiondef('archive.run_archive_job(boolean)'::regprocedure) ~* 'ensure_archive_server' THEN
        RAISE EXCEPTION 'Expected archive.run_archive_job(...) to avoid eager FDW setup, especially on dry-run';
    END IF;
END;
$$;

DO $$
DECLARE
    v_log_count_before bigint;
    v_log_count_after bigint;
BEGIN
    SELECT count(*) INTO v_log_count_before FROM archive.run_log;

    BEGIN
        CALL archive.run_archive_job(NULL);
        RAISE EXCEPTION 'Expected run_archive_job(NULL) to reject NULL dry-run';
    EXCEPTION WHEN others THEN
        IF position('p_dry_run must not be null' in SQLERRM) = 0 THEN RAISE; END IF;
    END;

    BEGIN
        CALL archive.archive_one_config(-1, NULL);
        RAISE EXCEPTION 'Expected archive_one_config(..., NULL) to reject NULL dry-run';
    EXCEPTION WHEN others THEN
        IF position('p_dry_run must not be null' in SQLERRM) = 0 THEN RAISE; END IF;
    END;

    BEGIN
        CALL archive.archive_one_config_with_run(-1, -1, NULL);
        RAISE EXCEPTION 'Expected archive_one_config_with_run(..., NULL) to reject NULL dry-run';
    EXCEPTION WHEN others THEN
        IF position('p_dry_run must not be null' in SQLERRM) = 0 THEN RAISE; END IF;
    END;

    BEGIN
        CALL archive.archive_partition(-1, -1, 'archive.config'::regclass, current_date, NULL);
        RAISE EXCEPTION 'Expected archive_partition(..., NULL) to reject NULL dry-run';
    EXCEPTION WHEN others THEN
        IF position('p_dry_run must not be null' in SQLERRM) = 0 THEN RAISE; END IF;
    END;

    SELECT count(*) INTO v_log_count_after FROM archive.run_log;
    IF v_log_count_after IS DISTINCT FROM v_log_count_before THEN
        RAISE EXCEPTION 'Expected NULL dry-run calls to leave run_log unchanged, before=% after=%',
            v_log_count_before, v_log_count_after;
    END IF;
END;
$$;

DROP TABLE IF EXISTS pg_temp.orders_range_parent CASCADE;
DROP TABLE IF EXISTS pg_temp.orders_plain;

CREATE TEMP TABLE orders_range_parent (
    order_id bigint NOT NULL,
    created_on date NOT NULL
) PARTITION BY RANGE (created_on);

CREATE TEMP TABLE orders_range_parent_2024
    PARTITION OF orders_range_parent
    FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');

CREATE TEMP TABLE orders_plain (
    order_id bigint NOT NULL,
    created_on date NOT NULL
);

DO $$
BEGIN
    IF archive.parse_partition_date('orders_range_parent_', 'orders_range_parent_2024') IS DISTINCT FROM DATE '2024-01-01' THEN
        RAISE EXCEPTION 'Expected YYYY suffix to parse';
    END IF;

    IF archive.parse_partition_date('orders_range_parent_', 'orders_range_parent_202402') IS DISTINCT FROM DATE '2024-02-01' THEN
        RAISE EXCEPTION 'Expected YYYYMM suffix to parse';
    END IF;

    IF archive.parse_partition_date('orders_range_parent_', 'orders_range_parent_20240229') IS DISTINCT FROM DATE '2024-02-29' THEN
        RAISE EXCEPTION 'Expected YYYYMMDD suffix to parse';
    END IF;

    IF archive.parse_partition_date('orders_range_parent_', 'orders_range_parent_2024_2') IS DISTINCT FROM DATE '2024-02-01' THEN
        RAISE EXCEPTION 'Expected YYYY_M suffix to parse';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'orders_range_parent_2024') IS DISTINCT FROM DATE '2025-01-01' THEN
        RAISE EXCEPTION 'Expected YYYY suffix period end to advance by one year';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'orders_range_parent_202402') IS DISTINCT FROM DATE '2024-03-01' THEN
        RAISE EXCEPTION 'Expected YYYYMM suffix period end to advance by one month';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'orders_range_parent_2024_2') IS DISTINCT FROM DATE '2024-03-01' THEN
        RAISE EXCEPTION 'Expected YYYY_M suffix period end to advance by one month';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'orders_range_parent_20240229') IS DISTINCT FROM DATE '2024-03-01' THEN
        RAISE EXCEPTION 'Expected YYYYMMDD suffix period end to advance by one day';
    END IF;

    IF archive.parse_partition_date('orders_range_parent_', 'other_parent_2024') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected prefix mismatch to return NULL';
    END IF;

    IF archive.parse_partition_date('orders_range_parent_', 'orders_range_parent_20240230') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected invalid date to return NULL';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'other_parent_2024') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected partition_period_end prefix mismatch to return NULL';
    END IF;

    IF archive.partition_period_end('orders_range_parent_', 'orders_range_parent_20240230') IS NOT NULL THEN
        RAISE EXCEPTION 'Expected partition_period_end invalid date to return NULL';
    END IF;

    IF archive.is_range_partitioned_table('orders_range_parent'::regclass) IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected RANGE partitioned parent to return true';
    END IF;

    IF archive.is_range_partitioned_table('orders_plain'::regclass) IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected plain table to return false';
    END IF;

    IF archive.is_range_partitioned_table('orders_range_parent_2024'::regclass) IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected partition child to return false';
    END IF;
END;
$$;

DO $$
DECLARE
    v_conn_id bigint;
    v_config_id bigint;
BEGIN
    INSERT INTO archive.arc_connection (
        connection_name,
        host_name,
        port_number,
        database_name,
        user_name,
        options
    )
    VALUES (
        'prefix_migration_contract',
        'localhost',
        5432,
        'archive_db',
        'archive_user',
        '{}'::jsonb
    )
    RETURNING connection_id INTO v_conn_id;

    ALTER TABLE archive.config
        DROP CONSTRAINT IF EXISTS config_partition_name_prefix_nonempty_check;

    ALTER TABLE archive.config
        ADD CONSTRAINT config_partition_name_prefix_nonempty_check
        CHECK (partition_name_prefix <> ''::text);

    INSERT INTO archive.config (
        parent_table,
        archive_schema_name,
        archive_table_prefix,
        partition_name_prefix,
        archive_connection_id
    )
    VALUES (
        'orders_plain'::regclass,
        'archive',
        '',
        '   ',
        v_conn_id
    )
    RETURNING config_id INTO v_config_id;
END;
$$;

\ir ../sql/pg_partition_archive.sql

DO $$
DECLARE
    v_prefix text;
BEGIN
    SELECT c.partition_name_prefix
    INTO v_prefix
    FROM archive.config c
    JOIN archive.arc_connection conn
        ON conn.connection_id = c.archive_connection_id
    WHERE conn.connection_name = 'prefix_migration_contract';

    IF v_prefix IS DISTINCT FROM 'orders_plain_' THEN
        RAISE EXCEPTION 'Expected whitespace-only partition_name_prefix migration backfill to reset to orders_plain_, got %', v_prefix;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint con
        JOIN pg_class rel
            ON rel.oid = con.conrelid
        JOIN pg_namespace nsp
            ON nsp.oid = rel.relnamespace
        WHERE nsp.nspname = 'archive'
          AND rel.relname = 'config'
          AND con.conname = 'config_partition_name_prefix_nonempty_check'
          AND pg_get_constraintdef(con.oid) = 'CHECK ((btrim(partition_name_prefix) <> ''''::text))'
    ) THEN
        RAISE EXCEPTION 'Expected migration rerun to converge config_partition_name_prefix_nonempty_check to trim-aware validation';
    END IF;

    DELETE FROM archive.config
    WHERE config_id IN (
        SELECT c.config_id
        FROM archive.config c
        JOIN archive.arc_connection conn
            ON conn.connection_id = c.archive_connection_id
        WHERE conn.connection_name = 'prefix_migration_contract'
    );

    DELETE FROM archive.arc_connection
    WHERE connection_name = 'prefix_migration_contract';
END;
$$;

DO $$
DECLARE
    v_conn_id bigint;
    v_conninfo text;
    v_bad_key_conn_id bigint;
BEGIN
    INSERT INTO archive.arc_connection (
        connection_name,
        host_name,
        port_number,
        database_name,
        user_name,
        options
    )
    VALUES (
        'dsn_contract',
        'db host',
        5544,
        'archive db',
        'arc''user',
        '{"application_name":"archive client","password":"s e''c\\\\ret"}'::jsonb
    )
    RETURNING connection_id INTO v_conn_id;

    v_conninfo := archive.get_arc_dsn(v_conn_id);

    IF v_conninfo IS DISTINCT FROM
        'host=''db host'' port=''5544'' dbname=''archive db'' user=''arc\''user'' application_name=''archive client'' password=''s e\''c\\\\ret'''
    THEN
        RAISE EXCEPTION 'Expected archive.get_arc_dsn(bigint) to safely quote conninfo, got: %', v_conninfo;
    END IF;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    INSERT INTO archive.arc_connection (
        connection_name,
        host_name,
        port_number,
        database_name,
        user_name,
        options
    )
    VALUES (
        'dsn_bad_key',
        'dbhost',
        5432,
        'archivedb',
        'arcuser',
        '{"bad-key":"value"}'::jsonb
    )
    RETURNING connection_id INTO v_bad_key_conn_id;

    BEGIN
        PERFORM archive.get_arc_dsn(v_bad_key_conn_id);
        RAISE EXCEPTION 'Expected archive.get_arc_dsn(bigint) to reject unsafe option keys';
    EXCEPTION
        WHEN others THEN
            IF position('Unsafe libpq option key' in SQLERRM) = 0 THEN
                RAISE;
            END IF;
    END;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_bad_key_conn_id;
END;
$$;

DO $$
DECLARE
    v_source_url text := NULLIF(:'archive_source_url', '');
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_source_proof text := NULLIF(:'archive_source_proof', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_target_suffix text;
    v_archive_schema text;
    v_archive_table text;
    v_source_table text;
    v_conn_id bigint;
    v_second_conn_id bigint;
    v_config_id bigint;
    v_first_server_name text;
    v_second_server_name text;
    v_exists boolean;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE NOTICE 'Skipping remote archive integration checks; archive_dest_url is not set.';
        RETURN;
    END IF;

    IF v_source_proof IS NULL THEN
        RAISE EXCEPTION 'Expected archive_source_proof from tests/run-tests.ps1 for integration checks';
    END IF;

    IF v_source_proof IS DISTINCT FROM 'runner-source-url' THEN
        RAISE EXCEPTION 'Unexpected archive_source_proof value: %', v_source_proof;
    END IF;

    IF v_source_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_source_url from tests/run-tests.ps1 for integration checks';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected schema test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected PG_ARCHIVE_TEST_DEST_URL to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected PG_ARCHIVE_TEST_DEST_URL to include a user name';
    END IF;

    v_target_suffix := lower(regexp_replace(v_run_suffix || '_' || pg_backend_pid()::text, '[^a-zA-Z0-9_]+', '_', 'g'));
    v_archive_schema := substr('archive_fdw_' || v_target_suffix, 1, 63);
    v_archive_table := substr('orders_remote_' || v_target_suffix, 1, 63);
    v_source_table := substr('orders_fdw_source_' || v_target_suffix, 1, 63);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %I', v_source_table);

    EXECUTE format(
        'CREATE TABLE %I (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        )',
        v_source_table
    );

    INSERT INTO archive.arc_connection (
        connection_name,
        host_name,
        port_number,
        database_name,
        user_name,
        options
    )
    VALUES (
        'remote_archive_' || v_target_suffix,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_fdw_test"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_fdw_test',
                'password',
                v_dest_password
            )
        END
    )
    RETURNING connection_id INTO v_conn_id;

    EXECUTE format(
        'INSERT INTO archive.config (
            parent_table,
            archive_schema_name,
            archive_table_prefix,
            partition_name_prefix,
            archive_connection_id
        )
        VALUES (
            %L::regclass,
            %L,
            %L,
            %L,
            %s
        )
        RETURNING config_id',
        v_source_table,
        v_archive_schema,
        '',
        v_source_table || '_',
        v_conn_id
    ) INTO v_config_id;

    EXECUTE format(
        'SELECT archive.ensure_archive_table(%s, %L::regclass, %L, %L)',
        v_config_id,
        v_source_table,
        v_archive_schema,
        v_archive_table
    );

    IF to_regclass(format('%I.%I', v_archive_schema, v_archive_table)) IS NULL THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_table(...) to create source-side foreign table %.%', v_archive_schema, v_archive_table;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_foreign_table ft
        JOIN pg_class c
            ON c.oid = ft.ftrelid
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE n.nspname = v_archive_schema
          AND c.relname = v_archive_table
    ) THEN
        RAISE EXCEPTION 'Expected %.% to be a foreign table', v_archive_schema, v_archive_table;
    END IF;

    v_first_server_name := archive.archive_server_name(v_conn_id);

    INSERT INTO archive.arc_connection (
        connection_name, host_name, port_number, database_name, user_name, options
    ) VALUES (
        'remote_archive_second_' || v_target_suffix,
        v_dest_host,
        v_dest_port,
        v_dest_dbname || '_second_target',
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{}'::jsonb
            ELSE jsonb_build_object('password', v_dest_password)
        END
    ) RETURNING connection_id INTO v_second_conn_id;

    v_second_server_name := archive.archive_server_name(v_second_conn_id);
    PERFORM archive.ensure_archive_server(v_second_conn_id);

    IF v_first_server_name = v_second_server_name
       OR v_first_server_name !~ '^archive_server_[0-9]+$'
       OR v_second_server_name !~ '^archive_server_[0-9]+$' THEN
        RAISE EXCEPTION 'Expected stable, legal, non-sensitive per-connection server names, got % and %',
            v_first_server_name, v_second_server_name;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_foreign_table ft
        JOIN pg_foreign_server s ON s.oid = ft.ftserver
        WHERE ft.ftrelid = format('%I.%I', v_archive_schema, v_archive_table)::regclass
          AND s.srvname = v_first_server_name
    ) THEN
        RAISE EXCEPTION 'Expected existing foreign table to remain bound to % after creating %',
            v_first_server_name, v_second_server_name;
    END IF;

    IF (
        SELECT split_part(option_value, '=', 2)
        FROM pg_foreign_server s
        CROSS JOIN LATERAL unnest(s.srvoptions) option_value
        WHERE s.srvname = v_first_server_name
          AND split_part(option_value, '=', 1) = 'dbname'
    ) IS DISTINCT FROM v_dest_dbname THEN
        RAISE EXCEPTION 'Expected first archive server destination to remain unchanged';
    END IF;

    SELECT remote_exists
    INTO v_exists
    FROM dblink(
        v_dest_url,
        format(
            'SELECT EXISTS (
                 SELECT 1
                 FROM information_schema.tables
                 WHERE table_schema = %L
                   AND table_name = %L
             )',
            v_archive_schema,
            v_archive_table
        )
    ) AS remote_check(remote_exists boolean);

    IF v_exists IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected archive.ensure_archive_table(...) to create %.% in the archive database', v_archive_schema, v_archive_table;
    END IF;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', v_archive_schema);
    EXECUTE format(
        'CREATE TABLE %I.%I (
            collision_text text
        )',
        v_archive_schema,
        v_archive_table
    );

    BEGIN
        EXECUTE format(
            'SELECT archive.ensure_archive_table(%s, %L::regclass, %L, %L)',
            v_config_id,
            v_source_table,
            v_archive_schema,
            v_archive_table
        );
        RAISE EXCEPTION 'Expected archive.ensure_archive_table(...) to reject an ordinary local table collision';
    EXCEPTION
        WHEN others THEN
            IF position('is not a foreign table' in SQLERRM) = 0 THEN
                RAISE;
            END IF;
    END;

    SELECT remote_exists
    INTO v_exists
    FROM dblink(
        v_dest_url,
        format(
            'SELECT EXISTS (
                 SELECT 1
                 FROM information_schema.columns
                 WHERE table_schema = %L
                   AND table_name = %L
                   AND column_name = %L
             )',
            v_archive_schema,
            v_archive_table,
            'collision_text'
        )
    ) AS remote_collision(remote_exists boolean);

    IF v_exists IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected local collision to prevent remote table replacement for %.%', v_archive_schema, v_archive_table;
    END IF;

    DELETE FROM archive.config
    WHERE parent_table = to_regclass(v_source_table);

    DELETE FROM archive.arc_connection
    WHERE connection_id IN (v_conn_id, v_second_conn_id);

    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %I', v_source_table);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I', v_archive_schema)
    );
END;
$$;

DROP TABLE IF EXISTS pg_temp.orders_range_parent CASCADE;
DROP TABLE IF EXISTS pg_temp.orders_plain;
