"""GW6-8 predicted-vs-actual review: model calibration, per-team XI/captain results,
bias by price band.

Usage: python review.py DATA_DIR/rev   (inputs from fetch_data.sh)
"""

import csv
import json
import os
import statistics as st
import sys

D = sys.argv[1]
snap = {6: "2026-10-01 18:05", 7: "2026-10-16 12:26", 8: "2026-10-23 17:02"}
proj = {g: {} for g in snap}
for r in csv.DictReader(open(D + "/proj.csv")):
    for g, s in snap.items():
        if r["captured_at"][:16] == s and r["next_gw_number"] == str(g):
            proj[g][int(r["player_id"])] = r


def corr(a, b):
    ma, mb = st.mean(a), st.mean(b)
    num = sum((x - ma) * (y - mb) for x, y in zip(a, b))
    return num / (
        (sum((x - ma) ** 2 for x in a) * sum((y - mb) ** 2 for y in b)) ** 0.5
    )


print("== Model calibration, all projected players")
for g in snap:
    live = {
        e["id"]: e["stats"] for e in json.load(open(f"{D}/live{g}.json"))["elements"]
    }
    pr = [
        (float(r["next_gw_points"]), live[p]["total_points"], live[p]["minutes"], r)
        for p, r in proj[g].items()
        if p in live
    ]
    pa = [x for x in pr if x[0] >= 2]
    top = sorted(pr, key=lambda x: -x[0])[:30]
    print(
        f"GW{g}: n={len(pa)} (proj>=2) mean pred {st.mean(x[0] for x in pa):.2f} "
        f"vs actual {st.mean(x[1] for x in pa):.2f}; "
        f"MAE {st.mean(abs(x[0] - x[1]) for x in pa):.2f}; "
        f"corr {corr([x[0] for x in pa], [x[1] for x in pa]):.2f} | "
        f"top-30 projected: pred {st.mean(x[0] for x in top):.2f} "
        f"actual {st.mean(x[1] for x in top):.2f}, "
        f"{sum(1 for x in top if x[2] == 0)} DNP"
    )
for t in (os.environ["AI_TEAM_ID"], os.environ["FPL_TEAM_ID"]):
    print(f"\n== Team {t}")
    for g in snap:
        live = {
            e["id"]: e["stats"]
            for e in json.load(open(f"{D}/live{g}.json"))["elements"]
        }
        p = json.load(open(f"{D}/p{g}_{t}.json"))
        h = p["entry_history"]
        rows = []
        pc = ac = 0
        for x in p["picks"]:
            r = proj[g].get(x["element"])
            pp = float(r["next_gw_points"]) if r else float("nan")
            a = live[x["element"]]["total_points"]
            rows.append(
                (
                    r["web_name"] if r else x["element"],
                    pp,
                    a,
                    x["multiplier"],
                    x["is_captain"],
                    live[x["element"]]["minutes"],
                )
            )
        xi = [r for r in rows if r[3] > 0]
        cap = [r for r in rows if r[4]][0]
        best_cap = max(xi, key=lambda r: r[2])
        top_proj_cap = max(xi, key=lambda r: r[1])
        print(
            f" GW{g}: actual {h['points']} (hit -{h['event_transfers_cost']}) "
            f"| XI pred {sum(r[1] * r[3] for r in xi):.1f} vs "
            f"actual {sum(r[2] * r[3] for r in xi)} | captain "
            f"{cap[0]} pred {cap[1]:.2f} -> {cap[2]} (best in "
            f"XI: {best_cap[0]} {best_cap[2]}; top-projected "
            f"in XI: {top_proj_cap[0]} {top_proj_cap[1]:.2f}->{top_proj_cap[2]})"
        )
        print(
            "   biggest misses: "
            + ", ".join(
                f"{r[0]} {r[1]:.1f}->{r[2]}{' (0 min)' if r[5] == 0 else ''}"
                for r in sorted(xi, key=lambda r: r[2] - r[1])[:4]
            )
        )
print("\n== Bias by price band, GW6-8 pooled, players projected >=3")
bands = [(0, 5.5), (5.5, 7), (7, 9), (9, 11), (11, 20)]
pool = []
for g in snap:
    live = {
        e["id"]: e["stats"] for e in json.load(open(f"{D}/live{g}.json"))["elements"]
    }
    pool += [
        (float(r["price"]), float(r["next_gw_points"]), live[p]["total_points"])
        for p, r in proj[g].items()
        if p in live and float(r["next_gw_points"]) >= 3
    ]
for lo, hi in bands:
    b = [x for x in pool if lo <= x[0] < hi]
    if b:
        print(
            f" £{lo}-{hi}m: n={len(b)} pred {st.mean(x[1] for x in b):.2f} "
            f"actual {st.mean(x[2] for x in b):.2f} "
            f"ratio {st.mean(x[2] for x in b) / st.mean(x[1] for x in b):.2f}"
        )
hp = [
    (g, float(r["next_gw_points"]))
    for g in snap
    for p, r in proj[g].items()
    if r["web_name"] == "Haaland"
]
print(" Haaland proj by GW:", hp)
