/*==============================================================================
  PLE culprit finder: "PLE dropped - which query did it?"

  How it works
    Every @interval_sec the capture procedure
      1. stores PLE, buffer pool size and cumulative page reads / lazy writes
      2. stores the top @top consumers of PHYSICAL reads in that interval, from
         two sources:
           running   sys.dm_exec_requests.reads delta   (still executing)
           completed sys.dm_exec_query_stats.total_physical_reads delta
                     (statements that finished between two samples)
    Afterwards, section 3 joins every PLE drop to the suspects of that interval.

  Install in the DBA database. Run section 2 in its own window or from an
  Agent job. Overhead is low at 5 s intervals but this is still a sampler:
  it can miss a statement that starts AND finishes with no plan cache entry.
==============================================================================*/
USE DBA;
GO

/*------------------------------------------------------------------------------
  1. OBJECTS
------------------------------------------------------------------------------*/
IF OBJECT_ID('dbo.PleSample')  IS NULL
CREATE TABLE dbo.PleSample
(   sample_time     datetime2(0) NOT NULL PRIMARY KEY,
    ple_sec         bigint       NULL,
    buffer_pool_mb  bigint       NULL,
    page_reads_cum  bigint       NULL,   -- cumulative, use LAG for a rate
    lazy_writes_cum bigint       NULL );

IF OBJECT_ID('dbo.PleSuspect') IS NULL
CREATE TABLE dbo.PleSuspect
(   sample_time   datetime2(0) NOT NULL,
    source        varchar(10)  NOT NULL,       -- running | completed
    session_id    int          NULL,
    login_name    sysname      NULL,
    host_name     sysname      NULL,
    program_name  sysname      NULL,
    database_name sysname      NULL,
    delta_pages   bigint       NOT NULL,       -- physical pages read in interval
    delta_mb      AS (delta_pages * 8 / 1024), -- computed
    wait_type     nvarchar(60) NULL,
    query_hash    binary(8)    NULL,
    statement_txt nvarchar(max) NULL,
    INDEX IX_PleSuspect_time CLUSTERED (sample_time) );
GO
IF COL_LENGTH('dbo.PleSample','target_server_mb') IS NULL
    ALTER TABLE dbo.PleSample ADD
        total_server_mb  bigint NULL,   -- Memory Manager: Total Server Memory
        target_server_mb bigint NULL,   -- Memory Manager: Target Server Memory (follows max server memory)
        grants_mb        bigint NULL;   -- Memory Manager: Granted Workspace Memory (sorts/hashes)
GO
IF OBJECT_ID('dbo.PleAlert') IS NULL
CREATE TABLE dbo.PleAlert
(   alert_time     datetime2(0)  NOT NULL PRIMARY KEY,
    ple_sec        bigint        NOT NULL,
    threshold_sec  int           NOT NULL,
    low_for_sec    int           NOT NULL,   -- how long PLE had been below the threshold
    probable_login sysname       NULL,
    mb_read        bigint        NULL,       -- read by the top query during the low period
    reason         nvarchar(600) NULL,
    statement_txt  nvarchar(300) NULL,
    message        nvarchar(2000) NOT NULL );
GO
IF COL_LENGTH('dbo.PleSuspect','plan_xml') IS NULL
    ALTER TABLE dbo.PleSuspect ADD
        plan_xml          xml           NULL,   -- live plan (running) or cached plan (completed)
        reason            nvarchar(600) NULL,   -- why this query reads so much, derived from the plan
        plan_has_op_reads bit           NULL;   -- 1 = plan carries per-operator physical reads
GO
IF COL_LENGTH('dbo.PleSuspect','command') IS NULL
    ALTER TABLE dbo.PleSuspect ADD
        command       nvarchar(32) NULL,   -- BACKUP DATABASE, DBCC, ALTER INDEX, SELECT, ...
        delta_logical bigint       NULL,   -- pages touched in the interval (cache churn)
        granted_mb    bigint       NULL,   -- memory grant held (sorts / hashes)
        elapsed_sec   int          NULL;   -- how long the operation / grant wait has been going
GO

