# Builds a self-contained HTML overview of all monitored servers from the central DBA database.
# The page holds query text, logins and host names: keep it internal.
param(
    [string]$Central = 'sql1',
    [int]$Hours = 24,
    [string]$OutFile = (Join-Path $PSScriptRoot 'reports\ple_report.html')
)
$ErrorActionPreference = 'Stop'

$conn = New-Object System.Data.SqlClient.SqlConnection
$conn.ConnectionString = "Server=$Central;Database=DBA;Integrated Security=True;TrustServerCertificate=True;Application Name=PleReport"
$conn.Open()
function Get-Rows($sql) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = $sql
    $cmd.CommandTimeout = 120
    [void]$cmd.Parameters.AddWithValue('@hours', $Hours)
    $table = New-Object System.Data.DataTable
    [void](New-Object System.Data.SqlClient.SqlDataAdapter($cmd)).Fill($table)
    foreach ($row in $table.Rows) {
        $item = [ordered]@{}
        foreach ($col in $table.Columns) {
            $v = $row[$col]
            if ($v -is [DBNull]) { $v = $null } elseif ($v -is [datetime]) { $v = $v.ToString('yyyy-MM-ddTHH:mm:ss') }
            $item[$col.ColumnName] = $v
        }
        $item
    }
}

# one row per server: latest values, and whether the counter still moves
$servers = @(Get-Rows @'
SET QUOTED_IDENTIFIER ON;
SELECT st.server_name AS name, st.threshold_sec AS floor_sec, st.last_error,
       last.sample_time AS last_sample, last.ple_sec AS ple, last.buffer_pool_mb AS pool_mb,
       DATEDIFF(SECOND, last.sample_time, SYSDATETIME()) AS age_sec,
       recent.n AS recent_samples, recent.distinct_ple
FROM   dbo.PleServerState AS st
OUTER  APPLY (SELECT TOP (1) sample_time, ple_sec, buffer_pool_mb FROM dbo.PleSample
              WHERE server_name = st.server_name ORDER BY sample_time DESC) AS last
OUTER  APPLY (SELECT COUNT(*) AS n, COUNT(DISTINCT ple_sec) AS distinct_ple FROM dbo.PleSample
              WHERE server_name = st.server_name AND sample_time > DATEADD(SECOND, -60, last.sample_time)) AS recent
ORDER  BY st.server_name;
'@)

# chart points: at most ~600 per server, keeping the LOWEST PLE of each bucket so drops stay visible
$points = @(Get-Rows @'
DECLARE @from datetime2(0) = DATEADD(HOUR, -@hours, SYSDATETIME()), @first datetime2(0), @bucket int;
SELECT @first = MIN(sample_time) FROM dbo.PleSample WHERE sample_time >= @from;
SET @bucket = CASE WHEN DATEDIFF(SECOND, @first, SYSDATETIME()) / 600 < 5 THEN 5
                   ELSE DATEDIFF(SECOND, @first, SYSDATETIME()) / 600 END;
SELECT server_name AS s, MIN(sample_time) AS t, MIN(ple_sec) AS v, @bucket AS bucket
FROM   dbo.PleSample WHERE sample_time >= @from
GROUP  BY server_name, DATEDIFF(SECOND, @first, sample_time) / @bucket
ORDER  BY server_name, t;
'@)

$incidents = @(Get-Rows @'
SET QUOTED_IDENTIFIER ON;
SELECT TOP (300) server_name AS s, when_it_happened AS t, incident_type AS type, what_happened AS what,
       probable_culprit AS who, why_it_read_so_much AS why, what_to_do_first AS todo,
       mb_read_from_disk_in_interval AS mb, concurrency_note AS note, LEFT(query_text, 2000) AS query
FROM   dbo.vw_PleIncidents
WHERE  when_it_happened >= DATEADD(HOUR, -@hours, SYSDATETIME())
ORDER  BY when_it_happened DESC;
'@)
$conn.Close()

$data = [ordered]@{
    generated = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    hours     = $Hours
    servers   = $servers
    points    = $points
    incidents = $incidents
}
# "<" is escaped so that no query text can close the script block
$json = (ConvertTo-Json $data -Depth 5 -Compress).Replace('<', '\u003c')
$template = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'ple_report_template.html')
$dir = Split-Path -Parent $OutFile
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
[IO.File]::WriteAllText("$OutFile.tmp", $template.Replace('/*DATA*/null', $json), (New-Object Text.UTF8Encoding($false)))
Move-Item -LiteralPath "$OutFile.tmp" -Destination $OutFile -Force
"written $OutFile ($($servers.Count) servers, $($incidents.Count) incidents)"
