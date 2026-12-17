# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

Tools and tests for SQL Server **Page Life Expectancy (PLE)**: a capture framework that finds the query behind a PLE drop,
scenario tests that provoke drops, and a simulated anomaly-detection demo. See `README.md` for the overview.

## Layout

- `ple_culprit.sql` is the main deliverable. The part above the `2. RUN IT` marker is the installable section
  (tables `PleSample`, `PleSuspect`, `PleAlert`, procedure `usp_PleCapture`, view `vw_PleIncidents`). The rest is usage notes,
  an optional Extended Events session, and cleanup.
- `ple_demo.sql`: the original test cases.
- `ple_scenarios.ps1` and `ple_watchdog.ps1`: scenario runner and its safety net.
- `ple_anomaly_sim.py`: writes `ple_anomaly.html`. Everything in it is simulated.

## Commands

All SQL work goes through `sqlcmd` with Windows authentication:

```powershell
sqlcmd -S localhost -E -C -b -I -i install.sql
python ple_anomaly_sim.py
```

## Rules that bite

- **Always use `sqlcmd -I`** (or `SET QUOTED_IDENTIFIER ON; GO` before the `CREATE PROCEDURE`). The classifier uses XML methods
  and fails with error 1934 otherwise.
- Install into the `DBA` database. Keep install steps idempotent (`CREATE OR ALTER`, guarded `ALTER TABLE ... ADD` with `COL_LENGTH`).
- `sqlcmd` flag conflicts: `-h` and `-y` cannot be combined; `-W` and `-y` cannot be combined.
- PowerShell variable names are case-insensitive: a local `$cap` overwrites a parameter `$Cap`. Use distinct names.
- The MCP `sqlserver` tool is SELECT-only and cannot read `msdb`, `master`, `model` or `tempdb`. Use `sqlcmd` for everything else.

## Safety

- **Never set `max server memory` below 4096 MB** during tests. Tiny caps starved a shared instance until it was restarted.
  Start `ple_watchdog.ps1` before any run that changes memory, and restore the original value (102400 on the author's machine) afterwards.
- Never leave test objects behind uninvited: the `PleLab` database and the `DBA` capture tables are removed only when the user says so.
- Stop only processes you started (the capture session, the runner, the watchdog), by id.
- Do not add Database Mail setup or any credential, app password or e-mail address to this repository. Mail was deliberately removed;
  alerts go to the SQL Server error log and `dbo.PleAlert`.
- The anomaly demo uses simulated data. Say so on any chart or number it produces.

## Conventions

- Keep reason texts in `usp_PleCapture` and `vw_PleIncidents` plain enough for a junior DBA.
- Prefer small, verified changes: reinstall, run a scenario, check `vw_PleIncidents`, then report what was and was not caught.
