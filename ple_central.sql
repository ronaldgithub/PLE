/*==============================================================================
  Central PLE capture: one DBA database (on sql1) for several servers.
  ple_collector.ps1 reads the servers and fills these tables.
  Classification and view are copies of those in ple_culprit.sql: change both.
  Run with sqlcmd -I.
==============================================================================*/
IF DB_ID('DBA') IS NULL CREATE DATABASE DBA;
GO
USE DBA;
GO
SET QUOTED_IDENTIFIER ON;
GO
IF OBJECT_ID('dbo.PleSample') IS NOT NULL AND COL_LENGTH('dbo.PleSample','server_name') IS NULL
    THROW 50001, 'DBA already holds the single-server PLE tables; drop them or use another database.', 1;
GO
IF OBJECT_ID('dbo.PleSample') IS NULL
CREATE TABLE dbo.PleSample
(   server_name      sysname      NOT NULL,
    sample_time      datetime2(0) NOT NULL,     -- clock of the collecting server
    ple_sec          bigint       NULL,
    buffer_pool_mb   bigint       NULL,
    page_reads_cum   bigint       NULL,
    lazy_writes_cum  bigint       NULL,
    total_server_mb  bigint       NULL,
    target_server_mb bigint       NULL,
    grants_mb        bigint       NULL,
    PRIMARY KEY (server_name, sample_time) );
IF OBJECT_ID('dbo.PleSuspect') IS NULL
CREATE TABLE dbo.PleSuspect
(   server_name   sysname      NOT NULL,
    sample_time   datetime2(0) NOT NULL,
    source        varchar(11)  NOT NULL,
    session_id    int          NULL,
    login_name    sysname      NULL,
    host_name     sysname      NULL,
    program_name  sysname      NULL,
    database_name sysname      NULL,
    delta_pages   bigint       NOT NULL,
    delta_mb      AS (delta_pages * 8 / 1024),
    wait_type     nvarchar(60) NULL,
    query_hash    binary(8)    NULL,
    statement_txt nvarchar(max) NULL,
    plan_xml      xml           NULL,
    reason        nvarchar(600) NULL,
    plan_has_op_reads bit       NULL,
    command       nvarchar(32)  NULL,
    delta_logical bigint        NULL,
    granted_mb    bigint        NULL,
    elapsed_sec   int           NULL,
    INDEX IX_PleSuspect CLUSTERED (server_name, sample_time) );
IF OBJECT_ID('dbo.PleAlert') IS NULL
CREATE TABLE dbo.PleAlert
(   server_name    sysname       NOT NULL,
    alert_time     datetime2(0)  NOT NULL,
    ple_sec        bigint        NOT NULL,
    threshold_sec  int           NOT NULL,
    low_for_sec    int           NOT NULL,
    probable_login sysname       NULL,
    mb_read        bigint        NULL,
    reason         nvarchar(600) NULL,
    statement_txt  nvarchar(300) NULL,
    message        nvarchar(2000) NOT NULL,
    PRIMARY KEY (server_name, alert_time) );
IF OBJECT_ID('dbo.PleServerState') IS NULL
CREATE TABLE dbo.PleServerState
(   server_name sysname      NOT NULL PRIMARY KEY,
    low_since   datetime2(0) NULL,
    alerted     bit          NOT NULL DEFAULT 0 );
IF COL_LENGTH('dbo.PleServerState','threshold_sec') IS NULL
    ALTER TABLE dbo.PleServerState ADD threshold_sec int NULL;   -- current alert floor, for the report
IF COL_LENGTH('dbo.PleServerState','last_ok') IS NULL
    ALTER TABLE dbo.PleServerState ADD
        last_ok       datetime2(0)   NULL,   -- last successful read
        last_error    nvarchar(1000) NULL,   -- set while the server cannot be read
        last_error_at datetime2(0)   NULL;
