#!/usr/bin/env python
"""Optimal Squad: picks the best 15-man FPL squad, starting XI, and captain under
real budget/formation constraints, maximizing total projected starting-XI points over
the next few gameweeks (whatever rpt__player_projected_points' optimizer_planning_gws
var is currently set to - 3 as of 2026-08-19, deliberately not longer: anything can
change - injuries, rotation, form - over a longer horizon).

One combined MILP (PuLP + its bundled CBC solver) - squad selection, starting XI
selection, and captaincy are solved together, not as separate stages. This matters: a
naive two-stage approach (pick the 15 that maximize summed points, then pick the best
11 from those 15) values bench players as if they were going to play, which
systematically discourages picking expensive premium players (an early version of this
script did exactly that, and its output visibly lacked the actual best player in the
pool - see git history). Bench players contribute *nothing* to this model's objective,
exactly like reality, so premiums get picked when they're actually worth their price,
and squad-filler goes to the cheapest players that satisfy the remaining
position/budget/club-limit constraints - also realistic.

Constraints:
  - Squad: 15 players (2 GKP, 5 DEF, 5 MID, 3 FWD), total price <= budget, max 3 from
    any one real club.
  - Starting XI: exactly 11 of the 15 (1 GKP, 3-5 DEF, 2-5 MID, 1-3 FWD - valid FPL
    formations), each a subset of the squad.
  - Captain: exactly 1 starter, whose projected points count double.
  - Candidates: available (status = 'a') AND trust_weight >= MIN_CANDIDATE_TRUST. The
    point of the bar (added 2026-08-19) is squad-selection *risk*,
    a different concern from the projection itself: rpt__player_projected_points'
    shrinkage already makes an unproven player's number defensible relative to their
    own limited sample, but "will they even get minutes" still matters as much as
    "what's their rate if they do."
    Was a binary is_established flag (trust_weight >= 1.0) until 2026-09-22. The
    cliff was doing the
    wrong work - Brobbey (trust 0.89, projecting 13.51 over 3 gameweeks at 5.7m) and
    Barry (0.93, 5 starts, 417 minutes) were both excluded, while Nketiah qualified
    at exactly 1.00 on 175 minutes and projected 4.90; so were the cheap, low-owned
    starters a differential hunt exists to surface (see MIN_CANDIDATE_TRUST). A bar
    keeps
    the real intent - no 0-minute punts - without pretending 0.99 and 0.60 are the same
    thing. Pass --min-trust to move it, or --include-unestablished (an alias for
    --min-trust 0) for the whole pool.

Reads gold_marts.rpt__player_projected_points
(dbt/models/gold/marts/optimizer_mart/) - a stable "player -> projected points"
interface deliberately decoupled from how those points are computed, so this script
doesn't need to change once real GW1 form data lands (that model's own recency-signal
formula self-corrects automatically), or if a proper prediction model eventually
replaces the current heuristic (see that model's docstring).

Writes its pick to gold_marts.rpt__optimizer_squad_pick (replacing any previous run's
rows) so it's queryable alongside gold_marts.rpt__my_squad_projected for a direct
comparison against
your own squad - see write_to_db()'s docstring. Pass --no-write to skip this.

Usage:
    python scripts/optimizer/optimize_squad.py             # default 100.0m budget
    python scripts/optimizer/optimize_squad.py --budget 99.5
    python scripts/optimizer/optimize_squad.py --exclude 123,456  # exclude player IDs
    python scripts/optimizer/optimize_squad.py --no-write   # skip writing to DB
    python scripts/optimizer/optimize_squad.py --include-unestablished
    python scripts/optimizer/optimize_squad.py --min-trust 0.9
"""

import argparse
import sys
from datetime import datetime, timezone
from pathlib import Path

import psycopg2
import psycopg2.extras
import pulp

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402
from substitution import compute_effective_points

SQUAD_SIZE = 15
SQUAD_POSITION_LIMITS = {"GKP": 2, "DEF": 5, "MID": 5, "FWD": 3}
MAX_PLAYERS_PER_TEAM = 3
DEFAULT_BUDGET = 100.0

