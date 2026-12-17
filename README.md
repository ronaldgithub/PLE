# PLE - Page Life Expectancy, done better

PLE = **P**age **L**ife **E**xpectancy (seconds a page stays in the buffer pool).
Also: **P**anic **L**evel **E**levated / **E**valuated.

## The problem
The "PLE >= 300" rule dates from the SQL Server 2000/2005 era, when servers had about 4 GB of RAM.
We still use it on servers with 64 GB to several TB. A better floor scales with memory:
`(buffer pool GB / 4) * 300`. And PLE alone can lie: after a cache flush or a memory cut it can
look healthy while the pool has collapsed.

## What is in here
| File | Purpose |
|---|---|
| `ple_demo.sql` | Test cases that move PLE (scans, key lookups, concurrency, CPU-only) on StackOverflow2013 |
| `ple_culprit.sql` | Capture framework: `usp_PleCapture`, `vw_PleIncidents` (junior-friendly "who and why"), sustained-low alert (SQL error log + dbo.PleAlert) |
| `ple_culprit_v1_backup.sql` | First version of the capture |
| `ple_scenarios.ps1` | Scenario runner (backup, rebuild, CHECKDB, SELECT INTO, concurrency, memory grant, cache flush, memory shrink) |
| `ple_watchdog.ps1` | Safety net: restores max server memory if the instance stops answering |
| `ple_anomaly_sim.py` / `ple_anomaly.html` | Simulated week of PLE with Isolation Forest anomaly detection |
| `scenario_log*.csv` | Timings of the test runs |

## Findings
- Backup does not hurt PLE. Index rebuild, CHECKDB, SELECT INTO and concurrent scans do.
- DROPCLEANBUFFERS and lowering max server memory empty the cache with no culprit query.
- A starved memory grant (RESOURCE_SEMAPHORE) hurts without moving PLE at all.
- Never test with tiny max-server-memory caps on a shared instance (keep >= 4 GB, use the watchdog).

Simulated data in the anomaly demo; the SQL tests were run on SQL Server 2025, instance WIN10.
