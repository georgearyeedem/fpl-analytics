#!/usr/bin/env python
"""Land raw FPL "my team" API responses into Postgres, unshaped, for dbt to model
downstream.

Personal data, not shared/public like ingest.py's bootstrap-static/fixtures/
element-summary — team IDs come from FPL_TEAM_ID and the optional AI_TEAM_ID
(scripts/config.py, set via .env, gitignored). AI_TEAM_ID is a second FPL entry
mirroring the squad optimizer's picks each gameweek, landed
into the same bronze tables as FPL_TEAM_ID (they're already keyed by team_id) so its
real scored points can eventually be compared against what the optimizer projected.

Usage (from the fpl-analytics/ directory, with the venv activated):

    python scripts/ingestion/ingest_team.py

For each configured team ID, lands entry/{team_id}/ (team summary),
entry/{team_id}/history/ (season history + chips), entry/{team_id}/transfers/
(transfer history), and entry/{team_id}/event/{gw}/picks/ for every gameweek already
played this season (per history's "current" list) — same append-only snapshot pattern
as ingest.py. Picks for a gameweek that hasn't been played yet correctly land nothing
(the endpoint 404s until the gameweek is finalized) rather than erroring.

Note: FPL protects /my-team/ (your squad before a gameweek's picks are publicly
published) with bot-detection (Datadome) that blocks scripted logins — confirmed via
the amosbastian/fpl community wrapper's own issue tracker (broken since 2023, still
unresolved as of 2026-06). Pre-deadline squad visibility isn't achievable here; squads
only land once entry_picks has real data, i.e. after each gameweek is played.
"""

import sys
from datetime import datetime, timezone

import psycopg2.extras
import psycopg2.sql as sql
import requests
from common import (
    BRONZE_SCHEMA,
    FPL_BASE_URL,
    ensure_bronze_schema,
    fetch_json,
    get_db_connection,
)
from config import settings


def ensure_my_team_tables(conn):
    ensure_bronze_schema(conn)
    schema = sql.Identifier(BRONZE_SCHEMA)
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.entry (
                id SERIAL PRIMARY KEY,
                team_id INTEGER NOT NULL,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.entry_history (
                id SERIAL PRIMARY KEY,
                team_id INTEGER NOT NULL,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.entry_transfers (
                id SERIAL PRIMARY KEY,
                team_id INTEGER NOT NULL,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
        cur.execute(
            sql.SQL("""
            CREATE TABLE IF NOT EXISTS {}.entry_picks (
                id SERIAL PRIMARY KEY,
                team_id INTEGER NOT NULL,
                gameweek INTEGER NOT NULL,
                fetched_at TIMESTAMPTZ NOT NULL,
                payload JSONB NOT NULL
            );
        """).format(schema)
        )
    conn.commit()


def _land(conn, table, team_id, payload):
    fetched_at = datetime.now(timezone.utc)
    with conn.cursor() as cur:
        cur.execute(
            sql.SQL(
                "INSERT INTO {}.{} (team_id, fetched_at, payload) VALUES (%s, %s, %s)"
            ).format(sql.Identifier(BRONZE_SCHEMA), sql.Identifier(table)),
            (team_id, fetched_at, psycopg2.extras.Json(payload)),
        )
    conn.commit()


def ingest_entry(conn, session, team_id):
    print(f"Fetching entry/{team_id}...")
    payload = fetch_json(session, f"{FPL_BASE_URL}/entry/{team_id}/")
    _land(conn, "entry", team_id, payload)
    print(f"  landed entry ({payload.get('name')!r})")


def ingest_entry_history(conn, session, team_id):
    print(f"Fetching entry/{team_id}/history...")
    payload = fetch_json(session, f"{FPL_BASE_URL}/entry/{team_id}/history/")
    _land(conn, "entry_history", team_id, payload)
    played_gameweeks = [gw["event"] for gw in payload.get("current", [])]
    print(
        f"  landed entry_history ({len(payload.get('past', []))} past seasons, "
        f"{len(played_gameweeks)} gameweeks played this season)"
    )
    return played_gameweeks


def ingest_entry_transfers(conn, session, team_id):
    print(f"Fetching entry/{team_id}/transfers...")
    payload = fetch_json(session, f"{FPL_BASE_URL}/entry/{team_id}/transfers/")
    _land(conn, "entry_transfers", team_id, payload)
    print(f"  landed entry_transfers ({len(payload)} transfers)")


def ingest_entry_picks(conn, session, team_id, gameweeks):
    if not gameweeks:
        print(
            "No gameweeks played yet this season — skipping picks (nothing to fetch)."
        )
        return
    print(f"Fetching picks for {len(gameweeks)} played gameweek(s)...")
    landed = 0
    for gw in gameweeks:
        picks_url = f"{FPL_BASE_URL}/entry/{team_id}/event/{gw}/picks/"
        payload = fetch_json(session, picks_url, allow_404=True)
        if payload is None:
            print(f"  GW{gw}: not published yet, skipped")
            continue
        fetched_at = datetime.now(timezone.utc)
        with conn.cursor() as cur:
            cur.execute(
                sql.SQL(
                    "INSERT INTO {}.entry_picks "
                    "(team_id, gameweek, fetched_at, payload) VALUES (%s, %s, %s, %s)"
                ).format(sql.Identifier(BRONZE_SCHEMA)),
                (team_id, gw, fetched_at, psycopg2.extras.Json(payload)),
            )
        conn.commit()
        landed += 1
    print(f"  landed picks for {landed}/{len(gameweeks)} gameweek(s)")


def main():
    if not settings.fpl_team_id:
        print(
            "FPL_TEAM_ID is not set — add it to .env (see .env.example). "
            "Personal config, not a shared default.",
            file=sys.stderr,
        )
        return 1

    # AI_TEAM_ID is genuinely optional (unlike FPL_TEAM_ID above) — no error if unset,
    # just one team instead of two.
    team_ids = [int(settings.fpl_team_id)]
    if settings.ai_team_id:
        team_ids.append(int(settings.ai_team_id))

    conn = get_db_connection()
    try:
        ensure_my_team_tables(conn)
        session = requests.Session()
        session.headers.update({"User-Agent": "fpl-analytics-ingest/1.0"})

        for team_id in team_ids:
            print(f"=== team_id={team_id} ===")
            ingest_entry(conn, session, team_id)
            played_gameweeks = ingest_entry_history(conn, session, team_id)
            ingest_entry_transfers(conn, session, team_id)
            ingest_entry_picks(conn, session, team_id, played_gameweeks)
        print("Done.")
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(main())
