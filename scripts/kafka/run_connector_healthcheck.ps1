<#
.SYNOPSIS
    Runs scripts/kafka/connector_healthcheck.py on a schedule - restarts any FAILED CDC
    connector/task. A no-op when the optional `cdc` profile isn't up,
    or when everything's already healthy.

.DESCRIPTION
    Thin wrapper, same pattern as scripts/run_pipeline.ps1 and scripts/backup/backup_db.ps1 -
    a plain PowerShell script scheduled via Windows Task Scheduler rather than something
    needing Airflow/cron. connector_healthcheck.py itself already tolerates Kafka Connect being
    unreachable (the common case, since cdc is off by default), so this wrapper doesn't need
    its own "is cdc running" check.

.EXAMPLE
    .\scripts\kafka\run_connector_healthcheck.ps1
#>

$ErrorActionPreference = "Stop"
$RepoRoot = Join-Path $PSScriptRoot "..\.."
$Python = Join-Path $RepoRoot ".venv\Scripts\python.exe"

& $Python (Join-Path $RepoRoot "scripts\kafka\connector_healthcheck.py")
exit $LASTEXITCODE