STARTING_XI_SIZE = 11
XI_POSITION_MIN = {"GKP": 1, "DEF": 3, "MID": 2, "FWD": 1}
XI_POSITION_MAX = {"GKP": 1, "DEF": 5, "MID": 5, "FWD": 3}


# How much of rpt__player_projected_points' trust_weight a player needs before the
# optimizer will consider him at all (see the module docstring for why this replaced the
# binary is_established flag on 2026-09-22).
#
# 0.5, not 0.85: a lower bar keeps differentials in the pool.
# trust_weight is capped at optimizer_non_top_priced_trust_cap (0.6) for anyone who
# isn't the most expensive player at their own club and position - the market's read on
# who starts, and exactly the read a differential hunt exists to disagree with. Measured
# 2026-09-22 across the 0.5-0.99 band: King (Fulham, 5.5m, 425 minutes, 2.4% owned,
# projecting 13.73 over 3 gameweeks), Thomas (Coventry, 4.0m, 437 minutes), Dasilva
# (4.0m, 444 minutes, 0.7% owned), Kostoulas, Belloumi - all real starters, all
# previously invisible to this script.
#
# 0.5 still excludes the punts, which is what the bar was for: the sub-0.4 bands are 141
# available players averaging 9-70 minutes and projecting ~0. Their projections are also
# already discounted twice by trust_weight (the rate is shrunk toward the position
# baseline, then the result is multiplied by it again), so a low-trust player has to be
# genuinely good value to beat a trusted one here.
MIN_CANDIDATE_TRUST = 0.5


def fetch_available_players(exclude_ids, min_trust=MIN_CANDIDATE_TRUST):
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )
    try:
        with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            # next_3_gws_total_points and the individual next_gw*_points columns are
            # coupled to rpt__player_projected_points' optimizer_planning_gws dbt var
            # (3 as of 2026-08-19) - the total is aliased to the generic
            # "projected_points" so the optimize()/print_squad() logic doesn't need to
            # know the exact horizon, but write_to_db() below surfaces the per-gameweek
            # breakdown too (added 2026-08-19 - "projected_points is for which
            # gameweek, all three?" is a fair question the combined total alone
            # doesn't answer).
            #
            # Trust floor (see MIN_CANDIDATE_TRUST and the module docstring): excludes
            # players with too little playing time to trust as a squad pick, regardless
            # of how reasonable their shrunk projection looks. min_trust 0 = whole pool.
            cur.execute(f"""
                SELECT player_id, web_name, team_id, team_name, position_short, price,
                       next_3_gws_total_points AS projected_points,
                       next_gw_number, next_gw_points, next_gw_points_if_fit,
                       next_gw_plus_1_number, next_gw_plus_1_points, next_gw_plus_1_points_if_fit,
                       next_gw_plus_2_number, next_gw_plus_2_points, next_gw_plus_2_points_if_fit,
                       chance_of_playing_next_round
                FROM gold_marts.rpt__player_projected_points
                WHERE status = 'a'
                  AND trust_weight >= %s
            """, (min_trust,))
            players = cur.fetchall()
    finally:
        conn.close()
    return [dict(p) for p in players if p["player_id"] not in exclude_ids]


# What a bench player's projection is worth in the objective, relative to a starter's
# (see the objective's own comment for why it isn't 0 any more).
BENCH_WEIGHT = 0.2


