# SWYNEX — Simulate Workflow (Warehouse Simulation)

**Internship Track:** Robotics & Automation Internship (Simulated Project)  
**Task:** Task 3 — Simulate workflow  

## 1. Overview & Workflow (Original-to-Output)

This repository implements an event-driven **Discrete-Event Simulation (DES)** for a 5-station warehouse workflow in Windows PowerShell (`5.1+`), building on the Task 1 constraints (`SWYNEX-Define-process-constraints`) and Task 2 state-machine logic (`SWYNEX-Design-control-logic`). Supplied inputs are preserved untouched in `data/raw/`, synthetic validation inputs are isolated in `data/synthetic/`, and all reproducible outputs are written to `output/`.

```text
data/raw/practice-data.csv    ──┐
data/raw/data-dictionary.csv  ├──► src/simulate_des.ps1     ──► output/event-log.csv
data/raw/mock-input.json      │                             ──► output/job-results.csv
data/synthetic/*.csv          ┴──► src/run_validation.ps1   ──► output/station-kpis.csv
                                                            ──► output/simulation-summary.txt
                                                            ──► output/validation-results.csv
                                                            ──► output/validation-log.txt
```

## 2. Discrete-Event Simulation (DES) Design

### Event Calendar & Tie-Breaking
The simulator (`src/simulate_des.ps1`) maintains a chronological future-event list ordered by:
1. `sim_time` (ascending, in integer minutes)
2. `event_order` (`JOB_DEPARTURE = 1` before `JOB_ARRIVAL = 2` so completing jobs free a station server before same-minute arrivals are evaluated)
3. `station` (ascending)
4. `job_id` (ascending)

### Queue Discipline & Operational Constraints
Each of the 5 stations (`Station 1`–`Station 5`) is modeled as a single-server, non-preemptive queue:
- **Server Capacity:** `1` job at a time
- **Queue Discipline:** Priority (`high > medium > low`), then FIFO (`arrival_min`), then `job_id`
- **Max Queue Length:** `2` waiting jobs (`QUEUE_OVERFLOW` if exceeded)
- **Max Wait Time:** `10` min (`MAX_WAIT_EXCEEDED` if exceeded)
- **Max Process Time:** `15` min (`MAX_PROCESS_EXCEEDED` if exceeded)
- **Shift Window:** `75` min (`1–60` min arrival window + `15` min drain buffer; `SHIFT_WINDOW_EXCEEDED` if exceeded)

## 3. Inputs & Synthetic Test Datasets

- **Supplied Inputs (`data/raw/`):**
  - `practice-data.csv`: 24 synthetic jobs across `Station 1`–`Station 5`
  - `data-dictionary.csv`: Schema definitions (`job_id`, `station`, `arrival_min`, `process_min`, `priority`)
  - `mock-input.json` & `validation-template.csv`: Reference input and validation schema
- **Synthetic Validation Inputs (`data/synthetic/`):**
  - `test-t02-missing-empty.csv`: Missing `arrival_min` (`JOB-SYN-001`) and empty `priority` (`JOB-SYN-002`)
  - `test-t03-constraint-violation.csv`: `process_min = 18 > 15` (`JOB-SYN-101`) and `Station 2` queue overflow (`JOB-SYN-105`, depth `3 > 2`) with downstream wait violations
  - `test-t04-priority-fifo.csv`: Simultaneous arrivals at `t=10` and `t=11` verifying `high`-priority `JOB-SYN-204` dispatches at `t=16` ahead of `low`-priority `JOB-SYN-202` at `t=18`

## 4. Assumptions & Limitations

1. **Independent Stations:** Jobs are routed directly to their assigned `station` without inter-station travel time or multi-stage routing.
2. **Integer Minute Granularity:** Arrival and processing durations are integer minutes per `data-dictionary.csv`.
3. **Fail-Fast Validation:** Missing or malformed fields halt execution immediately (`exit 2`) with no silent imputation.
4. **No Preemption:** Once a job begins processing on a station server, it runs to completion before the next queued job is dispatched.

## 5. Reproducibility (How to Run)

Requirements: Windows PowerShell `5.1+` (no external packages or dependencies).

```powershell
# Run the full validation suite (includes T01 on practice-data.csv and T02-T04 on synthetic inputs)
powershell -NoProfile -ExecutionPolicy Bypass -File .\src\run_validation.ps1

# Or run the DES engine directly on any input CSV
powershell -NoProfile -ExecutionPolicy Bypass -File .\src\simulate_des.ps1 -InputCsv data\raw\practice-data.csv -OutputDir output
```

## 6. Observed Results & Validation Evidence

### Primary Simulation (`data/raw/practice-data.csv`)
- **Total Jobs:** `24` completed / `24` input (`0` constraint violations)
- **Discrete Events Logged:** `72` (`output/event-log.csv`)
- **Overall Makespan:** `69` min (within `75` min shift window)

| Station | Jobs Completed | Avg Wait (min) | Max Wait (min) | Avg Turnaround (min) | Max Queue Depth | Busy Time (min) | Utilization (%) | Makespan (min) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| Station 1 | 5 | 0.6 | 3 | 6.6 | 1 | 30 | 40.00% | 61 |
| Station 2 | 5 | 2.2 | 9 | 7.8 | 2 | 28 | 37.33% | 59 |
| Station 3 | 5 | 0.6 | 3 | 5.8 | 1 | 26 | 34.67% | 69 |
| Station 4 | 5 | 2.0 | 6 | 7.2 | 1 | 26 | 34.67% | 67 |
| Station 5 | 4 | 1.5 | 6 | 7.75 | 1 | 25 | 33.33% | 59 |

### Validation Cases (`output/validation-results.csv`)

| Test ID | Test Case | Expected | Observed | Result | Evidence |
| :--- | :--- | :--- | :--- | :---: | :--- |
| `T01` | Normal input (`practice-data.csv`) | Exit `0`; 24 jobs completed, 0 violations | Exit `0`; 24 jobs completed, 72 events, makespan `69` min, `0` violations | **PASS** | `output/job-results.csv`, `output/station-kpis.csv`, `output/event-log.csv` |
| `T02` | Missing or empty input | Exit `2` with `INPUT_VALIDATION_ERROR` | Exit `2`; detected missing `arrival_min` (`JOB-SYN-001`) and empty `priority` (`JOB-SYN-002`) | **PASS** | `output/validation-log.txt` |
| `T03` | Constraint violation | Exit `3` detecting `MAX_PROCESS_EXCEEDED` and `QUEUE_OVERFLOW` | Exit `3`; rejected `JOB-SYN-101` (`18 > 15`) and `JOB-SYN-105` (depth `3 > 2`), flagged wait violations | **PASS** | `output/validation-log.txt` |
| `T04` | Priority queue dispatch ordering | Exit `0`; `JOB-SYN-204` (`high`) dispatches at `t=16` before `JOB-SYN-202` (`low`) at `t=18` | Exit `0`; `start_min`: `JOB-SYN-201=10`, `JOB-SYN-204=16`, `JOB-SYN-202=18` | **PASS** | `output/validation-log.txt` |