SET QUOTED_IDENTIFIER ON;   -- required by the XML methods used to classify plans
GO
CREATE OR ALTER PROCEDURE dbo.usp_PleCapture
    @minutes         int = 60,
    @interval_sec    int = 5,
    @top             int = 5,
    @low_ple_sec     int = NULL,   -- alert threshold; NULL = (pool GB / 4) * 300
    @low_for_sec     int = 60      -- PLE must stay below it this long before alerting
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @end   datetime2 = DATEADD(MINUTE, @minutes, SYSDATETIME()),
            @now   datetime2(0),
            @first bit = 1,
            @self  int = OBJECT_ID('dbo.usp_PleCapture'),
            @delay char(8) = CONVERT(char(8), DATEADD(SECOND, @interval_sec, 0), 108);

    DECLARE @churn_pages bigint, @grant_kb bigint, @ple bigint, @thr int, @low_since datetime2(0), @alerted bit = 0,
            @who sysname, @mb bigint, @reason nvarchar(600), @stmt nvarchar(300), @msg nvarchar(2000);
    SELECT  @thr = ISNULL(@low_ple_sec,
                    CAST(LEAST(CAST(c.value_in_use AS bigint), i.physical_memory_kb / 1024) / 1024.0 / 4 * 300 AS int))
    FROM    sys.configurations AS c CROSS JOIN sys.dm_os_sys_info AS i
    WHERE   c.name = 'max server memory (MB)';

    CREATE TABLE #prev_req (session_id int, request_id int, start_time datetime,
                            reads bigint, lreads bigint);
    CREATE TABLE #cur_req  (session_id int, request_id int, start_time datetime,
                            reads bigint, lreads bigint);
    CREATE TABLE #prev_qs  (plan_handle varbinary(64), stmt_start int, phys bigint,
                            PRIMARY KEY (plan_handle, stmt_start));
    CREATE TABLE #cur_qs   (plan_handle varbinary(64), stmt_start int, stmt_end int,
                            sql_handle varbinary(64), query_hash binary(8), phys bigint,
                            PRIMARY KEY (plan_handle, stmt_start));

    WHILE SYSDATETIME() < @end
    BEGIN
        SET @now = SYSDATETIME();

        /* 1. the counters */
        INSERT dbo.PleSample (sample_time, ple_sec, buffer_pool_mb, page_reads_cum, lazy_writes_cum,
                              total_server_mb, target_server_mb, grants_mb)
        SELECT @now,
               MAX(CASE WHEN counter_name = 'Page life expectancy' AND object_name LIKE '%Buffer Manager%' THEN cntr_value END),
               MAX(CASE WHEN counter_name = 'Database pages'       THEN cntr_value END) * 8 / 1024,
               MAX(CASE WHEN counter_name = 'Page reads/sec'       THEN cntr_value END),
               MAX(CASE WHEN counter_name = 'Lazy writes/sec'      THEN cntr_value END),
               MAX(CASE WHEN counter_name = 'Total Server Memory (KB)'      THEN cntr_value END) / 1024,
               MAX(CASE WHEN counter_name = 'Target Server Memory (KB)'     THEN cntr_value END) / 1024,
               MAX(CASE WHEN counter_name = 'Granted Workspace Memory (KB)' THEN cntr_value END) / 1024
        FROM   sys.dm_os_performance_counters
        WHERE  (object_name LIKE '%Buffer Manager%' OR object_name LIKE '%Memory Manager%')
          AND  counter_name IN ('Page life expectancy','Database pages','Page reads/sec','Lazy writes/sec',
                                'Total Server Memory (KB)','Target Server Memory (KB)','Granted Workspace Memory (KB)');

        /* thresholds scale with the pool: 5% of it, but never tiny */
        SELECT @churn_pages = CASE WHEN buffer_pool_mb * 128 / 20 > 20000 THEN buffer_pool_mb * 128 / 20 ELSE 20000 END,
               @grant_kb    = CASE WHEN target_server_mb * 1024 / 20 > 131072 THEN target_server_mb * 1024 / 20 ELSE 131072 END
        FROM   dbo.PleSample WHERE sample_time = @now;

        /* 2a. currently running requests: physical reads delta */
        TRUNCATE TABLE #cur_req;
        INSERT #cur_req
        SELECT session_id, request_id, start_time, MAX(reads), MAX(logical_reads)
        FROM   sys.dm_exec_requests
        WHERE  session_id > 50 AND session_id <> @@SPID AND status <> 'background' AND (reads > 0 OR logical_reads > 0)
        GROUP  BY session_id, request_id, start_time;

        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml,
                               command, delta_logical)
        SELECT TOP (@top) @now, 'running', r.session_id, s.login_name, s.host_name, s.program_name,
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
          AND  ISNULL(t.objectid, 0) <> @self             -- never list a capture session (ours or another one)
        ORDER  BY c.reads - ISNULL(p.reads, 0) DESC;

        /* 2a-2. CACHE CHURN: sessions that touch / create lots of pages without reading them from disk
                 (SELECT INTO, bulk loads, big UPDATEs on cached data, index builds on cached data) */
        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml,
                               command, delta_logical)
        SELECT TOP (@top) @now, 'cache-churn', r.session_id, s.login_name, s.host_name, s.program_name,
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
          AND  ISNULL(t.objectid, 0) <> @self
          AND  NOT EXISTS (SELECT 1 FROM dbo.PleSuspect AS x
                           WHERE x.sample_time = @now AND x.session_id = c.session_id AND x.source = 'running')
        ORDER  BY c.lreads - ISNULL(p.lreads, 0) DESC;

        /* 2a-3. MEMORY GRANTS: sorts / hashes holding a big slice of memory (taken from the buffer pool) */
        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, query_hash, statement_txt, plan_xml, command, granted_mb)
        SELECT TOP (@top) @now, 'mem-grant', g.session_id, s.login_name, s.host_name, s.program_name,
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
          AND  ISNULL(t.objectid, 0) <> @self
        ORDER  BY g.granted_memory_kb DESC;

        /* 2a-4. QUERIES WAITING FOR A MEMORY GRANT (RESOURCE_SEMAPHORE): can not even start */
        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, command,
                               granted_mb, elapsed_sec)
        SELECT TOP (@top) @now, 'grant-wait', g.session_id, s.login_name, s.host_name, s.program_name,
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
          AND  ISNULL(t.objectid, 0) <> @self
        ORDER  BY g.wait_time_ms DESC;

        /* 2a-5. BIG OPERATIONS: DDL, DBCC, BACKUP ... do their reads on worker threads that SQL Server does not
                 credit to the session while it runs, so reads-based ranking cannot see them. Log them by name. */
        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, command, elapsed_sec)
        SELECT TOP (@top) @now, 'operation', r.session_id, s.login_name, s.host_name, s.program_name,
               DB_NAME(r.database_id), 0, r.wait_type, r.query_hash, LEFT(t.text, 4000), r.command,
               r.total_elapsed_time / 1000
        FROM   sys.dm_exec_requests AS r
        JOIN   sys.dm_exec_sessions AS s ON s.session_id = r.session_id
        OUTER  APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
        WHERE  r.session_id > 50 AND r.session_id <> @@SPID AND ISNULL(t.objectid, 0) <> @self
          AND (r.command LIKE 'BACKUP%' OR r.command LIKE 'RESTORE%' OR r.command LIKE 'DBCC%'
            OR r.command LIKE 'ALTER INDEX%' OR r.command LIKE 'CREATE INDEX%' OR r.command LIKE 'UPDATE STATISTICS%'
            OR r.command LIKE 'SELECT INTO%' OR r.command LIKE 'BULK INSERT%' OR r.command LIKE 'INSERT BULK%'
            OR r.command LIKE 'ALTER TABLE%')
        ORDER  BY r.total_elapsed_time DESC;

        /* 2a-6. PARALLEL QUERIES: their reads are only credited when the statement ends, often after PLE has
                 already fallen. Log them while they run, so a drop still has a likely culprit. */
        IF @first = 0
        INSERT dbo.PleSuspect (sample_time, source, session_id, login_name, host_name, program_name,
                               database_name, delta_pages, wait_type, query_hash, statement_txt, plan_xml, command, elapsed_sec)
        SELECT TOP (@top) @now, 'parallel', r.session_id, s.login_name, s.host_name, s.program_name,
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
          AND  ISNULL(t.objectid, 0) <> @self
          AND  NOT EXISTS (SELECT 1 FROM dbo.PleSuspect AS x
                           WHERE x.sample_time = @now AND x.session_id = r.session_id AND (x.delta_pages >= 1280 OR x.source <> 'running'))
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
        INSERT dbo.PleSuspect (sample_time, source, database_name, delta_pages, query_hash, statement_txt, plan_xml)
        SELECT TOP (@top) @now, 'completed',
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
          AND  ISNULL(t.objectid, 0) <> @self        -- hide the capture's own statements
        ORDER  BY c.phys - ISNULL(p.phys, 0) DESC;

        /* 3. WHY: classify every new suspect from its plan */
        ;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
        UPDATE dbo.PleSuspect
        SET    plan_has_op_reads = plan_xml.exist('//RunTimeCountersPerThread[@ActualPhysicalReads > 0 or @ActualReadAheads > 0]'),
               reason = ISNULL(NULLIF(CONCAT_WS('; ',
                   CASE WHEN command LIKE 'BACKUP%'  THEN 'BACKUP: reads every page of the database (normally outside the buffer pool, so rarely the real PLE culprit)' END,
                   CASE WHEN command LIKE 'DBCC%'    THEN 'DBCC (CHECKDB / CHECKTABLE): reads every page to verify integrity; run off-hours or on a restored copy' END,
                   CASE WHEN command LIKE 'ALTER INDEX%' OR command LIKE 'CREATE INDEX%' OR command LIKE 'DROP INDEX%'
                        THEN 'INDEX REBUILD / CREATE: reads the whole index and writes a new copy; schedule off-hours, consider ONLINE, rebuild only what is fragmented' END,
                   CASE WHEN command LIKE 'UPDATE STATISTICS%' THEN 'UPDATE STATISTICS with a big sample: reads the whole table' END,
                   CASE WHEN command LIKE 'SELECT INTO%' OR command LIKE 'BULK INSERT%' OR command LIKE 'INSERT BULK%'
                        THEN 'BULK LOAD / SELECT INTO: creates millions of new pages that push cached pages out' END,
                   CASE WHEN source = 'grant-wait' THEN CONCAT('WAITING FOR A MEMORY GRANT: asked for ', granted_mb, ' MB (RESOURCE_SEMAPHORE). Memory is too small for this query: raise max server memory, cut its memory need (statistics, indexes) or lower concurrency') END,
                   CASE WHEN source = 'mem-grant' THEN CONCAT('MEMORY GRANT of ', granted_mb, ' MB: sorts / hashes take memory from the buffer pool; check row estimates, statistics and missing indexes') END,
                   CASE WHEN source = 'cache-churn' THEN CONCAT('CACHE CHURN: touched ', delta_logical * 8 / 1024, ' MB of pages in one interval (big UPDATE / load / index build on data that was already cached)') END,
                   CASE WHEN plan_xml.exist('//RelOp[@PhysicalOp="Clustered Index Scan" or @PhysicalOp="Index Scan" or @PhysicalOp="Table Scan"][not(*/Predicate)]') = 1
                         AND plan_xml.exist('//RelOp[@PhysicalOp="Filter"]') = 0
                        THEN 'FULL SCAN with no filter on '
                             + ISNULL(plan_xml.value('(//RelOp[@PhysicalOp="Clustered Index Scan" or @PhysicalOp="Index Scan" or @PhysicalOp="Table Scan"]/*/Object/@Table)[1]', 'nvarchar(128)'), '?')
                             + ' (reads the whole object; filter it, add TOP, or read less)' END,
                   CASE WHEN plan_xml.exist('//RelOp[@PhysicalOp="Clustered Index Scan" or @PhysicalOp="Index Scan" or @PhysicalOp="Table Scan"][*/Predicate]') = 1
                          OR plan_xml.exist('//RelOp[@PhysicalOp="Filter"]') = 1
                        THEN 'SCAN WITH FILTER on '
                             + ISNULL(plan_xml.value('(//RelOp[@PhysicalOp="Clustered Index Scan" or @PhysicalOp="Index Scan" or @PhysicalOp="Table Scan"]/*/Object/@Table)[1]', 'nvarchar(128)'), '?')
                             + ' (no usable index: whole object read, then filtered; add an index or narrow the search)' END,
                   CASE WHEN plan_xml.exist('//RelOp/IndexScan[@Lookup="1" or @Lookup="true"]') = 1
                        THEN 'KEY LOOKUPS (random page reads per row; consider a covering index)' END,
                   CASE WHEN plan_xml.exist('//MissingIndexes') = 1
                        THEN 'MISSING INDEX suggested by the optimizer' END,
                   CASE WHEN plan_xml.exist('//Warnings/PlanAffectingConvert') = 1
                        THEN 'IMPLICIT CONVERSION blocks an index seek' END,
                   CASE WHEN plan_xml.exist('//Warnings/SpillToTempDb') = 1
                        THEN 'SPILL to tempdb (memory grant too small)' END,
                   CASE WHEN plan_xml.exist('//QueryPlan[@DegreeOfParallelism > 1]') = 1
                        THEN 'PARALLEL plan (reads at full I/O speed)' END), ''),
                   CASE WHEN plan_xml IS NULL THEN 'No plan available (plan evicted or profiling off)'
                        ELSE 'No obvious plan-level cause (data simply larger than cache)' END)
        WHERE  sample_time = @now AND reason IS NULL;

        TRUNCATE TABLE #prev_qs;
        INSERT #prev_qs SELECT plan_handle, stmt_start, phys FROM #cur_qs;

        /* 4. ALERT when PLE stays below the threshold for @low_for_sec */
        SELECT @ple = ple_sec FROM dbo.PleSample WHERE sample_time = @now;
        IF @ple < @thr
        BEGIN
            IF @low_since IS NULL SET @low_since = @now;
            IF @alerted = 0 AND DATEDIFF(SECOND, @low_since, @now) >= @low_for_sec
            BEGIN
                SET @alerted = 1;                         -- one alert per low period
                SELECT @who = NULL, @mb = NULL, @reason = NULL, @stmt = NULL;
                SELECT TOP (1) @who = MAX(login_name), @mb = SUM(delta_mb), @reason = MAX(reason),
                               @stmt = MAX(LEFT(statement_txt, 300))
                FROM   dbo.PleSuspect
                WHERE  sample_time >= @low_since AND source = 'running'
                GROUP  BY query_hash ORDER BY SUM(delta_pages) DESC;
                IF @stmt IS NULL
                    SELECT TOP (1) @who = NULL, @mb = SUM(delta_mb), @reason = MAX(reason),
                                   @stmt = MAX(LEFT(statement_txt, 300))
                    FROM   dbo.PleSuspect
                    WHERE  sample_time >= @low_since AND source = 'completed'
                    GROUP  BY query_hash ORDER BY SUM(delta_pages) DESC;
                SET @msg = LEFT(CONCAT('PLE has stayed below ', @thr, ' s for ', DATEDIFF(SECOND, @low_since, @now),
                                ' s (now ', @ple, ' s). Probable cause: ', COALESCE(@who + ': ', ''),
                                COALESCE(@stmt, 'no query captured'), ' | Why: ', COALESCE(@reason, 'unknown')), 2000);
                INSERT dbo.PleAlert (alert_time, ple_sec, threshold_sec, low_for_sec, probable_login,
                                     mb_read, reason, statement_txt, message)
                VALUES (@now, @ple, @thr, DATEDIFF(SECOND, @low_since, @now), @who, @mb, @reason, @stmt, @msg);
                BEGIN TRY RAISERROR('%s', 10, 1, @msg) WITH LOG; END TRY BEGIN CATCH END CATCH;   -- SQL error log (error 50000)
            END;
        END
        ELSE
            SELECT @low_since = NULL, @alerted = 0;        -- recovered: re-arm

        SET @first = 0;
        WAITFOR DELAY @delay;
    END;