def optimize(players, budget, bench_weight=BENCH_WEIGHT, include_ids=None):
    """Jointly pick the 15-man squad, the 11 starters, and the captain.

    Returns (squad, starters, bench, captain). See module docstring for why this is
    one combined MILP rather than "pick 15 to maximize summed points, then pick 11 of
    those" - the latter mis-values bench players as if they were going to play.
    """
    prob = pulp.LpProblem("fpl_squad_and_xi", pulp.LpMaximize)
    projected = {p["player_id"]: float(p["projected_points"] or 0) for p in players}
    # Captain's doubling is scored against next_gw_points specifically, not the combined
    # multi-gameweek projected_points (changed 2026-08-21): captaincy gets
    # re-picked every week before each deadline in real FPL anyway, and a captain who blanks
    # or gets injured this week isn't guaranteed anything in future weeks - optimizing the
    # doubling bonus against a 3-gameweek total was picking whoever's *best over the whole
    # window* to captain, which isn't the same question as "who's the best captain for the
    # single upcoming gameweek this pick is actually for." Squad/XI selection still uses the
    # full multi-gameweek projected_points (you're choosing who to *own* across the window,
    # a genuinely different decision from who to captain this week).
    next_gw_points = {
        p["player_id"]: float(p.get("next_gw_points") or 0) for p in players
    }

    in_squad = {
        p["player_id"]: pulp.LpVariable(f"squad_{p['player_id']}", cat="Binary")
        for p in players
    }
    in_xi = {
        p["player_id"]: pulp.LpVariable(f"xi_{p['player_id']}", cat="Binary")
        for p in players
    }
    is_captain = {
        p["player_id"]: pulp.LpVariable(f"cap_{p['player_id']}", cat="Binary")
        for p in players
    }

    # Bench players (in_squad but not in_xi) are worth a fraction of their projection,
    # not nothing (changed 2026-09-22). They only score when an auto-substitution brings
    # them on, so they must stay worth far less than a starter - that asymmetry is what
    # lets a premium be worth its price instead of being crowded out by squad-filler.
    # But at exactly zero the solver was INDIFFERENT between any two benches costing the
    # same, and picked arbitrarily: on this day's wildcard it took Georginio and Zirkzee
    # (10.6m, projecting 2.87 and 2.43) over cheaper players projecting more, and left
    # 0.7m of the budget unspent because nothing in the objective wanted it.
    #
    # BENCH_WEIGHT is a judgement, not a measurement: a bench player needs a starter to
    # not play before he scores at all, so a fifth of face value is a deliberately
    # conservative stand-in for that chance. Tunable via --bench-weight; 0 restores the
    # old behaviour exactly.
    prob += (
        pulp.lpSum(in_xi[pid] * projected[pid] for pid in projected)
        + pulp.lpSum(is_captain[pid] * next_gw_points[pid] for pid in next_gw_points)
        + bench_weight
        * pulp.lpSum(
            (in_squad[pid] - in_xi[pid]) * projected[pid] for pid in projected
        )
    )

    # Forced picks (--include): in the squad, but the solver still decides whether they
    # start and everything around them. A player who isn't in the candidate pool at all
    # (injured, or below --min-trust) can't be forced in, and saying so beats silently
    # solving without him.
    for pid in include_ids or ():
        if pid not in in_squad:
            raise RuntimeError(
                f"Player {pid} can't be forced in - not in the candidate pool "
                "(injured, or below --min-trust)."
            )
        prob += in_squad[pid] == 1

    prob += pulp.lpSum(in_squad.values()) == SQUAD_SIZE
    prob += (
        pulp.lpSum(in_squad[p["player_id"]] * float(p["price"]) for p in players)
        <= budget
    )
    prob += pulp.lpSum(in_xi.values()) == STARTING_XI_SIZE
    prob += pulp.lpSum(is_captain.values()) == 1

    for p in players:
        pid = p["player_id"]
        prob += in_xi[pid] <= in_squad[pid]  # can only start if in the squad
        prob += is_captain[pid] <= in_xi[pid]  # captain must be a starter

    for position, limit in SQUAD_POSITION_LIMITS.items():
        squad_count = pulp.lpSum(
            in_squad[p["player_id"]] for p in players if p["position_short"] == position
        )
        prob += squad_count == limit
        xi_count = pulp.lpSum(
            in_xi[p["player_id"]] for p in players if p["position_short"] == position
        )
        prob += xi_count >= XI_POSITION_MIN[position]
        prob += xi_count <= XI_POSITION_MAX[position]

    team_ids = {p["team_id"] for p in players}
    for team_id in team_ids:
        team_count = pulp.lpSum(
            in_squad[p["player_id"]] for p in players if p["team_id"] == team_id
        )
        prob += team_count <= MAX_PLAYERS_PER_TEAM

    # PULP_CBC_CMD (not the newer COIN_CMD) deliberately - it uses the CBC binary
    # bundled with the pulp package itself, no separate system install needed.
    # COIN_CMD is the "current" API but requires cbc.exe already on PATH.
    status = prob.solve(pulp.PULP_CBC_CMD(msg=0))
    if pulp.LpStatus[status] != "Optimal":
        raise RuntimeError(f"Optimization infeasible: {pulp.LpStatus[status]}")

    squad = [p for p in players if in_squad[p["player_id"]].value() == 1]
    starters = [p for p in players if in_xi[p["player_id"]].value() == 1]
    bench = [p for p in squad if p not in starters]
    # Bench priority order (1st/2nd/3rd outfield sub) for
    # substitution.compute_effective_points() - the optimizer has no real manager
    # preference to draw on (unlike your actual squad's hand-entered bench_order), so
    # it ranks its own bench by projected_points descending, the same "best player
    # first" logic the MILP itself optimizes for. GK bench needs no ranking - only
    # one keeper sub slot exists.
    outfield_bench = sorted(
        (p for p in bench if p["position_short"] != "GKP"),
        key=lambda p: float(p["projected_points"] or 0),
        reverse=True,
    )
    for i, p in enumerate(outfield_bench, start=1):
        p["bench_order"] = i
    captain = next(p for p in players if is_captain[p["player_id"]].value() == 1)
    # Vice-captain: not part of the MILP itself (their points only matter in the edge
    # case where the captain doesn't play THIS gameweek, which this projection-only model
    # has no way to predict) - the standard, defensible policy is the next-best starter by
    # next_gw_points specifically, matching captaincy's own now-single-gameweek horizon
    # (changed 2026-08-21 alongside the captain objective above).
    vice_captain = max(
        (p for p in starters if p["player_id"] != captain["player_id"]),
        key=lambda p: float(p.get("next_gw_points") or 0),
    )
    return squad, starters, bench, captain, vice_captain


