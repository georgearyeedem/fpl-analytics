"""Replay the stored pre-deadline projections (GW6-11) with a different trust_weight rule.

Question (2026-11-23): regular starters capped at trust_weight 0.6 by the price-rank leg
(e.g. Belloumi, Hull: 9/11 starts, projected 2.38) look under-projected. Does lifting their
trust improve the model's PICKS (top-30 average actual, the project's yardstick), not just
their calibration?

trust_weight enters the projection twice (rpt__player_projected_points):
  recency_signal = tw * own + (1 - tw) * baseline(pos)      # shrink toward position baseline
  points         = damp(recency_signal * reliability * play_prob * tw * fixture_factor)
For a stored row, baseline(pos) is the mean recency_signal of that snapshot's tw = 1.0 players
(their recency_signal IS their own rate), own is solved back out of the stored row, and
fixture_factor is whatever makes the stored row reproduce. The baseline is held fixed (a
player newly reaching tw = 1.0 would move it slightly). A candidate rule only ever RAISES tw.

Usage: python trust_replay.py
Reads straight from the fpl-postgres container. Not part of the pipeline.
"""

import csv
import io
import statistics as st
import subprocess
from collections import defaultdict
from datetime import datetime, timedelta

T, F = 3.0, 0.75  # optimizer_projection_damp_threshold / _factor (dbt_project.yml)
RELIABLE_MIN, RELIABLE_STARTS = 900, 15  # optimizer_reliable_minutes / _starts
GWS = range(6, 12)
UNFINISHED_TEAMS = {"Brentford", "Everton"}  # GW11's last game had not been played on 11-23


def q(sql):
    out = subprocess.run(
        ["docker", "exec", "fpl-postgres", "psql", "-U", "fpl_user", "-d", "fpl_analytics",
         "-c", f"\\copy ({sql}) to stdout csv header"],
        capture_output=True, text=True, check=True,
    ).stdout
    return list(csv.DictReader(io.StringIO(out)))


def undamp(p):
    return T + (p - T) / F if p > T else p


def damp(x):
    return T + (x - T) * F if x > T else x


snap = q("""
    select distinct on (h.player_id, h.next_gw_number) h.player_id, h.next_gw_number gw,
           h.web_name, h.team_name, h.position_short pos, h.price, h.trust_weight tw,
           h.recency_signal rs, h.reliability_multiplier rm, h.play_probability pp,
           h.next_gw_points proj
    from gold_marts.rpt__player_projection_history h
    join silver.slvr__events e on e.gameweek = h.next_gw_number
    where h.captured_at < e.deadline_time and h.next_gw_number between 6 and 11
    order by h.player_id, h.next_gw_number, h.captured_at desc""")
perf = q("select player_id, gameweek, minutes, starts, total_points "
         "from gold_star.fct__player_gameweek_performance")
joined = {r["player_id"] for r in q(
    "select player_id from gold_star.dim__players where recently_joined_club")}

hist = defaultdict(dict)  # player -> gw -> (minutes, starts, points); doubles summed
for r in perf:
    m, s, p = hist[r["player_id"]].get(int(r["gameweek"]), (0, 0, 0))
    hist[r["player_id"]][int(r["gameweek"])] = (
        m + int(r["minutes"]), s + int(r["starts"]), p + int(r["total_points"]))

rows = []
for r in snap:
    g = int(r["gw"])
    if g == 11 and r["team_name"] in UNFINISHED_TEAMS:
        continue
    h = hist[r["player_id"]]
    prev = [h[x] for x in h if x < g]
    eff_min = max(min(RELIABLE_MIN, (g - 1) * 90), 1)
    eff_st = max(min(RELIABLE_STARTS, g - 1), 1)
    season_leg = min(sum(x[0] for x in prev) / eff_min, sum(x[1] for x in prev) / eff_st)
    started_last2 = all(h.get(x, (0, 0, 0))[1] >= 1 for x in (g - 1, g - 2))
    rows.append(dict(
        g=g, p=r["player_id"], name=r["web_name"], pos=r["pos"], price=float(r["price"]),
        tw=float(r["tw"]),
        rs=float(r["rs"]), rm=float(r["rm"]), pp=float(r["pp"]), proj=float(r["proj"]),
        season_leg=season_leg, started_last2=started_last2, joined=r["player_id"] in joined,
        act=h.get(g, (0, 0, 0))[2],
    ))

