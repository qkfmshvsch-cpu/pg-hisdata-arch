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
\if :{?archive_test_run_suffix}
\else
\set archive_test_run_suffix ''
\endif

CREATE SCHEMA IF NOT EXISTS archive;

\ir ../sql/pg_partition_archive.sql

DO $$
BEGIN
    IF to_regprocedure('archive.copy_partition_data(regclass,text,text,integer)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.copy_partition_data(regclass, text, text, integer) to exist';
    END IF;

    IF to_regprocedure('archive.verify_partition_count(regclass,text,text)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.verify_partition_count(regclass, text, text) to exist';
    END IF;

    IF to_regprocedure('archive.archive_partition(bigint,bigint,regclass,date,boolean)') IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(bigint, bigint, regclass, date, boolean) to exist';
    END IF;
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_plain_table text;
    v_plain_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run archive.run_log%ROWTYPE;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for Task 5 single-config tests';
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_t5_cfgerr', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_plain_table := substr('t5_cfg_plain_' || v_tag, 1, 63);
    v_plain_qualified := format('%I.%I', 'public', v_plain_table);

    EXECUTE format('DROP TABLE IF EXISTS %s', v_plain_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL
        )',
        v_plain_qualified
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
        't5_cfg_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_task5_cfg"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_task5_cfg',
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
            archive_connection_id,
            retention_days,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s, %s)
        RETURNING config_id',
        v_plain_qualified,
        substr('t5_cfg_arc_' || v_tag, 1, 63),
        'arc_',
        't5_cfg_part_' || v_tag || '_',
        v_conn_id,
        30,
        2
    )
    INTO v_config_id;

    CALL archive.archive_one_config(v_config_id, TRUE);

    SELECT *
    INTO v_run
    FROM archive.run_log
    WHERE config_id = v_config_id
    ORDER BY run_log_id DESC
    LIMIT 1;

    IF v_run.run_log_id IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_one_config(...) to insert archive.run_log for invalid config';
    END IF;

    IF v_run.status IS DISTINCT FROM 'configuration_error' THEN
        RAISE EXCEPTION 'Expected invalid single-config run to end as configuration_error, got %', v_run.status;
    END IF;

    IF v_run.finished_at IS NULL THEN
        RAISE EXCEPTION 'Expected invalid single-config run to finalize archive.run_log.finished_at';
    END IF;

    IF v_run.configs_scanned IS DISTINCT FROM 1
       OR v_run.partitions_considered IS DISTINCT FROM 0
       OR v_run.partitions_archived IS DISTINCT FROM 0
       OR v_run.partitions_failed IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Expected invalid single-config counters scanned=1 considered=0 archived=0 failed=0, got scanned=% considered=% archived=% failed=%',
            v_run.configs_scanned,
            v_run.partitions_considered,
            v_run.partitions_archived,
            v_run.partitions_failed;
    END IF;

    IF coalesce(v_run.error_message, '') !~ 'native RANGE partitioned table' THEN
        RAISE EXCEPTION 'Expected invalid single-config error_message to mention native RANGE validation, got %', v_run.error_message;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM archive.run_detail
        WHERE run_log_id = v_run.run_log_id
    ) THEN
        RAISE EXCEPTION 'Expected invalid single-config run to avoid partition-level run_detail rows';
    END IF;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP TABLE IF EXISTS %s', v_plain_qualified);
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_invalid_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_partial_month_partition text;
    v_current_partition text;
    v_unparseable_partition text;
    v_valid_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_parent_qualified text;
    v_invalid_parent_qualified text;
    v_old_qualified text;
    v_partial_month_qualified text;
    v_current_qualified text;
    v_unparseable_qualified text;
    v_conn_id bigint;
    v_invalid_config_id bigint;
    v_valid_config_id bigint;
    v_run_id_before bigint;
    v_run archive.run_log%ROWTYPE;
    v_detail archive.run_detail%ROWTYPE;
    v_server_count_before bigint;
    v_server_count_after bigint;
    v_mapping_count_before bigint;
    v_mapping_count_after bigint;
    v_old_count bigint;
    v_partial_month_count bigint;
    v_current_count bigint;
    v_unparseable_count bigint;
    v_remote_exists boolean;
    v_current_month_start date;
    v_previous_month_start date;
    v_next_month_start date;
    v_next_next_month_start date;
    v_partial_retention_days integer;
    v_detail_count bigint;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for Task 5 job tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected Task 5 flow test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_t5_job', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t5_job_parent_' || v_tag, 1, 40);
    v_invalid_parent_table := substr('t5_job_invalid_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t5_job_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_month_start := date_trunc('month', current_date)::date;
    v_previous_month_start := (date_trunc('month', current_date) - interval '1 month')::date;
    v_next_month_start := (date_trunc('month', current_date) + interval '1 month')::date;
    v_next_next_month_start := (date_trunc('month', current_date) + interval '2 month')::date;
    v_partial_retention_days := extract(day from current_date)::integer + 5;
    v_partial_month_partition := v_partition_prefix || to_char(v_previous_month_start, 'YYYYMM');
    v_current_partition := v_partition_prefix || to_char(v_current_month_start, 'YYYYMMDD');
    v_unparseable_partition := v_partition_prefix || 'hold';
    v_valid_archive_schema := substr('t5_job_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_invalid_parent_qualified := format('%I.%I', 'public', v_invalid_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_partial_month_qualified := format('%I.%I', 'public', v_partial_month_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);
    v_unparseable_qualified := format('%I.%I', 'public', v_unparseable_partition);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_valid_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_valid_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_invalid_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_partial_month_qualified,
        v_parent_qualified,
        v_previous_month_start,
        v_current_month_start
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        v_current_month_start,
        v_next_month_start
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_unparseable_qualified,
        v_parent_qualified,
        v_next_month_start,
        v_next_next_month_start
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (101, DATE %L, %L),
            (102, DATE %L, %L)',
        v_old_qualified,
        '2024-01-05',
        'task5 old 1',
        '2024-01-15',
        'task5 old 2'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (151, DATE %L, %L)',
        v_partial_month_qualified,
        v_previous_month_start,
        'task5 partial-retention month'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (201, DATE %L, %L)',
        v_current_qualified,
        v_current_month_start,
        'task5 current'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (301, DATE %L, %L)',
        v_unparseable_qualified,
        v_next_month_start,
        'task5 hold'
    );

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL
        ) PARTITION BY RANGE (created_on)',
        v_invalid_parent_qualified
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
        't5_job_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_task5_job"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_task5_job',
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
            archive_connection_id,
            retention_days,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s, %s)
        RETURNING config_id',
        v_invalid_parent_qualified,
        substr('t5_job_bad_arc_' || v_tag, 1, 63),
        v_archive_prefix,
        '   ',
        v_conn_id,
        30,
        2
    )
    INTO v_invalid_config_id;

    EXECUTE format(
        'INSERT INTO archive.config (
            parent_table,
            archive_schema_name,
            archive_table_prefix,
            partition_name_prefix,
            archive_connection_id,
            retention_days,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_valid_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        v_partial_retention_days,
        2
    )
    INTO v_valid_config_id;

    SELECT COALESCE(max(run_log_id), 0)
    INTO v_run_id_before
    FROM archive.run_log;

    SELECT count(*)
    INTO v_server_count_before
    FROM pg_foreign_server
    WHERE srvname LIKE 'archive_server_%';

    SELECT count(*)
    INTO v_mapping_count_before
    FROM pg_user_mapping um
    JOIN pg_foreign_server s
        ON s.oid = um.srvid
    WHERE s.srvname LIKE 'archive_server_%';

    CALL archive.run_archive_job(TRUE);

    SELECT *
    INTO v_run
    FROM archive.run_log
    WHERE run_log_id > v_run_id_before
    ORDER BY run_log_id DESC
    LIMIT 1;

    IF v_run.run_log_id IS NULL THEN
        RAISE EXCEPTION 'Expected archive.run_archive_job(...) to insert archive.run_log';
    END IF;

    IF v_run.status IS DISTINCT FROM 'completed_with_errors' THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run status completed_with_errors, got %', v_run.status;
    END IF;

    IF v_run.finished_at IS NULL THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to finalize archive.run_log.finished_at';
    END IF;

    IF v_run.configs_scanned IS DISTINCT FROM 2
       OR v_run.partitions_considered IS DISTINCT FROM 1
       OR v_run.partitions_archived IS DISTINCT FROM 0
       OR v_run.partitions_failed IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Expected Task 5 job counters scanned=2 considered=1 archived=0 failed=0, got scanned=% considered=% archived=% failed=%',
            v_run.configs_scanned,
            v_run.partitions_considered,
            v_run.partitions_archived,
            v_run.partitions_failed;
    END IF;

    IF coalesce(v_run.error_message, '') !~ format('config %s:', v_invalid_config_id) THEN
        RAISE EXCEPTION 'Expected Task 5 job error_message to include invalid config %, got %', v_invalid_config_id, v_run.error_message;
    END IF;

    IF coalesce(v_run.error_message, '') !~ 'partition_name_prefix' THEN
        RAISE EXCEPTION 'Expected Task 5 job error_message to mention partition_name_prefix validation, got %', v_run.error_message;
    END IF;

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id
    ORDER BY run_detail_id
    LIMIT 1;

    IF v_detail.run_detail_id IS NULL THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to log one candidate partition';
    END IF;

    IF v_detail.status IS DISTINCT FROM 'dry_run' THEN
        RAISE EXCEPTION 'Expected Task 5 job detail status dry_run, got %', v_detail.status;
    END IF;

    IF v_detail.partition_table_name IS DISTINCT FROM v_old_partition THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to consider only expired partition %, got %',
            v_old_partition,
            v_detail.partition_table_name;
    END IF;

    SELECT count(*)
    INTO v_detail_count
    FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id;

    IF v_detail_count IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to log exactly one expired partition, got %', v_detail_count;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM archive.run_detail
        WHERE run_log_id = v_run.run_log_id
          AND partition_table_name IN (v_partial_month_partition, v_current_partition, v_unparseable_partition)
    ) THEN
        RAISE EXCEPTION 'Expected partially retained, current, and unparseable Task 5 partitions to stay out of run_detail candidates';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM archive.run_detail
        WHERE run_log_id = v_run.run_log_id
          AND config_id = v_invalid_config_id
    ) THEN
        RAISE EXCEPTION 'Expected invalid-prefix config to fail before inserting archive.run_detail rows';
    END IF;

    EXECUTE format('SELECT count(*) FROM %s', v_old_qualified)
    INTO v_old_count;

    EXECUTE format('SELECT count(*) FROM %s', v_partial_month_qualified)
    INTO v_partial_month_count;

    EXECUTE format('SELECT count(*) FROM %s', v_current_qualified)
    INTO v_current_count;

    EXECUTE format('SELECT count(*) FROM %s', v_unparseable_qualified)
    INTO v_unparseable_count;

    IF v_old_count IS DISTINCT FROM 2
       OR v_partial_month_count IS DISTINCT FROM 1
       OR v_current_count IS DISTINCT FROM 1
       OR v_unparseable_count IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to preserve source rows old=2 partial=1 current=1 hold=1, got old=% partial=% current=% hold=%',
            v_old_count,
            v_partial_month_count,
            v_current_count,
            v_unparseable_count;
    END IF;

    IF to_regclass(v_old_qualified) IS NULL
       OR to_regclass(v_partial_month_qualified) IS NULL
       OR to_regclass(v_current_qualified) IS NULL
       OR to_regclass(v_unparseable_qualified) IS NULL THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to keep all source partitions present';
    END IF;

    IF to_regclass(format('%I.%I', v_valid_archive_schema, v_archive_table)) IS NOT NULL THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to avoid creating local foreign table %.%', v_valid_archive_schema, v_archive_table;
    END IF;

    SELECT remote_exists
    INTO v_remote_exists
    FROM dblink(
        v_dest_url,
        format(
            'SELECT EXISTS (
                SELECT 1
                FROM information_schema.tables
                WHERE table_schema = %L
                  AND table_name = %L
            )',
            v_valid_archive_schema,
            v_archive_table
        )
    ) AS remote_check(remote_exists boolean);

    IF v_remote_exists IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to avoid creating remote archive table %.%', v_valid_archive_schema, v_archive_table;
    END IF;

    SELECT count(*)
    INTO v_server_count_after
    FROM pg_foreign_server
    WHERE srvname LIKE 'archive_server_%';

    SELECT count(*)
    INTO v_mapping_count_after
    FROM pg_user_mapping um
    JOIN pg_foreign_server s
        ON s.oid = um.srvid
    WHERE s.srvname LIKE 'archive_server_%';

    IF v_server_count_after IS DISTINCT FROM v_server_count_before THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to leave archive_server count unchanged, before=% after=%',
            v_server_count_before,
            v_server_count_after;
    END IF;

    IF v_mapping_count_after IS DISTINCT FROM v_mapping_count_before THEN
        RAISE EXCEPTION 'Expected Task 5 job dry-run to leave archive_server mappings unchanged, before=% after=%',
            v_mapping_count_before,
            v_mapping_count_after;
    END IF;

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.config
    WHERE config_id IN (v_invalid_config_id, v_valid_config_id);

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_valid_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_invalid_parent_qualified);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_valid_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_valid_archive_schema)
    );
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_root_table text;
    v_year_parent_table text;
    v_leaf_prefix text;
    v_old_leaf_table text;
    v_root_qualified text;
    v_year_parent_qualified text;
    v_old_leaf_qualified text;
    v_archive_schema text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run archive.run_log%ROWTYPE;
    v_detail archive.run_detail%ROWTYPE;
    v_remote_count bigint;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for Task 5 nested-leaf tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected Task 5 nested-leaf test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_t5_nested', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_root_table := substr('t5_nested_root_' || v_tag, 1, 40);
    v_year_parent_table := substr('t5_nested_y2024_' || v_tag, 1, 40);
    v_leaf_prefix := substr('t5_nested_leaf_' || v_tag || '_', 1, 24);
    v_old_leaf_table := v_leaf_prefix || '202401';
    v_root_qualified := format('%I.%I', 'public', v_root_table);
    v_year_parent_qualified := format('%I.%I', 'public', v_year_parent_table);
    v_old_leaf_qualified := format('%I.%I', 'public', v_old_leaf_table);
    v_archive_schema := substr('t5_nested_arc_' || v_tag, 1, 63);

    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_root_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_root_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s
         FOR VALUES FROM (%L) TO (%L)
         PARTITION BY RANGE (created_on)',
        v_year_parent_qualified,
        v_root_qualified,
        DATE '2024-01-01',
        DATE '2025-01-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s
         FOR VALUES FROM (%L) TO (%L)',
        v_old_leaf_qualified,
        v_year_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (801, DATE %L, %L)',
        v_old_leaf_qualified,
        '2024-01-10',
        'nested old leaf'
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
        't5_nested_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_task5_nested"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_task5_nested',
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
            archive_connection_id,
            retention_days,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s, %s)
        RETURNING config_id',
        v_root_qualified,
        v_archive_schema,
        'arc_',
        v_leaf_prefix,
        v_conn_id,
        30,
        2
    )
    INTO v_config_id;

    CALL archive.archive_one_config(v_config_id, FALSE);

    SELECT *
    INTO v_run
    FROM archive.run_log
    WHERE config_id = v_config_id
    ORDER BY run_log_id DESC
    LIMIT 1;

    IF v_run.status IS DISTINCT FROM 'completed' THEN
        RAISE EXCEPTION 'Expected real nested-leaf archive to finalize as completed, got %', v_run.status;
    END IF;

    IF v_run.partitions_considered IS DISTINCT FROM 1
       OR v_run.partitions_archived IS DISTINCT FROM 1
       OR v_run.partitions_failed IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Expected nested-leaf counters considered=1 archived=1 failed=0, got considered=% archived=% failed=%',
            v_run.partitions_considered,
            v_run.partitions_archived,
            v_run.partitions_failed;
    END IF;

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_detail.status IS DISTINCT FROM 'archived' THEN
        RAISE EXCEPTION 'Expected real nested-leaf detail status archived, got %', v_detail.status;
    END IF;

    IF v_detail.parent_table_name IS DISTINCT FROM v_root_table THEN
        RAISE EXCEPTION 'Expected nested-leaf dry-run to preserve configured root metadata %, got %',
            v_root_table,
            v_detail.parent_table_name;
    END IF;

    IF v_detail.partition_table_name IS DISTINCT FROM v_old_leaf_table THEN
        RAISE EXCEPTION 'Expected nested-leaf dry-run to target leaf %, got %',
            v_old_leaf_table,
            v_detail.partition_table_name;
    END IF;

    IF to_regclass(v_old_leaf_qualified) IS NOT NULL THEN
        RAISE EXCEPTION 'Expected successful real nested-leaf archive to detach and drop %', v_old_leaf_qualified;
    END IF;

    SELECT remote_count
    INTO v_remote_count
    FROM dblink(
        v_dest_url,
        format('SELECT count(*) FROM %I.%I', v_archive_schema, 'arc_' || v_old_leaf_table)
    ) AS archived_rows(remote_count bigint);

    IF v_remote_count IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Expected one row in nested-leaf archive target, got %', v_remote_count;
    END IF;

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_root_qualified);

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, 'arc_' || v_old_leaf_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    PERFORM dblink_exec(v_dest_url, format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema));
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_current_partition text;
    v_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_drop_guard_fn text;
    v_drop_guard_trigger text;
    v_parent_qualified text;
    v_old_qualified text;
    v_current_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run archive.run_log%ROWTYPE;
    v_detail archive.run_detail%ROWTYPE;
    v_old_exists boolean;
    v_old_attached boolean;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for Task 5 detached-drop rollup test';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected Task 5 detached-drop rollup test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_t5_detach_run', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t5_dr_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t5_dr_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_partition := v_partition_prefix || '20260701';
    v_archive_schema := substr('t5_dr_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_drop_guard_fn := substr('t5_dr_fn_' || v_tag, 1, 63);
    v_drop_guard_trigger := substr('t5_dr_evt_' || v_tag, 1, 63);
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);

    PERFORM set_config('archive.test_drop_fail', '', false);

    BEGIN
        EXECUTE format('DROP EVENT TRIGGER IF EXISTS %I', v_drop_guard_trigger);
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE EXCEPTION 'Detached-drop-failed finalized-run test requires privilege to CREATE/DROP EVENT TRIGGER in the source test database';
    END;

    EXECUTE format('DROP FUNCTION IF EXISTS public.%I()', v_drop_guard_fn);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        DATE '2026-07-01',
        DATE '2026-08-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (901, DATE %L, %L),
            (902, DATE %L, %L)',
        v_old_qualified,
        '2024-01-08',
        'rollup old 1',
        '2024-01-18',
        'rollup old 2'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (903, DATE %L, %L)',
        v_current_qualified,
        '2026-07-21',
        'rollup current'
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
        't5_dr_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_task5_detach_rollup"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_task5_detach_rollup',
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
            archive_connection_id,
            retention_days,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        30,
        2
    )
    INTO v_config_id;

    EXECUTE format(
        'CREATE OR REPLACE FUNCTION public.%I()
         RETURNS event_trigger
         LANGUAGE plpgsql
         AS %L',
        v_drop_guard_fn,
        format(
            'BEGIN
                 IF current_setting(''archive.test_drop_fail'', true) = %L
                    AND TG_TAG = ''DROP TABLE''
                 THEN
                     RAISE EXCEPTION ''forced source drop failure'';
                 END IF;
             END;',
            v_drop_guard_trigger
        )
    );

    BEGIN
        EXECUTE format(
            'CREATE EVENT TRIGGER %I
             ON ddl_command_start
             WHEN TAG IN (''DROP TABLE'')
             EXECUTE FUNCTION public.%I()',
            v_drop_guard_trigger,
            v_drop_guard_fn
        );
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE EXCEPTION 'Detached-drop-failed finalized-run test requires privilege to CREATE EVENT TRIGGER in the source test database';
    END;

    PERFORM set_config('archive.test_drop_fail', v_drop_guard_trigger, false);

    CALL archive.archive_one_config(v_config_id, FALSE);

    PERFORM set_config('archive.test_drop_fail', '', false);

    SELECT *
    INTO v_run
    FROM archive.run_log
    WHERE config_id = v_config_id
    ORDER BY run_log_id DESC
    LIMIT 1;

    IF v_run.status IS DISTINCT FROM 'completed_with_errors' THEN
        RAISE EXCEPTION 'Expected detached-drop finalized run status completed_with_errors, got %', v_run.status;
    END IF;

    IF v_run.finished_at IS NULL THEN
        RAISE EXCEPTION 'Expected detached-drop finalized run to set finished_at';
    END IF;

    IF v_run.configs_scanned IS DISTINCT FROM 1
       OR v_run.partitions_considered IS DISTINCT FROM 1
       OR v_run.partitions_archived IS DISTINCT FROM 0
       OR v_run.partitions_failed IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Expected detached-drop finalized counters scanned=1 considered=1 archived=0 failed=1, got scanned=% considered=% archived=% failed=%',
            v_run.configs_scanned,
            v_run.partitions_considered,
            v_run.partitions_archived,
            v_run.partitions_failed;
    END IF;

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_detail.status IS DISTINCT FROM 'detached_drop_failed' THEN
        RAISE EXCEPTION 'Expected detached-drop finalized detail status detached_drop_failed, got %', v_detail.status;
    END IF;

    SELECT to_regclass(v_old_qualified) IS NOT NULL
    INTO v_old_exists;

    IF v_old_exists IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected detached-drop finalized run to keep detached source table % present', v_old_qualified;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_inherits
        WHERE inhparent = to_regclass(v_parent_qualified)
          AND inhrelid = to_regclass(v_old_qualified)
    )
    INTO v_old_attached;

    IF v_old_attached IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected detached-drop finalized run to detach % from %', v_old_qualified, v_parent_qualified;
    END IF;

    EXECUTE format('DROP EVENT TRIGGER IF EXISTS %I', v_drop_guard_trigger);
    EXECUTE format('DROP FUNCTION IF EXISTS public.%I()', v_drop_guard_fn);

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run.run_log_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s', v_old_qualified);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );
EXCEPTION
    WHEN others THEN
        PERFORM set_config('archive.test_drop_fail', '', false);

        BEGIN
            EXECUTE format('DROP EVENT TRIGGER IF EXISTS %I', v_drop_guard_trigger);
        EXCEPTION
            WHEN others THEN
                NULL;
        END;

        BEGIN
            EXECUTE format('DROP FUNCTION IF EXISTS public.%I()', v_drop_guard_fn);
        EXCEPTION
            WHEN others THEN
                NULL;
        END;

        IF v_run.run_log_id IS NOT NULL THEN
            BEGIN
                DELETE FROM archive.run_detail
                WHERE run_log_id = v_run.run_log_id;
                DELETE FROM archive.run_log
                WHERE run_log_id = v_run.run_log_id;
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        IF v_config_id IS NOT NULL THEN
            BEGIN
                DELETE FROM archive.config
                WHERE config_id = v_config_id;
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        IF v_conn_id IS NOT NULL THEN
            BEGIN
                DELETE FROM archive.arc_connection
                WHERE connection_id = v_conn_id;
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        IF v_archive_schema IS NOT NULL AND v_archive_table IS NOT NULL THEN
            BEGIN
                EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
                EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
                EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;

            BEGIN
                PERFORM dblink_exec(
                    v_dest_url,
                    format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
                    format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
                );
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        IF v_old_qualified IS NOT NULL THEN
            BEGIN
                EXECUTE format('DROP TABLE IF EXISTS %s', v_old_qualified);
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        IF v_parent_qualified IS NOT NULL THEN
            BEGIN
                EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);
            EXCEPTION
                WHEN others THEN
                    NULL;
            END;
        END IF;

        RAISE;
