#!/usr/bin/env python
"""Squad-builder API: backend for the drag-and-drop draft-squad UI (Phase 11,
2026-08-20). Serves the static frontend (static/) and a small JSON
API over public.draft_squads/draft_squad_players (see
scripts/squad_builder/draft_tables.py for the table DDL).

Whichever squad has is_active = true is the one gold_marts.int_active_squad (dbt) and
compute_my_squad_effective_points.py read - see those for the read side. This file is
the only place that writes to draft_squads/draft_squad_players.

Run directly (matches this project's other scripts):
    python scripts/squad_builder/api.py
or via `docker compose up -d squad-builder` (see docker-compose.yml) - the container
runs this same module under uvicorn.
"""

import sys
from contextlib import contextmanager
from pathlib import Path
from typing import Optional

import psycopg2
import psycopg2.extras
from fastapi import FastAPI, HTTPException
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

sys.path.insert(
    0, str(Path(__file__).parent.parent)
)  # scripts/ — for the shared config module
from config import settings  # noqa: E402

# Reused, not redefined - the same real FPL constraints optimize_squad.py enforces, so a
# squad the builder accepts is a squad optimize_squad.py would also accept as valid input.
sys.path.insert(0, str(Path(__file__).parent.parent / "optimizer"))
from optimize_squad import (  # noqa: E402
    DEFAULT_BUDGET,
    MAX_PLAYERS_PER_TEAM,
    SQUAD_POSITION_LIMITS,
    SQUAD_SIZE,
    STARTING_XI_SIZE,
    XI_POSITION_MAX,
    XI_POSITION_MIN,
)
import compute_my_squad_effective_points  # noqa: E402

# next_3_gws_total_points, not a dynamically-rendered column name - same fixed literal
# compute_my_squad_effective_points.py already uses, coupled to optimizer_planning_gws
# (3 as of 2026-08-19) the same way.
PROJECTED_POINTS_COL = "next_3_gws_total_points"

# Same fixed 3 gameweeks (next_gw/next_gw_plus_1/next_gw_plus_2) compute_my_squad_effective_points.py
# already reads - "next" is relative to whatever gameweek is actually current, so this slides
# forward automatically as gameweeks pass; no date logic needed here.
GW_COLS = ["next_gw", "next_gw_plus_1", "next_gw_plus_2"]
GW_SELECT = ", ".join(f"pp.{col}_number, pp.{col}_points" for col in GW_COLS)
# Same GW columns, unprefixed - for querying rpt__my_optimizer_projected directly (no "pp."
# alias there, unlike fetch_pool/get_squad's queries against rpt__player_projected_points).
GW_SELECT_PLAIN = ", ".join(f"{col}_number, {col}_points" for col in GW_COLS)

app = FastAPI(title="FPL Squad Builder")

# Cap on concurrent draft squads (added 2026-08-24, raised 2026-09-03 to make
# room for running several wildcard variants side by side) - enforced server-side in
# create_squad/duplicate_squad, not just a frontend affordance - delete one to make room.
MAX_DRAFT_SQUADS = 10


def fetch_squad_players_by_team(conn, team_id: int):
    """A tracked team's current 15 players (gold_marts.rpt__my_current_squad, keyed by
    team_id) shaped as PlayerAssignment-like dicts. Shared by fetch_real_squad_players
    (FPL_TEAM_ID) and /api/ai-squad (AI_TEAM_ID) - the view itself carries both team_ids,
    see its own comment. Correctly empty (and callers should treat that as "not seedable
    yet") until GW1 has been played for that team - see rpt__my_current_squad's own
    comment on why."""
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT player_id, squad_position, is_captain, is_vice_captain
            FROM gold_marts.rpt__my_current_squad
            WHERE team_id = %s
            ORDER BY squad_position
            """,
            (team_id,),
        )
        return cur.fetchall()


def fetch_real_squad_players(conn):
    """Your real, live squad's current 15 players - scoped to FPL_TEAM_ID, not AI_TEAM_ID
    (the separate optimizer-tracking account, see /api/ai-squad) - for seeding a new draft
    from it and for /api/real-squad."""
    if not settings.fpl_team_id:
        raise HTTPException(400, "FPL_TEAM_ID isn't configured - can't identify your real squad.")
    return fetch_squad_players_by_team(conn, int(settings.fpl_team_id))


def fetch_purchase_prices(conn, squad_id: int) -> dict:
    """player_id -> purchase_price for this squad's current rows - the cost basis
    validate_players' budget check compares against instead of today's live price. See
    purchase_price's own column comment (draft_tables.py) for why."""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT player_id, purchase_price FROM public.draft_squad_players WHERE squad_id = %s",
            (squad_id,),
        )
        return {row["player_id"]: row["purchase_price"] for row in cur.fetchall()}


@contextmanager
def get_conn():
    conn = psycopg2.connect(
        host=settings.postgres_host,
        port=settings.postgres_port,
        dbname=settings.postgres_db,
        user=settings.postgres_user,
        password=settings.postgres_password,
        cursor_factory=psycopg2.extras.RealDictCursor,
    )
    try:
        yield conn
    finally:
        conn.close()


class PlayerAssignment(BaseModel):
    player_id: int
    is_starting: bool = False
    is_captain: bool = False
    is_vice_captain: bool = False
    bench_order: Optional[int] = None
    # What was actually paid for this player (£m) - added 2026-08-28 as a manual override
    # alongside purchase_price's automatic carry-forward, since real historical purchase
    # prices aren't recoverable from FPL's API (see purchase_price's own column comment in
    # draft_tables.py: the one endpoint that has them, /my-team/, blocks scripted
    # logins). None means "use whatever this squad already has on file for this player, or
    # today's price if it's a new addition" - see validate_players' own comment on precedence.
    purchase_price: Optional[float] = None


class SquadCreate(BaseModel):
    name: str
    # Pre-fills the new squad with your real, live squad's current 15 players (added
    # 2026-08-24) instead of leaving it empty - lets a draft represent "what changes would
    # I make to my current squad" rather than a from-scratch build.
    seed_from_real: bool = False


VALID_CHIPS = {"wildcard", "free_hit", "bench_boost", "triple_captain"}


class ValidateRequest(BaseModel):
    players: list[PlayerAssignment]
    # Which squad this is validating a state for, if any - lets the budget check use that
    # squad's purchase prices (see validate_players) instead of assuming every player is a
    # fresh from-scratch buy. Omitted/null for the from-scratch builder flows that have no
    # squad yet.
    squad_id: Optional[int] = None


class SquadUpdate(BaseModel):
    name: Optional[str] = None
    players: Optional[list[PlayerAssignment]] = None
    active_chip: Optional[str] = None