def print_squad(squad, starters, bench, captain, vice_captain, budget):
    starter_ids = {p["player_id"] for p in starters}
    total_price = sum(float(p["price"]) for p in squad)
    xi_points = sum(float(p["projected_points"] or 0) for p in starters)
    # Captain's *next gameweek* points double, not their full multi-gameweek total - matches
    # the objective this pick was actually optimized for (see optimize()'s own comment).
    xi_points += float(captain.get("next_gw_points") or 0)

    print(
        f"Squad ({len(squad)} players, £{total_price:.1f}m / £{budget:.1f}m budget):\n"
    )
    for position in ["GKP", "DEF", "MID", "FWD"]:
        position_players = sorted(
            (p for p in squad if p["position_short"] == position),
            key=lambda p: float(p["projected_points"] or 0),
            reverse=True,
        )
        print(f"  {position}:")
        for p in position_players:
            mark = "*" if p["player_id"] in starter_ids else " "
            role = " (C)" if p["player_id"] == captain["player_id"] else ""
            role = " (VC)" if p["player_id"] == vice_captain["player_id"] else role
            proj = float(p["projected_points"] or 0)
            print(
                f"    {mark} {p['web_name']:<20} {p['team_name']:<20} "
                f"£{float(p['price']):.1f}m  proj(3gw)={proj:.2f}{role}"
            )
    print(
        f"\nProjected starting XI (next 3 GWs) + captain's next-GW bonus: {xi_points:.2f}"
    )
    print("(* = starting XI, C = captain, VC = vice-captain, unmarked = bench)")
    print(f"Bench: {', '.join(p['web_name'] for p in bench)}")