END;
GO

/*------------------------------------------------------------------------------
  1b. INCIDENT REPORT VIEW - one row per incident, written for a junior DBA.
      SELECT * FROM dbo.vw_PleIncidents ORDER BY when_it_happened DESC;
      Incident types
        PLE DROP                     PLE fell 25%+ and 5+ s; culprit = biggest reader / operation / grant
        HEAVY READ                   PLE did not fall, but one statement read 10%+ of the buffer pool
        POOL SHRANK                  memory target lowered (max server memory change, OS pressure): no query
        CACHE FLUSHED                buffer pool emptied (DBCC DROPCLEANBUFFERS, restart): no query
        BIG MEMORY GRANT             a sort/hash holds 5%+ of memory (taken from the buffer pool)
        WAITING FOR MEMORY GRANT     a query has waited 5+ s for memory and cannot even start
------------------------------------------------------------------------------*/
CREATE OR ALTER VIEW dbo.vw_PleIncidents
AS
WITH s AS
(   SELECT sample_time, ple_sec, buffer_pool_mb, target_server_mb,
           LAG(ple_sec)          OVER (ORDER BY sample_time)    AS prev_ple,
           LAG(buffer_pool_mb)   OVER (ORDER BY sample_time)    AS prev_pool,
           LAG(target_server_mb) OVER (ORDER BY sample_time)    AS prev_target,
           LAG(target_server_mb, 6) OVER (ORDER BY sample_time) AS prev_target6,
           page_reads_cum - LAG(page_reads_cum) OVER (ORDER BY sample_time) AS pages_read
    FROM   dbo.PleSample ),
