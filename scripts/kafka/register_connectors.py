#!/usr/bin/env python
"""Register the Debezium source and JDBC sink connectors with Kafka Connect.

Run after `docker compose --profile cdc up -d --build` and once Kafka Connect is healthy
(check with: curl http://localhost:8083/). Safe to re-run — PUTs to the connector's
config endpoint are idempotent (creates or updates in place).

Connector configs are templates (kafka/connectors/*.json.tmpl) rendered against the same
Settings object ingest.py uses (config.py), so the schema name and credentials have one
source of truth instead of being duplicated as literals in committed JSON.
"""

import json
import sys
import time
from pathlib import Path
from string import Template

import requests

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402

CONNECTORS_DIR = Path(__file__).parent.parent.parent / "kafka" / "connectors"
CONNECTOR_TEMPLATES = ["postgres-source.json.tmpl", "postgres-sink.json.tmpl"]

TEMPLATE_VARS = {
    "POSTGRES_USER": settings.postgres_user,
    "POSTGRES_PASSWORD": settings.postgres_password,
    "POSTGRES_DB": settings.postgres_db,
    "BRONZE_SCHEMA": settings.bronze_schema,
    "SINK_POSTGRES_DB": settings.sink_postgres_db,
    "SINK_POSTGRES_USER": settings.sink_postgres_user,
    "SINK_POSTGRES_PASSWORD": settings.sink_postgres_password,
}


def wait_for_connect(timeout_seconds=60):
    print(f"Waiting for Kafka Connect REST API at {settings.kafka_connect_url}...")
    deadline = time.time() + timeout_seconds
    while time.time() < deadline:
        try:
            if requests.get(settings.kafka_connect_url, timeout=5).ok:
                print("  Connect is up.")
                return
        except requests.RequestException:
            pass
        time.sleep(3)
    raise RuntimeError(
        f"Kafka Connect not reachable at {settings.kafka_connect_url}"
        f" after {timeout_seconds}s"
    )


def render(template_file):
    raw = (CONNECTORS_DIR / template_file).read_text()
    rendered = Template(raw).substitute(TEMPLATE_VARS)
    return json.loads(rendered)


def register(template_file):
    spec = render(template_file)
    name = spec["name"]
    url = f"{settings.kafka_connect_url}/connectors/{name}/config"
    response = requests.put(url, json=spec["config"], timeout=15)
    if response.ok:
        print(f"  {name}: {response.status_code} OK")
    else:
        print(f"  {name}: {response.status_code} {response.text}")
        response.raise_for_status()


def main():
    wait_for_connect()
    for template_file in CONNECTOR_TEMPLATES:
        print(f"Registering {template_file}...")
        register(template_file)
    print(
        f"Done. Check status with:"
        f" curl {settings.kafka_connect_url}/connectors/<name>/status"
    )


if __name__ == "__main__":
    sys.exit(main())