def fetch_ai_team_budget():
    """The AI team's real wildcard budget: what its current squad would actually sell
    for (gold_marts.rpt__my_squad_sell_prices, FPL's half-the-rise rule) plus its bank.

    The default --budget since 2026-09-22. It used to be a flat DEFAULT_BUDGET (100.0m),
    which the AI team couldn't actually spend - it had 99.4m once its losses on sold
    players were counted - so every scheduled pick was built on money that didn't exist.
    Falls back to DEFAULT_BUDGET when there's no AI squad to value yet (pre-GW1, or no
    AI_TEAM_ID configured)."""
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )
    try:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT
                    (SELECT SUM(sell_price) FROM gold_marts.rpt__my_squad_sell_prices
                     WHERE team_label = 'optimizer')
                    + (SELECT bank FROM gold_star.dim__my_team
                       WHERE team_label = 'optimizer')
            """)
            value = cur.fetchone()[0]
    finally:
        conn.close()
    return round(float(value), 1) if value is not None else DEFAULT_BUDGET


# Where the two kinds of pick live (split 2026-09-23, replacing a one-day-old lock):
#  - PICK_TABLE: the optimizer's own suggestion, rewritten by every scheduled run so it
#    always reflects today's prices, injuries and projections.
#  - PLANNED_TABLE: a pick shaped by hand (--include/--exclude, or --plan) - the squad
#    you've actually decided on. The scheduled run never touches it.
# Before the split, both shared PICK_TABLE and the daily run silently overwrote a
# planned GW6 wildcard squad with a default pick. A lock fixed that but froze the daily
# suggestion for weeks; two tables keep both visible.
PICK_TABLE = "rpt__optimizer_squad_pick"
PLANNED_TABLE = "rpt__optimizer_planned_squad"


def ensure_pick_table(cur, table=PICK_TABLE):
    """Create one of the pick tables if it doesn't exist (also used by bootstrap_db.py)."""
    gw_cols = ["next_gw", "next_gw_plus_1", "next_gw_plus_2"]
    gw_cols_sql = ", ".join(
        f"{col}_number INTEGER, {col}_points NUMERIC NOT NULL, "
        f"effective_{col}_points NUMERIC NOT NULL"
        for col in gw_cols
    )
    cur.execute(f"""
        CREATE TABLE IF NOT EXISTS gold_marts.{table} (
            player_id INTEGER NOT NULL,
            gameweek INTEGER NOT NULL,
            web_name TEXT NOT NULL,
            team_name TEXT NOT NULL,
            position_short TEXT NOT NULL,
            price NUMERIC NOT NULL,
            is_starting BOOLEAN NOT NULL,
            is_captain BOOLEAN NOT NULL,
            is_vice_captain BOOLEAN NOT NULL,
            {gw_cols_sql},
            projected_points NUMERIC NOT NULL,
            effective_points NUMERIC NOT NULL,
            budget NUMERIC NOT NULL,
            squad_total_price NUMERIC NOT NULL,
            squad_remaining_budget NUMERIC NOT NULL,
            squad_total_effective_points NUMERIC NOT NULL,
            run_at TIMESTAMPTZ NOT NULL,
            PRIMARY KEY (player_id, gameweek)
        )
    """)


