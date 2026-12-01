"""Simplified backtest of the season-rate shrinkage (K = optimizer_season_prior_games),
prior choice and form weight, GW3-8. Tests the rate leg ONLY - the full-model replay
(fullmodel_replay.py) is what decided against changing K. Also imported by bt_k.py and
fullmodel_replay.py.

Usage: python backtest_shrink.py DATA_DIR/bt   (inputs from fetch_data.sh)
"""

import collections
import csv
import statistics as st
import sys

D = sys.argv[1]
pos = {
    int(r["player_id"]): r["position_short"]
    for r in csv.DictReader(open(D + "/players.csv"))
}
GP = {"GKP": 10, "DEF": 6, "MID": 5, "FWD": 4}
gw = collections.defaultdict(dict)
for r in csv.DictReader(open(D + "/gw.csv")):
    p = int(r["player_id"])
    g = int(r["gameweek"])
    if p not in pos:
        continue

    def f(k):
        return float(r[k] or 0)

    d = gw[p].setdefault(g, dict(pts=0, mins=0, adj=0))  # sum over fixtures in a GW
    d["pts"] += f("total_points")
    d["mins"] += f("minutes")
    d["adj"] += (
        f("total_points")
        - f("goals_scored") * GP[pos[p]]
        - f("assists") * 3
        + f("expected_goals") * GP[pos[p]]
        + f("expected_assists") * 3
    )
W = {1: 0.6, 2: 0.25, 3: 0.15}
seas = collections.defaultdict(list)
for r in csv.DictReader(open(D + "/season.csv")):
    seas[int(r["player_id"])].append(
        (r["season_name"], float(r["total_points"]), float(r["minutes"]))
    )
own = {}
for p, L in seas.items():
    L = sorted(L, reverse=True)[:3]
    num = den = 0
    for i, (s, tp, m) in enumerate(L, 1):
        w = W[i] * max(m, 1)
        num += tp / max(m / 90, 1) * w
        den += w
    own[p] = num / den


def build(g, K, prior, fw_max):
    # position mean of per-app points from all apps before g
    pm = {}
    for P in GP:
        v = [
            d["pts"]
            for p in gw
            if pos[p] == P
            for h, d in gw[p].items()
            if h < g and d["mins"] > 0
        ]
        pm[P] = st.mean(v)
    out = []
    for p, hist in gw.items():
        prev = {h: d for h, d in hist.items() if h < g and d["mins"] > 0}
        if not prev or g not in hist or hist[g]["mins"] < 60:
            continue
        apps = len(prev)
        xr = sum(d["adj"] for d in prev.values()) / apps
        P = pos[p]
        o = own.get(p, pm[P])
        pr = {"own": o, "pos": pm[P], "mix": (o + pm[P]) / 2}[prior]
        rate = (apps * xr + K * pr) / (apps + K)
        last = [hist.get(h, {"pts": 0})["pts"] for h in range(max(1, g - 4), g)]
        form = st.mean(last)
        fw = fw_max * min(1, (g - 1) / 5)
        out.append((p, fw * form + (1 - fw) * rate, hist[g]["pts"]))
    return out


def corr(a, b):
    ma, mb = st.mean(a), st.mean(b)
    return sum((x - ma) * (y - mb) for x, y in zip(a, b)) / (
        (sum((x - ma) ** 2 for x in a) * sum((y - mb) ** 2 for y in b)) ** 0.5
    )


def evaluate(K, prior, fw, gws):
    allr = []
    top = []
    for g in gws:
        r = build(g, K, prior, fw)
        allr += r
        top += sorted(r, key=lambda x: -x[1])[:30]
    pr = [x[1] for x in allr]
    ac = [x[2] for x in allr]
    q = sorted(pr)
    t2 = q[2 * len(q) // 3]
    hi = [x for x in allr if x[1] >= t2]
    return dict(
        mae=st.mean(abs(a - b) for a, b in zip(pr, ac)),
        bias=st.mean(ac) - st.mean(pr),
        corr=corr(pr, ac),
        hi_ratio=st.mean(x[2] for x in hi) / st.mean(x[1] for x in hi),
        top_ratio=st.mean(x[2] for x in top) / st.mean(x[1] for x in top),
        top_act=st.mean(x[2] for x in top),
        n=len(allr),
    )


grid = [
    (K, pr, fw)
    for K in (3, 6, 10, 15, 25, 40)
    for pr in ("own", "pos", "mix")
    for fw in (0.15, 0)
]
for label, gws in (
    ("ALL GW3-8", range(3, 9)),
    ("TUNE GW3-5", range(3, 6)),
    ("CHECK GW6-8", range(6, 9)),
):
    res = sorted(
        ((evaluate(K, pr, fw, gws), K, pr, fw) for K, pr, fw in grid),
        key=lambda x: x[0]["mae"],
    )
    cur = [x for x in res if x[1:] == (3, "own", 0.15)][0]
    print(
        f"\n== {label} (n={cur[0]['n']} player-weeks, 60+ min) "
        "— current setting first, then best 6 by MAE"
    )
    for m, K, pr, fw in [cur] + res[:6]:
        print(
            f"  K={K:2} prior={pr:3} form={fw:.2f} | MAE {m['mae']:.3f} "
            f"bias {m['bias']:+.2f} corr {m['corr']:.3f} | top-third "
            f"act/pred {m['hi_ratio']:.2f} | top-30/GW act/pred "
            f"{m['top_ratio']:.2f}, avg actual {m['top_act']:.2f}"
        )
    best_sel = max(res, key=lambda x: x[0]["top_act"])
    print(
        f"  best for picking (top-30 avg actual): K={best_sel[1]} "
        f"prior={best_sel[2]} form={best_sel[3]} -> {best_sel[0]['top_act']:.2f} "
        f"vs current {cur[0]['top_act']:.2f}"
    )
