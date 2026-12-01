"""Why are £5.5-7m players over-projected? Breaks GW6-8 projections (>=3 pts) down by
position, reliability multiplier, base rate (recency_signal) tercile and penalty/set-
piece flags.

Usage: python band.py DATA_DIR/rev   (inputs from fetch_data.sh)
"""

import csv
import json
import statistics as st
import sys

D = sys.argv[1]
live = {
    g: {e["id"]: e["stats"] for e in json.load(open(f"{D}/live{g}.json"))["elements"]}
    for g in (6, 7, 8)
}
R = []
for r in csv.DictReader(open(D + "/snap.csv")):
    g = int(r["next_gw_number"])
    s = live[g].get(int(r["player_id"]))
    if not s:
        continue

    def f(k):
        return float(r[k])

    R.append(
        dict(
            g=g,
            name=r["web_name"],
            pos=r["position_short"],
            price=f("price"),
            pred=f("next_gw_points"),
            act=s["total_points"],
            mins=s["minutes"],
            rs=f("recency_signal"),
            rm=f("reliability_multiplier"),
            tw=f("trust_weight"),
            pp=f("play_probability"),
            pen=r["is_penalty_taker"] == "t",
            sp=r["is_set_piece_taker"] == "t",
        )
    )
R = [x for x in R if x["pred"] >= 3]


def rep(label, rows):
    if len(rows) < 5:
        return
    p = st.mean(x["pred"] for x in rows)
    a = st.mean(x["act"] for x in rows)
    print(
        f"  {label:28} n={len(rows):3} pred {p:.2f} actual {a:.2f} "
        f"ratio {a / p:.2f}  | mean rel.mult {st.mean(x['rm'] for x in rows):.2f}, "
        f"base rate {st.mean(x['rs'] for x in rows):.2f}, DNP "
        f"{sum(x['mins'] == 0 for x in rows)}"
    )


mid = [x for x in R if 5.5 <= x["price"] < 7]
cheap = [x for x in R if x["price"] < 5.5]
print("A. by position, £5.5-7m vs <£5.5m")
for pos in ("GKP", "DEF", "MID", "FWD"):
    rep(f"5.5-7 {pos}", [x for x in mid if x["pos"] == pos])
    rep(f"<5.5 {pos}", [x for x in cheap if x["pos"] == pos])
print("B. by reliability multiplier (all prices)")
for lo, hi in ((0, 0.9), (0.9, 1.0), (1.0, 1.1), (1.1, 9)):
    rep(f"rel.mult {lo}-{hi}", [x for x in R if lo <= x["rm"] < hi])
print("C. by base rate (recency_signal) tercile")
q = sorted(x["rs"] for x in R)
t1, t2 = q[len(q) // 3], q[2 * len(q) // 3]
rep(f"low <{t1:.2f}", [x for x in R if x["rs"] < t1])
rep("middle", [x for x in R if t1 <= x["rs"] < t2])
rep(f"high >={t2:.2f}", [x for x in R if x["rs"] >= t2])
print("D. flags")
for k in ("pen", "sp"):
    rep(f"{k}=True", [x for x in R if x[k]])
    rep(f"{k}=False", [x for x in R if not x[k]])
print("E. does the reliability multiplier help? (players proj>=3)")


def corr(a, b):
    ma, mb = st.mean(a), st.mean(b)
    return sum((x - ma) * (y - mb) for x, y in zip(a, b)) / (
        (sum((x - ma) ** 2 for x in a) * sum((y - mb) ** 2 for y in b)) ** 0.5
    )


act = [x["act"] for x in R]
print(f"  corr(full projection, actual) = {corr([x['pred'] for x in R], act):.3f}")
print(
    "  corr(projection / rel.mult, actual) = "
    f"{corr([x['pred'] / x['rm'] for x in R], act):.3f}"
)
print(
    f"  corr(rel.mult alone, actual) = {corr([x['rm'] for x in R], act):.3f}; "
    f"corr(base rate alone) = {corr([x['rs'] for x in R], act):.3f}"
)
print("F. worst over-projected £5.5-7m player-weeks")
for x in sorted(mid, key=lambda x: x["act"] - x["pred"])[:12]:
    print(
        f"  GW{x['g']} {x['name']:14}{x['pos']} £{x['price']} "
        f"pred {x['pred']:.1f} -> {x['act']} ({x['mins']}min) "
        f"rm {x['rm']:.2f} rs {x['rs']:.2f}"
    )