def write_to_db(
    squad, starters, bench, captain, vice_captain, budget, table=PICK_TABLE
):
    """Persist the optimizer's pick to gold_marts.rpt__optimizer_squad_pick, so it's
    queryable alongside gold_marts.rpt__my_squad_projected (your active draft squad) for a
    direct model-vs-your-picks comparison, without re-running this script and reading
    output.

    Deliberately NOT a dbt model - dbt can't run a MILP solver, so this is the one table
    in gold_marts populated by a script writing directly to Postgres rather than by
    `dbt build`. Documented as a dbt source
    (dbt/models/gold/marts/optimizer_mart/sources.yml) for exactly this reason - dbt
    docs should still know it exists even though dbt doesn't own it.

    Keyed by (player_id, gameweek) - added 2026-08-19 so a scheduled run accumulates one
    row set per gameweek instead of overwriting the previous run, which is what makes a
    week-to-week "what did the optimizer pick for GW n" comparison possible at all.
    gameweek is next_gw_number (the upcoming gameweek this pick is *for*) - the same
    value across every player in a given run, since it comes from
    rpt__player_projected_points' single global "next gameweek" CTE. Re-running within
    the same gameweek replaces only that gameweek's rows (DELETE WHERE gameweek = ...),
    so it stays idempotent without destroying prior weeks' history.
    """
    starter_ids = {p["player_id"] for p in starters}
    gameweek = next(
        (p["next_gw_number"] for p in squad if p["next_gw_number"] is not None), None
    )
    if gameweek is None:
        raise RuntimeError(
            "Can't determine the current gameweek (next_gw_number) from the squad - "
            "not writing a pick with no gameweek to key it by."
        )
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
    )
    try:
        with conn.cursor() as cur:
            # GW_COLS: the three individual-gameweek columns fetch_available_players()
            # pulled from rpt__player_projected_points, hardcoded here the same way
            # next_3_gws_total_points is above - coupled to optimizer_planning_gws=3.
            gw_cols = ["next_gw", "next_gw_plus_1", "next_gw_plus_2"]

            ensure_pick_table(cur, table)
            # A short-lived `locked` column (2026-09-22) stopped the daily run from
            # overwriting a deliberate pick, but it also froze the daily suggestion
            # until the deadline. Deliberate picks now go to
            # their own table (see PLANNED_TABLE), so the column has nothing left to do.
            cur.execute(
                "ALTER TABLE gold_marts.rpt__optimizer_squad_pick "
                "DROP COLUMN IF EXISTS locked"
            )

            cur.execute(
                f"DELETE FROM gold_marts.{table} WHERE gameweek = %s",
                (gameweek,),
            )

            run_at = datetime.now(timezone.utc)
            squad_total_price = sum(float(p["price"]) for p in squad)

            # Real bench points modeled (2026-08-19), not a flat 0 - see
            # substitution.py's module docstring for the actual FPL auto-sub rule this
            # replicates. Run once per individual gameweek column (chance_of_playing is
            # inherently single-gameweek information) - every horizon reads
            # chance_of_playing_next_round (changed 2026-08-28, caught live: this_round is
            # pegged to FPL's own current_event, which stays on the just-finished gameweek
            # right up until the NEXT gameweek's deadline passes, so it's stale/moot
            # pre-deadline, not a signal about next_gw despite the name - see
            # rpt__player_projected_points' schema.yml doc for the full story and the real
            # case that caught it, Matheus Nunes). The combined projected_points horizon's
            # effective value is the SUM of the per-gameweek effective values below, not an
            # independent simulation over a blended multi-gameweek total.
            # _if_fit fields, not the plain play_probability-discounted ones - compute_effective_points
            # does its own scenario-based chance_of_playing weighting below, so feeding it an
            # already-discounted number double-discounts (caught 2026-08-21, same bug already
            # fixed in compute_my_squad_effective_points.py but missed here).
            def substitution_input(points_field):
                return [
                    {
                        "player_id": p["player_id"],
                        "position_short": p["position_short"],
                        "is_starting": p["player_id"] in starter_ids,
                        "is_captain": p["player_id"] == captain["player_id"],
                        "is_vice_captain": p["player_id"] == vice_captain["player_id"],
                        "bench_order": p.get("bench_order"),
                        "chance_of_playing": p.get("chance_of_playing_next_round"),
                        "points": float(p[points_field] or 0),
                    }
                    for p in squad
                ]

            effective_by_col = {
                col: compute_effective_points(substitution_input(f"{col}_points_if_fit"))
                for col in gw_cols
            }
            effective_total = {
                p["player_id"]: sum(
                    effective_by_col[col][p["player_id"]] for col in gw_cols
                )
                for p in squad
            }
            squad_total_effective_points = sum(effective_total.values())

            rows = []
            for p in squad:
                is_starting = p["player_id"] in starter_ids
                is_cap = p["player_id"] == captain["player_id"]
                is_vc = p["player_id"] == vice_captain["player_id"]
                proj = float(p["projected_points"] or 0)
                gw_values = []
                for col in gw_cols:
                    gw_values.append(p[f"{col}_number"])
                    gw_values.append(float(p[f"{col}_points"] or 0))
                    gw_values.append(effective_by_col[col][p["player_id"]])
                rows.append(
                    (
                        p["player_id"],
                        gameweek,
                        p["web_name"],
                        p["team_name"],
                        p["position_short"],
                        float(p["price"]),
                        is_starting,
                        is_cap,
                        is_vc,
                        *gw_values,
                        proj,
                        effective_total[p["player_id"]],
                        budget,
                        squad_total_price,
                        budget - squad_total_price,
                        squad_total_effective_points,
                        run_at,
                    )
                )

            gw_col_list = ", ".join(
                f"{col}_number, {col}_points, effective_{col}_points" for col in gw_cols
            )
            psycopg2.extras.execute_values(
                cur,
                f"""INSERT INTO gold_marts.{table}
                   (player_id, gameweek, web_name, team_name, position_short, price,
                    is_starting, is_captain, is_vice_captain, {gw_col_list},
                    projected_points, effective_points, budget, squad_total_price,
                    squad_remaining_budget, squad_total_effective_points, run_at)
                   VALUES %s""",
                rows,
            )
        conn.commit()
    finally:
        conn.close()


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--budget",
        type=float,
        default=None,
        help=(
            "total squad budget in £m (default: the AI team's real sell value plus "
            f"bank, or {DEFAULT_BUDGET} if there's no AI squad yet)"
        ),
    )
    parser.add_argument(
        "--plan",
        action="store_true",
        help=(
            f"write to {PLANNED_TABLE} (your planned squad) instead of {PICK_TABLE} "
            "(the daily suggestion) - implied by --include or --exclude"
        ),
    )
    parser.add_argument(
        "--exclude",
        type=str,
        default="",
        help="comma-separated player IDs to exclude (e.g. injured players)",
    )
    parser.add_argument(
        "--no-write",
        action="store_true",
        help="skip writing the pick to gold_marts.rpt__optimizer_squad_pick",
    )
    parser.add_argument(
        "--min-trust",
        type=float,
        default=MIN_CANDIDATE_TRUST,
        help=(
            "minimum rpt__player_projected_points.trust_weight to consider a player "
            f"(default {MIN_CANDIDATE_TRUST}); 0 includes the whole pool"
        ),
    )
    parser.add_argument(
        "--include-unestablished",
        action="store_true",
        help="alias for --min-trust 0 - consider every available player",
    )
    parser.add_argument(
        "--include",
        type=str,
        default="",
        help=(
            "comma-separated player IDs to force into the squad - for 'keep him and "
            "re-run' questions (added 2026-09-22)"
        ),
    )
    parser.add_argument(
        "--bench-weight",
        type=float,
        default=BENCH_WEIGHT,
        help=(
            "what a bench player's projection is worth against a starter's "
            f"(default {BENCH_WEIGHT}); 0 ignores the bench entirely"
        ),
    )
    return parser.parse_args()