GO
/* classify the new suspects of one sample and raise the sustained-low alert */
CREATE OR ALTER PROCEDURE dbo.usp_PleProcess
    @server sysname, @now datetime2(0), @thr int, @low_for_sec int = 60
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ple bigint, @low_since datetime2(0), @alerted bit, @who sysname, @mb bigint,
            @reason nvarchar(600), @stmt nvarchar(300), @msg nvarchar(2000);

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
        WHERE  server_name = @server AND sample_time = @now AND reason IS NULL;

    IF NOT EXISTS (SELECT 1 FROM dbo.PleServerState WHERE server_name = @server)
        INSERT dbo.PleServerState (server_name) VALUES (@server);
    SELECT @low_since = low_since, @alerted = alerted FROM dbo.PleServerState WHERE server_name = @server;
    SELECT @ple = ple_sec FROM dbo.PleSample WHERE server_name = @server AND sample_time = @now;

    IF @ple < @thr
    BEGIN
        IF @low_since IS NULL SET @low_since = @now;
        IF @alerted = 0 AND DATEDIFF(SECOND, @low_since, @now) >= @low_for_sec
        BEGIN
            SET @alerted = 1;
            SELECT TOP (1) @who = MAX(login_name), @mb = SUM(delta_mb), @reason = MAX(reason),
                           @stmt = MAX(LEFT(statement_txt, 300))
            FROM   dbo.PleSuspect
            WHERE  server_name = @server AND sample_time >= @low_since AND source = 'running'
            GROUP  BY query_hash ORDER BY SUM(delta_pages) DESC;
            IF @stmt IS NULL
                SELECT TOP (1) @mb = SUM(delta_mb), @reason = MAX(reason), @stmt = MAX(LEFT(statement_txt, 300))
                FROM   dbo.PleSuspect
                WHERE  server_name = @server AND sample_time >= @low_since AND source = 'completed'
                GROUP  BY query_hash ORDER BY SUM(delta_pages) DESC;
            SET @msg = LEFT(CONCAT(@server, ': PLE has stayed below ', @thr, ' s for ', DATEDIFF(SECOND, @low_since, @now),
                            ' s (now ', @ple, ' s). Probable cause: ', COALESCE(@who + ': ', ''),
                            COALESCE(@stmt, 'no query captured'), ' | Why: ', COALESCE(@reason, 'unknown')), 2000);
            INSERT dbo.PleAlert (server_name, alert_time, ple_sec, threshold_sec, low_for_sec, probable_login,
                                 mb_read, reason, statement_txt, message)
            VALUES (@server, @now, @ple, @thr, DATEDIFF(SECOND, @low_since, @now), @who, @mb, @reason, @stmt, @msg);
            BEGIN TRY RAISERROR('%s', 10, 1, @msg) WITH LOG; END TRY BEGIN CATCH END CATCH;
        END;
    END
    ELSE
        SELECT @low_since = NULL, @alerted = 0;

    UPDATE dbo.PleServerState SET threshold_sec = @thr, low_since = @low_since, alerted = @alerted, last_ok = @now, last_error = NULL, last_error_at = NULL WHERE server_name = @server;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_PlePurge @keep_days int = 14
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @old datetime2(0) = DATEADD(DAY, -@keep_days, SYSDATETIME());
    DELETE dbo.PleSuspect WHERE sample_time < @old;
    DELETE dbo.PleSample  WHERE sample_time < @old;
END;
GO
CREATE OR ALTER VIEW dbo.vw_PleIncidents
AS
WITH s AS
(   SELECT server_name, sample_time, ple_sec, buffer_pool_mb, target_server_mb,
           LAG(ple_sec)          OVER (PARTITION BY server_name ORDER BY sample_time)    AS prev_ple,
           LAG(buffer_pool_mb)   OVER (PARTITION BY server_name ORDER BY sample_time)    AS prev_pool,
           LAG(target_server_mb) OVER (PARTITION BY server_name ORDER BY sample_time)    AS prev_target,
           LAG(target_server_mb, 6) OVER (PARTITION BY server_name ORDER BY sample_time) AS prev_target6,
           page_reads_cum - LAG(page_reads_cum) OVER (PARTITION BY server_name ORDER BY sample_time) AS pages_read
    FROM   dbo.PleSample ),
