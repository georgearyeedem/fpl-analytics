"""Real FPL automatic-substitution engine: computes each squad player's *expected*
effective points for one gameweek, accounting for the actual FPL auto-sub rule rather
than the naive "bench always scores 0" assumption both rpt__my_squad_projected and
optimize_squad.py used before 2026-08-19.

The real rule (see reference/fpl_rules/FPL_RULES.md and general FPL community
knowledge - not itself exposed by the bootstrap-static API, so not in that file):
  - Bench = 1 reserve GK + 3 outfield subs, in a manager-set priority order
    (1st/2nd/3rd).
  - A substitution only triggers for a STARTING player who records 0 minutes in the
    actual match - there's no real match yet at projection time, so this uses each
    player's chance_of_playing_next_round (from the FPL API, already in dim__players -
    NOT chance_of_playing_this_round, despite the name; see
    rpt__player_projected_points' schema.yml doc for why) as the play-probability
    proxy: None/100 = fully expected to play (deterministic),
    a genuine fraction (e.g. 75/50/25) creates real uncertainty, 0 = definitely out
    (also deterministic).
  - Reserve GK comes on only if the starting GK blanks.
  - For each outfield blank, the bench is tried strictly in priority order; a sub is
    only brought on if doing so keeps the XI within valid FPL formation bounds
    (GKP=1, DEF 3-5, MID 2-5, FWD 1-3) - a bench forward is skipped over a bench
    defender if bringing the forward on would drop the team below 3 defenders, even
    if the forward has higher bench priority. This formation check is evaluated
    against the ORIGINAL starting XI's shape (blanked-but-unfilled starters still
    "occupy" their original position slot for this bookkeeping, even though they
    score 0) - not against whichever players happen to already be confirmed playing,
    since that's what the real rule is checking.
  - Captaincy: if the captain doesn't play, the vice-captain's points double instead
    (sys_vice_captain_enabled - see FPL_RULES.md). This is independent of the bench
    substitution above - the armband simply passes to whichever of captain/
    vice-captain actually played, captain taking priority.

Approach: exact expected-value calculation via scenario enumeration. Only players
whose play-probability is a genuine fraction (0 < p < 1) create branching - a fully
fit or definitely-out squad (the common case) has zero branching players, so this
stays cheap even in the worst realistic case (a handful of flagged players at once
means at most 2**k scenarios, k typically 0-3).
"""

from itertools import product

XI_POSITION_MIN = {"GKP": 1, "DEF": 3, "MID": 2, "FWD": 1}
XI_POSITION_MAX = {"GKP": 1, "DEF": 5, "MID": 5, "FWD": 3}


def _play_probability(chance_of_playing):
    """FPL's chance_of_playing_next_round (the field callers actually pass here - see
    module docstring): None means "no doubt" (100%), otherwise a 0-100 percentage.
    Clamped defensively even though the API only ever returns 0/25/50/75/100/None."""
    if chance_of_playing is None:
        return 1.0
    return max(0.0, min(1.0, float(chance_of_playing) / 100.0))


def _position_counts(player_ids, players_by_id):
    counts = {"GKP": 0, "DEF": 0, "MID": 0, "FWD": 0}
    for pid in player_ids:
        counts[players_by_id[pid]["position_short"]] += 1
    return counts


