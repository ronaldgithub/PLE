/*==============================================================================
  Page Life Expectancy (PLE) demo against StackOverflow2013
  Run each numbered block separately in SSMS (Ctrl+Alt+T / grid is fine).
  Use a TEST instance only: block 0 changes max server memory and drops clean
  buffers.
==============================================================================*/

/*------------------------------------------------------------------------------
  0. SETUP - shrink the buffer pool so 110 GB of data can actually pressure it
     (your instance currently has max server memory = 102400 MB)
------------------------------------------------------------------------------*/
EXEC sys.sp_configure 'show advanced options', 1;  RECONFIGURE;
EXEC sys.sp_configure 'max server memory (MB)', 4096;  RECONFIGURE;
-- restore later:  EXEC sys.sp_configure 'max server memory (MB)', 102400; RECONFIGURE;

USE StackOverflow2013;
GO
CHECKPOINT;
DBCC DROPCLEANBUFFERS;     -- start from a cold cache
GO

/*------------------------------------------------------------------------------
  1. MONITOR - run this in a SECOND query window while the tests run
     Samples once a second, shows PLE, buffer pool size and read activity.
------------------------------------------------------------------------------*/
SET NOCOUNT ON;
DECLARE @i int = 0;
WHILE @i < 120   -- 2 minutes; raise as needed
BEGIN
    SELECT  SYSDATETIME()                                   AS sample_time,
            MAX(CASE WHEN counter_name = 'Page life expectancy' AND object_name LIKE '%Buffer Manager%'
                     THEN cntr_value END)                   AS ple_sec,
            MAX(CASE WHEN counter_name = 'Database pages' AND object_name LIKE '%Buffer Manager%'
                     THEN cntr_value END) * 8 / 1024        AS buffer_pool_mb,
            MAX(CASE WHEN counter_name = 'Page reads/sec'   THEN cntr_value END) AS page_reads_cum,
            MAX(CASE WHEN counter_name = 'Lazy writes/sec'  THEN cntr_value END) AS lazy_writes_cum,
            MAX(CASE WHEN counter_name = 'Free list stalls/sec' THEN cntr_value END) AS free_stalls_cum
    FROM    sys.dm_os_performance_counters
    WHERE   object_name LIKE '%Buffer Manager%'
      AND   counter_name IN ('Page life expectancy','Database pages','Page reads/sec',
                             'Lazy writes/sec','Free list stalls/sec');
    SET @i += 1;
    WAITFOR DELAY '00:00:01';
END;
-- NOTE: the "/sec" counters are cumulative; subtract two samples to get a rate.

/*------------------------------------------------------------------------------
  2. WHAT IS IN THE BUFFER POOL RIGHT NOW (who owns the cache)
------------------------------------------------------------------------------*/
SELECT  DB_NAME(database_id)                    AS db,
        COUNT_BIG(*) * 8 / 1024                 AS cached_mb,
        SUM(CASE WHEN is_modified = 1 THEN 1 ELSE 0 END) * 8 / 1024 AS dirty_mb,
        AVG(CAST(read_microsec AS bigint))      AS avg_read_us
FROM    sys.dm_os_buffer_descriptors
GROUP BY database_id
ORDER BY cached_mb DESC;

/*------------------------------------------------------------------------------
  TEST A - "The big scan": one query reads a table far larger than the cache.
           Expected: pool fills, then PLE collapses to a few seconds/minutes
           and stays low while the scan runs. Page reads/sec jumps.
           CHECKSUM_AGG over all columns forces the LOB (Body) pages in too.
------------------------------------------------------------------------------*/
USE StackOverflow2013;
SELECT COUNT_BIG(*) AS rows_, CHECKSUM_AGG(BINARY_CHECKSUM(*)) AS chk
FROM   dbo.Posts WITH (INDEX = 1);          -- clustered index scan, ~17M rows

/*------------------------------------------------------------------------------
  TEST B - "Same scan twice, when it FITS": pick a table smaller than the pool.
           Run it twice: first run = physical reads, second = 0 reads, PLE
           keeps growing. Shows PLE is about data that must be re-fetched.
------------------------------------------------------------------------------*/
SET STATISTICS IO ON;
SELECT COUNT_BIG(*), MAX(Reputation) FROM dbo.Users;     -- run twice, compare
SET STATISTICS IO OFF;

