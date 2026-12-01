<#
.SYNOPSIS
    Brings up all fpl-analytics Docker Compose services on login, via `docker compose up`.

.DESCRIPTION
    Fixes a real gap found 2026-08-19: Docker Desktop's own "restart previously running
    containers" autostart feature restarts each container independently, not through
    `docker compose up` - so it doesn't honor compose's `depends_on: condition:
    service_healthy` ordering. Confirmed live: after a machine restart, fpl-airflow raced
    ahead of fpl-airflow-postgres's healthcheck, crashed on startup, and its own
    `restart: unless-stopped` policy didn't recover it either - needed a manual
    `docker start` once airflow-postgres was actually healthy.

    `docker compose up -d` is idempotent and respects `depends_on` - safe to run every
    login regardless of whether containers are already up. Includes the optional cdc and
    airflow profiles since both are in regular use; core
    (Postgres) always comes up regardless of profile.

    Waits for Docker Desktop itself to be reachable first (it needs time to start after
    login), rather than failing immediately if `docker compose up` is run too early.

.EXAMPLE
    .\scripts\startup\restart_containers.ps1
#>

$ErrorActionPreference = "Stop"
$RepoRoot = Join-Path $PSScriptRoot "..\.."

$maxWaitSeconds = 120
$waited = 0
while ($waited -lt $maxWaitSeconds) {
    docker version *> $null
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep -Seconds 5
    $waited += 5
}
if ($LASTEXITCODE -ne 0) {
    Write-Error "Docker Desktop not reachable after ${maxWaitSeconds}s, giving up."
    exit 1
}

Push-Location $RepoRoot
try {
    docker compose --profile cdc --profile airflow up -d
    exit $LASTEXITCODE
} finally {
    Pop-Location
}