drops AS
(   SELECT * FROM s
    WHERE  prev_ple IS NOT NULL AND ple_sec <= prev_ple * 0.75 AND prev_ple - ple_sec >= 5 ),
agg AS
(   SELECT server_name, sample_time, COUNT(DISTINCT session_id) AS sessions_reading, SUM(delta_mb) AS combined_mb
    FROM   dbo.PleSuspect WHERE source = 'running' AND delta_pages > 0 GROUP BY server_name, sample_time ),
cand AS
(   SELECT d.server_name, d.sample_time, d.prev_ple, d.ple_sec, d.buffer_pool_mb, d.pages_read,
           su.source, su.session_id, su.login_name, su.host_name, su.program_name, su.query_hash,
           su.delta_mb, su.reason, su.statement_txt, su.plan_xml, su.command,
           ROW_NUMBER() OVER (PARTITION BY d.server_name, d.sample_time
                              ORDER BY sc.score DESC, CASE su.source WHEN 'running' THEN 0 ELSE 1 END, su.elapsed_sec DESC) AS rn
    FROM   drops AS d
    LEFT   JOIN dbo.PleSuspect AS su ON su.server_name = d.server_name AND su.sample_time = d.sample_time AND su.source <> 'grant-wait'
    CROSS  APPLY (SELECT CASE
                   WHEN su.source IS NULL          THEN NULL
                   WHEN su.source = 'operation'    THEN CASE WHEN su.command LIKE 'BACKUP%' THEN 0.1 ELSE 0.6 END * (d.pages_read * 8 / 1024)
                   WHEN su.source = 'mem-grant'    THEN su.granted_mb
                   WHEN su.source = 'cache-churn'  THEN su.delta_logical * 8 / 1024 * 0.5
                   WHEN su.source = 'parallel'    THEN 0.3 * (d.pages_read * 8 / 1024)   -- only if nothing read measurably more
                   ELSE su.delta_mb END AS score) AS sc ),
drop_incidents AS
(   SELECT c.*, a.sessions_reading, a.combined_mb FROM cand AS c
    LEFT JOIN agg AS a ON a.server_name = c.server_name AND a.sample_time = c.sample_time WHERE c.rn = 1 ),
heavy AS
(   SELECT su.server_name, su.sample_time, ps.ple_sec, ps.buffer_pool_mb, su.query_hash, su.delta_mb,
           su.reason, su.statement_txt, su.plan_xml, who.session_id, who.login_name,
           who.host_name, who.program_name
    FROM   dbo.PleSuspect AS su
    JOIN   dbo.PleSample  AS ps ON ps.server_name = su.server_name AND ps.sample_time = su.sample_time
    OUTER  APPLY (SELECT TOP (1) r.session_id, r.login_name, r.host_name, r.program_name
                  FROM   dbo.PleSuspect AS r
                  WHERE  r.server_name = su.server_name AND r.source = 'running' AND r.query_hash = su.query_hash
                    AND  r.sample_time <= su.sample_time
                  ORDER  BY r.sample_time DESC) AS who
    WHERE  su.source = 'completed'
      AND  su.delta_mb >= 0.10 * ps.buffer_pool_mb
      AND  NOT EXISTS (SELECT 1 FROM drop_incidents AS di WHERE di.server_name = su.server_name AND di.query_hash = su.query_hash AND di.source <> 'parallel') ),
shrink AS
(   SELECT server_name, sample_time, prev_target, target_server_mb FROM s
    WHERE  prev_target IS NOT NULL AND target_server_mb <= prev_target * 0.9 AND prev_target - target_server_mb >= 128 ),
