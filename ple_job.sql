/*==============================================================================
  Agent job on sql1 that keeps the central collector running.
  Before running: copy ple_collector.ps1 and ple_collect.sql to C:\Program Files\PLE
  (admin-only write access), and run ple_central.sql.
  The job step runs as the SQL Server Agent service account (here OPENDATA\sa_sql).
  That account needs, on every monitored server:   GRANT VIEW SERVER STATE
  and on sql1:                                     a user in DBA (see below)
==============================================================================*/
USE DBA;
GO
IF USER_ID(N'OPENDATA\sa_sql') IS NULL CREATE USER [OPENDATA\sa_sql] FOR LOGIN [OPENDATA\sa_sql];
GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::dbo TO [OPENDATA\sa_sql];
GO
USE msdb;
GO
IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'PLE - central collector')
    EXEC dbo.sp_delete_job @job_name = N'PLE - central collector';
DECLARE @owner sysname = SUSER_SNAME(0x01);
EXEC dbo.sp_add_job @job_name = N'PLE - central collector', @owner_login_name = @owner,
     @description = N'Reads PLE and the heaviest queries from sql1-sql5 into DBA. Runs continuously; the schedule restarts it if it stops.';
EXEC dbo.sp_add_jobstep @job_name = N'PLE - central collector', @step_name = N'collect', @subsystem = N'CmdExec',
     @command = N'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\PLE\ple_collector.ps1" -Servers "sql1,sql2,sql3,sql4,sql5" -Central sql1';
EXEC dbo.sp_add_jobschedule @job_name = N'PLE - central collector', @name = N'every minute (restart if stopped)',
     @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 1;
EXEC dbo.sp_add_jobserver @job_name = N'PLE - central collector';
EXEC dbo.sp_start_job @job_name = N'PLE - central collector';
GO
