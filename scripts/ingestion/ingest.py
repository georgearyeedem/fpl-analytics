#!/usr/bin/env python
"""Land raw FPL API responses into Postgres, unshaped, for dbt to model downstream.

Usage (from the fpl-analytics/ directory, with the venv activated):

    python scripts/ingestion/ingest.py                  # everything, incl. history
    python scripts/ingestion/ingest.py --skip-history    # bootstrap + fixtures only
    python scripts/ingestion/ingest.py --players 1,2,3   # only these player IDs

Each fetch is appended as a new timestamped snapshot rather than overwritten, so
re-running is always safe (idempotent in the sense that it never corrupts prior
data) and later snapshots let dbt track things like price movement over time.
"""

import argparse
import sys
import time
from datetime import datetime, timezone

import psycopg2.extras
import psycopg2.sql as sql
import requests
from common import (
    BRONZE_SCHEMA,
    FPL_BASE_URL,
    REQUEST_DELAY_SECONDS,
    ensure_bronze_schema,
    fetch_json,
    get_db_connection,
)


def ensure_bootstrap_tables(conn):
    ensure_bronze_schema(conn)
    schema = sql.Identifier(BRONZE_SCHEMA)
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.bootstrap_static (
                id SERIAL PRIMARY KEY,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.fixtures (
                id SERIAL PRIMARY KEY,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.element_summary (
                id SERIAL PRIMARY KEY,
                player_id INTEGER NOT NULL,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
    conn.commit()


def ingest_bootstrap_static(conn, session):
    print("Fetching bootstrap-static...")
    payload = fetch_json(session, f"{FPL_BASE_URL}/bootstrap-static/")
    fetched_at = datetime.now(timezone.utc)
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL(
                "INSERT INTO {}.bootstrap_static (fetched_at, payload) VALUES (%s, %s)"
            ).format(sql.Identifier(BRONZE_SCHEMA)),
            (fetched_at, psycopg2.extras.Json(payload)),
        )
    conn.commit()
    player_ids = [element["id"] for element in payload.get("elements", [])]
    n_teams = len(payload.get("teams", []))
    n_events = len(payload.get("events", []))
    print(
        f"  landed bootstrap-static ({len(player_ids)} players, "
        f"{n_teams} teams, {n_events} gameweeks)"
    )
    return player_ids


def ingest_fixtures(conn, session):
    print("Fetching fixtures...")
    payload = fetch_json(session, f"{FPL_BASE_URL}/fixtures/")
    fetched_at = datetime.now(timezone.utc)
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL(
                "INSERT INTO {}.fixtures (fetched_at, payload) VALUES (%s, %s)"
            ).format(sql.Identifier(BRONZE_SCHEMA)),
            (fetched_at, psycopg2.extras.Json(payload)),
        )
    conn.commit()
    print(f"  landed fixtures ({len(payload)} fixtures)")


def ingest_element_summaries(conn, session, player_ids):
    print(f"Fetching element-summary for {len(player_ids)} players...")
    rows = []
    failures = []
    for i, player_id in enumerate(player_ids, start=1):
        try:
            payload = fetch_json(
                session, f"{FPL_BASE_URL}/element-summary/{player_id}/"
            )
        except RuntimeError as exc:
            print(f"  [{i}/{len(player_ids)}] player {player_id}: FAILED ({exc})")
            failures.append(player_id)
            continue
        rows.append(
            (player_id, datetime.now(timezone.utc), psycopg2.extras.Json(payload))
        )
        if i % 50 == 0 or i == len(player_ids):
            print(f"  [{i}/{len(player_ids)}] fetched")
        time.sleep(REQUEST_DELAY_SECONDS)

    insert_sql = sql.SQL(
        "INSERT INTO {}.element_summary (player_id, fetched_at, payload) VALUES %s"
    ).format(sql.Identifier(BRONZE_SCHEMA))
    with conn.cursor() as cur:
        psycopg2.extras.execute_values(cur, insert_sql.as_string(cur), rows)
    conn.commit()
    print(
        f"  landed {len(rows)} element-summary responses"
        + (f", {len(failures)} failed: {failures}" if failures else "")
    )


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--skip-history",
        action="store_true",
        help="skip the per-player element-summary loop (bootstrap + fixtures only)",
    )
    parser.add_argument(
        "--players",
        type=str,
        default=None,
        help="comma-separated player IDs to fetch history for, instead of all players",
    )
    return parser.parse_args()


def main():
    args = parse_args()
    conn = get_db_connection()
    try:
        ensure_bootstrap_tables(conn)
        session = requests.Session()
        session.headers.update({"User-Agent": "fpl-analytics-ingest/1.0"})

        player_ids = ingest_bootstrap_static(conn, session)
        ingest_fixtures(conn, session)

        if args.skip_history:
            print("Skipping element-summary history (--skip-history).")
            return

        if args.players:
            player_ids = [int(p.strip()) for p in args.players.split(",") if p.strip()]

        ingest_element_summaries(conn, session, player_ids)
        print("Done.")
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(main())