/*------------------------------------------------------------------------------
  TEST C - "Many tables, one after the other" (what a nightly report looks like)
------------------------------------------------------------------------------*/
SELECT COUNT_BIG(*) AS c, SUM(CAST(BountyAmount AS bigint)) AS s FROM dbo.Votes;
SELECT COUNT_BIG(*) AS c, SUM(Score)                       AS s FROM dbo.Comments;
SELECT COUNT_BIG(*) AS c, MAX(Date)                        AS s FROM dbo.Badges;

/*------------------------------------------------------------------------------
  TEST D - "Random reads": key lookups with no covering index.
           A non-selective predicate makes the optimizer lookup row by row,
           each lookup touching a random clustered index page => pool churn
           with far more physical reads than a scan.
           (MAXDOP 1 keeps it simple; FORCESEEK/INDEX hint forces the pattern.)
------------------------------------------------------------------------------*/
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_ple_demo_Score' AND object_id = OBJECT_ID('dbo.Posts'))
    CREATE INDEX IX_ple_demo_Score ON dbo.Posts (Score);   -- drop afterwards!

SELECT p.Id, p.Title, p.Body, p.LastActivityDate
FROM   dbo.Posts AS p WITH (INDEX = IX_ple_demo_Score)
WHERE  p.Score >= 1                               -- millions of rows -> millions of lookups
OPTION (MAXDOP 1);

-- cleanup:  DROP INDEX IX_ple_demo_Score ON dbo.Posts;

/*------------------------------------------------------------------------------
  TEST E - "Many sessions at once": parallel pressure with ostress / SQLQueryStress,
           or simply open 4 windows and run this loop in each, each on a
           different table segment (random Id ranges).
------------------------------------------------------------------------------*/
DECLARE @n int = 0, @start int, @c bigint;
WHILE @n < 200
BEGIN
    SET @start = ABS(CHECKSUM(NEWID())) % 40000000;
    SELECT @c = COUNT_BIG(*) FROM (SELECT TOP (200000) Id, Body FROM dbo.Posts
                                   WHERE Id >= @start ORDER BY Id) AS x;
    SET @n += 1;
END;

/*------------------------------------------------------------------------------
  TEST F - "The counter-example": a query that LOOKS heavy but doesn't hurt PLE.
           A big sort/aggregate over data already cached (or a CPU bound query)
           burns CPU, not buffer pool. PLE stays flat => PLE alone != health.
------------------------------------------------------------------------------*/
SELECT TOP (10) a.Id, COUNT_BIG(*) AS n
FROM   dbo.Users AS a
CROSS JOIN (SELECT TOP (200) Id FROM dbo.Users) AS b
GROUP BY a.Id
ORDER BY n DESC, a.Id;

/*------------------------------------------------------------------------------
  4. BUFFER POOL HEALTH BEYOND PLE - read these together
------------------------------------------------------------------------------*/
-- Rough "expected PLE floor": (buffer pool GB / 4) * 300 seconds
SELECT  (CAST(value_in_use AS int) / 1024.0 / 4) * 300 AS suggested_min_ple_sec
FROM    sys.configurations WHERE name = 'max server memory (MB)';

-- Top cached objects in the current db
SELECT TOP (15)
        OBJECT_SCHEMA_NAME(p.object_id) + '.' + OBJECT_NAME(p.object_id) AS obj,
        i.name AS index_name,
        COUNT_BIG(*) * 8 / 1024 AS cached_mb
FROM    sys.dm_os_buffer_descriptors AS b
JOIN    sys.allocation_units AS a ON a.allocation_unit_id = b.allocation_unit_id
JOIN    sys.partitions       AS p ON p.hobt_id = a.container_id AND a.type IN (1,3)
JOIN    sys.indexes          AS i ON i.object_id = p.object_id AND i.index_id = p.index_id
WHERE   b.database_id = DB_ID()
GROUP BY p.object_id, i.name
ORDER BY cached_mb DESC;

/*------------------------------------------------------------------------------
  5. RESTORE WHEN DONE
------------------------------------------------------------------------------*/
EXEC sys.sp_configure 'max server memory (MB)', 102400;  RECONFIGURE;
