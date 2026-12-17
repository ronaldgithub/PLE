<#
  Safety net for the PLE scenario tests. Runs as its OWN process, so it still works if the
  test runner hangs or dies. It restores max server memory when
    - the marker file appears (tests finished)           -> restore and exit
    - the deadline passes                                -> restore and exit
    - SQL Server stops answering two checks in a row     -> restore (admin connection first) and exit
#>
param(
    [string] $MarkerFile,
    [int]    $DeadlineMin = 40,
    [int]    $RestoreTo   = 102400
)
$deadline = (Get-Date).AddMinutes($DeadlineMin)
$fails = 0
function Restore {
    $sql = "EXEC sp_configure 'show advanced options',1; RECONFIGURE; EXEC sp_configure 'max server memory (MB)',$RestoreTo; RECONFIGURE;"
    foreach ($i in 1..6) {
        foreach ($mode in @('-A', '')) {                       # admin connection first (needs no normal memory)
            $a = @('-S','localhost','-E','-C','-l','15','-t','30','-b','-Q',$sql)
            if ($mode) { $a = @($mode) + $a }
            & sqlcmd @a 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        Start-Sleep 10
    }
    return $false
}
while ($true) {
    if ($MarkerFile -and (Test-Path $MarkerFile)) { [void](Restore); break }
    if ((Get-Date) -gt $deadline)                { [void](Restore); break }
    & sqlcmd -S localhost -E -C -l 10 -t 10 -b -Q 'SELECT 1' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $fails++ } else { $fails = 0 }
    if ($fails -ge 2)                            { [void](Restore); break }
    Start-Sleep 20
}