END;
$$;

-- This detached_drop_failed path needs privilege to CREATE EVENT TRIGGER in the source test database.
DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_current_partition text;
    v_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_drop_guard_fn text;
    v_drop_guard_trigger text;
    v_parent_qualified text;
    v_old_qualified text;
    v_current_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run_id bigint;
    v_detail archive.run_detail%ROWTYPE;
    v_old_exists boolean;
    v_old_attached boolean;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for flow tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected flow test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_detach', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t4_dd_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t4_dd_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_partition := v_partition_prefix || '20260701';
    v_archive_schema := substr('t4_dd_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_drop_guard_fn := substr('t4_dd_fn_' || v_tag, 1, 63);
    v_drop_guard_trigger := substr('t4_dd_evt_' || v_tag, 1, 63);
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);

    PERFORM set_config('archive.test_drop_fail', '', false);

    BEGIN
        EXECUTE format('DROP EVENT TRIGGER IF EXISTS %I', v_drop_guard_trigger);
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE EXCEPTION 'Detached-drop-failed test requires privilege to CREATE/DROP EVENT TRIGGER in the source test database';
    END;

    EXECUTE format('DROP FUNCTION IF EXISTS public.%I()', v_drop_guard_fn);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        DATE '2026-07-01',
        DATE '2026-08-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (21, DATE %L, %L),
            (22, DATE %L, %L)',
        v_old_qualified,
        '2024-01-08',
        'detach old 1',
        '2024-01-18',
        'detach old 2'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (23, DATE %L, %L)',
        v_current_qualified,
        '2026-07-21',
        'detach current'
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
        't4_dd_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_flow_detach"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_flow_detach',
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
            archive_connection_id,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        2
    )
    INTO v_config_id;

    EXECUTE format(
        'CREATE OR REPLACE FUNCTION public.%I()
         RETURNS event_trigger
         LANGUAGE plpgsql
         AS %L',
        v_drop_guard_fn,
        format(
            'BEGIN
                 IF current_setting(''archive.test_drop_fail'', true) = %L
                    AND TG_TAG = ''DROP TABLE''
                 THEN
                     RAISE EXCEPTION ''forced source drop failure'';
                 END IF;
             END;',
            v_drop_guard_trigger
        )
    );

    BEGIN
        EXECUTE format(
            'CREATE EVENT TRIGGER %I
             ON ddl_command_start
             WHEN TAG IN (''DROP TABLE'')
             EXECUTE FUNCTION public.%I()',
            v_drop_guard_trigger,
            v_drop_guard_fn
        );
    EXCEPTION
        WHEN insufficient_privilege THEN
            RAISE EXCEPTION 'Detached-drop-failed test requires privilege to CREATE EVENT TRIGGER in the source test database';
    END;

    INSERT INTO archive.run_log (config_id, status)
    VALUES (v_config_id, 'pending')
    RETURNING run_log_id INTO v_run_id;

    PERFORM set_config('archive.test_drop_fail', v_drop_guard_trigger, false);

    CALL archive.archive_partition(
        v_run_id,
        v_config_id,
        to_regclass(v_old_qualified),
        DATE '2024-01-01',
        FALSE
    );

    PERFORM set_config('archive.test_drop_fail', '', false);

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_detail.status IS DISTINCT FROM 'detached_drop_failed' THEN
        RAISE EXCEPTION 'Expected detached_drop_failed status, got %', v_detail.status;
    END IF;

    SELECT to_regclass(v_old_qualified) IS NOT NULL
    INTO v_old_exists;

    IF v_old_exists IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected detached-drop-failed path to keep detached table % present', v_old_qualified;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_inherits
        WHERE inhparent = to_regclass(v_parent_qualified)
          AND inhrelid = to_regclass(v_old_qualified)
    )
    INTO v_old_attached;

    IF v_old_attached IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected detached-drop-failed path to detach % from %', v_old_qualified, v_parent_qualified;
    END IF;

    EXECUTE format('DROP EVENT TRIGGER IF EXISTS %I', v_drop_guard_trigger);
    EXECUTE format('DROP FUNCTION IF EXISTS public.%I()', v_drop_guard_fn);

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s', v_old_qualified);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_current_partition text;
    v_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_parent_qualified text;
    v_old_qualified text;
    v_current_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run_id bigint;
    v_detail archive.run_detail%ROWTYPE;
    v_partition_exists boolean;
    v_attached boolean;
    v_remote_exists boolean;
    v_server_count_before bigint;
    v_server_count_after bigint;
    v_mapping_count_before bigint;
    v_mapping_count_after bigint;
    v_source_count bigint;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for flow tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected flow test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_dry', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t4_dry_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t4_dry_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_partition := v_partition_prefix || '20260701';
    v_archive_schema := substr('t4_dry_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        DATE '2026-07-01',
        DATE '2026-08-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (1, DATE %L, %L),
            (2, DATE %L, %L)',
        v_old_qualified,
        '2024-01-05',
        'dry old 1',
        '2024-01-15',
        'dry old 2'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (10, DATE %L, %L)',
        v_current_qualified,
        '2026-07-10',
        'dry current'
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
        't4_dry_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_flow_dry"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_flow_dry',
                'password',
                v_dest_password
            )
        END
    )
    RETURNING connection_id INTO v_conn_id;

    SELECT count(*)
    INTO v_server_count_before
    FROM pg_foreign_server
    WHERE srvname LIKE 'archive_server_%';

    SELECT count(*)
    INTO v_mapping_count_before
    FROM pg_user_mapping um
    JOIN pg_foreign_server s
        ON s.oid = um.srvid
    WHERE s.srvname LIKE 'archive_server_%';

    EXECUTE format(
        'INSERT INTO archive.config (
            parent_table,
            archive_schema_name,
            archive_table_prefix,
            partition_name_prefix,
            archive_connection_id,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        2
    )
    INTO v_config_id;

    INSERT INTO archive.run_log (config_id, status)
    VALUES (v_config_id, 'pending')
    RETURNING run_log_id INTO v_run_id;

    CALL archive.archive_partition(
        v_run_id,
        v_config_id,
        to_regclass(v_old_qualified),
        DATE '2024-01-01',
        TRUE
    );

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_detail.run_detail_id IS NULL THEN
        RAISE EXCEPTION 'Expected archive.archive_partition(...) dry-run to insert archive.run_detail';
    END IF;

    IF v_detail.status IS DISTINCT FROM 'dry_run' THEN
        RAISE EXCEPTION 'Expected dry-run status, got %', v_detail.status;
    END IF;

    IF v_detail.archive_schema_name IS DISTINCT FROM v_archive_schema
       OR v_detail.archive_table_name IS DISTINCT FROM v_archive_table THEN
        RAISE EXCEPTION 'Expected dry-run detail to record archive target %.%', v_archive_schema, v_archive_table;
    END IF;

    EXECUTE format('SELECT count(*) FROM %s', v_old_qualified)
    INTO v_source_count;

    IF v_source_count IS DISTINCT FROM 2 THEN
        RAISE EXCEPTION 'Expected dry-run to preserve source row count 2, got %', v_source_count;
    END IF;

    SELECT to_regclass(v_old_qualified) IS NOT NULL
    INTO v_partition_exists;

    IF v_partition_exists IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected dry-run to preserve source partition %', v_old_qualified;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_inherits
        WHERE inhparent = to_regclass(v_parent_qualified)
          AND inhrelid = to_regclass(v_old_qualified)
    )
    INTO v_attached;

    IF v_attached IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected dry-run to preserve partition attachment for %', v_old_qualified;
    END IF;

    IF to_regclass(format('%I.%I', v_archive_schema, v_archive_table)) IS NOT NULL THEN
        RAISE EXCEPTION 'Expected dry-run to avoid creating local archive foreign table %.%', v_archive_schema, v_archive_table;
    END IF;

    SELECT remote_exists
    INTO v_remote_exists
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

    IF v_remote_exists IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected dry-run to avoid creating remote archive table %.%', v_archive_schema, v_archive_table;
    END IF;

    SELECT count(*)
    INTO v_server_count_after
    FROM pg_foreign_server
    WHERE srvname LIKE 'archive_server_%';

    SELECT count(*)
    INTO v_mapping_count_after
    FROM pg_user_mapping um
    JOIN pg_foreign_server s
        ON s.oid = um.srvid
    WHERE s.srvname LIKE 'archive_server_%';

    IF v_server_count_after IS DISTINCT FROM v_server_count_before THEN
        RAISE EXCEPTION 'Expected dry-run to leave archive_server count unchanged, before=% after=%',
            v_server_count_before,
            v_server_count_after;
    END IF;

    IF v_mapping_count_after IS DISTINCT FROM v_mapping_count_before THEN
        RAISE EXCEPTION 'Expected dry-run to leave archive_server user mappings unchanged, before=% after=%',
            v_mapping_count_before,
            v_mapping_count_after;
    END IF;

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_current_partition text;
    v_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_remote_mismatch_fn text;
    v_remote_mismatch_trigger text;
    v_parent_qualified text;
    v_old_qualified text;
    v_current_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_run_id bigint;
    v_detail archive.run_detail%ROWTYPE;
    v_verify record;
    v_attached boolean;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for flow tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected flow test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_mismatch', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t4_mm_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t4_mm_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_partition := v_partition_prefix || '20260701';
    v_archive_schema := substr('t4_mm_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_remote_mismatch_fn := substr('t4_mm_fn_' || v_tag, 1, 63);
    v_remote_mismatch_trigger := substr('t4_mm_trg_' || v_tag, 1, 63);
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TRIGGER IF EXISTS %I ON %I.%I', v_remote_mismatch_trigger, v_archive_schema, v_archive_table) || '; ' ||
        format('DROP FUNCTION IF EXISTS %I.%I()', v_archive_schema, v_remote_mismatch_fn) || '; ' ||
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        DATE '2026-07-01',
        DATE '2026-08-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (11, DATE %L, %L),
            (12, DATE %L, %L),
            (13, DATE %L, %L)',
        v_old_qualified,
        '2024-01-03',
        'mm old 1',
        '2024-01-10',
        'mm old 2',
        '2024-01-20',
        'mm old 3'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (20, DATE %L, %L)',
        v_current_qualified,
        '2026-07-12',
        'mm current'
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
        't4_mm_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_flow_mismatch"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_flow_mismatch',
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
            archive_connection_id,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        2
    )
    INTO v_config_id;

    PERFORM archive.ensure_archive_table(
        v_config_id,
        to_regclass(v_old_qualified),
        v_archive_schema,
        v_archive_table
    );

    PERFORM dblink_exec(
        v_dest_url,
        format(
            'INSERT INTO %I.%I (order_id, created_on, notes) VALUES (-1, DATE %L, %L)',
            v_archive_schema,
            v_archive_table,
            '2023-12-31',
            'preloaded mismatch row'
        )
    );

    SELECT *
    INTO v_verify
    FROM archive.verify_partition_count(
        to_regclass(v_old_qualified),
        v_archive_schema,
        v_archive_table
    );

    IF v_verify.source_rows IS DISTINCT FROM 3
       OR v_verify.archive_rows IS DISTINCT FROM 1
       OR v_verify.matched IS DISTINCT FROM FALSE THEN
        RAISE EXCEPTION 'Expected independent verifier mismatch source=3 archive=1 matched=false, got source=% archive=% matched=%',
            v_verify.source_rows,
            v_verify.archive_rows,
            v_verify.matched;
    END IF;

    PERFORM dblink_exec(
        v_dest_url,
        format('TRUNCATE TABLE %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format(
            'CREATE OR REPLACE FUNCTION %I.%I() RETURNS trigger LANGUAGE plpgsql AS %L',
            v_archive_schema,
            v_remote_mismatch_fn,
            'BEGIN DELETE FROM ' || format('%I.%I', v_archive_schema, v_archive_table) ||
            ' WHERE ctid IN (SELECT ctid FROM ' || format('%I.%I', v_archive_schema, v_archive_table) ||
            ' ORDER BY ctid DESC LIMIT 1); RETURN NULL; END;'
        ) || '; ' ||
        format(
            'CREATE TRIGGER %I AFTER INSERT ON %I.%I FOR EACH STATEMENT EXECUTE FUNCTION %I.%I()',
            v_remote_mismatch_trigger,
            v_archive_schema,
            v_archive_table,
            v_archive_schema,
            v_remote_mismatch_fn
        )
    );

    INSERT INTO archive.run_log (config_id, status)
    VALUES (v_config_id, 'pending')
    RETURNING run_log_id INTO v_run_id;

    CALL archive.archive_partition(
        v_run_id,
        v_config_id,
        to_regclass(v_old_qualified),
        DATE '2024-01-01',
        FALSE
    );

    SELECT *
    INTO v_detail
    FROM archive.run_detail
    WHERE run_log_id = v_run_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_detail.status IS DISTINCT FROM 'verify_failed' THEN
        RAISE EXCEPTION 'Expected verify_failed status, got %', v_detail.status;
    END IF;

    IF v_detail.source_row_count IS DISTINCT FROM 3
       OR v_detail.archive_row_count IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Expected verify_failed counts source=3 archive=1, got source=% archive=%',
            v_detail.source_row_count,
            v_detail.archive_row_count;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_inherits
        WHERE inhparent = to_regclass(v_parent_qualified)
          AND inhrelid = to_regclass(v_old_qualified)
    )
    INTO v_attached;

    IF v_attached IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected verify_failed path to keep partition % attached to %', v_old_qualified, v_parent_qualified;
    END IF;

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TRIGGER IF EXISTS %I ON %I.%I', v_remote_mismatch_trigger, v_archive_schema, v_archive_table) || '; ' ||
        format('DROP FUNCTION IF EXISTS %I.%I()', v_archive_schema, v_remote_mismatch_fn) || '; ' ||
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    DELETE FROM archive.run_detail
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.run_log
    WHERE run_log_id = v_run_id;

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);
END;
$$;

