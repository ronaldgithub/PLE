<#
  PLE scenario runner. Test cases for situations that move page life expectancy.
  Needs: PleLab database (copies of Users/Comments), DBA capture installed.
  Usage:  .\ple_scenarios.ps1 -Names backup,rebuild,checkdb -BaseCap 2048 -LogFile scenario_log.csv
  It caps max server memory (restored in finally{}), runs DBA.dbo.usp_PleCapture in the
  background, and for every scenario: fill the pool, rest 20 s, run it, rest 20 s.
  Every scenario is logged to the CSV the moment it ends.
#>
param(
    [string[]] $Names = @('backup','rebuild','checkdb','selectinto','concurrent'),
    [int]      $BaseCap   = 2048,
    [int]      $RestoreTo = 102400,
    [string]   $LogFile = "$PSScriptRoot\scenario_log.csv",
    [int]      $Top = 10,
    [int]      $FillSec = 30,
    [int]      $ShrinkTo = 4096
)
$ErrorActionPreference = 'Continue'
function Sql($db, $text, [int]$timeout = 0) {
    $a = @('-S','localhost','-E','-C','-d',$db,'-b','-Q',$text)
    if ($timeout -le 0) { $timeout = 300 }               # nothing may wait forever
    $a += @('-t', $timeout)
    (& sqlcmd @a 2>&1) | Out-Null
}
$MinSafeMB = 4096
function SetMem([int]$mb) {
    if ($mb -lt $MinSafeMB -and $mb -ne $RestoreTo) { Write-Host "refusing cap $mb MB (floor $MinSafeMB)"; $mb = $MinSafeMB } Sql 'master' "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',$mb; RECONFIGURE;" }
function FillPool([int]$sec = 14) { Sql 'StackOverflow2013' 'SELECT COUNT_BIG(*), CHECKSUM_AGG(BINARY_CHECKSUM(*)) FROM dbo.Posts WHERE Id > 20000000' $sec }
function KillCaptures {   # a stray capture would double-log every sample
    $k = "DECLARE @s nvarchar(max) = N''; SELECT @s += N'KILL ' + CAST(r.session_id AS varchar(10)) + N'; ' FROM sys.dm_exec_requests r CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t WHERE t.objectid = OBJECT_ID('DBA.dbo.usp_PleCapture') AND r.session_id <> @@SPID; EXEC (@s);"
    Sql 'master' $k
}

# cap = max server memory for this scenario, fill = seconds of pool filling, timeout = sqlcmd -t
$scenarios = [ordered]@{
 'backup'     = @{ db='PleLab'; sql="BACKUP DATABASE PleLab TO DISK = N'NUL' WITH COPY_ONLY, NO_COMPRESSION;" }
 'rebuild'    = @{ db='PleLab'; sql="ALTER INDEX ALL ON dbo.CommentsCopy REBUILD;" }
 'checkdb'    = @{ db='PleLab'; sql="DBCC CHECKDB (PleLab) WITH NO_INFOMSGS;"; cap=4096; fill=24; timeout=240 }
 'grantwait'  = @{ db='PleLab'; sql="DBCC CHECKDB (PleLab) WITH NO_INFOMSGS;"; timeout=45 }
 'selectinto' = @{ db='PleLab'; sql="SELECT TOP (8000000) n = CAST(ROW_NUMBER() OVER (ORDER BY (SELECT 1)) AS bigint), pad = CAST('x' AS char(200)) INTO dbo.GenBig FROM sys.all_columns a CROSS JOIN sys.all_columns b;"; post="DROP TABLE IF EXISTS dbo.GenBig;" }
 'concurrent' = @{ db='StackOverflow2013'; parallel=12 }
 'memgrant'   = @{ db='PleLab'; sql="SELECT MAX(rn), MAX(LEN(pad)) FROM (SELECT rn = ROW_NUMBER() OVER (ORDER BY HASHBYTES('MD5', pad + CAST(n AS varchar(20)))), pad FROM (SELECT TOP (4000000) n = ROW_NUMBER() OVER (ORDER BY (SELECT 1)), pad = REPLICATE(CAST('x' AS varchar(400)), 400) FROM sys.all_columns a CROSS JOIN sys.all_columns b) g) q OPTION (MAXDOP 1, MIN_GRANT_PERCENT = 25);"; timeout=120 }
 'shrinkmem'  = @{ db='master'; sql="EXEC sp_configure 'max server memory (MB)', $ShrinkTo; RECONFIGURE;"; post="EXEC sp_configure 'max server memory (MB)', $BaseCap; RECONFIGURE;"; hold=25 }
 'dropclean'  = @{ db='master'; sql="DBCC DROPCLEANBUFFERS;" }
 'statsfull'  = @{ db='PleLab'; sql="UPDATE STATISTICS dbo.CommentsCopy WITH FULLSCAN;" }
 'bigupdate'  = @{ db='PleLab'; sql="UPDATE dbo.CommentsCopy SET Score = Score;" }
}

$capProc = $null
$curCap = $BaseCap
try {
    KillCaptures
    SetMem $BaseCap
    Start-Sleep 20
    $mins = [int](($Names.Count * 4) + 6)
    $capProc = Start-Process sqlcmd -ArgumentList "-S localhost -E -C -d DBA -b -Q `"EXEC dbo.usp_PleCapture @minutes=$mins,@interval_sec=2,@top=$Top,@low_ple_sec=0`"" -PassThru -WindowStyle Hidden
    Start-Sleep 5
    foreach ($n in $Names) {
        $sc = $scenarios[$n]
        if (-not $sc) { Write-Host "unknown scenario $n"; continue }
        $want = if ($sc.cap) { [int]$sc.cap } else { $BaseCap }
        if ($want -ne $curCap) { SetMem $want; $curCap = $want; Start-Sleep 25 }
        FillPool $(if ($sc.fill) { $sc.fill } else { $FillSec })
        Start-Sleep 20                                    # PLE climbs back up
        $start = Get-Date
        if ($sc.parallel) {
            $procs = foreach ($k in 0..($sc.parallel - 1)) {
                $from = 2000000 + $k * 3000000
                $q = "SELECT COUNT_BIG(*), CHECKSUM_AGG(BINARY_CHECKSUM(*)) FROM (SELECT TOP (80000) * FROM dbo.Posts WHERE Id >= $from ORDER BY Id) x;"
                Start-Process sqlcmd -ArgumentList "-S localhost -E -C -d StackOverflow2013 -b -Q `"$q`"" -PassThru -WindowStyle Hidden
            }
            $procs | Wait-Process -Timeout 300
        } else {
            Sql $sc.db $sc.sql $(if ($sc.timeout) { $sc.timeout } else { 0 })
            if ($sc.hold) { Start-Sleep $sc.hold }
        }
        $end = Get-Date
        if ($sc.post) { Sql $sc.db $sc.post }
        [pscustomobject]@{ scenario=$n; start=$start.ToString('yyyy-MM-dd HH:mm:ss'); end=$end.ToString('yyyy-MM-dd HH:mm:ss'); secs=[int]($end-$start).TotalSeconds; cap_mb=$curCap } |
            Export-Csv $LogFile -NoTypeInformation -Append
        Start-Sleep 20
    }
}
finally {
    if ($capProc -and -not $capProc.HasExited) { Stop-Process -Id $capProc.Id -Force -ErrorAction SilentlyContinue }
    KillCaptures
    SetMem $RestoreTo
    (& sqlcmd -S localhost -E -C -l 15 -t 30 -A -Q "EXEC sp_configure 'max server memory (MB)',$RestoreTo; RECONFIGURE;" 2>&1) | Out-Null
}
