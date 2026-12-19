# PLE: Page Life Expectancy, done better

**PLE** = **P**age **L**ife **E**xpectancy: how many seconds an average page stays in the SQL Server buffer pool.
Also known as **P**anic **L**evel **E**levated, and hopefully **P**anic **L**evel **E**valuated before anyone panics.

## Why this repository exists

The classic rule "PLE should be at least 300" dates from the SQL Server 2000/2005 era, when servers had about 4 GB of RAM.
We still use it on servers with 64 GB to several TB. This can be better:

- A floor that scales with memory: `(buffer pool GB / 4) * 300` seconds.
- PLE alone can lie. After `DBCC DROPCLEANBUFFERS` or a max-server-memory cut the cache is gone while PLE still looks fine.
- A DBA needs the **cause**: which query, which plan, and why it read so much.

## Live graph

[![PLE anomaly detection over one week (simulated)](docs/ple_anomaly.png)](https://ronaldgithub.github.io/PLE/ple_anomaly.html)

**[Open the interactive version](https://ronaldgithub.github.io/PLE/ple_anomaly.html)** (hover the red dots for time, PLE, pool size, MB read and the test behind each one). Simulated data.
## What is in here

| File | Purpose |
|---|---|
| `ple_demo.sql` | Test cases that move PLE (table scans, key lookups, concurrent sessions, a CPU-only query) on StackOverflow2013 |
| `ple_culprit.sql` | Capture framework: `usp_PleCapture`, the `vw_PleIncidents` view (junior-friendly "who and why") and the sustained-low alert (SQL error log + `dbo.PleAlert`) |
| `ple_scenarios.ps1` | Scenario runner: backup, index rebuild, CHECKDB, SELECT INTO, concurrency, memory grant, cache flush, memory shrink |
| `ple_watchdog.ps1` | Separate safety net that restores max server memory if the instance stops answering |
| `ple_anomaly_sim.py` | Simulated week of PLE with Isolation Forest anomaly detection (scikit-learn) |
| `ple_anomaly.html` | Output of the simulation: interactive SVG graph and results table |
| `scenario_log*.csv` | Start/end times of the scenario runs |

## Quick start

Requirements: SQL Server (tested on 2025), a `DBA` database, `sqlcmd`, the StackOverflow2013 database for the demo, Python 3 with `scikit-learn`, `pandas`, `numpy` for the simulation.

```powershell
# 1. Install the capture objects in database DBA (the part of the script above the "2. RUN IT" marker)
$lines = Get-Content ple_culprit.sql; $idx = ($lines | Select-String -SimpleMatch '2. RUN IT').LineNumber
$lines[0..($idx-3)] | Set-Content install.sql -Encoding UTF8
sqlcmd -S localhost -E -C -b -I -i install.sql          # -I is required (QUOTED_IDENTIFIER)

# 2. Run the capture for an hour, then read the incidents
sqlcmd -S localhost -E -C -d DBA -Q "EXEC dbo.usp_PleCapture @minutes = 60, @interval_sec = 5, @top = 5;"
sqlcmd -S localhost -E -C -d DBA -Q "SELECT * FROM dbo.vw_PleIncidents ORDER BY when_it_happened DESC;"

# 3. The anomaly simulation
python ple_anomaly_sim.py                                # writes ple_anomaly.html
```

## Several servers, one database

![How sql1 collects PLE data from five servers](docs/ple_architecture.svg)

[![PLE overview report: status per server and PLE over time (anonymised lab data)](docs/ple_report.png)](https://ronaldgithub.github.io/PLE/docs/ple_report_example.html)

**[Example overview report](https://ronaldgithub.github.io/PLE/docs/ple_report_example.html)**: a real report from the test lab, with domain, account and server names replaced.

One `DBA` database and one Agent job (on sql1) watch sql1 to sql5. Nothing is installed on the other servers; needs SQL Server 2022 or later.

| File | Purpose |
|---|---|
| `ple_central.sql` | Tables, alert procedure and `vw_PleIncidents`, all with a `server_name` column |
| `ple_collector.ps1` + `ple_collect.sql` | Reads every server each 5 seconds and writes to the central database |
| `ple_job.sql` | Agent job that keeps the collector running |

```powershell
sqlcmd -S sql1 -E -C -b -I -i ple_central.sql
# in an elevated prompt
New-Item -ItemType Directory -Force 'C:\Program Files\PLE'; Copy-Item ple_collector.ps1, ple_collect.sql 'C:\Program Files\PLE'
# on every monitored server, for the Agent service account:  GRANT VIEW SERVER STATE TO [DOMAIN\account];
sqlcmd -S sql1 -E -C -b -I -i ple_job.sql
# optional: overview page every 5 minutes, see the header of ple_report_job.sql
sqlcmd -S sql1 -E -C -b -I -i ple_report_job.sql
```

```sql
SELECT * FROM DBA.dbo.vw_PleIncidents ORDER BY when_it_happened DESC;
SELECT server_name, last_ok, last_error FROM DBA.dbo.PleServerState;   -- is every server still being read?
```

Alerts go to `dbo.PleAlert`; writing them to the error log as well needs `GRANT ALTER TRACE` for the service account on the central server.
The queries and view are copies of those in `ple_culprit.sql`: change both.

## What the tests showed

| Situation | PLE | What the capture says |
|---|---|---|
| Full table scan | drops to 0 | PLE DROP, reason "FULL SCAN" |
| Filtered scan without an index | may not drop | HEAVY READ, reason "SCAN WITH FILTER" |
| Backup | no effect | nothing: backup bypasses the buffer pool |
| Index rebuild, CHECKDB | drops to 0 | PLE DROP, attributed by command (their reads are not credited to the session while running) |
| SELECT INTO / bulk load | drops with 0 MB read | PLE DROP, reason "BULK LOAD" |
| Many concurrent sessions | drops | PLE DROP plus a "fix the pattern, not one query" note |
| Big memory grant, or starved grant | may not move | BIG MEMORY GRANT / WAITING FOR MEMORY GRANT |
| `DBCC DROPCLEANBUFFERS` | often does not fall | CACHE FLUSHED (no query) |
| Lowering max server memory | falls briefly | POOL SHRANK (no query) |

In the simulated week, Isolation Forest caught 8 of 9 real problems with 1 false alarm. The classic "PLE < 450" rule caught 6 of 9.
It missed the flush and the memory cut, because PLE looked healthy there. This is simulated data; it shows the method, not your server.

## Safety notes

- The scenario runner changes `max server memory` on the instance it runs against. Never go below about 4 GB on a shared instance:
  a 1-2 GB cap once left an instance refusing connections until it was restarted.
- Always start `ple_watchdog.ps1` first. It runs as its own process and restores the setting if the runner dies.
- Run the tests on a test instance. The capture is read-only apart from its own tables, but the scenarios are heavy on purpose.

## License

See `LICENSE`.