drops AS
(   SELECT * FROM s
    WHERE  prev_ple IS NOT NULL AND ple_sec <= prev_ple * 0.75 AND prev_ple - ple_sec >= 5 ),
agg AS
(   SELECT sample_time, COUNT(DISTINCT session_id) AS sessions_reading, SUM(delta_mb) AS combined_mb
    FROM   dbo.PleSuspect WHERE source = 'running' AND delta_pages > 0 GROUP BY sample_time ),
cand AS
(   SELECT d.sample_time, d.prev_ple, d.ple_sec, d.buffer_pool_mb, d.pages_read,
           su.source, su.session_id, su.login_name, su.host_name, su.program_name, su.query_hash,
           su.delta_mb, su.reason, su.statement_txt, su.plan_xml, su.command,
           ROW_NUMBER() OVER (PARTITION BY d.sample_time
                              ORDER BY sc.score DESC, CASE su.source WHEN 'running' THEN 0 ELSE 1 END, su.elapsed_sec DESC) AS rn
    FROM   drops AS d
    LEFT   JOIN dbo.PleSuspect AS su ON su.sample_time = d.sample_time AND su.source <> 'grant-wait'
    CROSS  APPLY (SELECT CASE
                   WHEN su.source IS NULL          THEN NULL
                   WHEN su.source = 'operation'    THEN CASE WHEN su.command LIKE 'BACKUP%' THEN 0.1 ELSE 0.6 END * (d.pages_read * 8 / 1024)
                   WHEN su.source = 'mem-grant'    THEN su.granted_mb
                   WHEN su.source = 'cache-churn'  THEN su.delta_logical * 8 / 1024 * 0.5
                   WHEN su.source = 'parallel'    THEN 0.3 * (d.pages_read * 8 / 1024)   -- only if nothing read measurably more
                   ELSE su.delta_mb END AS score) AS sc ),
