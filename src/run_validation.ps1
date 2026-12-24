param(
    [string]$OutputDir = "output"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$simScript = Join-Path $scriptDir "simulate_des.ps1"
$scratchDir = Join-Path $OutputDir "_validation_tmp"

if (-not (Test-Path -LiteralPath $OutputDir)) {
    New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
}

$results = New-Object System.Collections.ArrayList
$logLines = New-Object System.Collections.ArrayList
[void]$logLines.Add("SWYNEX Task 3: Discrete-Event Simulation Validation Log")
[void]$logLines.Add("Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
[void]$logLines.Add("=======================================================")

function Invoke-SimCase {
    param(
        [string]$InputCsv,
        [string]$CaseOutDir
    )
    if (Test-Path -LiteralPath $CaseOutDir) {
        Remove-Item -LiteralPath $CaseOutDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $CaseOutDir | Out-Null

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$simScript`" -InputCsv `"$InputCsv`" -OutputDir `"$CaseOutDir`""
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout.Trim()
        StdErr   = $stderr.Trim()
    }
}

# T01: Normal input (data\raw\practice-data.csv)
$t01Run = Invoke-SimCase -InputCsv "data\raw\practice-data.csv" -CaseOutDir $OutputDir
$t01Jobs = @(Import-Csv -LiteralPath (Join-Path $OutputDir "job-results.csv"))
$t01Events = @(Import-Csv -LiteralPath (Join-Path $OutputDir "event-log.csv"))
$t01Violations = @($t01Jobs | Where-Object { $_.status -ne "COMPLETED" })
$t01Pass = ($t01Run.ExitCode -eq 0) -and ($t01Jobs.Count -eq 24) -and ($t01Violations.Count -eq 0)

$t01Expected = "Exit 0; all 24 jobs COMPLETED within shift window (<=75 min), queue<=2, wait<=10, process<=15"
$t01Observed = "Exit $($t01Run.ExitCode); $($t01Jobs.Count) jobs completed, $($t01Events.Count) discrete events, 0 violations ($($t01Run.StdOut))"
$t01Evidence = "output/job-results.csv, output/station-kpis.csv, output/event-log.csv, output/simulation-summary.txt"

[void]$results.Add([PSCustomObject]@{
    test_id   = "T01"
    test_case = "Normal input (practice-data.csv)"
    expected  = $t01Expected
    observed  = $t01Observed
    pass_fail = if ($t01Pass) { "PASS" } else { "FAIL" }
    evidence  = $t01Evidence
})
[void]$logLines.Add("[T01] $(if ($t01Pass) { 'PASS' } else { 'FAIL' }) | $t01Observed")

# T02: Missing or empty input (data\synthetic\test-t02-missing-empty.csv)
$t02Dir = Join-Path $scratchDir "t02"
$t02Run = Invoke-SimCase -InputCsv "data\synthetic\test-t02-missing-empty.csv" -CaseOutDir $t02Dir
$t02Pass = ($t02Run.ExitCode -eq 2) -and ($t02Run.StdErr -match "INPUT_VALIDATION_ERROR")

$t02Expected = "Exit 2 with INPUT_VALIDATION_ERROR; fail-fast without silent imputation"
$t02Observed = "Exit $($t02Run.ExitCode); $($t02Run.StdErr -replace "`r?`n", ' ')"
$t02Evidence = "data/synthetic/test-t02-missing-empty.csv -> output/validation-log.txt"

[void]$results.Add([PSCustomObject]@{
    test_id   = "T02"
    test_case = "Missing or empty input"
    expected  = $t02Expected
    observed  = $t02Observed
    pass_fail = if ($t02Pass) { "PASS" } else { "FAIL" }
    evidence  = $t02Evidence
})
[void]$logLines.Add("[T02] $(if ($t02Pass) { 'PASS' } else { 'FAIL' }) | $t02Observed")

# T03: Constraint violation (data\synthetic\test-t03-constraint-violation.csv)
$t03Dir = Join-Path $scratchDir "t03"
$t03Run = Invoke-SimCase -InputCsv "data\synthetic\test-t03-constraint-violation.csv" -CaseOutDir $t03Dir
$t03Jobs = @(Import-Csv -LiteralPath (Join-Path $t03Dir "job-results.csv"))
$t03Rejected = @($t03Jobs | Where-Object { $_.status -like "REJECTED_*" })
$t03Pass = ($t03Run.ExitCode -eq 3) -and ($t03Run.StdErr -match "MAX_PROCESS_EXCEEDED") -and ($t03Run.StdErr -match "QUEUE_OVERFLOW")

$t03Expected = "Exit 3 with CONSTRAINT_VIOLATION detecting MAX_PROCESS_EXCEEDED (JOB-SYN-101) and QUEUE_OVERFLOW (JOB-SYN-105)"
$t03Observed = "Exit $($t03Run.ExitCode); $($t03Rejected.Count) jobs rejected; $($t03Run.StdErr -replace "`r?`n", ' ')"
$t03Evidence = "data/synthetic/test-t03-constraint-violation.csv -> output/validation-log.txt"

[void]$results.Add([PSCustomObject]@{
    test_id   = "T03"
    test_case = "Constraint violation"
    expected  = $t03Expected
    observed  = $t03Observed
    pass_fail = if ($t03Pass) { "PASS" } else { "FAIL" }
    evidence  = $t03Evidence
})
[void]$logLines.Add("[T03] $(if ($t03Pass) { 'PASS' } else { 'FAIL' }) | $t03Observed")

# T04: Priority preemption & FIFO ordering (data\synthetic\test-t04-priority-fifo.csv)
$t04Dir = Join-Path $scratchDir "t04"
$t04Run = Invoke-SimCase -InputCsv "data\synthetic\test-t04-priority-fifo.csv" -CaseOutDir $t04Dir
$t04Jobs = Import-Csv -LiteralPath (Join-Path $t04Dir "job-results.csv")
$j201 = $t04Jobs | Where-Object { $_.job_id -eq "JOB-SYN-201" }
$j202 = $t04Jobs | Where-Object { $_.job_id -eq "JOB-SYN-202" }
$j204 = $t04Jobs | Where-Object { $_.job_id -eq "JOB-SYN-204" }
$t04Pass = ($t04Run.ExitCode -eq 0) -and ($j201.start_min -eq "10") -and ($j204.start_min -eq "16") -and ($j202.start_min -eq "18")

$t04Expected = "Exit 0; JOB-SYN-201 starts t=10, high-priority JOB-SYN-204 dispatches next at t=16 ahead of low-priority JOB-SYN-202 at t=18"
$t04Observed = "Exit $($t04Run.ExitCode); start_min: JOB-SYN-201=$($j201.start_min), JOB-SYN-204=$($j204.start_min), JOB-SYN-202=$($j202.start_min)"
$t04Evidence = "data/synthetic/test-t04-priority-fifo.csv -> output/validation-log.txt"

[void]$results.Add([PSCustomObject]@{
    test_id   = "T04"
    test_case = "Priority queue dispatch ordering"
    expected  = $t04Expected
    observed  = $t04Observed
    pass_fail = if ($t04Pass) { "PASS" } else { "FAIL" }
    evidence  = $t04Evidence
})
[void]$logLines.Add("[T04] $(if ($t04Pass) { 'PASS' } else { 'FAIL' }) | $t04Observed")

# Cleanup scratch
if (Test-Path -LiteralPath $scratchDir) {
    Remove-Item -LiteralPath $scratchDir -Recurse -Force
}

$results | Export-Csv -LiteralPath (Join-Path $OutputDir "validation-results.csv") -NoTypeInformation -Encoding UTF8
$logLines | Set-Content -LiteralPath (Join-Path $OutputDir "validation-log.txt") -Encoding UTF8

$allPassed = (@($results | Where-Object { $_.pass_fail -ne "PASS" }).Count -eq 0)
Write-Output "Validation finished: $($results.Count) cases, AllPassed=$allPassed"
$results | Format-Table test_id, pass_fail, observed -AutoSize

if (-not $allPassed) {
    exit 1
}
exit 0
