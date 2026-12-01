"""Single source of truth for settings shared by scripts/ingestion and scripts/kafka.

A single typed settings class (a common convention in FastAPI-style Python services,
e.g. a core/config.py module) at the scale this project actually needs: one typed
object read once from environment variables (populated from .env via python-dotenv),
rather than scattered os.environ.get() calls duplicated across scripts, or a
multi-section .cfg file built for dozens of unrelated integrations that this
single-environment project doesn't have.
"""

import os
from dataclasses import dataclass

from dotenv import load_dotenv

load_dotenv()


@dataclass(frozen=True)
class Settings:
    # 127.0.0.1, not "localhost" - on this Windows machine, Python's requests/psycopg2
    # sometimes resolve "localhost" to the IPv6 ::1 loopback and hang for 10s+ before
    # timing out, even though the IPv4 connection succeeds instantly (confirmed
    # 2026-08-18: curl to localhost:8083 returned in 31ms while requests.get() to the
    # same URL timed out twice in a row; switching to 127.0.0.1 fixed it immediately).
    postgres_host: str = os.environ.get("POSTGRES_HOST", "127.0.0.1")
    postgres_port: str = os.environ.get("POSTGRES_PORT", "5432")
    postgres_db: str = os.environ.get("POSTGRES_DB", "fpl_analytics")
    postgres_user: str = os.environ.get("POSTGRES_USER", "fpl_user")
    postgres_password: str = os.environ.get("POSTGRES_PASSWORD", "fpl_password")

    # Landing schema name — also templated into kafka/connectors/*.json.tmpl by
    # register_connectors.py, so this is the one place that needs editing to rename it.
    bronze_schema: str = os.environ.get("BRONZE_SCHEMA", "bronze")

    # Personal FPL team ID (scripts/ingestion/ingest_team.py) — not a shared default
    # like the others above, so no fallback; the script errors clearly if unset.
    fpl_team_id: str = os.environ.get("FPL_TEAM_ID", "")

    # Optional second team ID — mirrors the squad optimizer's picks, so its real scored
    # points can be compared against what the optimizer projected. Empty string (not
    # unset-and-error like fpl_team_id) since it's genuinely optional.
    ai_team_id: str = os.environ.get("AI_TEAM_ID", "")

    sink_postgres_db: str = os.environ.get("SINK_POSTGRES_DB", "fpl_analytics_sink")
    sink_postgres_user: str = os.environ.get("SINK_POSTGRES_USER", "fpl_sink_user")
    sink_postgres_password: str = os.environ.get(
        "SINK_POSTGRES_PASSWORD", "fpl_sink_password"
    )

    # Same 127.0.0.1 reasoning as postgres_host above.
    kafka_connect_url: str = os.environ.get(
        "KAFKA_CONNECT_URL", "http://127.0.0.1:8083"
    )


settings = Settings()
