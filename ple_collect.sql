/*PleCollector*/
/* Same queries as usp_PleCapture in ple_culprit.sql: change both. Runs on a monitored server; keeps its state in temp tables of this session. */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
DECLARE @top int = 5, @first bit = 0, @churn_pages bigint, @grant_kb bigint, @thr int;

IF OBJECT_ID('tempdb..#cur_req') IS NULL
BEGIN
    SET @first = 1;
    CREATE TABLE #prev_req (session_id int, request_id int, start_time datetime,
                            reads bigint, lreads bigint);
    CREATE TABLE #cur_req  (session_id int, request_id int, start_time datetime,
                            reads bigint, lreads bigint);
    CREATE TABLE #prev_qs  (plan_handle varbinary(64), stmt_start int, phys bigint,
                            PRIMARY KEY (plan_handle, stmt_start));
    CREATE TABLE #cur_qs   (plan_handle varbinary(64), stmt_start int, stmt_end int,
                            sql_handle varbinary(64), query_hash binary(8), phys bigint,
                            PRIMARY KEY (plan_handle, stmt_start));
    CREATE TABLE #out      (source varchar(11), session_id int, login_name sysname NULL, host_name sysname NULL,
                            program_name sysname NULL, database_name sysname NULL, delta_pages bigint,
                            wait_type nvarchar(60) NULL, query_hash binary(8), statement_txt nvarchar(max),
                            plan_xml xml, command nvarchar(32), delta_logical bigint, granted_mb bigint, elapsed_sec int);
END;
TRUNCATE TABLE #out;

SELECT @thr = CAST(LEAST(CAST(c.value_in_use AS bigint), i.physical_memory_kb / 1024) / 1024.0 / 4 * 300 AS int)
FROM   sys.configurations AS c CROSS JOIN sys.dm_os_sys_info AS i
WHERE  c.name = 'max server memory (MB)';

/* PLE can not be higher than the uptime: just after a restart, lower the alert floor to half the uptime */
SELECT @thr = LEAST(@thr, DATEDIFF(SECOND, sqlserver_start_time, SYSDATETIME()) / 2) FROM sys.dm_os_sys_info;

SELECT @thr AS threshold_sec,
               MAX(CASE WHEN counter_name = 'Page life expectancy' AND object_name LIKE '%Buffer Manager%' THEN cntr_value END) AS ple_sec,
               MAX(CASE WHEN counter_name = 'Database pages'       THEN cntr_value END) * 8 / 1024 AS buffer_pool_mb,
               MAX(CASE WHEN counter_name = 'Page reads/sec'       THEN cntr_value END) AS page_reads_cum,
               MAX(CASE WHEN counter_name = 'Lazy writes/sec'      THEN cntr_value END) AS lazy_writes_cum,
               MAX(CASE WHEN counter_name = 'Total Server Memory (KB)'      THEN cntr_value END) / 1024 AS total_server_mb,
               MAX(CASE WHEN counter_name = 'Target Server Memory (KB)'     THEN cntr_value END) / 1024 AS target_server_mb,
               MAX(CASE WHEN counter_name = 'Granted Workspace Memory (KB)' THEN cntr_value END) / 1024 AS grants_mb
        INTO   #sample
        FROM   sys.dm_os_performance_counters
        WHERE  (object_name LIKE '%Buffer Manager%' OR object_name LIKE '%Memory Manager%')
          AND  counter_name IN ('Page life expectancy','Database pages','Page reads/sec','Lazy writes/sec',
                                'Total Server Memory (KB)','Target Server Memory (KB)','Granted Workspace Memory (KB)');

SELECT @churn_pages = CASE WHEN buffer_pool_mb * 128 / 20 > 20000 THEN buffer_pool_mb * 128 / 20 ELSE 20000 END,
       @grant_kb    = CASE WHEN target_server_mb * 1024 / 20 > 131072 THEN target_server_mb * 1024 / 20 ELSE 131072 END
