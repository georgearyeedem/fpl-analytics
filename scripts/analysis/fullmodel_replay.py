"""Replay the REAL model's stored GW6-8 projections with a different
optimizer_season_prior_games (K), keeping every other stored leg (reliability
multiplier, trust, play prob, fixture factor) fixed. K=3 must reproduce the stored
projections exactly (printed as a check). Also imported by replay_form.py.

Usage: python fullmodel_replay.py DATA_DIR
(DATA_DIR holds bt/ and rev/ from fetch_data.sh)
"""

import contextlib
import csv
import io
import json
import runpy
import statistics as st
import sys
from pathlib import Path

S = sys.argv[1]
sys.argv = ["backtest_shrink.py", S + "/bt"]
with contextlib.redirect_stdout(io.StringIO()):
    ns = runpy.run_path(str(Path(__file__).with_name("backtest_shrink.py")))
gw, pos, own, GP = ns["gw"], ns["pos"], ns["own"], ns["GP"]
T, F = 3.0, 0.75  # optimizer_projection_damp_threshold / _factor in dbt_project.yml


def undamp(p):
    return T + (p - T) / F if p > T else p


def damp(x):
    return T + (x - T) * F if x > T else x


live = {
    g: {
        e["id"]: e["stats"]
        for e in json.load(open(f"{S}/rev/live{g}.json"))["elements"]
    }
    for g in (6, 7, 8)
}
rows = list(csv.DictReader(open(S + "/rev/snap.csv")))
pm_cache = {}


def pm(g, P):
    if (g, P) not in pm_cache:
        pm_cache[(g, P)] = st.mean(
            d["pts"]
            for p in gw
            if pos.get(p) == P
            for h, d in gw[p].items()
            if h < g and d["mins"] > 0
        )
    return pm_cache[(g, P)]


def shrunk(p, g, K):
    prev = {h: d for h, d in gw.get(p, {}).items() if h < g and d["mins"] > 0}
    if not prev:
        return None
    apps = len(prev)
    xr = sum(d["adj"] for d in prev.values()) / apps
    pr = own.get(p, pm(g, pos[p]))
    return (apps * xr + K * pr) / (apps + K)


def replay(K):
    out = []
    for r in rows:
        g = int(r["next_gw_number"])
        p = int(r["player_id"])
        s = live[g].get(p)
        if not s or p not in pos:
            continue

        def f(k):
            return float(r[k])

        rs, rm, pp, tw, old = (
            f("recency_signal"),
            f("reliability_multiplier"),
            f("play_probability"),
            f("trust_weight"),
            f("next_gw_points"),
        )
        base = rs * rm * pp * tw
        new = old
        if base > 0 and old > 0:
            fix = undamp(old) / base
            a, b = shrunk(p, g, K), shrunk(p, g, 3)
            nrs = rs + (tw * (1 - 0.15) * (a - b) if a is not None else 0)
            new = damp(nrs * rm * pp * tw * fix)
        out.append(
            dict(
                g=g,
                p=p,
                name=r["web_name"],
                pos=r["position_short"],
                price=f("price"),
                old=old,
                new=new,
                act=s["total_points"],
            )
        )
    return out


def topn(rs, key, n, by_pos=False):
    sel = []
    for g in (6, 7, 8):
        R = [x for x in rs if x["g"] == g]
        if by_pos:
            for P, k in (("GKP", 3), ("DEF", 8), ("MID", 8), ("FWD", 5)):
                sel += sorted([x for x in R if x["pos"] == P], key=lambda x: -x[key])[
                    :k
                ]
        else:
            sel += sorted(R, key=lambda x: -x[key])[:n]
    return sel


if __name__ == "__main__":
    base = replay(3)
    print(
        "check K=3 reproduces stored projections: max abs diff",
        round(max(abs(x["new"] - x["old"]) for x in base), 4),
    )
    print(
        "Full-model replay GW6-8 (stored multipliers, fixtures, "
        "trust, play prob kept; only K changed)"
    )
    for K in (3, 10, 15, 25, 40):
        R = replay(K)
        for lbl, kw in (
            ("top-30 overall", dict(n=30)),
            ("top by position (3/8/8/5)", dict(n=0, by_pos=True)),
        ):
            sel = topn(R, "new", **kw)
            per = [st.mean(x["act"] for x in sel if x["g"] == g) for g in (6, 7, 8)]
            print(
                f" K={K:2} {lbl:26} avg actual {st.mean(x['act'] for x in sel):.2f}  "
                f"(GW6 {per[0]:.2f}, GW7 {per[1]:.2f}, GW8 {per[2]:.2f})  act/pred "
                f"{st.mean(x['act'] for x in sel) / st.mean(x['new'] for x in sel):.2f}"
            )
    R15 = replay(15)
    out = [x for x in topn(base, "new", 30) if x not in topn(R15, "new", 30)]
    print(
        "\nDropped from top-30 at K=15 (vs K=3), sample:",
        ", ".join(
            f"GW{x['g']} {x['name']}({x['old']:.1f}->{x['act']})" for x in out[:12]
        ),
    )
    inn = [
        x
        for x in topn(R15, "new", 30)
        if x["p"] not in {y["p"] for y in topn(base, "new", 30) if y["g"] == x["g"]}
    ]
    print(
        "Added:",
        ", ".join(
            f"GW{x['g']} {x['name']}({x['new']:.1f}->{x['act']})" for x in inn[:12]
        ),
    )
