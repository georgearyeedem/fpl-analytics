#!/usr/bin/env python
"""Computes your real squad's (whichever draft squad is active - public.draft_squads,
managed via the squad-builder UI) substitution-aware expected effective points, and
writes them to gold_marts.rpt__my_squad_effective_points.

Before 2026-08-19, rpt__my_squad_projected computed effective_points inline in dbt SQL
with a flat "0 if not starting" rule - bench players never contributed anything, even
though they genuinely do (via FPL's real automatic-substitution rule) whenever a
starter blanks. That combinatorial, formation-aware calculation isn't practical in
plain SQL, so it lives here instead, in the same "Python computes, dbt view reads"
pattern optimize_squad.py already uses for the optimizer's own squad (this script's
counterpart) - see scripts/optimizer/substitution.py for the actual auto-sub engine
and the real rule it implements.

Run *after* `dbt build` (needs public.draft_squads/draft_squad_players and
gold_marts.rpt__player_projected_points to already exist) - rpt__my_squad_projected is
a dbt VIEW, so it doesn't need dbt to run again afterwards; it just reads this script's
output fresh on every query.

Usage:
    python scripts/optimizer/compute_my_squad_effective_points.py
"""

import sys
from datetime import datetime, timezone
from pathlib import Path

import psycopg2
import psycopg2.extras

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402
from substitution import compute_effective_points

# Coupled to optimizer_planning_gws (3 as of 2026-08-19) and
# rpt__player_projected_points' next_gw/next_gw_plus_N column naming, same coupling
# optimize_squad.py already has.
GW_COLS = ["next_gw", "next_gw_plus_1", "next_gw_plus_2"]


def fetch_squad():
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )
    try:
        with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            # _points_if_fit, not the plain _points column - this script's own substitution
            # engine (compute_effective_points) does its own scenario-based play-probability
            # weighting from chance_of_playing below, so it needs the undiscounted rate as
            # input. The plain _points column is already play-probability-discounted at the
            # source (rpt__player_projected_points, added 2026-08-21) for every *other*
            # consumer (the optimizer's own selection, squad-builder, Metabase) - reading that
            # one here instead would double-discount every uncertain player.
            gw_select = ", ".join(f"pp.{col}_points_if_fit AS {col}_points" for col in GW_COLS)
            cur.execute(f"""
                SELECT
                    ms.player_id, ms.is_starting, ms.is_captain, ms.is_vice_captain,
                    ms.bench_order,
                    pp.position_short, pp.next_3_gws_total_points AS projected_points,
                    pp.chance_of_playing_next_round,
                    {gw_select}
                FROM public.draft_squad_players AS ms
                INNER JOIN public.draft_squads AS ds
                    ON ms.squad_id = ds.id AND ds.is_active
                INNER JOIN gold_marts.rpt__player_projected_points AS pp
                    ON ms.player_id = pp.player_id
            """)
            rows = cur.fetchall()
    finally:
        conn.close()
    return [dict(r) for r in rows]


def _substitution_input(squad, points_field):
    """Builds substitution.compute_effective_points()'s expected player-dict shape for
    one specific points horizon. Always reads chance_of_playing_next_round, for every
    horizon including next_gw itself (changed 2026-08-28, caught live - see below) -
    there is only ever one genuinely forward-looking play-probability signal available
    pre-deadline, and it always lives in next_round, not this_round."""
    return [
        {
            "player_id": p["player_id"],
            "position_short": p["position_short"],
            "is_starting": p["is_starting"],
            "is_captain": p["is_captain"],
            "is_vice_captain": p["is_vice_captain"],
            "bench_order": p["bench_order"],
            "chance_of_playing": p["chance_of_playing_next_round"],
            "points": p[points_field],
        }
        for p in squad
    ]


def compute_all_effective_points(squad):
    """Returns {player_id: {"effective_points": ..., "effective_next_gw_points": ...,
    ...}} - effective_points (the multi-gameweek total) is the SUM of the individual
    per-gameweek effective values, not an independent simulation over the combined
    total - see substitution.py's module docstring for why per-gameweek is the right
    unit (chance_of_playing is inherently single-gameweek information).

    next_gw used chance_of_playing_this_round here until 2026-08-28 (same original
    assumption rpt__player_projected_points' play_probability and the squad-builder
    frontend's fitness badge both had, and both got fixed the same day - see those two
    for the full story): this_round is pegged to FPL's own current_event, which stays on
    the just-finished gameweek right up until the NEXT gameweek's deadline passes -
    confirmed live against bootstrap-static's events[].is_current directly, alongside
    Matheus Nunes' real case (chance_of_playing_this_round = 100, a stale leftover;
    chance_of_playing_next_round = 75, matching real injury news dated the day before).
    next_gw's own points column is next_gw_points (this model's own next_gameweek CTE,
    slvr__events.is_next) - and next_round is exactly the field describing THAT
    gameweek, at any point in the deadline cycle, regardless of where current_event
    happens to sit. There is no distinct further-out signal beyond that (unchanged from
    before this fix - this_round was never actually filling that gap correctly either)."""
    per_gw = {}
    for col in GW_COLS:
        per_gw[col] = compute_effective_points(
            _substitution_input(squad, f"{col}_points")
        )

    result = {}
    for p in squad:
        pid = p["player_id"]
        result[pid] = {f"effective_{col}_points": per_gw[col][pid] for col in GW_COLS}
        result[pid]["effective_points"] = sum(
            per_gw[col][pid] for col in GW_COLS
        )
    return result


def ensure_effective_points_table(cur):
    """Create the output table if it doesn't exist (also used by bootstrap_db.py)."""
    gw_cols_sql = ", ".join(
        f"effective_{col}_points NUMERIC NOT NULL" for col in GW_COLS
    )
    cur.execute(f"""
        CREATE TABLE IF NOT EXISTS gold_marts.rpt__my_squad_effective_points (
            player_id INTEGER PRIMARY KEY,
            effective_points NUMERIC NOT NULL,
            {gw_cols_sql},
            run_at TIMESTAMPTZ NOT NULL
        )
    """)


def write_to_db(squad, effective_points):
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )
    try:
        with conn.cursor() as cur:
            ensure_effective_points_table(cur)
            cur.execute("TRUNCATE gold_marts.rpt__my_squad_effective_points")

            run_at = datetime.now(timezone.utc)
            gw_col_list = ", ".join(f"effective_{col}_points" for col in GW_COLS)
            rows = [
                (
                    p["player_id"],
                    effective_points[p["player_id"]]["effective_points"],
                    *(
                        effective_points[p["player_id"]][f"effective_{col}_points"]
                        for col in GW_COLS
                    ),
                    run_at,
                )
                for p in squad
            ]
            psycopg2.extras.execute_values(
                cur,
                f"""INSERT INTO gold_marts.rpt__my_squad_effective_points
                   (player_id, effective_points, {gw_col_list}, run_at)
                   VALUES %s""",
                rows,
            )
        conn.commit()
    finally:
        conn.close()


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    squad = fetch_squad()
    if len(squad) != 15:
        raise RuntimeError(
            f"Expected 15 squad players from the active draft squad, found {len(squad)}"
        )

    effective_points = compute_all_effective_points(squad)
    write_to_db(squad, effective_points)
    print(
        f"Written {len(squad)} players' effective points to "
        "gold_marts.rpt__my_squad_effective_points."
    )


if __name__ == "__main__":
    sys.exit(main())
