<#
.SYNOPSIS
    Dumps the source Postgres (fpl-postgres) to a timestamped plain-SQL file in BACKUP_DIR.

.DESCRIPTION
    Before GW1, nothing in the DB is irreplaceable - everything is re-fetchable from the live
    FPL API. Once GW1 is played and ingest.py starts accumulating real gameweek-by-gameweek
    snapshots, that historical time series becomes genuinely irreplaceable (the FPL API only
    exposes current/recent state, not full history). This script exists for that point.

    Only the source Postgres (fpl-postgres) is backed up. The CDC sink and Kafka volumes are
    pure derived copies - never need backup, just rebuild via
    "docker compose --profile cdc up -d --build" + register_connectors.py.

    Plain SQL format (pg_dump default, not -Fc) deliberately: this is a small hobby-scale DB, so
    the size penalty is negligible, and a plain-text .sql file is human-diffable and avoids the
    binary-redirection pitfalls of piping pg_dump's custom-format bytes through PowerShell
    redirection.

    Keeps at most one backup per calendar day - if a backup already exists for today (e.g. a
    manual re-run, or testing), the older same-day file(s) are deleted after the new dump
    succeeds, so re-running doesn't grow BACKUP_DIR unbounded.

    Keeps only the newest $BackupsKept (2) backups, pruning the rest after the new dump
    succeeds (changed 2026-09-24). It used to keep 7 days' worth, but each dump
    is now ~600MB and a full disk stops Docker Desktop from starting. Two is enough to
    recover from one bad ingestion run or bad dbt build: the older of the two predates it.
    Counting files rather than ages also means a gap in scheduled runs can never prune
    everything (the 2026-09-16 failure mode of the old age-only rule).

    Waits up to 2 minutes for fpl-postgres to answer pg_isready before attempting the dump
    (added 2026-08-28, caught live: a real 3-day gap in backups, 2026-08-25/26/27, with no
    error ever surfacing since Task Scheduler only keeps the LAST run's result) - the daily
    06:00 trigger uses WakeToRun, which wakes the machine right at the trigger time, but
    Docker Desktop (and therefore fpl-postgres) can take 30s-2min to finish starting after a
    wake. This script previously called docker exec pg_dump once with no retry, so a run
    landing in that startup window failed immediately and silently skipped the whole day -
    the exact same "job fires before Docker's actually up" gotcha already documented for
    this project's other 06:00 jobs (project_fpl_analytics_task_scheduler_gotchas memory),
    just not yet fixed here specifically.

.EXAMPLE
    .\scripts\backup\backup_db.ps1
#>

$ErrorActionPreference = "Stop"

function Get-EnvValue($Name, $Default) {
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ($value) { return $value }
    $envFile = Join-Path $PSScriptRoot "..\..\.env"
    if (Test-Path $envFile) {
        $match = Get-Content $envFile | Select-String "^$Name=(.+)$"
        if ($match) { return $match.Matches[0].Groups[1].Value.Trim() }
    }
    return $Default
}

$PostgresUser = Get-EnvValue "POSTGRES_USER" "fpl_user"
$PostgresDb = Get-EnvValue "POSTGRES_DB" "fpl_analytics"
$BackupDir = Get-EnvValue "BACKUP_DIR" (Join-Path $PSScriptRoot "..\..\backups")

if (-not (Test-Path $BackupDir)) {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
}

$DateStamp = Get-Date -Format "yyyyMMdd"
$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$DestPath = Join-Path $BackupDir "fpl_analytics_$Timestamp.sql"

# Polls pg_isready rather than just retrying pg_dump itself - a container that's still
# starting (or doesn't exist yet because Docker Desktop itself isn't up) fails fast either
# way, but pg_isready is the cheaper, purpose-built check and keeps the retry loop's own
# logic separate from the actual dump attempt below.
function Wait-ForPostgresReady {
    param(
        [string]$User,
        [string]$Db,
        [int]$TimeoutSeconds = 120,
        [int]$PollIntervalSeconds = 5
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        docker exec fpl-postgres pg_isready -U $User -d $Db | Out-Null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds $PollIntervalSeconds
    } while ((Get-Date) -lt $deadline)
    return $false
}

Write-Host "Waiting for fpl-postgres to be ready (up to 2 min - covers a WakeToRun run landing before Docker Desktop has finished starting)..."
if (-not (Wait-ForPostgresReady -User $PostgresUser -Db $PostgresDb)) {
    Write-Error "fpl-postgres never became ready within 2 minutes - is Docker Desktop running? (docker compose up -d)"
    exit 1
}

Write-Host "Dumping $PostgresDb from fpl-postgres to $DestPath ..."
docker exec fpl-postgres pg_dump -U $PostgresUser -d $PostgresDb --no-owner --no-privileges |
    Out-File -FilePath $DestPath -Encoding utf8

if ($LASTEXITCODE -ne 0) {
    Write-Error "pg_dump failed (exit $LASTEXITCODE) - is fpl-postgres running? (docker compose up -d)"
    exit 1
}

$SizeKb = [math]::Round((Get-Item $DestPath).Length / 1KB, 1)
Write-Host ("Done: {0} ({1} KB)" -f $DestPath, $SizeKb)

# Keep only the latest backup per calendar day - only prune same-day files, and only
# after the new dump above has already succeeded, so a failed pg_dump never costs the
# day's existing backup.
$SameDayOlder = Get-ChildItem -Path $BackupDir -Filter "fpl_analytics_$DateStamp*.sql" |
    Where-Object { $_.FullName -ne $DestPath }
foreach ($old in $SameDayOlder) {
    Write-Host "Pruning earlier same-day backup: $($old.Name)"
    Remove-Item -Path $old.FullName -Force
}

# Keep only the newest $BackupsKept backups - only after the new dump above has already
# succeeded, so a failed pg_dump never costs an existing backup. Count-based, not age-based:
# see the header comment for why (disk space, and a scheduling gap must never prune
# everything).
$BackupsKept = 2
$Expired = Get-ChildItem -Path $BackupDir -Filter "fpl_analytics_*.sql" |
    Sort-Object LastWriteTime -Descending |
    Select-Object -Skip $BackupsKept
foreach ($old in $Expired) {
    Write-Host "Pruning backup beyond the newest $BackupsKept`: $($old.Name)"
    Remove-Item -Path $old.FullName -Force
}