def _purchase_price_for(p: "PlayerAssignment", purchase_prices: dict, pool_by_id: dict):
    """The single precedence rule for what a player's cost-basis purchase_price should be,
    shared between validate_players' budget check and update_squad's INSERT (added
    2026-08-28, code-review: these two were reimplementing the same precedence slightly
    differently, and update_squad's own version used dict.get()'s default - which only
    covers a MISSING key, not a present-but-NULL value - so a NULL row (e.g. an old Free
    Hit round-trip predating that snapshot table's own purchase_price column) kept
    propagating NULL forever instead of ever healing. `is not None` throughout, not
    truthiness (`or`), so a genuine purchase_price of 0 - unlikely for a real FPL player,
    but not a case to silently mishandle - isn't treated as "missing" either.

    Precedence: 1) an explicit PlayerAssignment.purchase_price (a manual "what I actually
    paid" override from the frontend's paid-btn edit), 2) purchase_prices[player_id] (this
    squad's own stored cost basis, when present and non-null - a price rise on a player
    you already hold shouldn't read as "over budget", since real FPL's bank only moves on
    actual transfers), 3) the live pool price (a genuinely new addition, or a NULL-healing
    fallback, same as what buying it now would actually cost)."""
    if p.purchase_price is not None:
        return p.purchase_price
    existing = purchase_prices.get(p.player_id)
    if existing is not None:
        return existing
    return pool_by_id[p.player_id]["price"]


def validate_players(
    players: list[PlayerAssignment], pool_by_id: dict, purchase_prices: Optional[dict] = None
) -> list[str]:
    """Same constraints optimize_squad.py's MILP enforces as hard constraints - see that
    module's SQUAD_SIZE/SQUAD_POSITION_LIMITS/MAX_PLAYERS_PER_TEAM/XI_POSITION_MIN/MAX.
    Returns a list of human-readable error strings; empty means valid.

    Budget check precedence per player: 1) an explicit PlayerAssignment.purchase_price (a
    manual "what I actually paid" override from the frontend's paid-btn edit), 2)
    purchase_prices[player_id] (this squad's own stored cost basis, when given - a price rise
    on a player you already hold shouldn't read as "over budget", since real FPL's bank only
    moves on actual transfers), 3) the live pool price (a genuinely new addition, same as what
    buying it now would actually cost). Callers with no squad context (e.g. the from-scratch
    /api/validate call) pass purchase_prices=None and fall straight to (1) then (3)."""
    errors = []

    if len(players) != SQUAD_SIZE:
        errors.append(f"Squad must have exactly {SQUAD_SIZE} players, got {len(players)}.")

    unknown = [p.player_id for p in players if p.player_id not in pool_by_id]
    if unknown:
        errors.append(f"Unknown player_id(s): {unknown}")
        # Can't check position/budget/team constraints against players not in the pool.
        players = [p for p in players if p.player_id in pool_by_id]

    if len(set(p.player_id for p in players)) != len(players):
        errors.append("Duplicate player_id in squad.")

    def budget_price(p):
        return float(_purchase_price_for(p, purchase_prices or {}, pool_by_id))

    total_price = sum(budget_price(p) for p in players)
    if total_price > DEFAULT_BUDGET:
        errors.append(f"Total price £{total_price:.1f}m exceeds budget £{DEFAULT_BUDGET:.1f}m.")

    position_counts: dict[str, int] = {}
    team_counts: dict[int, int] = {}
    for p in players:
        pool = pool_by_id[p.player_id]
        position_counts[pool["position_short"]] = (
            position_counts.get(pool["position_short"], 0) + 1
        )
        team_counts[pool["team_id"]] = team_counts.get(pool["team_id"], 0) + 1

    for position, limit in SQUAD_POSITION_LIMITS.items():
        if position_counts.get(position, 0) != limit:
            errors.append(
                f"Need exactly {limit} {position}, got {position_counts.get(position, 0)}."
            )

    for team_id, count in team_counts.items():
        if count > MAX_PLAYERS_PER_TEAM:
            team_name = next(
                (pool_by_id[p.player_id]["team_name"] for p in players
                 if pool_by_id[p.player_id]["team_id"] == team_id),
                team_id,
            )
            errors.append(
                f"Max {MAX_PLAYERS_PER_TEAM} players per club - {team_name} has {count}."
            )

    starters = [p for p in players if p.is_starting]
    if len(starters) != STARTING_XI_SIZE:
        errors.append(f"Starting XI must have exactly {STARTING_XI_SIZE} players, got {len(starters)}.")

    xi_position_counts: dict[str, int] = {}
    for p in starters:
        pos = pool_by_id[p.player_id]["position_short"]
        xi_position_counts[pos] = xi_position_counts.get(pos, 0) + 1
    for position, min_count in XI_POSITION_MIN.items():
        count = xi_position_counts.get(position, 0)
        max_count = XI_POSITION_MAX[position]
        if not (min_count <= count <= max_count):
            errors.append(
                f"Starting XI needs {min_count}-{max_count} {position}, got {count}."
            )

    captains = [p for p in players if p.is_captain]
    vices = [p for p in players if p.is_vice_captain]
    if len(captains) != 1:
        errors.append(f"Exactly one captain required, got {len(captains)}.")
    if len(vices) != 1:
        errors.append(f"Exactly one vice-captain required, got {len(vices)}.")
    if captains and vices and captains[0].player_id == vices[0].player_id:
        errors.append("Captain and vice-captain must be different players.")
    if any(not p.is_starting for p in captains):
        errors.append("Captain must be in the starting XI.")
    if any(not p.is_starting for p in vices):
        errors.append("Vice-captain must be in the starting XI.")

    return errors


def refresh_effective_points():
    """Keeps gold_marts.rpt__my_squad_effective_points in sync with whichever squad is
    now active, right after a save/activate - without this, rpt__my_squad_projected
    (an INNER JOIN against that table) silently drops any newly added player until the
    next scheduled pipeline run picks it up (confirmed 2026-08-20: a swapped-in player
    disappeared from rpt__my_squad_projected entirely, not just showed stale numbers).
    Best-effort: failure here doesn't fail the squad save/activate that triggered it -
    the daily pipeline will still catch up regardless. Returns an error string, or None
    on success."""
    try:
        compute_my_squad_effective_points.main()
        return None
    except Exception as e:
        return str(e)


def get_next_gameweek(cur):
    """The upcoming, not-yet-played gameweek - same source rpt__player_projected_points'
    own next_gameweek CTE and /api/players/{id}/fixtures already use."""
    cur.execute("SELECT gameweek FROM silver.slvr__events WHERE is_next")
    row = cur.fetchone()
    return row["gameweek"] if row else None


