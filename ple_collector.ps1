# Central PLE collector: reads each server, stores the results in DBA on the central server.
# Windows authentication; the account needs VIEW SERVER STATE on every monitored server.
param(
    [string[]]$Servers = @('sql1','sql2','sql3','sql4','sql5'),
    [string]$Central = 'sql1',
    [int]$IntervalSec = 5,
    [int]$Minutes = 0,          # 0 = run until stopped
    [int]$KeepDays = 14
)
$ErrorActionPreference = 'Stop'
# powershell.exe -File passes "a,b,c" as one string
$Servers = @($Servers | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$pollSql = Get-Content -Raw -Path (Join-Path $PSScriptRoot 'ple_collect.sql')

function Open-Sql($server, $db) {
    $conn = New-Object System.Data.SqlClient.SqlConnection
    $conn.ConnectionString = "Server=$server;Database=$db;Integrated Security=True;TrustServerCertificate=True;Encrypt=True;Connect Timeout=5;Application Name=PleCollector;Pooling=False"
    $conn.Open()
    return $conn
}
function Invoke-Central($text, $values) {
    $cmd = $centralConn.CreateCommand()
    $cmd.CommandText = $text
    foreach ($key in $values.Keys) {
        $val = $values[$key]
        if ($null -eq $val) { $val = [DBNull]::Value }
        [void]$cmd.Parameters.AddWithValue("@$key", $val)
    }
    [void]$cmd.ExecuteNonQuery()
}
function Write-Table($table, $destination) {
    $bulk = New-Object System.Data.SqlClient.SqlBulkCopy($centralConn)
    $bulk.DestinationTableName = $destination
    foreach ($col in $table.Columns) { [void]$bulk.ColumnMappings.Add($col.ColumnName, $col.ColumnName) }
    $bulk.WriteToServer($table)
    $bulk.Close()
}

$remote = @{}
$failing = @{}
$centralConn = Open-Sql $Central 'DBA'
Invoke-Central 'EXEC dbo.usp_PlePurge @keep_days = @keep' @{ keep = $KeepDays }
$stopAt = if ($Minutes -gt 0) { (Get-Date).AddMinutes($Minutes) } else { [datetime]::MaxValue }

while ((Get-Date) -lt $stopAt) {
    $started = Get-Date
    foreach ($server in $Servers) {
        try {
            if (-not $remote[$server]) { $remote[$server] = Open-Sql $server 'master' }
            $cmd = $remote[$server].CreateCommand()
            $cmd.CommandText = $pollSql
            $cmd.CommandTimeout = 15
            $data = New-Object System.Data.DataSet
            [void](New-Object System.Data.SqlClient.SqlDataAdapter($cmd)).Fill($data)

            $now = Get-Date
            $now = $now.AddTicks(-($now.Ticks % [TimeSpan]::TicksPerSecond))
            $sample = $data.Tables[0]
            $suspects = $data.Tables[1]
            $threshold = $sample.Rows[0]['threshold_sec']
            $sample.Columns.Remove('threshold_sec')
            foreach ($table in $sample, $suspects) {
                [void]$table.Columns.Add('server_name', [string])
                [void]$table.Columns.Add('sample_time', [datetime])
                foreach ($row in $table.Rows) { $row['server_name'] = $server; $row['sample_time'] = $now }
            }
            Write-Table $sample 'dbo.PleSample'
            if ($suspects.Rows.Count) {
                try { Write-Table $suspects 'dbo.PleSuspect' }
                catch {
                    # a plan too deeply nested for the xml type must not cost us the rows
                    foreach ($row in $suspects.Rows) { $row['plan_xml'] = [DBNull]::Value }
                    Write-Table $suspects 'dbo.PleSuspect'
                }
            }
            Invoke-Central 'EXEC dbo.usp_PleProcess @server = @server, @now = @now, @thr = @thr' @{ server = $server; now = $now; thr = $threshold }
            if ($failing[$server]) { Write-Output "$(Get-Date -Format s) $server is back"; $failing[$server] = $false }
        }
        catch {
            # report once per outage, reconnect on the next round
            if (-not $failing[$server]) { Write-Output "$(Get-Date -Format s) $server failed: $($_.Exception.Message)"; $failing[$server] = $true }
            $why = $_.Exception.Message
            if ($centralConn.State -eq 'Open') {
                Invoke-Central "IF NOT EXISTS (SELECT 1 FROM dbo.PleServerState WHERE server_name = @server) INSERT dbo.PleServerState (server_name) VALUES (@server); UPDATE dbo.PleServerState SET last_error = LEFT(@why, 1000), last_error_at = SYSDATETIME() WHERE server_name = @server;" @{ server = $server; why = $why }
            }
            if ($remote[$server]) { $remote[$server].Dispose(); $remote[$server] = $null }
            if ($centralConn.State -ne 'Open') { throw }   # no central database: end, the Agent schedule restarts us
        }
    }
    $wait = $IntervalSec * 1000 - [int]((Get-Date) - $started).TotalMilliseconds
    if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
}
foreach ($conn in $remote.Values) { if ($conn) { $conn.Dispose() } }
$centralConn.Dispose()
