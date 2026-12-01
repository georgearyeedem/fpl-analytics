<#
.SYNOPSIS
    Stops every optional docker-compose service (cdc/airflow/bi profiles), leaving only
    the always-needed postgres + squad-builder running.

.DESCRIPTION
    Memory is tight on an 8GB machine (see docker-compose.yml's own postgres/
    metabase comments) - Docker Desktop's WSL2 VM alone holds over 1GB even with nothing
    running in it, so leaving the cdc/airflow/bi profile containers up "just in case"
    after a one-off task (running the DAG, checking a dashboard, testing the CDC
    pipeline) is what was forcing repeated Docker/machine restarts (confirmed live
    2026-08-24 - 3 Docker restarts and 1 full machine restart in a single day).

    `restart: unless-stopped` means these containers persist across a Docker Desktop
    restart UNLESS explicitly stopped first - this script is that explicit stop, meant
    to be run right after you're done with whichever optional stack you started, not
    just before a reboot.

    Safe to re-run - `docker compose stop` on an already-stopped service is a no-op, and
    none of this touches data (everything lives in named volumes, untouched by stop).

.EXAMPLE
    .\scripts\stop_optional_containers.ps1
#>

Set-Location (Join-Path $PSScriptRoot "..")

docker compose stop kafka kafka-connect kafbat-ui postgres-sink airflow airflow-postgres metabase

Write-Host "`nStill running (should just be postgres + squad-builder):"
docker compose ps --format "table {{.Name}}\t{{.Status}}"