def maybe_clear_stale_chip(conn, squad_id):
    """Clears a squad's planned chip once its gameweek has passed - real FPL chips (Wildcard,
    Free Hit, Bench Boost, Triple Captain) are each played for one specific gameweek, not an
    indefinite state (FPL has two sets of chips each season -
    each half-season window has its own 2 of each; a chip label that never cleared after its
    gameweek would keep suppressing hit costs, or showing e.g. "Bench Boost active", for
    every later transfer indefinitely). Checked on every squad read (get_squad/list_squads)
    rather than on a schedule - this planner has no background job of its own, so this means
    "the next time you look at it after the gameweek this was for has passed", not "the
    instant the final whistle blows."

    Free Hit specifically also reverts the squad itself back to its pre-chip snapshot (real
    FPL behavior, added 2026-08-24: "the revision should happen organically... the team
    should update back to original before the free hit team was selected"). The other three
    chips don't touch squad membership at all - "wildcard does not revert, all changes are
    permanent... they just do not incur hits" - only their own label clears.

    Only applies to the active squad ("only if the active squad is what use[d] the free
    hit") - real FPL only ever has one squad you're actually playing; a chip toggled on a
    non-active draft is just a hypothetical what-if, not something being "played" this
    gameweek, so it shouldn't get silently mutated by this background check. If that draft
    is later made active, the next read after that will evaluate it normally.

    Returns True if anything changed."""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT is_active, active_chip, active_chip_gameweek FROM public.draft_squads WHERE id = %s",
            (squad_id,),
        )
        squad = cur.fetchone()
        if (
            not squad
            or not squad["is_active"]
            or squad["active_chip"] is None
            or squad["active_chip_gameweek"] is None
        ):
            return False
        next_gw = get_next_gameweek(cur)
        if next_gw is not None and squad["active_chip_gameweek"] >= next_gw:
            return False  # the planned gameweek hasn't passed yet

        if squad["active_chip"] == "free_hit":
            cur.execute(
                "SELECT player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price "
                "FROM public.draft_squad_free_hit_snapshot WHERE squad_id = %s",
                (squad_id,),
            )
            snapshot = cur.fetchall()
            if snapshot:
                cur.execute("DELETE FROM public.draft_squad_players WHERE squad_id = %s", (squad_id,))
                cur.executemany(
                    """
                    INSERT INTO public.draft_squad_players
                        (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                    VALUES (%s, %s, %s, %s, %s, %s, %s)
                    """,
                    [
                        (squad_id, p["player_id"], p["is_starting"], p["is_captain"],
                         p["is_vice_captain"], p["bench_order"], p["purchase_price"])
                        for p in snapshot
                    ],
                )
                cur.execute("DELETE FROM public.draft_squad_free_hit_snapshot WHERE squad_id = %s", (squad_id,))
            # No snapshot to restore (shouldn't happen if it was set the same way it's set in
            # update_squad below) still clears the now-stale chip/gameweek below rather than
            # leaving the squad permanently stuck "on" a Free Hit whose gameweek has passed.

        cur.execute(
            "UPDATE public.draft_squads SET active_chip = NULL, active_chip_gameweek = NULL, updated_at = now() WHERE id = %s",
            (squad_id,),
        )
        conn.commit()
        return True


def fetch_season_start_prices(conn) -> dict:
    """player_id -> price at the start of the season (today's live price minus
    cost_change_start, FPL's own running total of price movement since day 1 - added
    2026-08-28, caught live: seeding a draft "from your real squad" stamped purchase_price
    at today's LIVE price, same wrong-by-design approximation the original migration
    backfill used, and for the same reason overstated the budget for anyone whose players
    had risen since - confirmed against a real case, De Cuyper bought at £4.5m, live price
    £4.6m, cost_change_start=1 (+£0.1m) recovers exactly £4.5m). Only correct for a player
    held since day 1 - a player added via a later transfer needs their actual transfer-day
    price, which this can't recover (no per-transaction price history exists) - but
    seed_from_real's own source (rpt__my_current_squad, gated on GW1+ having been played)
    means every seeded player's squad_position reflects last-played-gameweek picks, so this
    is a meaningfully better default than live price even though it isn't perfect for a
    team with mid-season transfers already made."""
    with conn.cursor() as cur:
        cur.execute("""
            SELECT DISTINCT ON (player_id) player_id, price, cost_change_start
            FROM silver.slvr__player_price_history
            ORDER BY player_id, fetched_at DESC
        """)
        return {
            row["player_id"]: float(row["price"]) - float(row["cost_change_start"]) / 10.0
            for row in cur.fetchall()
        }


def fetch_pool(conn) -> dict:
    with conn.cursor() as cur:
        # selected_by_percent (total ownership %) joined from gold_star.dim__players - not
        # already on rpt__player_projected_points, which has no reason to carry it (it's a
        # squad-builder-only sort/filter need, not something the optimizer or dbt reports use).
        # price_watch_status (rising_candidate/falling_candidate/rise/fall, NULL for
        # everyone else - added 2026-08-28) from rpt__price_change_watch,
        # which only carries a row for players with actual momentum - LEFT JOIN, not INNER,
        # so the (large) majority of players with no signal still show up in the pool.
        cur.execute(f"""
            SELECT pp.player_id, pp.web_name, pp.team_id, pp.team_name, pp.position_short,
                   pp.price, pp.{PROJECTED_POINTS_COL} AS projected_points, {GW_SELECT},
                   pp.status, pp.status_label, pp.chance_of_playing_this_round,
                   pp.chance_of_playing_next_round, dp.news,
                   dp.selected_by_percent AS ownership,
                   pcw.watch_status AS price_watch_status
            FROM gold_marts.rpt__player_projected_points AS pp
            INNER JOIN gold_star.dim__players AS dp ON dp.player_id = pp.player_id
            LEFT JOIN gold_marts.rpt__price_change_watch AS pcw ON pcw.player_id = pp.player_id
        """)
        return {row["player_id"]: row for row in cur.fetchall()}


@app.get("/api/players")
def list_players():
    with get_conn() as conn:
        return list(fetch_pool(conn).values())


