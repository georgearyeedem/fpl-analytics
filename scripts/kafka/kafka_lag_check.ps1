<#
.SYNOPSIS
    Reports Kafka topic head offset vs. the sink connector's committed offset (lag) for the
    CDC pipeline. Answers "has the sink caught up?"

.DESCRIPTION
    Adapted from a common pattern for checking Debezium/Kafka Connect sink lag. That approach
    uses `kcat -L` against a real cluster with baseline-delta tracking across many partitions;
    this is the hobby-scale equivalent — a single-broker, single-partition-per-topic setup, so
    it shells out to the kafka-* CLI tools already bundled in the `fpl-kafka` container instead
    of requiring a local kcat install.

    Topics are discovered dynamically (any `fpl.<BRONZE_SCHEMA>.*` topic) rather than hardcoded,
    so this doesn't go stale if BRONZE_SCHEMA is renamed or a table is added — the same class of
    bug fixed in scripts/config.py for the Python side.

.EXAMPLE
    .\scripts\kafka\kafka_lag_check.ps1
#>

$ErrorActionPreference = "Stop"
$Group = "connect-fpl-postgres-sink"

$BronzeSchema = $env:BRONZE_SCHEMA
if (-not $BronzeSchema) {
    $envFile = Join-Path $PSScriptRoot "..\..\.env"
    if (Test-Path $envFile) {
        $match = Get-Content $envFile | Select-String '^BRONZE_SCHEMA=(.+)$'
        if ($match) { $BronzeSchema = $match.Matches[0].Groups[1].Value.Trim() }
    }
}
if (-not $BronzeSchema) { $BronzeSchema = "bronze" }

$allTopics = docker exec fpl-kafka /opt/kafka/bin/kafka-topics.sh `
    --bootstrap-server localhost:9092 --list 2>$null
$Topics = $allTopics | Where-Object { $_ -like "fpl.$BronzeSchema.*" }

if (-not $Topics) {
    Write-Host "No topics found matching fpl.$BronzeSchema.* — is the source connector registered and has it produced yet?"
    exit 1
}

Write-Host ("{0,-28} {1,12} {2,12} {3,8}" -f "TOPIC", "HEAD", "COMMITTED", "LAG")
Write-Host ("-" * 64)

$groupDescribe = docker exec fpl-kafka /opt/kafka/bin/kafka-consumer-groups.sh `
    --bootstrap-server localhost:9092 --describe --group $Group 2>$null

foreach ($topic in $Topics) {
    $headLine = docker exec fpl-kafka /opt/kafka/bin/kafka-get-offsets.sh `
        --bootstrap-server localhost:9092 --topic $topic 2>$null
    $head = ($headLine -split ":")[-1]

    $committedLine = $groupDescribe | Select-String -SimpleMatch $topic
    if ($committedLine) {
        # columns: GROUP  TOPIC  PARTITION  CURRENT-OFFSET  LOG-END-OFFSET  LAG  ...
        $fields = ($committedLine.Line -split "\s+") | Where-Object { $_ -ne "" }
        $committed = $fields[3]
    } else {
        $committed = "-"
    }

    if ($committed -match '^\d+$' -and $head -match '^\d+$') {
        $lag = [int]$head - [int]$committed
    } else {
        $lag = "?"
    }

    Write-Host ("{0,-28} {1,12} {2,12} {3,8}" -f $topic, $head, $committed, $lag)
}

Write-Host ""
Write-Host "Lag 0 on every topic means the sink (fpl-postgres-sink) has caught up with the source."
