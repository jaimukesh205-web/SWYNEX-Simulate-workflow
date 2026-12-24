param(
    [string]$InputCsv = "data\raw\practice-data.csv",
    [string]$OutputDir = "output",
    [int]$MaxQueueLength = 2,
    [int]$MaxWaitMin = 10,
    [int]$MaxProcessMin = 15,
    [int]$ShiftWindowMin = 75
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Priority ranking: lower number = higher dispatch priority
$PriorityRank = @{
    "high"   = 1
    "medium" = 2
    "low"    = 3
}

$ValidStations = @("Station 1", "Station 2", "Station 3", "Station 4", "Station 5")

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
}

function Get-SortedEvents {
    param([System.Collections.ArrayList]$Events)
    # Chronological order: sim_time asc, event_order asc (DEPARTURE=1 before ARRIVAL=2), station asc, job_id asc
    return @($Events | Sort-Object -Property @(
        @{ Expression = { $_.sim_time }; Ascending = $true },
        @{ Expression = { $_.event_order }; Ascending = $true },
        @{ Expression = { $_.station }; Ascending = $true },
        @{ Expression = { $_.job_id }; Ascending = $true }
    ))
}

function Select-NextQueuedJob {
    param([System.Collections.ArrayList]$Queue)
    $ordered = @($Queue | Sort-Object -Property @(
        @{ Expression = { $PriorityRank[$_.priority] }; Ascending = $true },
        @{ Expression = { $_.arrival_min }; Ascending = $true },
        @{ Expression = { $_.job_id }; Ascending = $true }
    ))
    return $ordered[0]
}

Ensure-Directory -Path $OutputDir

if (-not (Test-Path -LiteralPath $InputCsv)) {
    [Console]::Error.WriteLine("INPUT_NOT_FOUND: Input file '$InputCsv' does not exist.")
    exit 2
}

$rawRows = @(Import-Csv -LiteralPath $InputCsv)
if ($rawRows.Count -eq 0) {
    [Console]::Error.WriteLine("INPUT_VALIDATION_ERROR: Input file '$InputCsv' contains no data rows.")
    exit 2
}

# 1. Strict Input Validation (fail-fast, no silent imputation)
$validationErrors = New-Object System.Collections.ArrayList
$jobs = New-Object System.Collections.ArrayList
$seenIds = @{}

$rowIndex = 1
foreach ($row in $rawRows) {
    $rowIndex++
    $jid = if ($null -ne $row.job_id) { $row.job_id.Trim() } else { "" }
    $stn = if ($null -ne $row.station) { $row.station.Trim() } else { "" }
    $arrStr = if ($null -ne $row.arrival_min) { $row.arrival_min.Trim() } else { "" }
    $procStr = if ($null -ne $row.process_min) { $row.process_min.Trim() } else { "" }
    $pri = if ($null -ne $row.priority) { $row.priority.Trim().ToLower() } else { "" }

    if ([string]::IsNullOrWhiteSpace($jid)) {
        [void]$validationErrors.Add("Row ${rowIndex}: Missing job_id")
        continue
    }
    if ($seenIds.ContainsKey($jid)) {
        [void]$validationErrors.Add("Row ${rowIndex} ($jid): Duplicate job_id")
        continue
    }
    $seenIds[$jid] = $true

    if ($ValidStations -notcontains $stn) {
        [void]$validationErrors.Add("Row ${rowIndex} ($jid): Invalid or missing station '$stn'")
    }

    $arrVal = 0
    if (-not [int]::TryParse($arrStr, [ref]$arrVal) -or $arrVal -lt 0) {
        [void]$validationErrors.Add("Row ${rowIndex} ($jid): Invalid or missing arrival_min '$arrStr'")
    }

    $procVal = 0
    if (-not [int]::TryParse($procStr, [ref]$procVal) -or $procVal -le 0) {
        [void]$validationErrors.Add("Row ${rowIndex} ($jid): Invalid or missing process_min '$procStr'")
    }

    if (-not $PriorityRank.ContainsKey($pri)) {
        [void]$validationErrors.Add("Row ${rowIndex} ($jid): Invalid or missing priority '$pri'")
    }

    if ($validationErrors.Count -eq 0) {
        [void]$jobs.Add([PSCustomObject]@{
            job_id      = $jid
            station     = $stn
            arrival_min = $arrVal
            process_min = $procVal
            priority    = $pri
        })
    }
}