# Rule C2 (shipped 2026-11-23): a 0-minute gameweek is EXCUSED (skipped, like a blank) when FPL
# flagged the player (status not 'a') from 3 days before that GW's deadline up to the next
# deadline; at most 2 skipped. Mirrors flagged_gameweeks / recent_starts in the model.
deadline = {int(r["gameweek"]): datetime.fromisoformat(r["deadline_time"])
            for r in q("select gameweek, deadline_time from silver.slvr__events")}
flagged_at = defaultdict(list)
for r in q("select player_id, fetched_at from silver.slvr__player_price_history where status <> 'a'"):
    flagged_at[r["player_id"]].append(datetime.fromisoformat(r["fetched_at"]))


def excused(p, g):
    if hist[p].get(g, (0, 0, 0))[0] > 0:
        return False
    lo = deadline[g] - timedelta(days=3)
    hi = deadline.get(g + 1, deadline[g] + timedelta(days=7))
    return any(lo <= t < hi for t in flagged_at[p])


def started_last2_excusing_injury(p, g, max_excused=2):
    counted, skipped = [], 0
    for x in sorted((x for x in hist[p] if x < g), reverse=True):
        if skipped < max_excused and excused(p, x):
            skipped += 1
            continue
        counted.append(hist[p][x][1] >= 1)
        if len(counted) == 2:
            break
    return len(counted) == 2 and all(counted)


for r in rows:
    r["started_last2_exc"] = started_last2_excusing_injury(r["p"], r["g"])

baseline = defaultdict(list)
for r in rows:
    if r["tw"] >= 1.0:
        baseline[(r["g"], r["pos"])].append(r["rs"])
baseline = {k: st.mean(v) for k, v in baseline.items()}


def replay(rule):
    out = []
    for r in rows:
        tw, new_tw = r["tw"], max(r["tw"], rule(r))
        new = r["proj"]
        base = r["rs"] * r["rm"] * r["pp"] * tw
        if new_tw > tw and tw > 0 and base > 0 and r["proj"] > 0:
            b = baseline[(r["g"], r["pos"])]
            own = (r["rs"] - (1 - tw) * b) / tw
            new_rs = new_tw * own + (1 - new_tw) * b
            fix = undamp(r["proj"]) / base
            new = damp(new_rs * r["rm"] * r["pp"] * new_tw * fix)
        out.append(dict(r, new=new, new_tw=new_tw))
    return out


def picks(R, by_pos):
    sel = []
    for g in GWS:
        G = [x for x in R if x["g"] == g]
        if by_pos:
            for P, k in (("GKP", 3), ("DEF", 8), ("MID", 8), ("FWD", 5)):
                sel += sorted((x for x in G if x["pos"] == P), key=lambda x: -x["new"])[:k]
        else:
            sel += sorted(G, key=lambda x: -x["new"])[:30]
    return sel


RULES = {
    "current model": lambda r: 0.0,
    "A: season_leg>=0.8 -> tw=season_leg": lambda r: (
        min(r["season_leg"], 1.0) if r["season_leg"] >= 0.8 and not r["joined"] else 0.0),
    "B: started last 2 -> tw=1.0": lambda r: (
        1.0 if r["started_last2"] and not r["joined"] else 0.0),
    "C: started last 2 & leg>=0.6 -> 1.0": lambda r: (
        1.0 if r["started_last2"] and r["season_leg"] >= 0.6 and not r["joined"] else 0.0),
    "D: tw=max(tw, season_leg) (no cap)": lambda r: (
        min(r["season_leg"], 1.0) if not r["joined"] else 0.0),
    "C2: C, skipping injury absences": lambda r: (
        1.0 if r["started_last2_exc"] and r["season_leg"] >= 0.6 and not r["joined"] else 0.0),
}

if __name__ == "__main__":
    chk = replay(lambda r: 0.0)
    print("check: current rule reproduces stored projections, max abs diff",
          round(max(abs(x["new"] - x["proj"]) for x in chk), 4))
    print(f"rows {len(rows)}, GW{GWS.start}-{GWS.stop - 1} "
          "(GW11 without Brentford/Everton)\n")
    for name, rule in RULES.items():
        R = replay(rule)
        changed = sum(1 for x in R if x["new_tw"] > x["tw"])
        line = f"{name:38} raised {changed:4} |"
        for lbl, bp in (("top-30", False), ("by-pos 3/8/8/5", True)):
            sel = picks(R, bp)
            per = " ".join(f"{st.mean(x['act'] for x in sel if x['g'] == g):.2f}" for g in GWS)
            line += (f" {lbl} {st.mean(x['act'] for x in sel):.2f} "
                     f"(act/pred {st.mean(x['act'] for x in sel) / st.mean(x['new'] for x in sel):.2f};"
                     f" per GW {per}) |")
        print(line)