DO $$
DECLARE
    v_dest_url text := NULLIF(:'archive_dest_url', '');
    v_source_dbname text := NULLIF(:'archive_source_dbname', '');
    v_run_suffix text := NULLIF(:'archive_test_run_suffix', '');
    v_dest_match text[];
    v_dest_user text;
    v_dest_password text;
    v_dest_host text;
    v_dest_port integer;
    v_dest_dbname text;
    v_tag text;
    v_parent_table text;
    v_partition_prefix text;
    v_old_partition text;
    v_current_partition text;
    v_archive_schema text;
    v_archive_prefix text := 'arc_';
    v_archive_table text;
    v_remote_fail_fn text;
    v_remote_fail_trigger text;
    v_parent_qualified text;
    v_old_qualified text;
    v_current_qualified text;
    v_conn_id bigint;
    v_config_id bigint;
    v_first_run_id bigint;
    v_second_run_id bigint;
    v_first_detail archive.run_detail%ROWTYPE;
    v_second_detail archive.run_detail%ROWTYPE;
    v_remote_count bigint;
    v_negative_count bigint;
    v_row_mismatch_count bigint;
    v_current_attached boolean;
BEGIN
    IF v_dest_url IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url for flow tests';
    END IF;

    IF v_source_dbname IS NOT NULL AND current_database() IS DISTINCT FROM v_source_dbname THEN
        RAISE EXCEPTION 'Expected flow test to run against source database %, got %', v_source_dbname, current_database();
    END IF;

    IF v_run_suffix IS NULL OR v_run_suffix !~ '^[a-zA-Z0-9_-]+$' THEN
        RAISE EXCEPTION 'Expected archive_test_run_suffix with only letters, digits, underscore, or hyphen';
    END IF;

    v_dest_match := regexp_match(
        v_dest_url,
        '^postgres(?:ql)?://(?:([^:/?#]+)(?::([^@/?#]*))?@)?([^:/?#]+)(?::([0-9]+))?/([^?#]+)(?:\?.*)?$'
    );

    IF v_dest_match IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to be a postgres:// or postgresql:// URL';
    END IF;

    v_dest_user := NULLIF(v_dest_match[1], '');
    v_dest_password := NULLIF(v_dest_match[2], '');
    v_dest_host := v_dest_match[3];
    v_dest_port := COALESCE(NULLIF(v_dest_match[4], '')::integer, 5432);
    v_dest_dbname := v_dest_match[5];

    IF v_dest_user IS NULL THEN
        RAISE EXCEPTION 'Expected archive_dest_url to include a user name';
    END IF;

    v_tag := lower(regexp_replace(v_run_suffix || '_retry', '[^a-zA-Z0-9_]+', '_', 'g'));
    v_parent_table := substr('t4_rt_parent_' || v_tag, 1, 40);
    v_partition_prefix := substr('t4_rt_part_' || v_tag || '_', 1, 24);
    v_old_partition := v_partition_prefix || '20240101';
    v_current_partition := v_partition_prefix || '20260701';
    v_archive_schema := substr('t4_rt_arc_' || v_tag, 1, 63);
    v_archive_table := v_archive_prefix || v_old_partition;
    v_remote_fail_fn := substr('t4_rt_fn_' || v_tag, 1, 63);
    v_remote_fail_trigger := substr('t4_rt_trg_' || v_tag, 1, 63);
    v_parent_qualified := format('%I.%I', 'public', v_parent_table);
    v_old_qualified := format('%I.%I', 'public', v_old_partition);
    v_current_qualified := format('%I.%I', 'public', v_current_partition);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TRIGGER IF EXISTS %I ON %I.%I', v_remote_fail_trigger, v_archive_schema, v_archive_table) || '; ' ||
        format('DROP FUNCTION IF EXISTS %I.%I()', v_archive_schema, v_remote_fail_fn) || '; ' ||
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    EXECUTE format(
        'CREATE TABLE %s (
            order_id bigint NOT NULL,
            created_on date NOT NULL,
            notes text
        ) PARTITION BY RANGE (created_on)',
        v_parent_qualified
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_old_qualified,
        v_parent_qualified,
        DATE '2024-01-01',
        DATE '2024-02-01'
    );

    EXECUTE format(
        'CREATE TABLE %s PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
        v_current_qualified,
        v_parent_qualified,
        DATE '2026-07-01',
        DATE '2026-08-01'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (31, DATE %L, %L),
            (32, DATE %L, %L),
            (33, DATE %L, %L)',
        v_old_qualified,
        '2024-01-04',
        'retry old 1',
        '2024-01-14',
        'retry old 2',
        '2024-01-24',
        'retry old 3'
    );

    EXECUTE format(
        'INSERT INTO %s (order_id, created_on, notes) VALUES
            (40, DATE %L, %L)',
        v_current_qualified,
        '2026-07-18',
        'retry current'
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
        't4_rt_conn_' || v_tag,
        v_dest_host,
        v_dest_port,
        v_dest_dbname,
        v_dest_user,
        CASE
            WHEN v_dest_password IS NULL THEN '{"application_name":"archive_flow_retry"}'::jsonb
            ELSE jsonb_build_object(
                'application_name',
                'archive_flow_retry',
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
            archive_connection_id,
            batch_size
        )
        VALUES (%L::regclass, %L, %L, %L, %s, %s)
        RETURNING config_id',
        v_parent_qualified,
        v_archive_schema,
        v_archive_prefix,
        v_partition_prefix,
        v_conn_id,
        2
    )
    INTO v_config_id;

    PERFORM archive.ensure_archive_table(
        v_config_id,
        to_regclass(v_old_qualified),
        v_archive_schema,
        v_archive_table
    );

    PERFORM dblink_exec(
        v_dest_url,
        format(
            'INSERT INTO %I.%I (order_id, created_on, notes) VALUES
                (-100, DATE %L, %L),
                (-101, DATE %L, %L)',
            v_archive_schema,
            v_archive_table,
            '2023-12-20',
            'stale row 1',
            '2023-12-21',
            'stale row 2'
        ) || '; ' ||
        format(
            'CREATE OR REPLACE FUNCTION %I.%I() RETURNS trigger LANGUAGE plpgsql AS %L',
            v_archive_schema,
            v_remote_fail_fn,
            'BEGIN RAISE EXCEPTION ''forced remote insert failure''; END;'
        ) || '; ' ||
        format(
            'CREATE TRIGGER %I BEFORE INSERT ON %I.%I FOR EACH STATEMENT EXECUTE FUNCTION %I.%I()',
            v_remote_fail_trigger,
            v_archive_schema,
            v_archive_table,
            v_archive_schema,
            v_remote_fail_fn
        )
    );

    INSERT INTO archive.run_log (config_id, status)
    VALUES (v_config_id, 'pending')
    RETURNING run_log_id INTO v_first_run_id;

    CALL archive.archive_partition(
        v_first_run_id,
        v_config_id,
        to_regclass(v_old_qualified),
        DATE '2024-01-01',
        FALSE
    );

    SELECT *
    INTO v_first_detail
    FROM archive.run_detail
    WHERE run_log_id = v_first_run_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_first_detail.status IS DISTINCT FROM 'failed' THEN
        RAISE EXCEPTION 'Expected first retry run to fail, got %', v_first_detail.status;
    END IF;

    SELECT remote_count
    INTO v_remote_count
    FROM dblink(
        v_dest_url,
        format(
            'SELECT count(*)::bigint FROM %I.%I',
            v_archive_schema,
            v_archive_table
        )
    ) AS remote_count(remote_count bigint);

    IF v_remote_count IS DISTINCT FROM 2 THEN
        RAISE EXCEPTION 'Expected failed retry run to preserve two stale remote rows, got %', v_remote_count;
    END IF;

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TRIGGER IF EXISTS %I ON %I.%I', v_remote_fail_trigger, v_archive_schema, v_archive_table) || '; ' ||
        format('DROP FUNCTION IF EXISTS %I.%I()', v_archive_schema, v_remote_fail_fn)
    );

    INSERT INTO archive.run_log (config_id, status)
    VALUES (v_config_id, 'pending')
    RETURNING run_log_id INTO v_second_run_id;

    CALL archive.archive_partition(
        v_second_run_id,
        v_config_id,
        to_regclass(v_old_qualified),
        DATE '2024-01-01',
        FALSE
    );

    SELECT *
    INTO v_second_detail
    FROM archive.run_detail
    WHERE run_log_id = v_second_run_id
    ORDER BY run_detail_id DESC
    LIMIT 1;

    IF v_second_detail.status IS DISTINCT FROM 'archived' THEN
        RAISE EXCEPTION 'Expected second retry run to archive successfully, got %', v_second_detail.status;
    END IF;

    IF v_second_detail.source_row_count IS DISTINCT FROM 3
       OR v_second_detail.archive_row_count IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'Expected archived counts source=3 archive=3, got source=% archive=%',
            v_second_detail.source_row_count,
            v_second_detail.archive_row_count;
    END IF;

    IF to_regclass(v_old_qualified) IS NOT NULL THEN
        RAISE EXCEPTION 'Expected successful archive to drop old partition %', v_old_qualified;
    END IF;

    IF to_regclass(v_current_qualified) IS NULL THEN
        RAISE EXCEPTION 'Expected successful archive to keep current partition %', v_current_qualified;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM pg_inherits
        WHERE inhparent = to_regclass(v_parent_qualified)
          AND inhrelid = to_regclass(v_current_qualified)
    )
    INTO v_current_attached;

    IF v_current_attached IS DISTINCT FROM TRUE THEN
        RAISE EXCEPTION 'Expected successful archive to keep current partition attached to %', v_parent_qualified;
    END IF;

    EXECUTE format(
        'WITH expected(order_id, created_on, notes) AS (
            VALUES
                (31::bigint, DATE %L, %L),
                (32::bigint, DATE %L, %L),
                (33::bigint, DATE %L, %L)
        ),
        diff AS (
            (SELECT order_id, created_on, notes FROM expected
             EXCEPT
             SELECT order_id, created_on, notes FROM %I.%I)
            UNION ALL
            (SELECT order_id, created_on, notes FROM %I.%I
             EXCEPT
             SELECT order_id, created_on, notes FROM expected)
        )
        SELECT count(*) FROM diff',
        '2024-01-04',
        'retry old 1',
        '2024-01-14',
        'retry old 2',
        '2024-01-24',
        'retry old 3',
        v_archive_schema,
        v_archive_table,
        v_archive_schema,
        v_archive_table
    )
    INTO v_row_mismatch_count;

    IF v_row_mismatch_count IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Expected archived rows to exactly match the source fixture, mismatch count=%', v_row_mismatch_count;
    END IF;

    SELECT remote_count
    INTO v_remote_count
    FROM dblink(
        v_dest_url,
        format(
            'SELECT count(*)::bigint FROM %I.%I',
            v_archive_schema,
            v_archive_table
        )
    ) AS remote_count(remote_count bigint);

    IF v_remote_count IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'Expected retry-safe copy to leave exactly three remote rows, got %', v_remote_count;
    END IF;

    SELECT remote_count
    INTO v_negative_count
    FROM dblink(
        v_dest_url,
        format(
            'SELECT count(*)::bigint FROM %I.%I WHERE order_id < 0',
            v_archive_schema,
            v_archive_table
        )
    ) AS remote_negative(remote_count bigint);

    IF v_negative_count IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Expected retry-safe copy to clear stale remote rows before retry, found % stale rows', v_negative_count;
    END IF;

    DELETE FROM archive.run_detail
    WHERE run_log_id IN (v_first_run_id, v_second_run_id);

    DELETE FROM archive.run_log
    WHERE run_log_id IN (v_first_run_id, v_second_run_id);

    DELETE FROM archive.config
    WHERE config_id = v_config_id;

    DELETE FROM archive.arc_connection
    WHERE connection_id = v_conn_id;

    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table);
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema);
    EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', v_parent_qualified);

    PERFORM dblink_exec(
        v_dest_url,
        format('DROP TRIGGER IF EXISTS %I ON %I.%I', v_remote_fail_trigger, v_archive_schema, v_archive_table) || '; ' ||
        format('DROP FUNCTION IF EXISTS %I.%I()', v_archive_schema, v_remote_fail_fn) || '; ' ||
        format('DROP TABLE IF EXISTS %I.%I', v_archive_schema, v_archive_table) || '; ' ||
        format('DROP SCHEMA IF EXISTS %I CASCADE', v_archive_schema)
    );
END;
$$;