drop_incidents AS
(   SELECT c.*, a.sessions_reading, a.combined_mb FROM cand AS c
    LEFT JOIN agg AS a ON a.sample_time = c.sample_time WHERE c.rn = 1 ),
heavy AS
(   SELECT su.sample_time, ps.ple_sec, ps.buffer_pool_mb, su.query_hash, su.delta_mb,
           su.reason, su.statement_txt, su.plan_xml, who.session_id, who.login_name,
           who.host_name, who.program_name
    FROM   dbo.PleSuspect AS su
    JOIN   dbo.PleSample  AS ps ON ps.sample_time = su.sample_time
    OUTER  APPLY (SELECT TOP (1) r.session_id, r.login_name, r.host_name, r.program_name
                  FROM   dbo.PleSuspect AS r
                  WHERE  r.source = 'running' AND r.query_hash = su.query_hash
                    AND  r.sample_time <= su.sample_time
                  ORDER  BY r.sample_time DESC) AS who
    WHERE  su.source = 'completed'
      AND  su.delta_mb >= 0.10 * ps.buffer_pool_mb
      AND  NOT EXISTS (SELECT 1 FROM drop_incidents AS di WHERE di.query_hash = su.query_hash AND di.source <> 'parallel') ),
shrink AS
(   SELECT sample_time, prev_target, target_server_mb FROM s
    WHERE  prev_target IS NOT NULL AND target_server_mb <= prev_target * 0.9 AND prev_target - target_server_mb >= 128 ),
