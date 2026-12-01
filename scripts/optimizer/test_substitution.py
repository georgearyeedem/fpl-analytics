"""Unit tests for scripts/optimizer/substitution.py's auto-sub expected-points engine.

Uses a small synthetic 15-man squad (1 GKP+1 GKP bench, 3 DEF+2 DEF bench... shaped per
test) rather than real player data, per the pattern in test_optimize_squad.py.
"""

import pytest
from substitution import compute_effective_points


def _p(
    player_id,
    position,
    is_starting,
    points,
    is_captain=False,
    is_vice_captain=False,
    bench_order=None,
    chance_of_playing=None,
):
    return {
        "player_id": player_id,
        "position_short": position,
        "is_starting": is_starting,
        "is_captain": is_captain,
        "is_vice_captain": is_vice_captain,
        "bench_order": bench_order,
        "chance_of_playing": chance_of_playing,
        "points": points,
    }


def _base_squad(overrides=None):
    """11 starters (1 GKP, 3 DEF, 5 MID, 2 FWD - a valid, minimum-DEF formation) + 4
    bench (1 GKP, 2 DEF, 1 FWD), captain=101, vice=201. Every player fully fit
    (chance_of_playing=None) unless overridden via {player_id: {field: value}}."""
    overrides = overrides or {}
    squad = [
        _p(1, "GKP", True, 4),
        _p(101, "DEF", True, 6, is_captain=True),
        _p(102, "DEF", True, 5),
        _p(103, "DEF", True, 5),
        _p(201, "MID", True, 7, is_vice_captain=True),
        _p(202, "MID", True, 6),
        _p(203, "MID", True, 5),
        _p(204, "MID", True, 4),
        _p(205, "MID", True, 3),
        _p(301, "FWD", True, 8),
        _p(302, "FWD", True, 6),
        # Bench
        _p(2, "GKP", False, 3),
        _p(111, "DEF", False, 4, bench_order=2),
        _p(112, "DEF", False, 2, bench_order=3),
        _p(311, "FWD", False, 5, bench_order=1),
    ]
    for player_id, changes in overrides.items():
        for p in squad:
            if p["player_id"] == player_id:
                p.update(changes)
    return squad


def test_everyone_fit_bench_scores_nothing_captain_doubled():
    squad = _base_squad()
    result = compute_effective_points(squad)

    for p in squad:
        if not p["is_starting"]:
            assert result[p["player_id"]] == 0
    assert result[101] == 12  # captain, doubled
    assert result[201] == 7  # vice-captain plays alongside captain, not doubled
    assert result[301] == 8


def test_captain_definitely_out_vice_captain_doubles_instead():
    squad = _base_squad({101: {"chance_of_playing": 0}})
    result = compute_effective_points(squad)

    assert result[101] == 0
    assert result[201] == 14  # vice-captain doubled instead


def test_starter_blanks_same_position_bench_sub_comes_on():
    # DEF 103 (5 pts) definitely blanks; bench_order=2 DEF (111, 4 pts) should come on.
    squad = _base_squad({103: {"chance_of_playing": 0}})
    result = compute_effective_points(squad)

    assert result[103] == 0
    assert result[111] == 4
    assert result[112] == 0  # 3rd-priority DEF sub not needed


def test_bench_priority_order_respected():
    # Both bench DEF definitely play; only ONE blank exists, so only the higher-
    # priority sub (111, bench_order=2) should be used over 112 (bench_order=3).
    squad = _base_squad({103: {"chance_of_playing": 0}})
    result = compute_effective_points(squad)
    assert result[111] == 4
    assert result[112] == 0


def test_higher_priority_sub_skipped_when_it_would_break_formation_minimum():
    # Exactly 3 DEF start (the minimum). One blanks. bench_order=1 is a FWD (311) -
    # bringing them on for the DEF blank would drop DEF to 2, below the XI minimum of
    # 3, so it must be skipped in favour of the (lower-priority) DEF sub.
    squad = _base_squad({103: {"chance_of_playing": 0}})
    result = compute_effective_points(squad)

    assert result[311] == 0  # FWD sub correctly rejected - would break DEF minimum
    assert result[111] == 4  # DEF sub used instead, despite lower bench priority


def test_reserve_gk_only_comes_on_for_starting_gk_blank():
    squad = _base_squad({1: {"chance_of_playing": 0}})
    result = compute_effective_points(squad)

    assert result[1] == 0
    assert result[2] == 3  # reserve GK's own points


def test_partial_chance_of_playing_produces_weighted_expectation():
    # 50% chance the DEF starter (103, 5 pts) plays; bench_order=2 DEF (111, 4 pts)
    # only fully fit sub eligible to replace them.
    squad = _base_squad({103: {"chance_of_playing": 50}})
    result = compute_effective_points(squad)

    assert result[103] == pytest.approx(2.5)  # 0.5 * 5
    assert result[111] == pytest.approx(2.0)  # 0.5 * 4 (comes on only when 103 blanks)


def test_both_captain_and_vice_captain_blank_nobody_doubled():
    squad = _base_squad(
        {101: {"chance_of_playing": 0}, 201: {"chance_of_playing": 0}}
    )
    result = compute_effective_points(squad)

    assert result[101] == 0
    assert result[201] == 0
    # No one else gets doubled either - armband simply doesn't apply this gameweek.
    assert result[301] == 8