def _simulate_final_xi(
    players_by_id, played_ids, starter_ids, bench_gk_id, bench_outfield_ordered
):
    """Given which of the 15 squad players actually played in this scenario, apply
    the real auto-sub rule and return the set of player_ids in the final scoring XI
    (starters who played, plus whichever bench players came on for blanks)."""
    starting_gk_id = next(
        pid for pid in starter_ids if players_by_id[pid]["position_short"] == "GKP"
    )
    blanked_starters = [pid for pid in starter_ids if pid not in played_ids]
    final_xi = {pid for pid in starter_ids if pid in played_ids}

    # GK sub: like-for-like position, so it never affects outfield formation bounds.
    if (
        starting_gk_id in blanked_starters
        and bench_gk_id is not None
        and bench_gk_id in played_ids
    ):
        final_xi.add(bench_gk_id)
        blanked_starters.remove(starting_gk_id)

    # Formation bookkeeping starts from the XI *as originally selected* - a blanked,
    # not-yet-filled starter still "occupies" their original position slot here, even
    # though they contribute 0 points, since that's what the real formation-validity
    # check is evaluated against.
    formation_counts = _position_counts(starter_ids, players_by_id)
    remaining_blanks = [
        pid for pid in blanked_starters if players_by_id[pid]["position_short"] != "GKP"
    ]

    for sub_id in bench_outfield_ordered:
        if sub_id not in played_ids or not remaining_blanks:
            continue
        sub_pos = players_by_id[sub_id]["position_short"]
        for candidate in remaining_blanks:
            cand_pos = players_by_id[candidate]["position_short"]
            trial = dict(formation_counts)
            trial[cand_pos] -= 1
            trial[sub_pos] += 1
            if all(
                XI_POSITION_MIN[pos] <= trial[pos] <= XI_POSITION_MAX[pos]
                for pos in trial
            ):
                formation_counts = trial
                final_xi.add(sub_id)
                remaining_blanks.remove(candidate)
                break

    return final_xi


def compute_effective_points(players):
    """players: list of dicts, one per squad player (normally 15), each with:
      - player_id
      - position_short ("GKP"/"DEF"/"MID"/"FWD")
      - is_starting (bool)
      - is_captain / is_vice_captain (bool)
      - bench_order: 1/2/3 for the 3 outfield bench players (priority order, 1st sub
        first), None for the reserve GK and every starter
      - chance_of_playing: 0-100 or None (None = fully fit)
      - points: the raw projected points for whichever single horizon is being
        computed (call this once per gameweek/points column, not once for a blended
        multi-gameweek total - see rpt__my_squad_projected's docstring for why a
        blended total is avoided elsewhere in this project)

    Returns {player_id: expected_effective_points}, replacing the naive "0 if not
    starting" rule with the real, formation-aware, probability-weighted auto-sub
    calculation described in this module's docstring.
    """
    players_by_id = {p["player_id"]: p for p in players}
    starter_ids = [p["player_id"] for p in players if p["is_starting"]]
    bench = [p for p in players if not p["is_starting"]]
    bench_gk = next((p for p in bench if p["position_short"] == "GKP"), None)
    bench_gk_id = bench_gk["player_id"] if bench_gk else None
    bench_outfield_ordered = [
        p["player_id"]
        for p in sorted(
            (p for p in bench if p["position_short"] != "GKP"),
            key=lambda p: p["bench_order"] if p.get("bench_order") is not None else 99,
        )
    ]

    captain_id = next((p["player_id"] for p in players if p.get("is_captain")), None)
    vice_captain_id = next(
        (p["player_id"] for p in players if p.get("is_vice_captain")), None
    )

    all_ids = [p["player_id"] for p in players]
    play_prob = {
        pid: _play_probability(players_by_id[pid].get("chance_of_playing"))
        for pid in all_ids
    }
    # Only genuinely uncertain players (0 < p < 1) branch the scenario tree -
    # deterministic players (fully fit or definitely out) are folded straight into
    # every scenario's baseline "who played" set.
    risky_ids = [pid for pid in all_ids if 0 < play_prob[pid] < 1]
    deterministic_played = {pid for pid in all_ids if play_prob[pid] == 1.0}

    expected = {pid: 0.0 for pid in all_ids}

    for combo in product([True, False], repeat=len(risky_ids)):
        scenario_played = set(deterministic_played)
        scenario_prob = 1.0
        for pid, plays in zip(risky_ids, combo):
            p = play_prob[pid]
            scenario_prob *= p if plays else (1 - p)
            if plays:
                scenario_played.add(pid)
        if scenario_prob == 0:
            continue

        final_xi = _simulate_final_xi(
            players_by_id,
            scenario_played,
            starter_ids,
            bench_gk_id,
            bench_outfield_ordered,
        )

        if captain_id in final_xi:
            doubled_id = captain_id
        elif vice_captain_id in final_xi:
            doubled_id = vice_captain_id
        else:
            doubled_id = None

        for pid in final_xi:
            points = float(players_by_id[pid].get("points") or 0)
            multiplier = 2 if pid == doubled_id else 1
            expected[pid] += scenario_prob * points * multiplier

    return expected