flush AS
(   SELECT sample_time, prev_pool, buffer_pool_mb, ple_sec FROM s
    WHERE  prev_pool >= 500 AND buffer_pool_mb <= prev_pool * 0.5
      AND  (prev_target6 IS NULL OR target_server_mb >= prev_target6 * 0.95)
      AND  NOT EXISTS (SELECT 1 FROM dbo.PleSuspect AS o       -- DBCC drops its hidden snapshot when it ends: not a flush
                       WHERE o.source = 'operation' AND o.command LIKE 'DBCC%'
                         AND o.sample_time BETWEEN DATEADD(SECOND, -20, s.sample_time) AND s.sample_time) ),
grants AS
(   SELECT MIN(sample_time) AS sample_time, session_id, MAX(login_name) AS login_name, MAX(host_name) AS host_name,
           MAX(program_name) AS program_name, MAX(granted_mb) AS granted_mb, COUNT(*) AS samples,
           MAX(reason) AS reason, MAX(statement_txt) AS statement_txt
    FROM   dbo.PleSuspect WHERE source = 'mem-grant' GROUP BY session_id, query_hash ),
gwait AS
(   SELECT MIN(sample_time) AS sample_time, session_id, MAX(login_name) AS login_name, MAX(host_name) AS host_name,
           MAX(program_name) AS program_name, MAX(granted_mb) AS requested_mb, MAX(elapsed_sec) AS waited_sec,
           MAX(reason) AS reason, MAX(statement_txt) AS statement_txt
    FROM   dbo.PleSuspect WHERE source = 'grant-wait' GROUP BY session_id, query_hash )