def main():
    # Windows terminals commonly default stdout to cp1252, which can't encode "£" -
    # reconfigure rather than avoid the symbol, since price is naturally GBP throughout.
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    args = parse_args()
    exclude_ids = {int(x.strip()) for x in args.exclude.split(",") if x.strip()}

    min_trust = 0.0 if args.include_unestablished else args.min_trust
    players = fetch_available_players(exclude_ids, min_trust)
    if len(players) < SQUAD_SIZE:
        raise RuntimeError(
            f"Only {len(players)} available players found - need at least {SQUAD_SIZE}"
        )

    include_ids = {int(x.strip()) for x in args.include.split(",") if x.strip()}
    budget = args.budget if args.budget is not None else fetch_ai_team_budget()
    squad, starters, bench, captain, vice_captain = optimize(
        players, budget, args.bench_weight, include_ids
    )
    print_squad(squad, starters, bench, captain, vice_captain, budget)

    if not args.no_write:
        # A pick shaped by hand (players forced in or out) is a decision, not a
        # suggestion - it goes to the planned table, which the daily scheduled run
        # (never passing either flag) can't reach.
        planned = args.plan or bool(include_ids) or bool(exclude_ids)
        table = PLANNED_TABLE if planned else PICK_TABLE
        write_to_db(
            squad, starters, bench, captain, vice_captain, budget, table=table
        )
        print(f"\nWritten to gold_marts.{table}.")


if __name__ == "__main__":
    sys.exit(main())
