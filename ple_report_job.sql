/*==============================================================================
  Agent job on sql1 that rebuilds the overview page every 5 minutes.
  Before running (elevated):
    copy ple_report.ps1 and ple_report_template.html to C:\Program Files\PLE
    create C:\ProgramData\PLE and give the Agent service account Modify on it.
  The page holds query text and logins: give read access only to those who may see them.
  Run ple_job.sql first (it gives the service account its rights in DBA).
==============================================================================*/
USE msdb;
GO
IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'PLE - report')
    EXEC dbo.sp_delete_job @job_name = N'PLE - report';
DECLARE @owner sysname = SUSER_SNAME(0x01);
EXEC dbo.sp_add_job @job_name = N'PLE - report', @owner_login_name = @owner,
     @description = N'Rebuilds C:\ProgramData\PLE\ple_report.html from the DBA database.';
EXEC dbo.sp_add_jobstep @job_name = N'PLE - report', @step_name = N'build', @subsystem = N'CmdExec',
     @command = N'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\PLE\ple_report.ps1" -Central sql1 -OutFile "C:\ProgramData\PLE\ple_report.html"';
EXEC dbo.sp_add_jobschedule @job_name = N'PLE - report', @name = N'every 5 minutes',
     @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 5;
EXEC dbo.sp_add_jobserver @job_name = N'PLE - report';
EXEC dbo.sp_start_job @job_name = N'PLE - report';
GO