SELECT  x.sample_time AS when_it_happened, x.incident_type, x.what_happened,
        x.mb_read_from_disk_in_interval, x.probable_culprit, x.pct_of_all_reads,
        x.pct_of_buffer_pool, x.why_it_read_so_much,
        CASE
            WHEN x.why_it_read_so_much LIKE 'WAITING FOR A MEMORY GRANT%' THEN 'It will wait forever. Check max server memory and the query''s row estimates; kill or reschedule it.'
            WHEN x.why_it_read_so_much LIKE 'MEMORY GRANT of%'            THEN 'Update statistics or add the missing index so the sort / hash needs less memory; look for a bad row estimate.'
            WHEN x.why_it_read_so_much LIKE 'POOL SHRANK%'                THEN 'Find who changed max server memory (error log, sp_configure) or whether the OS took memory back.'
            WHEN x.why_it_read_so_much LIKE 'CACHE FLUSHED%'              THEN 'Find who ran DBCC DROPCLEANBUFFERS or restarted the instance. Expect heavy reads until the cache is warm.'
            WHEN x.why_it_read_so_much LIKE 'BACKUP%'                     THEN 'Usually harmless for PLE: look for another cause. Keep backups off-hours.'
            WHEN x.why_it_read_so_much LIKE 'DBCC%'                       THEN 'Run CHECKDB off-hours or on a restored copy; WITH PHYSICAL_ONLY is a lighter check.'
            WHEN x.why_it_read_so_much LIKE 'INDEX REBUILD%'              THEN 'Rebuild only fragmented indexes, off-hours; consider REORGANIZE or ONLINE.'
            WHEN x.why_it_read_so_much LIKE 'UPDATE STATISTICS%'          THEN 'Use a sampled update instead of FULLSCAN on big tables.'
            WHEN x.why_it_read_so_much LIKE 'BULK LOAD%'                  THEN 'Load in batches or off-hours; consider minimal logging.'
            WHEN x.why_it_read_so_much LIKE 'CACHE CHURN%'                THEN 'Batch the big UPDATE / DELETE (10-50k rows at a time) or run it off-hours.'
            WHEN x.why_it_read_so_much LIKE 'No query read much%'         THEN 'Look at POOL SHRANK / CACHE FLUSHED incidents around this time.'
            WHEN x.why_it_read_so_much LIKE '%IMPLICIT CONVERSION%'       THEN 'Make the parameter / column data types match so an index seek is possible.'
            WHEN x.why_it_read_so_much LIKE '%SPILL%'                     THEN 'Update statistics and check the memory grant; the sort or hash needs more memory.'
            WHEN x.why_it_read_so_much LIKE '%KEY LOOKUPS%'               THEN 'Make the index covering: INCLUDE the columns the query fetches via the lookup.'
            WHEN x.why_it_read_so_much LIKE '%SCAN WITH FILTER%'          THEN 'Add an index on the filtered column(s), or avoid a leading wildcard such as LIKE ''%text%''.'
            WHEN x.why_it_read_so_much LIKE '%MISSING INDEX%'             THEN 'Review the missing-index suggestion in the plan; do not create it blindly.'
            WHEN x.why_it_read_so_much LIKE '%FULL SCAN%'                 THEN 'Ask if all rows are needed: add a WHERE / TOP, run it off-hours, or use a summary table.'
            ELSE 'Open the plan and look at the operator with the most rows.' END AS what_to_do_first,
        x.concurrency_note, x.query_text, x.execution_plan
FROM
(   SELECT sample_time, 'PLE DROP' AS incident_type,
           CONCAT('PLE fell from ', prev_ple, ' s to ', ple_sec, ' s') AS what_happened,
           pages_read * 8 / 1024 AS mb_read_from_disk_in_interval,
           CASE WHEN source IS NULL THEN 'no query found'
                ELSE CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', COALESCE(CAST(session_id AS varchar(10)), '?'), ')') END AS probable_culprit,
           CAST(CASE WHEN source <> 'parallel' THEN delta_mb END * 100.0 / NULLIF(pages_read * 8 / 1024, 0) AS decimal(5,0)) AS pct_of_all_reads,
           CAST(CASE WHEN source <> 'parallel' THEN delta_mb END * 100.0 / NULLIF(buffer_pool_mb, 0) AS decimal(7,1)) AS pct_of_buffer_pool,
           COALESCE(reason, 'No query read much in this interval (memory was taken away, not read)') AS why_it_read_so_much,
           CASE WHEN source = 'parallel'
                THEN 'Likely, not proven: this parallel query was running when PLE fell. SQL Server reports its reads only when it ends.'
                WHEN sessions_reading >= 3
                THEN CONCAT(sessions_reading, ' sessions read ', combined_mb, ' MB together; the top one is only ',
                            CAST(delta_mb * 100.0 / NULLIF(combined_mb, 0) AS int), '% of it: fix the pattern, not one query')
                END AS concurrency_note,
           statement_txt AS query_text, plan_xml AS execution_plan
    FROM   drop_incidents
    UNION ALL
    SELECT sample_time, 'HEAVY READ (PLE did not fall)',
           CONCAT('PLE stayed at ', ple_sec, ' s, but one statement read ', delta_mb, ' MB'),
           delta_mb,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', COALESCE(CAST(session_id AS varchar(10)), '?'), ')'),
           NULL, CAST(delta_mb * 100.0 / NULLIF(buffer_pool_mb, 0) AS decimal(7,1)),
           reason, NULL, statement_txt, plan_xml
    FROM   heavy
    UNION ALL
    SELECT sample_time, 'POOL SHRANK (no query)',
           CONCAT('Memory target fell from ', prev_target, ' MB to ', target_server_mb, ' MB'),
           NULL, 'not a query: max server memory was lowered or the OS took memory back', NULL, NULL,
           'POOL SHRANK: SQL Server was told to use less memory, so cached pages were thrown out at once', NULL, NULL, NULL
    FROM   shrink
    UNION ALL
    SELECT sample_time, 'CACHE FLUSHED (no query)',
           CONCAT('Buffer pool fell from ', prev_pool, ' MB to ', buffer_pool_mb, ' MB in one step (PLE shows ', ple_sec, ' s)'),
           NULL, 'not a query: DBCC DROPCLEANBUFFERS, a restart or a failover', NULL, NULL,
           'CACHE FLUSHED: the whole cache was emptied; the next queries must read from disk', NULL, NULL, NULL
    FROM   flush
    UNION ALL
    SELECT sample_time, 'BIG MEMORY GRANT',
           CONCAT('A query held ', granted_mb, ' MB of memory for about ', samples, ' samples'),
           NULL,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', session_id, ')'),
           NULL, NULL, reason, NULL, statement_txt, NULL
    FROM   grants
    UNION ALL
    SELECT sample_time, 'WAITING FOR MEMORY GRANT',
           CONCAT('A query asked for ', requested_mb, ' MB and waited ', waited_sec, ' s without starting'),
           NULL,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', session_id, ')'),
           NULL, NULL, reason, NULL, statement_txt, NULL
    FROM   gwait ) AS x;