if ($validationErrors.Count -gt 0) {
    $errMsg = "INPUT_VALIDATION_ERROR: " + ($validationErrors -join "; ")
    [Console]::Error.WriteLine($errMsg)
    exit 2
}

# 2. Initialize Station State & Event Calendar
$stationState = @{}
foreach ($s in $ValidStations) {
    $stationState[$s] = [PSCustomObject]@{
        station         = $s
        busy            = $false
        current_job     = $null
        queue           = (New-Object System.Collections.ArrayList)
        jobs_completed  = 0
        total_wait_min  = 0
        max_wait_min    = 0
        total_turn_min  = 0
        max_queue_depth = 0
        busy_min        = 0
        last_finish_min = 0
    }
}

$eventCalendar = New-Object System.Collections.ArrayList
foreach ($job in $jobs) {
    [void]$eventCalendar.Add([PSCustomObject]@{
        sim_time    = $job.arrival_min
        event_order = 2
        event_type  = "JOB_ARRIVAL"
        station     = $job.station
        job_id      = $job.job_id
        priority    = $job.priority
        job         = $job
    })
}

$eventLog = New-Object System.Collections.ArrayList
$jobResults = New-Object System.Collections.ArrayList
$constraintViolations = New-Object System.Collections.ArrayList
$eventSeq = 0

function Add-EventLog {
    param(
        [int]$SimTime,
        [string]$EventType,
        [string]$JobId,
        [string]$Station,
        [string]$Priority,
        [object]$StateObj,
        [string]$Note
    )
    $script:eventSeq++
    $serverState = if ($StateObj.busy) { "BUSY ($($StateObj.current_job.job_id))" } else { "IDLE" }
    $queuedIds = if ($StateObj.queue.Count -gt 0) {
        (@($StateObj.queue | ForEach-Object { $_.job_id }) -join ";")
    } else {
        "none"
    }
    [void]$script:eventLog.Add([PSCustomObject]@{
        event_seq    = $script:eventSeq
        sim_time_min = $SimTime
        event_type   = $EventType
        job_id       = $JobId
        station      = $Station
        priority     = $Priority
        server_state = $serverState
        queue_depth  = $StateObj.queue.Count
        queued_jobs  = $queuedIds
        note         = $Note
    })
}