flush AS
(   SELECT server_name, sample_time, prev_pool, buffer_pool_mb, ple_sec FROM s
    WHERE  prev_pool >= 500 AND buffer_pool_mb <= prev_pool * 0.5
      AND  (prev_target6 IS NULL OR target_server_mb >= prev_target6 * 0.95)
      AND  NOT EXISTS (SELECT 1 FROM dbo.PleSuspect AS o       -- DBCC drops its hidden snapshot when it ends: not a flush
                       WHERE o.server_name = s.server_name AND o.source = 'operation' AND o.command LIKE 'DBCC%'
                         AND o.sample_time BETWEEN DATEADD(SECOND, -20, s.sample_time) AND s.sample_time) ),
grants AS
(   SELECT server_name, MIN(sample_time) AS sample_time, session_id, MAX(login_name) AS login_name, MAX(host_name) AS host_name,
           MAX(program_name) AS program_name, MAX(granted_mb) AS granted_mb, COUNT(*) AS samples,
           MAX(reason) AS reason, MAX(statement_txt) AS statement_txt
    FROM   dbo.PleSuspect WHERE source = 'mem-grant' GROUP BY server_name, session_id, query_hash ),
gwait AS
(   SELECT server_name, MIN(sample_time) AS sample_time, session_id, MAX(login_name) AS login_name, MAX(host_name) AS host_name,
           MAX(program_name) AS program_name, MAX(granted_mb) AS requested_mb, MAX(elapsed_sec) AS waited_sec,
           MAX(reason) AS reason, MAX(statement_txt) AS statement_txt
    FROM   dbo.PleSuspect WHERE source = 'grant-wait' GROUP BY server_name, session_id, query_hash )
SELECT  x.server_name, x.sample_time AS when_it_happened, x.incident_type, x.what_happened,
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
(   SELECT server_name, sample_time, 'PLE DROP' AS incident_type,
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
    SELECT server_name, sample_time, 'HEAVY READ (PLE did not fall)',
           CONCAT('PLE stayed at ', ple_sec, ' s, but one statement read ', delta_mb, ' MB'),
           delta_mb,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', COALESCE(CAST(session_id AS varchar(10)), '?'), ')'),
           NULL, CAST(delta_mb * 100.0 / NULLIF(buffer_pool_mb, 0) AS decimal(7,1)),
           reason, NULL, statement_txt, plan_xml
    FROM   heavy
    UNION ALL
    SELECT server_name, sample_time, 'POOL SHRANK (no query)',
           CONCAT('Memory target fell from ', prev_target, ' MB to ', target_server_mb, ' MB'),
           NULL, 'not a query: max server memory was lowered or the OS took memory back', NULL, NULL,
           'POOL SHRANK: SQL Server was told to use less memory, so cached pages were thrown out at once', NULL, NULL, NULL
    FROM   shrink
    UNION ALL
    SELECT server_name, sample_time, 'CACHE FLUSHED (no query)',
           CONCAT('Buffer pool fell from ', prev_pool, ' MB to ', buffer_pool_mb, ' MB in one step (PLE shows ', ple_sec, ' s)'),
           NULL, 'not a query: DBCC DROPCLEANBUFFERS, a restart or a failover', NULL, NULL,
           'CACHE FLUSHED: the whole cache was emptied; the next queries must read from disk', NULL, NULL, NULL
    FROM   flush
    UNION ALL
    SELECT server_name, sample_time, 'BIG MEMORY GRANT',
           CONCAT('A query held ', granted_mb, ' MB of memory for about ', samples, ' samples'),
           NULL,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', session_id, ')'),
           NULL, NULL, reason, NULL, statement_txt, NULL
    FROM   grants
    UNION ALL
    SELECT server_name, sample_time, 'WAITING FOR MEMORY GRANT',
           CONCAT('A query asked for ', requested_mb, ' MB and waited ', waited_sec, ' s without starting'),
           NULL,
           CONCAT(COALESCE(login_name, 'unknown login'), ' from ', COALESCE(host_name, '?'),
                  ' (', COALESCE(program_name, '?'), ', session ', session_id, ')'),
           NULL, NULL, reason, NULL, statement_txt, NULL
    FROM   gwait ) AS x;
GO


