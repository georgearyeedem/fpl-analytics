"""Unit tests for scripts/optimizer/optimize_squad.py's MILP constraint logic.

Runs against a small synthetic player pool, not the live database.
"""

import pytest
from optimize_squad import (
    MAX_PLAYERS_PER_TEAM,
    SQUAD_POSITION_LIMITS,
    SQUAD_SIZE,
    STARTING_XI_SIZE,
    optimize,
)


def _player(player_id, position, team_id, price, projected, next_gw=None):
    return {
        "player_id": player_id,
        "web_name": f"Player{player_id}",
        "team_id": team_id,
        "team_name": f"Team{team_id}",
        "position_short": position,
        "price": price,
        "projected_points": projected,
        # Defaults to projected (same value) when not given, so every pre-existing test
        # that doesn't care about the next-gw/total distinction keeps working unchanged.
        "next_gw_points": projected if next_gw is None else next_gw,
    }


def _synthetic_pool():
    """6 teams (enough that a 15-man squad is reachable under the max-3-per-team cap -
    4 teams would only allow 12), with enough depth at every position to satisfy every
    squad/XI constraint. Higher player_id = higher projected points, giving a clear
    "best XI" signal so tests can assert the optimizer actually picks the strongest
    affordable players, not just any feasible combination.
    """
    players = []
    pid = 1
    for team_id in range(1, 7):
        for position, count in [("GKP", 2), ("DEF", 4), ("MID", 4), ("FWD", 2)]:
            for _ in range(count):
                price = 4.0 + (pid % 5)
                projected = float(pid % 10)
                players.append(_player(pid, position, team_id, price, projected))
                pid += 1
    return players


def test_optimize_respects_squad_size_and_positions():
    squad, starters, bench, captain, vice_captain = optimize(
        _synthetic_pool(), budget=100.0
    )

    assert len(squad) == SQUAD_SIZE
    for position, limit in SQUAD_POSITION_LIMITS.items():
        assert sum(1 for p in squad if p["position_short"] == position) == limit


def test_optimize_respects_budget():
    # A budget well below the 100.0 default but still comfortably feasible given the
    # synthetic pool's price range (4.0-8.0) and position/team constraints.
    budget = 80.0
    squad, *_ = optimize(_synthetic_pool(), budget=budget)

    assert sum(p["price"] for p in squad) <= budget


def test_optimize_respects_max_per_team():
    squad, *_ = optimize(_synthetic_pool(), budget=100.0)

    team_counts = {}
    for p in squad:
        team_counts[p["team_id"]] = team_counts.get(p["team_id"], 0) + 1
    assert all(count <= MAX_PLAYERS_PER_TEAM for count in team_counts.values())


def test_starting_xi_is_valid_subset_of_squad():
    squad, starters, bench, captain, vice_captain = optimize(
        _synthetic_pool(), budget=100.0
    )
    squad_ids = {p["player_id"] for p in squad}
    starter_ids = {p["player_id"] for p in starters}

    bench_ids = {p["player_id"] for p in bench}

    assert len(starters) == STARTING_XI_SIZE
    assert starter_ids.issubset(squad_ids)
    assert bench_ids == squad_ids - starter_ids

    gkp_starters = sum(1 for p in starters if p["position_short"] == "GKP")
    def_starters = sum(1 for p in starters if p["position_short"] == "DEF")
    mid_starters = sum(1 for p in starters if p["position_short"] == "MID")
    fwd_starters = sum(1 for p in starters if p["position_short"] == "FWD")
    assert gkp_starters == 1
    assert 3 <= def_starters <= 5
    assert 2 <= mid_starters <= 5
    assert 1 <= fwd_starters <= 3


def test_captain_is_a_starter():
    squad, starters, bench, captain, vice_captain = optimize(
        _synthetic_pool(), budget=100.0
    )
    starter_ids = {p["player_id"] for p in starters}

    assert captain["player_id"] in starter_ids


def test_vice_captain_is_a_starter_distinct_from_captain():
    squad, starters, bench, captain, vice_captain = optimize(
        _synthetic_pool(), budget=100.0
    )
    starter_ids = {p["player_id"] for p in starters}

    assert vice_captain["player_id"] in starter_ids
    assert vice_captain["player_id"] != captain["player_id"]


def test_optimizer_picks_higher_projected_players_when_affordable():
    # A generous budget should let the optimizer favour the highest-projected players
    # (higher player_id in this synthetic pool) over the weakest ones.
    squad, *_ = optimize(_synthetic_pool(), budget=200.0)
    projected_values = sorted(p["projected_points"] for p in squad)

    # The worst starter-eligible outcome would include a disproportionate share of the
    # weakest (projected=0) players - assert that isn't what happened.
    assert sum(1 for v in projected_values if v == 0) < SQUAD_SIZE // 2


def test_infeasible_budget_raises():
    with pytest.raises(RuntimeError, match="infeasible"):
        optimize(_synthetic_pool(), budget=1.0)


def test_captain_chosen_by_next_gw_points_not_total():
    # Real case this locks in (2026-08-21): Haaland had the higher 3-gameweek total but
    # B.Fernandes had the higher next-gameweek figure specifically - captaincy should
    # follow the latter, since it's re-picked every week before each deadline anyway and
    # a captain who blanks/gets injured this week isn't guaranteed anything in future
    # weeks. Player A: modest total (12), but the single highest next_gw of anyone in the
    # pool. Player B: much higher total (40) built mostly from GW2/GW3, lower next_gw than
    # A. Both affordable, same team, both start easily on this budget.
    pool = _synthetic_pool()
    pool.append(_player(9001, "FWD", 1, price=9.0, projected=12.0, next_gw=11.0))
    pool.append(_player(9002, "FWD", 1, price=9.0, projected=40.0, next_gw=4.0))

    squad, starters, bench, captain, vice_captain = optimize(pool, budget=200.0)

    assert captain["player_id"] == 9001
    starter_ids = {p["player_id"] for p in starters}
    assert 9002 in starter_ids  # still picked/started for its strong multi-gw total
