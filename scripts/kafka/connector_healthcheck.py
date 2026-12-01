#!/usr/bin/env python
"""Self-heal for the CDC pipeline: restart any FAILED Kafka Connect connector/task.

Kafka Connect does not automatically restart a task that fails outright (e.g.
postgres-sink being unreachable for longer than the JDBC sink connector's own
built-in retry window) - it sits in a FAILED state until someone calls the
/restart endpoint. This script is that someone: check every registered
connector's status, and restart anything FAILED. A no-op when everything is
already healthy, so it's safe to run on a schedule
rather than only by hand after noticing a problem.

Usage:
    python scripts/kafka/connector_healthcheck.py
"""

import sys
from pathlib import Path

import requests

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402

CONNECT_URL = settings.kafka_connect_url


def main():
    # The cdc profile is optional and off by default - Kafka
    # Connect simply not being reachable is the expected common case here, not an error.
    try:
        response = requests.get(f"{CONNECT_URL}/connectors", timeout=10)
        response.raise_for_status()
    except requests.exceptions.ConnectionError:
        print(
            f"Kafka Connect not reachable at {CONNECT_URL} - cdc profile not up, "
            "skipping."
        )
        return
    connector_names = response.json()

    if not connector_names:
        print("No connectors registered.")
        return

    restarted = []
    for name in connector_names:
        status = requests.get(
            f"{CONNECT_URL}/connectors/{name}/status", timeout=10
        ).json()
        connector_state = status["connector"]["state"]
        failed_task_ids = [t["id"] for t in status["tasks"] if t["state"] == "FAILED"]

        if connector_state == "FAILED" or failed_task_ids:
            print(
                f"{name}: connector={connector_state}, failed tasks={failed_task_ids} "
                "-> restarting failed tasks"
            )
            requests.post(
                f"{CONNECT_URL}/connectors/{name}/restart",
                params={"includeTasks": "true", "onlyFailed": "true"},
                timeout=10,
            ).raise_for_status()
            restarted.append(name)
        else:
            task_states = [t["state"] for t in status["tasks"]]
            print(f"{name}: healthy (connector={connector_state}, tasks={task_states})")

    if restarted:
        print(f"Restarted: {restarted}")
    else:
        print("All connectors healthy, nothing to do.")


if __name__ == "__main__":
    sys.exit(main())
