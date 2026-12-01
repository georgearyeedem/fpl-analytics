"""Shared HTTP/DB helpers for the ingestion scripts (ingest.py, ingest_team.py).

Kept separate from config.py's Settings object: this module holds ingestion *behavior*
(retry/backoff, DB connection), Settings holds *configuration* (env-var-derived values).
"""

import sys
import time
from pathlib import Path

import psycopg2
import psycopg2.sql as sql
import requests

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402

FPL_BASE_URL = "https://fantasy.premierleague.com/api"
REQUEST_TIMEOUT = 15
REQUEST_DELAY_SECONDS = (
    0.3  # be polite to the API when looping over many players/gameweeks
)
MAX_RETRIES = 3
BRONZE_SCHEMA = settings.bronze_schema


def get_db_connection():
    return psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )


def ensure_bronze_schema(conn):
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL("CREATE SCHEMA IF NOT EXISTS {};").format(
                sql.Identifier(BRONZE_SCHEMA)
            )
        )
    conn.commit()


def fetch_json(session, url, allow_404=False):
    """Fetch and parse JSON from `url`, retrying transient failures with backoff.

    allow_404=True treats a 404 as "not published yet" rather than an error — returns
    None immediately, no retries, for endpoints like gameweek picks that don't exist
    until real data is public (e.g. picks for a gameweek that hasn't been played yet).

    Logs every request (one line out, one line in) - the single choke point every
    ingestion script's HTTP calls go through, so this is the one place that needs to log
    for full request-level visibility across ingest.py and ingest_team.py alike, rather
    than each call site having to remember to log for itself.
    """
    last_error = None
    for attempt in range(1, MAX_RETRIES + 1):
        retry_suffix = f" (attempt {attempt}/{MAX_RETRIES})" if attempt > 1 else ""
        print(f"  GET {url}{retry_suffix}")
        try:
            response = session.get(url, timeout=REQUEST_TIMEOUT)
            if allow_404 and response.status_code == 404:
                print("    -> 404 (not yet published)")
                return None
            response.raise_for_status()
            print(f"    -> {response.status_code}")
            return response.json()
        except requests.RequestException as exc:
            last_error = exc
            print(f"    -> failed: {exc}")
            if attempt < MAX_RETRIES:
                time.sleep(1.5 * attempt)
    raise RuntimeError(
        f"Failed to fetch {url} after {MAX_RETRIES} attempts"
    ) from last_error