# 3. Discrete-Event Simulation Loop
while ($eventCalendar.Count -gt 0) {
    $sorted = Get-SortedEvents -Events $eventCalendar
    $ev = $sorted[0]
    [void]$eventCalendar.Remove($ev)

    $t = $ev.sim_time
    $st = $stationState[$ev.station]
    $job = $ev.job

    if ($ev.event_type -eq "JOB_ARRIVAL") {
        if ($job.process_min -gt $MaxProcessMin) {
            $msg = "MAX_PROCESS_EXCEEDED: $($job.job_id) at $($job.station) has process_min=$($job.process_min) > $MaxProcessMin"
            [void]$constraintViolations.Add($msg)
            Add-EventLog -SimTime $t -EventType "CONSTRAINT_VIOLATION" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note $msg
            [void]$jobResults.Add([PSCustomObject]@{
                job_id         = $job.job_id
                station        = $job.station
                priority       = $job.priority
                arrival_min    = $job.arrival_min
                start_min      = ""
                finish_min     = ""
                process_min    = $job.process_min
                wait_min       = ""
                turnaround_min = ""
                status         = "REJECTED_MAX_PROCESS"
            })
            continue
        }

        if (-not $st.busy) {
            # Server is idle: start immediately
            $st.busy = $true
            $st.current_job = $job
            $finishTime = $t + $job.process_min

            Add-EventLog -SimTime $t -EventType "JOB_ARRIVAL" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note "Server idle; immediate dispatch"
            Add-EventLog -SimTime $t -EventType "JOB_START" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note "Started (wait=0 min, finish_at=$finishTime)"

            [void]$eventCalendar.Add([PSCustomObject]@{
                sim_time    = $finishTime
                event_order = 1
                event_type  = "JOB_DEPARTURE"
                station     = $job.station
                job_id      = $job.job_id
                priority    = $job.priority
                job         = [PSCustomObject]@{
                    job_id      = $job.job_id
                    station     = $job.station
                    arrival_min = $job.arrival_min
                    start_min   = $t
                    finish_min  = $finishTime
                    process_min = $job.process_min
                    priority    = $job.priority
                }
            })
        }
        else {
            # Server is busy: enqueue if within MaxQueueLength
            if ($st.queue.Count -ge $MaxQueueLength) {
                $newDepth = $st.queue.Count + 1
                $msg = "QUEUE_OVERFLOW: $($job.job_id) at $($job.station) at t=$t (depth $newDepth > $MaxQueueLength)"
                [void]$constraintViolations.Add($msg)
                Add-EventLog -SimTime $t -EventType "CONSTRAINT_VIOLATION" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note $msg
                [void]$jobResults.Add([PSCustomObject]@{
                    job_id         = $job.job_id
                    station        = $job.station
                    priority       = $job.priority
                    arrival_min    = $job.arrival_min
                    start_min      = ""
                    finish_min     = ""
                    process_min    = $job.process_min
                    wait_min       = ""
                    turnaround_min = ""
                    status         = "REJECTED_QUEUE_OVERFLOW"
                })
                continue
            }

            [void]$st.queue.Add($job)
            if ($st.queue.Count -gt $st.max_queue_depth) {
                $st.max_queue_depth = $st.queue.Count
            }
            Add-EventLog -SimTime $t -EventType "JOB_QUEUED" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note "Server busy; queued at depth $($st.queue.Count)"
        }
    }
    elseif ($ev.event_type -eq "JOB_DEPARTURE") {
        $waitMin = $job.start_min - $job.arrival_min
        $turnMin = $job.finish_min - $job.arrival_min
        $status = "COMPLETED"

        if ($waitMin -gt $MaxWaitMin) {
            $msg = "MAX_WAIT_EXCEEDED: $($job.job_id) at $($job.station) waited $waitMin min > $MaxWaitMin min"
            [void]$constraintViolations.Add($msg)
            $status = "VIOLATION_MAX_WAIT"
        }
        if ($job.finish_min -gt $ShiftWindowMin) {
            $msg = "SHIFT_WINDOW_EXCEEDED: $($job.job_id) at $($job.station) finished at $($job.finish_min) min > $ShiftWindowMin min"
            [void]$constraintViolations.Add($msg)
            $status = "VIOLATION_SHIFT_WINDOW"
        }

        $st.jobs_completed++
        $st.total_wait_min += $waitMin
        if ($waitMin -gt $st.max_wait_min) { $st.max_wait_min = $waitMin }
        $st.total_turn_min += $turnMin
        $st.busy_min += $job.process_min
        if ($job.finish_min -gt $st.last_finish_min) { $st.last_finish_min = $job.finish_min }

        $st.busy = $false
        $st.current_job = $null

        Add-EventLog -SimTime $t -EventType "JOB_DEPARTURE" -JobId $job.job_id -Station $job.station -Priority $job.priority -StateObj $st -Note "Completed (wait=$waitMin min, turnaround=$turnMin min, status=$status)"

        [void]$jobResults.Add([PSCustomObject]@{
            job_id         = $job.job_id
            station        = $job.station
            priority       = $job.priority
            arrival_min    = $job.arrival_min
            start_min      = $job.start_min
            finish_min     = $job.finish_min
            process_min    = $job.process_min
            wait_min       = $waitMin
            turnaround_min = $turnMin
            status         = $status
        })

        # Dispatch next queued job if any
        if ($st.queue.Count -gt 0) {
            $nextJob = Select-NextQueuedJob -Queue $st.queue
            [void]$st.queue.Remove($nextJob)

            $nextWait = $t - $nextJob.arrival_min
            $nextFinish = $t + $nextJob.process_min
            $st.busy = $true
            $st.current_job = $nextJob

            Add-EventLog -SimTime $t -EventType "JOB_START" -JobId $nextJob.job_id -Station $nextJob.station -Priority $nextJob.priority -StateObj $st -Note "Dispatched from queue (wait=$nextWait min, finish_at=$nextFinish)"

            [void]$eventCalendar.Add([PSCustomObject]@{
                sim_time    = $nextFinish
                event_order = 1
                event_type  = "JOB_DEPARTURE"
                station     = $nextJob.station
                job_id      = $nextJob.job_id
                priority    = $nextJob.priority
                job         = [PSCustomObject]@{
                    job_id      = $nextJob.job_id
                    station     = $nextJob.station
                    arrival_min = $nextJob.arrival_min
                    start_min   = $t
                    finish_min  = $nextFinish
                    process_min = $nextJob.process_min
                    priority    = $nextJob.priority
                }
            })
        }
    }
}