@app.get("/api/players/{player_id}/fixtures")
def player_fixtures(player_id: int):
    """Next 5 fixtures for this player's club - home/away and FDR come straight from
    gold_star.fct__fixtures (no projection needed for those). Predicted points are NOT
    computed here - the pipeline only projects optimizer_planning_gws (3) gameweeks ahead
    (see rpt__player_projected_points's own comment on why not 5+), so this endpoint just
    returns the raw fixture facts; the frontend overlays predicted points for whichever of
    these gameweeks it already has from /api/players, leaving the rest blank rather than
    inventing a number the pipeline doesn't actually produce."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT team_id FROM gold_marts.rpt__player_projected_points WHERE player_id = %s",
            (player_id,),
        )
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "Player not found")
        team_id = row["team_id"]
        cur.execute(
            """
            SELECT f.fixture_id, f.gameweek, f.kickoff_time,
                   f.team_h_id = %(team_id)s AS is_home,
                   CASE WHEN f.team_h_id = %(team_id)s THEN f.team_a_name ELSE f.team_h_name END
                       AS opponent_name,
                   CASE WHEN f.team_h_id = %(team_id)s THEN f.team_a_short_name ELSE f.team_h_short_name END
                       AS opponent_short_name,
                   CASE WHEN f.team_h_id = %(team_id)s THEN f.team_h_difficulty ELSE f.team_a_difficulty END
                       AS difficulty
            FROM gold_star.fct__fixtures AS f
            WHERE (f.team_h_id = %(team_id)s OR f.team_a_id = %(team_id)s)
              AND f.gameweek >= (SELECT gameweek FROM silver.slvr__events WHERE is_next)
            ORDER BY f.gameweek, f.kickoff_time
            LIMIT 5
            """,
            {"team_id": team_id},
        )
        return cur.fetchall()


@app.get("/api/price-watch")
def get_price_watch():
    """Players with real transfer/ownership momentum suggesting a price move is CLOSE but
    hasn't happened yet (rising_candidate/falling_candidate only - not rise/fall, see below),
    split into rising/falling lists - added 2026-08-28 as a dedicated
    panel, on top of the per-card arrow badge already shipped
    earlier the same day, so a player worth watching doesn't require already knowing their
    name to find.

    Excludes 'rise'/'fall' (already happened this event, per cost_change_event) - added
    2026-08-28: this panel's whole purpose is anticipatory ("get in before it
    moves"), and a move that's already happened has nothing left to act on for THIS panel's
    purpose, so surfacing it here is just clutter. The per-card badge (buildCard/
    priceWatchBadge in app.js) still shows both - that's a different, informational context
    (e.g. seeing an owned player's value already moved), not this actionable list.

    Sorted by momentum (net_transfers_event, most extreme first)."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT player_id, web_name, team_name, position_short, price,
                   selected_by_percent, ownership_change, net_transfers_event,
                   is_in_my_team, owned_by_team_names, watch_status
            FROM gold_marts.rpt__price_change_watch
            WHERE watch_status IN ('rising_candidate', 'falling_candidate')
        """)
        rows = cur.fetchall()
        rising = sorted(
            (r for r in rows if r["watch_status"] == "rising_candidate"),
            key=lambda r: -(r["net_transfers_event"] or 0),
        )
        falling = sorted(
            (r for r in rows if r["watch_status"] == "falling_candidate"),
            key=lambda r: r["net_transfers_event"] or 0,
        )
        return {"rising": rising, "falling": falling}


@app.get("/api/differentials")
def get_differentials():
    """Low-ownership players who project well above their position's own baseline
    (gold_marts.rpt__best_differentials) - and, for each, whether they'd actually improve
    either tracked squad right now (would_upgrade_squad/upgrade_for_team_name/
    upgrade_replaces_web_name/points_improvement, cross-referenced against
    rpt__my_transfer_suggestions). Added 2026-09-07, same list/modal pattern as
    GET /api/price-watch above.

    Sorted by points_above_position_average (highest upside relative to the position's own
    established-player average first)."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT player_id, web_name, team_name, position_short, price, selected_by_percent,
                   next_gw_points, next_3_gws_total_points, points_above_position_average,
                   is_in_my_team, owned_by_team_names, would_upgrade_squad,
                   upgrade_for_team_name, upgrade_replaces_web_name, points_improvement
            FROM gold_marts.rpt__best_differentials
            ORDER BY points_above_position_average DESC
        """)
        return {"differentials": cur.fetchall()}


@app.get("/api/optimizer-squad")
def get_optimizer_squad():
    """The optimizer's own most recent pick (scripts/optimizer/optimize_squad.py), shaped
    like GET /api/squads/{id} so the frontend's squad-comparison view can treat it as just
    another squad to compare against. gold_marts.rpt__my_optimizer_projected already carries
    this in the same next_gw/next_gw_plus_N shape as rpt__player_projected_points - see that
    view's own header comment."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(f"""
            SELECT player_id, web_name, team_name, position_short, price,
                   is_starting, is_captain, is_vice_captain, {GW_SELECT_PLAIN},
                   projected_points, squad_total_price
            FROM gold_marts.rpt__my_optimizer_projected
        """)
        players = cur.fetchall()
        if not players:
            raise HTTPException(404, "No optimizer pick available yet - run scripts/optimizer/optimize_squad.py first.")
        return {
            "id": "optimizer",
            # Not "Optimizer pick" (renamed 2026-09-03) - this is an
            # unconstrained from-scratch best-XV rebuild, typically ~11 transfers away from
            # whatever's actually owned, so "best wildcard/free hit squad" is a more honest
            # label than something implying it's a realistic weekly transfer suggestion
            # (that's /api/my-transfer-suggestions' job instead).
            "name": "Best wildcard/free hit squad",
            "is_active": False,
            "active_chip": None,
            "players": players,
            "total_price": players[0]["squad_total_price"],
        }


@app.get("/api/planned-squad")
def get_planned_squad():
    """Your planned squad (gold_marts.rpt__optimizer_planned_squad) - a pick shaped by
    hand with optimize_squad.py --include/--exclude/--plan, kept apart from the daily
    suggestion that GET /api/optimizer-squad serves. Added 2026-09-23 (see
    optimize_squad.py's PLANNED_TABLE for why the two were split).

    The players and their roles come from the plan; the POINTS come from today's
    rpt__player_projected_points, so a planned squad chosen weeks before a deadline
    still shows current projections rather than the numbers from the day it was saved.
    Shaped like GET /api/squads/{id}, so the compare view treats it as one more squad.
    """
    with get_conn() as conn, conn.cursor() as cur:
        # optimize_squad.py creates the table on its first planned write, so before that
        # there's nothing to query - a clean 404, not a 500 from a missing relation.
        cur.execute(
            "SELECT to_regclass('gold_marts.rpt__optimizer_planned_squad') IS NOT NULL "
            "AS present"
        )
        if not cur.fetchone()["present"]:
            raise HTTPException(
                404,
                "No planned squad yet - write one with optimize_squad.py "
                "--include/--plan.",
            )
        cur.execute(
            f"""
            SELECT pp.player_id, pp.web_name, pp.team_name, pp.position_short,
                   pp.price, ps.is_starting, ps.is_captain, ps.is_vice_captain,
                   {GW_SELECT}, pp.{PROJECTED_POINTS_COL} AS projected_points,
                   ps.gameweek
            FROM gold_marts.rpt__optimizer_planned_squad AS ps
            INNER JOIN gold_marts.rpt__player_projected_points AS pp
                ON pp.player_id = ps.player_id
            WHERE ps.gameweek = (
                SELECT MAX(gameweek) FROM gold_marts.rpt__optimizer_planned_squad
            )
            """
        )
        players = cur.fetchall()
    if not players:
        raise HTTPException(
            404,
            "No planned squad yet - write one with optimize_squad.py --include/--plan.",
        )
    return {
        "id": "planned",
        "name": f"My planned squad (GW{players[0]['gameweek']})",
        "is_active": False,
        "active_chip": None,
        "players": players,
        "total_price": sum(float(p["price"]) for p in players),
    }


class BestXiRequest(BaseModel):
    players: list[int]
    active_chip: Optional[str] = None


@app.post("/api/best-xi")
def best_xi(body: BestXiRequest):
    """The highest-scoring legal arrangement of the 15 players currently on the
    pitch: which 11 start, in what formation, who captains, who's vice, and the
    bench order. Added 2026-09-22.

    NEXT GAMEWEEK ONLY (next_gw_points), rather than the 3-gameweek
    total: the team is re-picked every week, so a player who blanks this week but
    has two good fixtures after him belongs in next week's XI, not this one's.

    next_gw_points is already discounted by chance of playing, so a flagged player
    drifts down the order on his own. Deliberately no hard fitness rule on top: a
    75%-fit player can still start if his discounted projection is still the best available.

    The formation search is exhaustive and tiny - every legal (DEF, MID, FWD) split
    within XI_POSITION_MIN/MAX, and within each split the best players by
    projection, which is optimal because the positions don't interact. Reuses
    optimize_squad.py's own constants, so this can't drift from what
    validate_players accepts.

    Captain is simply the highest projection in the chosen XI, vice the second.
    Both inherit whatever optimism the projection model carries at the top end
    (measured 2026-09-22: big projections return ~73% of predicted), but the
    damping is monotonic, so that moves the number shown, not who gets picked.
    """
    if len(body.players) != SQUAD_SIZE:
        raise HTTPException(
            400, f"Need exactly {SQUAD_SIZE} players, got {len(body.players)}."
        )
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT player_id, web_name, position_short, next_gw_points
            FROM gold_marts.rpt__player_projected_points
            WHERE player_id = ANY(%s)
            """,
            (body.players,),
        )
        pool = cur.fetchall()
    if len(pool) != SQUAD_SIZE:
        raise HTTPException(400, "Some players are missing from the projections.")

    def projection(player):
        return float(player["next_gw_points"] or 0)

    by_position: dict[str, list] = {}
    for player in pool:
        by_position.setdefault(player["position_short"], []).append(player)
    for position in by_position:
        by_position[position].sort(key=projection, reverse=True)

    keepers = by_position.get("GKP", [])
    if not keepers:
        raise HTTPException(400, "No goalkeeper in the squad.")

    best = None
    for defenders in range(XI_POSITION_MIN["DEF"], XI_POSITION_MAX["DEF"] + 1):
        for midfielders in range(XI_POSITION_MIN["MID"], XI_POSITION_MAX["MID"] + 1):
            forwards = STARTING_XI_SIZE - 1 - defenders - midfielders
            if not XI_POSITION_MIN["FWD"] <= forwards <= XI_POSITION_MAX["FWD"]:
                continue
            counts = {"DEF": defenders, "MID": midfielders, "FWD": forwards}
            if any(len(by_position.get(pos, [])) < n for pos, n in counts.items()):
                continue
            xi = [keepers[0]] + [
                player
                for pos, n in counts.items()
                for player in by_position[pos][:n]
            ]
            total = sum(projection(player) for player in xi)
            if best is None or total > best["points"]:
                best = {"points": total, "xi": xi, "counts": counts}

    if best is None:
        raise HTTPException(400, "No legal formation is possible from these 15.")

    xi_ids = {player["player_id"] for player in best["xi"]}
    xi_ranked = sorted(best["xi"], key=projection, reverse=True)
    captain, vice = xi_ranked[0], xi_ranked[1]
    # The bench keeper gets no bench_order - he can only replace the starting
    # keeper, never come on as one of the outfield subs. Same rule
    # renderSquadOnPitch and collectPayload already follow.
    bench_outfield = sorted(
        (
            player
            for player in pool
            if player["player_id"] not in xi_ids
            and player["position_short"] != "GKP"
        ),
        key=projection,
        reverse=True,
    )
    bench_order_by_id = {
        player["player_id"]: order + 1
        for order, player in enumerate(bench_outfield)
    }

    note = None
    if body.active_chip == "bench_boost":
        note = "Bench Boost is set: all 15 score, so bench order doesn't matter."

    counts = best["counts"]
    return {
        "formation": f"{counts['DEF']}-{counts['MID']}-{counts['FWD']}",
        "projected_points": round(best["points"] + projection(captain), 2),
        "captain": captain["web_name"],
        "vice_captain": vice["web_name"],
        "note": note,
        "players": [
            {
                "player_id": player["player_id"],
                "is_starting": player["player_id"] in xi_ids,
                "is_captain": player["player_id"] == captain["player_id"],
                "is_vice_captain": player["player_id"] == vice["player_id"],
                "bench_order": bench_order_by_id.get(player["player_id"]),
            }
            for player in pool
        ],
    }


@app.get("/api/budget-basis")
def get_budget_basis():
    """What the frontend's "Remaining" figure is anchored to: your REAL bank, plus
    the FPL sell price of each player you really own
    (gold_marts.rpt__my_squad_sell_prices).

    Added 2026-09-22 - the builder showed 0.3m remaining against
    0.1m in the FPL app. It was computing the 100m budget minus what it stamped as
    each player's price when they were added, which drifts from the real bank two
    ways: a squad seeded from the real squad stamps today's price rather than what
    was actually paid, and a realised loss on a past sale never shows up at all
    (measured the same day: budget minus purchase prices = 0.2m, against a real
    bank of 0.1m).

    remaining = bank
                + (sell price of everyone you own but have taken OUT of the draft)
                - (today's price of everyone in the draft you don't already own)

    which is also the right sum for planning a wildcard: nothing owned is kept, so
    it reduces to bank + sell value of the whole squad - cost of the new one.
    """
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT player_id, sell_price
            FROM gold_marts.rpt__my_squad_sell_prices
            WHERE team_label = 'real'
            """
        )
        owned = cur.fetchall()
        cur.execute(
            "SELECT bank FROM gold_star.dim__my_team WHERE team_label = 'real'"
        )
        row = cur.fetchone()
    return {
        # None (not 0) when there's no real squad yet - the frontend falls back to
        # its own cost-basis sum rather than anchoring to a budget of nothing.
        "bank": float(row["bank"]) if row and row["bank"] is not None else None,
        "owned": [
            {"player_id": p["player_id"], "sell_price": float(p["sell_price"])}
            for p in owned
        ],
    }


@app.get("/api/real-squad")
def get_real_squad():
    """Your real, live squad (gold_marts.rpt__my_current_squad, FPL_TEAM_ID), shaped like
    GET /api/squads/{id} so it plugs into the existing compare picker the same way
    /api/optimizer-squad already does - added 2026-08-24 alongside seed_from_real, so a
    draft squad can be compared directly against what you actually own right now."""
    with get_conn() as conn, conn.cursor() as cur:
        real_players = fetch_real_squad_players(conn)
        if not real_players:
            raise HTTPException(404, "Your real squad has no picks yet - GW1 hasn't been played.")
        player_ids = [p["player_id"] for p in real_players]
        by_id = {p["player_id"]: p for p in real_players}
        cur.execute(f"""
            SELECT player_id, web_name, team_name, position_short, price,
                   {PROJECTED_POINTS_COL} AS projected_points, {GW_SELECT_PLAIN},
                   status, status_label
            FROM gold_marts.rpt__player_projected_points
            WHERE player_id = ANY(%s)
        """, (player_ids,))
        players = []
        for row in cur.fetchall():
            meta = by_id[row["player_id"]]
            players.append({
                **row,
                "is_starting": meta["squad_position"] <= STARTING_XI_SIZE,
                "is_captain": meta["is_captain"],
                "is_vice_captain": meta["is_vice_captain"],
                "bench_order": meta["squad_position"] - STARTING_XI_SIZE
                    if meta["squad_position"] > STARTING_XI_SIZE else None,
            })
        return {
            "id": "real",
            "name": "My real squad",
            "is_active": False,
            "active_chip": None,
            "players": players,
            "total_price": sum(p["price"] for p in players),
        }


@app.get("/api/ai-squad")
def get_ai_squad():
    """The AI-tracked team's current live squad (AI_TEAM_ID, gold_marts.rpt__my_current_squad),
    shaped like GET /api/real-squad so it plugs into the same compare picker - added
    2026-09-03: the raw optimizer pick (/api/optimizer-squad) always
    implies a from-scratch rebuild (~11 transfers most weeks), which isn't a fair
    comparison against a squad that's actually managed week to week - this is that
    week-to-week managed squad instead, the same relationship /api/real-squad already has
    to FPL_TEAM_ID."""
    if not settings.ai_team_id:
        raise HTTPException(400, "AI_TEAM_ID isn't configured.")
    with get_conn() as conn, conn.cursor() as cur:
        ai_players = fetch_squad_players_by_team(conn, int(settings.ai_team_id))
        if not ai_players:
            raise HTTPException(404, "The AI-tracked team has no picks yet - GW1 hasn't been played.")
        player_ids = [p["player_id"] for p in ai_players]
        by_id = {p["player_id"]: p for p in ai_players}
        cur.execute(f"""
            SELECT player_id, web_name, team_name, position_short, price,
                   {PROJECTED_POINTS_COL} AS projected_points, {GW_SELECT_PLAIN},
                   status, status_label
            FROM gold_marts.rpt__player_projected_points
            WHERE player_id = ANY(%s)
        """, (player_ids,))
        players = []
        for row in cur.fetchall():
            meta = by_id[row["player_id"]]
            players.append({
                **row,
                "is_starting": meta["squad_position"] <= STARTING_XI_SIZE,
                "is_captain": meta["is_captain"],
                "is_vice_captain": meta["is_vice_captain"],
                "bench_order": meta["squad_position"] - STARTING_XI_SIZE
                    if meta["squad_position"] > STARTING_XI_SIZE else None,
            })
        return {
            "id": "ai",
            "name": "AI-tracked squad",
            "is_active": False,
            "active_chip": None,
            "players": players,
            "total_price": sum(p["price"] for p in players),
        }


@app.get("/api/free-transfers")
def get_free_transfers():
    """Free transfers available for your real squad's next deadline - reconstructed by
    gold_marts.rpt__my_free_transfers from transfer history (see that model's own comment
    for why it can't just be read off the FPL API directly). Correctly empty until GW1 is
    played."""
    if not settings.fpl_team_id:
        raise HTTPException(400, "FPL_TEAM_ID isn't configured.")
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT next_gameweek, free_transfers_available FROM gold_marts.rpt__my_free_transfers WHERE team_id = %s",
            (int(settings.fpl_team_id),),
        )
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "No free-transfer data yet - GW1 hasn't been played.")
        return row


@app.get("/api/squads")
def list_squads():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT id FROM public.draft_squads WHERE active_chip IS NOT NULL")
        for row in cur.fetchall():
            maybe_clear_stale_chip(conn, row["id"])
        cur.execute("""
            SELECT ds.id, ds.name, ds.is_active, ds.created_at, ds.active_chip,
                   COUNT(dsp.player_id) AS player_count,
                   COALESCE(SUM(pp.price), 0) AS total_price
            FROM public.draft_squads AS ds
            LEFT JOIN public.draft_squad_players AS dsp ON dsp.squad_id = ds.id
            LEFT JOIN gold_marts.rpt__player_projected_points AS pp
                ON pp.player_id = dsp.player_id
            GROUP BY ds.id, ds.name, ds.is_active, ds.created_at, ds.active_chip
            ORDER BY ds.created_at
        """)
        return cur.fetchall()


@app.post("/api/squads", status_code=201)
def create_squad(body: SquadCreate):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) AS n FROM public.draft_squads")
        if cur.fetchone()["n"] >= MAX_DRAFT_SQUADS:
            raise HTTPException(
                400,
                f"Max {MAX_DRAFT_SQUADS} draft squads - delete one before creating another.",
            )

        real_players = fetch_real_squad_players(conn) if body.seed_from_real else None
        if body.seed_from_real and not real_players:
            raise HTTPException(400, "Your real squad has no picks yet (GW1 hasn't been played) - nothing to seed from.")
        # Seeding from your real squad: this app has no visibility into what you actually paid
        # for these (the /entry/{id}/picks/ history it reads doesn't carry purchase price - see
        # brnz__my_team_picks.sql's own comment), so season-start price is used as the cost
        # basis (see fetch_season_start_prices' own comment for why that's a meaningfully
        # better default than live price - added 2026-08-28, replacing the old live-price
        # approximation) - falls back to live pool price only for a player with no tracked
        # price history at all (shouldn't normally happen for anyone already in a real squad).
        pool = fetch_pool(conn) if real_players else None
        season_start_prices = fetch_season_start_prices(conn) if real_players else None

        cur.execute(
            "INSERT INTO public.draft_squads (name) VALUES (%s) RETURNING id",
            (body.name,),
        )
        squad_id = cur.fetchone()["id"]

        if real_players:
            cur.executemany(
                """
                INSERT INTO public.draft_squad_players
                    (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                [
                    (
                        squad_id,
                        p["player_id"],
                        p["squad_position"] <= STARTING_XI_SIZE,
                        p["is_captain"],
                        p["is_vice_captain"],
                        p["squad_position"] - STARTING_XI_SIZE if p["squad_position"] > STARTING_XI_SIZE else None,
                        season_start_prices.get(p["player_id"])
                        if season_start_prices.get(p["player_id"]) is not None
                        else (pool[p["player_id"]]["price"] if p["player_id"] in pool else None),
                    )
                    for p in real_players
                ],
            )

        conn.commit()
        return {"id": squad_id, "name": body.name, "is_active": False}


@app.post("/api/squads/{squad_id}/duplicate", status_code=201)
def duplicate_squad(squad_id: int):
    """Clone an existing draft (players, starting XI/captaincy/bench order, purchase prices,
    and any planned chip) into a new draft under the cap - lets a wildcard rebuild be forked
    into variants to compare instead of overwriting the original while trying alternatives."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) AS n FROM public.draft_squads")
        if cur.fetchone()["n"] >= MAX_DRAFT_SQUADS:
            raise HTTPException(
                400,
                f"Max {MAX_DRAFT_SQUADS} draft squads - delete one before creating another.",
            )

        cur.execute(
            "SELECT name, active_chip, active_chip_gameweek FROM public.draft_squads WHERE id = %s",
            (squad_id,),
        )
        source = cur.fetchone()
        if not source:
            raise HTTPException(404, "Squad not found")

        cur.execute(
            "SELECT player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price "
            "FROM public.draft_squad_players WHERE squad_id = %s",
            (squad_id,),
        )
        players = cur.fetchall()

        new_name = f"{source['name']} (copy)"
        cur.execute(
            "INSERT INTO public.draft_squads (name, active_chip, active_chip_gameweek) "
            "VALUES (%s, %s, %s) RETURNING id",
            (new_name, source["active_chip"], source["active_chip_gameweek"]),
        )
        new_id = cur.fetchone()["id"]

        if players:
            cur.executemany(
                """
                INSERT INTO public.draft_squad_players
                    (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                [
                    (
                        new_id,
                        p["player_id"],
                        p["is_starting"],
                        p["is_captain"],
                        p["is_vice_captain"],
                        p["bench_order"],
                        p["purchase_price"],
                    )
                    for p in players
                ],
            )

        conn.commit()
        return {"id": new_id, "name": new_name, "is_active": False}


@app.get("/api/squads/{squad_id}")
def get_squad(squad_id: int):
    with get_conn() as conn:
        maybe_clear_stale_chip(conn, squad_id)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT id, name, is_active, created_at, active_chip FROM public.draft_squads WHERE id = %s",
            (squad_id,),
        )
        squad = cur.fetchone()
        if not squad:
            raise HTTPException(404, "Squad not found")
        cur.execute(f"""
            SELECT dsp.player_id, dsp.is_starting, dsp.is_captain, dsp.is_vice_captain,
                   dsp.bench_order, dsp.purchase_price, pp.web_name, pp.team_name,
                   pp.position_short, pp.price,
                   pp.{PROJECTED_POINTS_COL} AS projected_points, {GW_SELECT},
                   pp.status, pp.status_label, pp.chance_of_playing_this_round,
                   pp.chance_of_playing_next_round, dp.news,
                   pcw.watch_status AS price_watch_status
            FROM public.draft_squad_players AS dsp
            INNER JOIN gold_marts.rpt__player_projected_points AS pp
                ON pp.player_id = dsp.player_id
            INNER JOIN gold_star.dim__players AS dp ON dp.player_id = dsp.player_id
            LEFT JOIN gold_marts.rpt__price_change_watch AS pcw ON pcw.player_id = dsp.player_id
            WHERE dsp.squad_id = %s
        """, (squad_id,))
        players = cur.fetchall()
        # total_price: today's live squad value (informational - what it'd cost to buy this
        # exact squad right now). total_purchase_price: the actual budget/cost-basis figure -
        # what was paid for each player when added, unaffected by later price rises/falls.
        return {
            **squad,
            "players": players,
            "total_price": sum(p["price"] for p in players),
            "total_purchase_price": sum(
                p["purchase_price"] if p["purchase_price"] is not None else p["price"]
                for p in players
            ),
        }


@app.get("/api/squads/{squad_id}/best-transfer")
def get_best_transfer(squad_id: int):
    """The top 3 non-overlapping affordable same-position upgrades for this squad (added
    2026-08-24, next to View optimizer
    pick; extended same day to top-3 - a single native confirm() couldn't offer a choice of
    which to apply, or let several be combined) - same upgrade logic
    gold_marts.rpt__my_transfer_suggestions already applies to your real squad, run ad hoc
    here against THIS squad's actual 15 (a draft squad isn't tied to a real team_id, so it
    can't just read that mart directly - see rpt__my_transfer_suggestions' own comment on why
    it was migrated off the old squad-builder-squad source).

    "Non-overlapping": each of the 3 suggestions uses a distinct outgoing AND incoming player
    (greedy - picks the single best pair, removes both players from further consideration,
    repeats) - so all 3 could in principle be applied together as 3 separate transfers, not
    3 different ideas for replacing the same one player. Each candidate's price is still
    checked against the squad's ORIGINAL remaining budget independently (not combined), same
    simplifying assumption rpt__my_transfer_suggestions documents - selecting more than one
    in the frontend can still fail PUT's own validate_players() budget check if their combined
    cost doesn't fit, which is surfaced as a normal validation error rather than silently
    guessed around here.

    free_transfers_available (gold_marts.rpt__my_free_transfers, rolling bank up to 5) is
    returned as-is, not pre-multiplied into a hit_cost here - how many transfers you're
    actually about to make (1, 2, or all 3 selected) is a frontend selection, not something
    this endpoint can know in advance, so the hit math has to happen client-side against
    however many you pick."""
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT id FROM public.draft_squads WHERE id = %s", (squad_id,))
        if not cur.fetchone():
            raise HTTPException(404, "Squad not found")

        cur.execute(f"""
            SELECT dsp.player_id, pp.web_name, pp.team_id AS club_id, pp.team_name,
                   pp.position_short, pp.price, pp.{PROJECTED_POINTS_COL} AS projected_points
            FROM public.draft_squad_players AS dsp
            INNER JOIN gold_marts.rpt__player_projected_points AS pp
                ON pp.player_id = dsp.player_id
            WHERE dsp.squad_id = %s
        """, (squad_id,))
        squad = cur.fetchall()
        if len(squad) != SQUAD_SIZE:
            raise HTTPException(400, f"Squad must have {SQUAD_SIZE} players before a transfer can be suggested.")
        # price/projected_points come back as Decimal from postgres numeric columns - cast to
        # float here, once, rather than at every arithmetic site below.
        for p in squad:
            p["price"] = float(p["price"])
            p["projected_points"] = float(p["projected_points"])
        squad_ids = {p["player_id"] for p in squad}
        remaining_budget = DEFAULT_BUDGET - sum(p["price"] for p in squad)
        club_counts = {}
        for p in squad:
            club_counts[p["club_id"]] = club_counts.get(p["club_id"], 0) + 1

        cur.execute(f"""
            SELECT player_id, web_name, team_id AS club_id, team_name, position_short, price,
                   {PROJECTED_POINTS_COL} AS projected_points
            FROM gold_marts.rpt__player_projected_points
            WHERE status = 'a' AND is_established
        """)
        candidates = cur.fetchall()
        for c in candidates:
            c["price"] = float(c["price"])
            c["projected_points"] = float(c["projected_points"])

        free_transfers_available = 0
        if settings.fpl_team_id:
            cur.execute(
                "SELECT free_transfers_available FROM gold_marts.rpt__my_free_transfers WHERE team_id = %s",
                (int(settings.fpl_team_id),),
            )
            row = cur.fetchone()
            if row:
                free_transfers_available = row["free_transfers_available"]

        all_pairs = []
        for out_p in squad:
            for in_p in candidates:
                if in_p["player_id"] in squad_ids:
                    continue
                if in_p["position_short"] != out_p["position_short"]:
                    continue
                if in_p["price"] > out_p["price"] + remaining_budget:
                    continue
                if in_p["club_id"] != out_p["club_id"] and club_counts.get(in_p["club_id"], 0) >= MAX_PLAYERS_PER_TEAM:
                    continue
                improvement = in_p["projected_points"] - out_p["projected_points"]
                if improvement <= 0:
                    continue
                all_pairs.append({
                    "out_player_id": out_p["player_id"],
                    "out_web_name": out_p["web_name"],
                    "out_team_name": out_p["team_name"],
                    "out_price": out_p["price"],
                    "out_projected_points": out_p["projected_points"],
                    "in_player_id": in_p["player_id"],
                    "in_web_name": in_p["web_name"],
                    "in_team_name": in_p["team_name"],
                    "in_price": in_p["price"],
                    "in_projected_points": in_p["projected_points"],
                    "points_improvement": improvement,
                })
        all_pairs.sort(key=lambda x: x["points_improvement"], reverse=True)

        top_3 = []
        used_out, used_in = set(), set()
        for pair in all_pairs:
            if pair["out_player_id"] in used_out or pair["in_player_id"] in used_in:
                continue
            top_3.append(pair)
            used_out.add(pair["out_player_id"])
            used_in.add(pair["in_player_id"])
            if len(top_3) == 3:
                break

        return {
            "suggestions": top_3,
            "free_transfers_available": free_transfers_available,
        }


@app.put("/api/squads/{squad_id}")
def update_squad(squad_id: int, body: SquadUpdate):
    with get_conn() as conn:
        maybe_clear_stale_chip(conn, squad_id)
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT id, is_active, active_chip FROM public.draft_squads WHERE id = %s",
            (squad_id,),
        )
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "Squad not found")
        is_active = row["is_active"]
        previous_chip = row["active_chip"]

        if body.name is not None:
            cur.execute(
                "UPDATE public.draft_squads SET name = %s, updated_at = now() WHERE id = %s",
                (body.name, squad_id),
            )

        if body.players is not None:
            pool = fetch_pool(conn)
            # This squad's current cost basis (player_id -> what was paid when added) - carried
            # forward onto whichever of these player_ids survive this save, so the budget check
            # (and the stored purchase_price) reflect what you actually paid, not today's live
            # price. A player_id with no prior entry here is a genuinely new addition and gets
            # stamped at today's price below, same as a real buy.
            existing_purchase_prices = fetch_purchase_prices(conn, squad_id)
            errors = validate_players(body.players, pool, existing_purchase_prices)
            if errors:
                raise HTTPException(400, {"errors": errors})

            cur.execute("DELETE FROM public.draft_squad_players WHERE squad_id = %s", (squad_id,))
            cur.executemany(
                """
                INSERT INTO public.draft_squad_players
                    (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                [
                    (
                        squad_id, p.player_id, p.is_starting, p.is_captain, p.is_vice_captain, p.bench_order,
                        _purchase_price_for(p, existing_purchase_prices, pool),
                    )
                    for p in body.players
                ],
            )

        # "active_chip" in model_fields_set (not "body.active_chip is not None") - the field
        # needs to distinguish "omitted from the request" (leave alone) from "explicitly sent
        # as null" (a real action: clearing the planned chip), which a plain None check can't.
        if "active_chip" in body.model_fields_set:
            if body.active_chip is not None and body.active_chip not in VALID_CHIPS:
                raise HTTPException(400, f"active_chip must be one of {sorted(VALID_CHIPS)} or null")

            # Free Hit snapshot/restore (added 2026-08-24, alongside maybe_clear_stale_chip's
            # organic revert above) - turning it ON captures the squad as it stands right now
            # (what it reverts back to); turning it OFF again before the gameweek is over
            # (manually cancelling the plan, as opposed to the organic revert once the
            # gameweek has actually passed) restores that same snapshot immediately, same as
            # if the plan had never been made. Every chip (not just Free Hit) records
            # active_chip_gameweek when newly set, so maybe_clear_stale_chip can clear the
            # stale label once its gameweek passes - "wildcard does not revert, all changes
            # are permanent... they just do not incur hits", so only Free Hit's branch below
            # touches draft_squad_players/its snapshot table.
            if body.active_chip == "free_hit" and previous_chip != "free_hit":
                cur.execute(
                    "SELECT player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price "
                    "FROM public.draft_squad_players WHERE squad_id = %s",
                    (squad_id,),
                )
                current_players = cur.fetchall()
                cur.execute("DELETE FROM public.draft_squad_free_hit_snapshot WHERE squad_id = %s", (squad_id,))
                cur.executemany(
                    """
                    INSERT INTO public.draft_squad_free_hit_snapshot
                        (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                    VALUES (%s, %s, %s, %s, %s, %s, %s)
                    """,
                    [
                        (squad_id, p["player_id"], p["is_starting"], p["is_captain"],
                         p["is_vice_captain"], p["bench_order"], p["purchase_price"])
                        for p in current_players
                    ],
                )
                next_gw = get_next_gameweek(cur)
                cur.execute(
                    "UPDATE public.draft_squads SET active_chip = %s, active_chip_gameweek = %s, updated_at = now() WHERE id = %s",
                    (body.active_chip, next_gw, squad_id),
                )
            elif previous_chip == "free_hit" and body.active_chip != "free_hit":
                cur.execute(
                    "SELECT player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price "
                    "FROM public.draft_squad_free_hit_snapshot WHERE squad_id = %s",
                    (squad_id,),
                )
                snapshot = cur.fetchall()
                if snapshot:
                    cur.execute("DELETE FROM public.draft_squad_players WHERE squad_id = %s", (squad_id,))
                    cur.executemany(
                        """
                        INSERT INTO public.draft_squad_players
                            (squad_id, player_id, is_starting, is_captain, is_vice_captain, bench_order, purchase_price)
                        VALUES (%s, %s, %s, %s, %s, %s, %s)
                        """,
                        [
                            (squad_id, p["player_id"], p["is_starting"], p["is_captain"],
                             p["is_vice_captain"], p["bench_order"], p["purchase_price"])
                            for p in snapshot
                        ],
                    )
                    cur.execute("DELETE FROM public.draft_squad_free_hit_snapshot WHERE squad_id = %s", (squad_id,))
                # Switching straight to a different non-null chip in the same call (not
                # currently reachable from the UI, which only ever toggles one chip on/off
                # at a time, but handled correctly regardless) still needs its own
                # active_chip_gameweek recorded, same as the plain-set branch below.
                next_gw = get_next_gameweek(cur) if body.active_chip is not None else None
                cur.execute(
                    "UPDATE public.draft_squads SET active_chip = %s, active_chip_gameweek = %s, updated_at = now() WHERE id = %s",
                    (body.active_chip, next_gw, squad_id),
                )
            else:
                next_gw = get_next_gameweek(cur) if body.active_chip is not None else None
                cur.execute(
                    "UPDATE public.draft_squads SET active_chip = %s, active_chip_gameweek = %s, updated_at = now() WHERE id = %s",
                    (body.active_chip, next_gw, squad_id),
                )

        conn.commit()

        # Only the active squad feeds gold_marts.rpt__my_squad_effective_points - editing
        # a squad that isn't active yet has nothing downstream to refresh.
        warning = None
        if body.players is not None and is_active:
            warning = refresh_effective_points()

        result = get_squad(squad_id)
        if warning:
            result["effective_points_warning"] = warning
        return result


@app.post("/api/validate")
def validate_squad_endpoint(body: ValidateRequest):
    with get_conn() as conn:
        pool = fetch_pool(conn)
        purchase_prices = fetch_purchase_prices(conn, body.squad_id) if body.squad_id else None
    errors = validate_players(body.players, pool, purchase_prices)
    total_price = sum(
        pool[p.player_id]["price"] for p in body.players if p.player_id in pool
    )
    return {"valid": not errors, "errors": errors, "total_price": total_price}


@app.post("/api/squads/{squad_id}/activate")
def activate_squad(squad_id: int):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT id FROM public.draft_squads WHERE id = %s", (squad_id,))
        if not cur.fetchone():
            raise HTTPException(404, "Squad not found")
        cur.execute("SELECT COUNT(*) AS n FROM public.draft_squad_players WHERE squad_id = %s", (squad_id,))
        if cur.fetchone()["n"] != SQUAD_SIZE:
            raise HTTPException(400, f"Squad must have {SQUAD_SIZE} players before it can be activated.")
        # Deactivate the current active squad first - the partial unique index on
        # is_active would otherwise reject activating a second row in the same instant.
        cur.execute("UPDATE public.draft_squads SET is_active = false WHERE is_active")
        cur.execute("UPDATE public.draft_squads SET is_active = true WHERE id = %s", (squad_id,))
        conn.commit()

    warning = refresh_effective_points()
    result = {"id": squad_id, "is_active": True}
    if warning:
        result["effective_points_warning"] = warning
    return result


@app.delete("/api/squads/{squad_id}", status_code=204)
def delete_squad(squad_id: int):
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT is_active FROM public.draft_squads WHERE id = %s", (squad_id,))
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "Squad not found")
        if row["is_active"]:
            raise HTTPException(400, "Can't delete the active squad - activate another one first.")
        cur.execute("DELETE FROM public.draft_squads WHERE id = %s", (squad_id,))
        conn.commit()


# Serves static/index.html + app.js at "/" - same origin as the API, no CORS needed.
app.mount("/", StaticFiles(directory=Path(__file__).parent / "static", html=True), name="static")


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=8090)