FROM   #sample;

        /* 2a. currently running requests: physical reads delta */
        TRUNCATE TABLE #cur_req;
        INSERT #cur_req
        SELECT session_id, request_id, start_time, MAX(reads), MAX(logical_reads)
        FROM   sys.dm_exec_requests
        WHERE  session_id > 50 AND session_id <> @@SPID AND status <> 'background' AND (reads > 0 OR logical_reads > 0)
        GROUP  BY session_id, request_id, start_time;

        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml,
                               command, delta_logical)
        SELECT TOP (@top) 'running', r.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), c.reads - ISNULL(p.reads, 0), r.wait_type, r.query_hash,
               SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                         ((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(t.text)
                                ELSE r.statement_end_offset END) - r.statement_start_offset) / 2 + 1),
               px.query_plan, r.command, c.lreads - ISNULL(p.lreads, 0)
        FROM   #cur_req AS c
        JOIN   sys.dm_exec_requests AS r ON r.session_id = c.session_id AND r.request_id = c.request_id
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = c.session_id
        LEFT   JOIN #prev_req AS p ON p.session_id = c.session_id AND p.request_id = c.request_id
                                  AND p.start_time = c.start_time
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        OUTER  APPLY sys.dm_exec_query_statistics_xml(c.session_id) AS px
        WHERE  c.reads - ISNULL(p.reads, 0) > 0
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'             -- never list the collector itself
        ORDER  BY c.reads - ISNULL(p.reads, 0) DESC;

        /* 2a-2. CACHE CHURN: sessions that touch / create lots of pages without reading them from disk
                 (SELECT INTO, bulk loads, big UPDATEs on cached data, index builds on cached data) */
        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml,
                               command, delta_logical)
        SELECT TOP (@top) 'cache-churn', r.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), c.reads - ISNULL(p.reads, 0), r.wait_type, r.query_hash,
               SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                         ((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(t.text)
                                ELSE r.statement_end_offset END) - r.statement_start_offset) / 2 + 1),
               px.query_plan, r.command, c.lreads - ISNULL(p.lreads, 0)
        FROM   #cur_req AS c
        JOIN   sys.dm_exec_requests AS r ON r.session_id = c.session_id AND r.request_id = c.request_id
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = c.session_id
        LEFT   JOIN #prev_req AS p ON p.session_id = c.session_id AND p.request_id = c.request_id
                                  AND p.start_time = c.start_time
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        OUTER  APPLY sys.dm_exec_query_statistics_xml(c.session_id) AS px
        WHERE  c.lreads - ISNULL(p.lreads, 0) >= @churn_pages
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'
          AND  NOT EXISTS (SELECT 1 FROM #out AS x
                           WHERE x.session_id = c.session_id AND x.source = 'running')
        ORDER  BY c.lreads - ISNULL(p.lreads, 0) DESC;

        /* 2a-3. MEMORY GRANTS: sorts / hashes holding a big slice of memory (taken from the buffer pool) */
        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, query_hash, statement_txt, plan_xml, command, granted_mb)
        SELECT TOP (@top) 'mem-grant', g.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), 0, r.query_hash,
               SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                         ((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(t.text)
                                ELSE r.statement_end_offset END) - r.statement_start_offset) / 2 + 1),
               px.query_plan, r.command, g.granted_memory_kb / 1024
        FROM   sys.dm_exec_query_memory_grants AS g
        JOIN   sys.dm_exec_requests AS r ON r.session_id = g.session_id AND r.request_id = g.request_id
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = g.session_id
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        OUTER  APPLY sys.dm_exec_query_statistics_xml(g.session_id) AS px
        WHERE  g.granted_memory_kb >= @grant_kb AND g.session_id <> @@SPID
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'
        ORDER  BY g.granted_memory_kb DESC;

        /* 2a-4. QUERIES WAITING FOR A MEMORY GRANT (RESOURCE_SEMAPHORE): can not even start */
        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, command,
                               granted_mb, elapsed_sec)
        SELECT TOP (@top) 'grant-wait', g.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), 0, r.wait_type, r.query_hash,
               SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                         ((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(t.text)
                                ELSE r.statement_end_offset END) - r.statement_start_offset) / 2 + 1),
               r.command, g.requested_memory_kb / 1024, g.wait_time_ms / 1000
        FROM   sys.dm_exec_query_memory_grants AS g
        JOIN   sys.dm_exec_requests AS r ON r.session_id = g.session_id AND r.request_id = g.request_id
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = g.session_id
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        WHERE  g.granted_memory_kb IS NULL AND g.wait_time_ms >= 5000 AND g.session_id <> @@SPID
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'
        ORDER  BY g.wait_time_ms DESC;

        /* 2a-5. BIG OPERATIONS: DDL, DBCC, BACKUP ... do their reads on worker threads that SQL Server does not
                 credit to the session while it runs, so reads-based ranking cannot see them. Log them by name. */
        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, command, elapsed_sec)
        SELECT TOP (@top) 'operation', r.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), 0, r.wait_type, r.query_hash, LEFT(t.text, 4000), r.command,
               r.total_elapsed_time / 1000
        FROM   sys.dm_exec_requests AS r
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = r.session_id
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        WHERE  r.session_id > 50 AND r.session_id <> @@SPID AND ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'
          AND (r.command LIKE 'BACKUP%' OR r.command LIKE 'RESTORE%' OR r.command LIKE 'DBCC%'
            OR r.command LIKE 'ALTER INDEX%' OR r.command LIKE 'CREATE INDEX%' OR r.command LIKE 'UPDATE STATISTICS%'
            OR r.command LIKE 'SELECT INTO%' OR r.command LIKE 'BULK INSERT%' OR r.command LIKE 'INSERT BULK%'
            OR r.command LIKE 'ALTER TABLE%')
        ORDER  BY r.total_elapsed_time DESC;

        /* 2a-6. PARALLEL QUERIES: their reads are only credited when the statement ends, often after PLE has
                 already fallen. Log them while they run, so a drop still has a likely culprit. */
        IF @first = 0
        INSERT #out (source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml, command, elapsed_sec)
        SELECT TOP (@top) 'parallel', r.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), 0, r.wait_type, r.query_hash,
               SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                         ((CASE WHEN r.statement_end_offset = -1 THEN DATALENGTH(t.text)
                                ELSE r.statement_end_offset END) - r.statement_start_offset) / 2 + 1),
               px.query_plan, r.command, r.total_elapsed_time / 1000
        FROM   sys.dm_exec_requests AS r
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = r.session_id
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        OUTER  APPLY sys.dm_exec_query_statistics_xml(r.session_id) AS px
        WHERE  s.is_user_process = 1 AND r.session_id <> @@SPID AND r.dop > 1 AND r.total_elapsed_time >= 1000
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'
          AND  NOT EXISTS (SELECT 1 FROM #out AS x
                           WHERE x.session_id = r.session_id AND (x.delta_pages >= 1280 OR x.source <> 'running'))
        ORDER  BY r.total_elapsed_time DESC;

        TRUNCATE TABLE #prev_req;        INSERT #prev_req SELECT * FROM #cur_req;

        /* 2b. finished statements: physical reads delta from the plan cache */
        TRUNCATE TABLE #cur_qs;
        INSERT #cur_qs
        SELECT plan_handle, statement_start_offset, statement_end_offset, sql_handle,
               query_hash, total_physical_reads
        FROM   sys.dm_exec_query_stats
        WHERE  total_physical_reads > 0;

        IF @first = 0
        INSERT #out (source, database_name, delta_pages, query_hash, statement_txt, plan_xml)
        SELECT TOP (@top) 'completed',
               DB_NAME(TRY_CONVERT(int, pa.value)),
               c.phys - ISNULL(p.phys, 0), c.query_hash,
               SUBSTRING(t.text, c.stmt_start / 2 + 1,
                         ((CASE WHEN c.stmt_end = -1 THEN DATALENGTH(t.text)
                                ELSE c.stmt_end END) - c.stmt_start) / 2 + 1),
               qp.query_plan
        FROM   #cur_qs AS c
        LEFT   JOIN #prev_qs AS p ON p.plan_handle = c.plan_handle AND p.stmt_start = c.stmt_start
        OUTER  APPLY sys.dm_exec_sql_text(c.sql_handle) AS t
        OUTER  APPLY sys.dm_exec_query_plan(c.plan_handle) AS qp
        OUTER  APPLY (SELECT value FROM sys.dm_exec_plan_attributes(c.plan_handle)
                      WHERE attribute = 'dbid') AS pa
        WHERE  c.phys - ISNULL(p.phys, 0) > 0
          AND  ISNULL(t.text, N'') NOT LIKE N'%/*PleCollector*/%'        -- hide the collector's own statements
        ORDER  BY c.phys - ISNULL(p.phys, 0) DESC;

        TRUNCATE TABLE #prev_qs;
INSERT #prev_qs SELECT plan_handle, stmt_start, phys FROM #cur_qs;

SELECT * FROM #sample;
DROP TABLE #sample;
SELECT source, session_id, login_name, host_name, program_name, database_name, delta_pages, wait_type, query_hash,
       statement_txt, CAST(plan_xml AS nvarchar(max)) AS plan_xml, command, delta_logical, granted_mb, elapsed_sec
FROM   #out;