# 4. Compute Station KPIs & Export Outputs
$stationKpis = New-Object System.Collections.ArrayList
$totalCompleted = 0
$totalBusy = 0
$overallMakespan = 0

foreach ($s in $ValidStations) {
    $st = $stationState[$s]
    $avgWait = if ($st.jobs_completed -gt 0) { [math]::Round($st.total_wait_min / $st.jobs_completed, 2) } else { 0 }
    $avgTurn = if ($st.jobs_completed -gt 0) { [math]::Round($st.total_turn_min / $st.jobs_completed, 2) } else { 0 }
    $utilPct = [math]::Round(($st.busy_min / $ShiftWindowMin) * 100, 2)

    $totalCompleted += $st.jobs_completed
    $totalBusy += $st.busy_min
    if ($st.last_finish_min -gt $overallMakespan) { $overallMakespan = $st.last_finish_min }

    [void]$stationKpis.Add([PSCustomObject]@{
        station            = $s
        jobs_completed     = $st.jobs_completed
        avg_wait_min       = $avgWait
        max_wait_min       = $st.max_wait_min
        avg_turnaround_min = $avgTurn
        max_queue_depth    = $st.max_queue_depth
        busy_min           = $st.busy_min
        utilization_pct    = $utilPct
        makespan_min       = $st.last_finish_min
    })
}

$eventLog | Export-Csv -LiteralPath (Join-Path $OutputDir "event-log.csv") -NoTypeInformation -Encoding UTF8
($jobResults | Sort-Object -Property job_id) | Export-Csv -LiteralPath (Join-Path $OutputDir "job-results.csv") -NoTypeInformation -Encoding UTF8
$stationKpis | Export-Csv -LiteralPath (Join-Path $OutputDir "station-kpis.csv") -NoTypeInformation -Encoding UTF8

$summaryLines = @(
    "SWYNEX Discrete-Event Simulation Summary"
    "========================================"
    "Input file           : $InputCsv"
    "Total input jobs     : $($jobs.Count)"
    "Total completed jobs : $totalCompleted"
    "Total discrete events: $($eventLog.Count)"
    "Overall makespan     : $overallMakespan min (shift window: $ShiftWindowMin min)"
    "Constraint violations: $($constraintViolations.Count)"
)
if ($constraintViolations.Count -gt 0) {
    $summaryLines += "Violation details:"
    foreach ($v in $constraintViolations) {
        $summaryLines += "  - $v"
    }
}
$summaryLines | Set-Content -LiteralPath (Join-Path $OutputDir "simulation-summary.txt") -Encoding UTF8

Write-Output "Simulation complete: $($jobs.Count) jobs, $($eventLog.Count) events, makespan=$overallMakespan min, violations=$($constraintViolations.Count)"

if ($constraintViolations.Count -gt 0) {
    [Console]::Error.WriteLine(("CONSTRAINT_VIOLATION: " + ($constraintViolations -join "; ")))
    exit 3
}
exit 0