GO

/*------------------------------------------------------------------------------
  2. RUN IT (own window, or an Agent job). 60 minutes, sample every 5 s.
------------------------------------------------------------------------------*/
-- EXEC DBA.dbo.usp_PleCapture @minutes = 60, @interval_sec = 5, @top = 5;
-- Alerts are always stored in dbo.PleAlert and written to the SQL Server error log (error 50000).
-- SELECT * FROM dbo.PleAlert ORDER BY alert_time DESC;

/*------------------------------------------------------------------------------
  3. WHO DID IT?  Every PLE drop (>= 25% and >= 60 s, tune to taste) with its
     top 3 suspects in that interval, biggest reader first.
------------------------------------------------------------------------------*/
;WITH s AS
(   SELECT sample_time, ple_sec, buffer_pool_mb,
           LAG(ple_sec)        OVER (ORDER BY sample_time) AS prev_ple,
           page_reads_cum - LAG(page_reads_cum) OVER (ORDER BY sample_time) AS pages_read_in_interval
    FROM   dbo.PleSample ),
drops AS
(   SELECT *, prev_ple - ple_sec AS ple_drop
    FROM   s
    WHERE  prev_ple IS NOT NULL
      AND  ple_sec <= prev_ple * 0.75
      AND  prev_ple - ple_sec >= 60 )
SELECT  d.sample_time, d.prev_ple, d.ple_sec, d.ple_drop,
        d.pages_read_in_interval * 8 / 1024 AS mb_read_in_interval,
        x.source, x.session_id, x.login_name, x.host_name, x.program_name,
        x.database_name, x.delta_mb,
        CAST(x.delta_mb * 100.0 / NULLIF(d.buffer_pool_mb, 0) AS decimal(9,1)) AS pct_of_pool,
        x.reason, x.plan_has_op_reads, x.wait_type,
        CONVERT(varchar(18), x.query_hash, 1) AS query_hash,
        LEFT(x.statement_txt, 400) AS statement_txt,
        x.plan_xml          -- click it in SSMS to open the plan
FROM    drops AS d
CROSS   APPLY (SELECT TOP (3) * FROM dbo.PleSuspect AS su
               WHERE su.sample_time = d.sample_time
               ORDER BY su.delta_pages DESC) AS x
ORDER   BY d.sample_time DESC, x.delta_mb DESC;

/*------------------------------------------------------------------------------
  4. REPEAT OFFENDERS: which query shapes consume the most cache over time
------------------------------------------------------------------------------*/
SELECT TOP (20)
        CONVERT(varchar(18), query_hash, 1)  AS query_hash,
        COUNT(*)                             AS intervals_seen,
        SUM(delta_mb)                        AS total_mb_read,
        MAX(delta_mb)                        AS worst_interval_mb,
        MAX(LEFT(statement_txt, 300))        AS sample_statement
FROM    dbo.PleSuspect
WHERE   query_hash IS NOT NULL
GROUP   BY query_hash
ORDER   BY total_mb_read DESC;

/*------------------------------------------------------------------------------
  5. OPTIONAL - exact attribution with Extended Events (no sampling gaps).
     Logs every statement that reads > 10 000 pages (~80 MB) physically.
------------------------------------------------------------------------------*/
/*
CREATE EVENT SESSION ple_big_readers ON SERVER
ADD EVENT sqlserver.sql_statement_completed
(   ACTION (sqlserver.session_id, sqlserver.client_app_name, sqlserver.client_hostname,
            sqlserver.database_name, sqlserver.query_hash, sqlserver.sql_text)
    WHERE  physical_reads > 10000 )
ADD TARGET package0.event_file (SET filename = N'ple_big_readers', max_file_size = 50)
WITH (MAX_DISPATCH_LATENCY = 5 SECONDS);
ALTER EVENT SESSION ple_big_readers ON SERVER STATE = START;
*/

/*------------------------------------------------------------------------------
  6. CLEANUP
------------------------------------------------------------------------------*/
-- DROP PROCEDURE dbo.usp_PleCapture; DROP TABLE dbo.PleSuspect; DROP TABLE dbo.PleSample;
