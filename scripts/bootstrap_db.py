#!/usr/bin/env python
"""Create the empty tables that dbt reads but other scripts fill.

Run once, after the first ingest and before the first `dbt build`. Some reports read tables
written by ingest_team.py, the optimizer scripts and the squad builder; without this, the first
build fails because those tables don't exist yet. Safe to re-run: it only creates what is missing.

Usage:
    python scripts/bootstrap_db.py
"""

import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
for folder in ("", "ingestion", "optimizer", "squad_builder"):
    sys.path.insert(0, str(SCRIPTS / folder))

from common import get_db_connection  # noqa: E402
from compute_my_squad_effective_points import (  # noqa: E402
    ensure_effective_points_table,
)
from draft_tables import DDL as DRAFT_TABLES_DDL  # noqa: E402
from ingest_team import ensure_my_team_tables  # noqa: E402
from optimize_squad import (  # noqa: E402
    PICK_TABLE,
    PLANNED_TABLE,
    ensure_pick_table,
)


def main():
    conn = get_db_connection()
    try:
        ensure_my_team_tables(conn)
        with conn.cursor() as cur:
            cur.execute(DRAFT_TABLES_DDL)
            cur.execute("CREATE SCHEMA IF NOT EXISTS gold_marts")
            ensure_pick_table(cur, PICK_TABLE)
            ensure_pick_table(cur, PLANNED_TABLE)
            ensure_effective_points_table(cur)
        conn.commit()
        print("Tables ready.")
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(main())
