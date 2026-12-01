<#
.SYNOPSIS
    Runs the full daily pipeline: ingest.py, ingest_team.py, dbt build,
    compute_my_squad_effective_points.py, my_squad_projected_snapshot, then the squad
    optimizer.

.DESCRIPTION
    Same idea as scripts/backup/backup_db.ps1 - a plain wrapper script scheduled via
    Windows Task Scheduler, rather than the full Airflow setup.
    Idempotent: ingest.py/ingest_team.py always append new timestamped snapshots, dbt
    build is safe to re-run (snapshots/my_squad_projected_snapshot.sql is excluded from it
    and run as its own step after compute_my_squad_effective_points.py - dbt orders it
    after the model it ref()s, but can't see that model's dependency on a Python-written
    table, so inside the main build it snapshotted stale effective points),
    compute_my_squad_effective_points.py replaces the whole table on every run (a
    single "current" snapshot - historization is handled downstream by
    rpt__my_squad_projected's own dbt snapshot, not by this script), and
    optimize_squad.py replaces only the current gameweek's rows in
    gold_marts.rpt__optimizer_squad_pick (keyed by gameweek - see that script's
    write_to_db() docstring), so past weeks' picks accumulate instead of being
    overwritten. compute_my_squad_effective_points.py must run *after* dbt build (needs
    gold_marts.rpt__player_projected_points, which dbt build produces) and *before*
    anything reads rpt__my_squad_projected (a dbt VIEW that INNER JOINs this script's
    output table, same "Python writes, dbt view reads" dependency
    rpt__my_optimizer_projected already has on optimize_squad.py). Starts fpl-postgres
    itself and waits for it to accept connections before ingesting (see Wait-ForPostgres
    below) rather than assuming it's already up - this task runs via WakeToRun, and a
    resume-from-sleep doesn't guarantee Docker Desktop's network stack is ready the
    instant Windows wakes.

.EXAMPLE
    .\scripts\run_pipeline.ps1
#>

$ErrorActionPreference = "Stop"
$RepoRoot = Join-Path $PSScriptRoot ".."
$Python = Join-Path $RepoRoot ".venv\Scripts\python.exe"
$Dbt = Join-Path $RepoRoot ".venv\Scripts\dbt.exe"

function Invoke-Step($Description, $ScriptBlock) {
    Write-Host "=== $Description ==="
    & $ScriptBlock
    if ($LASTEXITCODE -ne 0) {
        Write-Error "$Description failed (exit $LASTEXITCODE)"
        exit 1
    }
}

# Waking from sleep (this task runs WakeToRun, see SERVICES.md) is not the same as a fresh
# logon - Docker Desktop doesn't get relaunched by "FPL Docker Containers Startup" (that task
# only fires on logon), and even when Docker Desktop was already running before sleep, its
# WSL2 backend can take anywhere from a few seconds to over a minute to reconnect its network
# stack after resume. Previously this script went straight into ingest.py, which would fail
# outright (a Postgres connection refused) if fpl-postgres wasn't reachable yet the instant
# this task woke up - this was the actual mechanism behind "history lost because the machine
# was asleep," not the wake itself failing. Poll instead of assuming, and also actually start
# the container in case Docker Desktop autostart didn't bring it up on its own.
#
# Function-local $ErrorActionPreference = "Continue": `docker compose up` writes its normal
# progress lines ("Container fpl-postgres  Running") to stderr, and under the script-wide
# "Stop" Windows PowerShell 5.1 turns any redirected native stderr line into a terminating
# NativeCommandError - so the pipeline died here before ingesting anything, even with
# Postgres healthy (caught 2026-09-16 re-running after a 9-day gap). Success is decided by
# pg_isready's exit code below, not by stderr being empty. Scoped to this function only, so
# every Invoke-Step still runs under "Stop".
function Wait-ForPostgres {
    param([int]$TimeoutSeconds = 300)
    $ErrorActionPreference = "Continue"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    Write-Host "=== Waiting for fpl-postgres to be reachable ==="
    docker compose -f (Join-Path $RepoRoot "docker-compose.yml") up -d postgres 2>&1 | Out-Null
    while ((Get-Date) -lt $deadline) {
        docker exec fpl-postgres pg_isready -U fpl_user -d fpl_analytics *> $null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "fpl-postgres is ready."
            return
        }
        Start-Sleep -Seconds 5
    }
    Write-Error "fpl-postgres did not become ready within $TimeoutSeconds seconds - Docker Desktop may not have started. Aborting rather than running ingestion against an unreachable database."
    exit 1
}
Wait-ForPostgres

Invoke-Step "Ingesting public FPL data (ingest.py)" {
    & $Python (Join-Path $RepoRoot "scripts\ingestion\ingest.py")
}

Invoke-Step "Ingesting my team (ingest_team.py)" {
    & $Python (Join-Path $RepoRoot "scripts\ingestion\ingest_team.py")
}

# my_squad_projected_snapshot is excluded here and run on its own after
# compute_my_squad_effective_points.py (below) - see that step's comment.
Invoke-Step "Running dbt build" {
    Push-Location (Join-Path $RepoRoot "dbt")
    try {
        & $Dbt build --exclude my_squad_projected_snapshot
    } finally {
        Pop-Location
    }
}

Invoke-Step "Computing my squad's substitution-aware effective points" {
    & $Python (Join-Path $RepoRoot "scripts\optimizer\compute_my_squad_effective_points.py")
}

# Must run *after* compute_my_squad_effective_points.py: the snapshot reads
# rpt__my_squad_projected, a view that INNER JOINs the table that script rewrites. Inside
# the plain `dbt build` above it captured the *previous* run's effective points under the
# *new* next_gw_number - hidden on a daily cadence (the next run overwrote it), but after
# the 2026-09-07 -> 09-16 gap it recorded GW4's numbers as GW5's prediction.
Invoke-Step "Snapshotting my squad's projection (my_squad_projected_snapshot)" {
    Push-Location (Join-Path $RepoRoot "dbt")
    try {
        & $Dbt build --select my_squad_projected_snapshot
    } finally {
        Pop-Location
    }
}

Invoke-Step "Running squad optimizer" {
    & $Python (Join-Path $RepoRoot "scripts\optimizer\optimize_squad.py")
}

Write-Host "Pipeline complete."
