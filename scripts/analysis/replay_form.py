"""Full-model replay varying the form weight (optimizer_form_max_weight) together with
K.

Usage: python replay_form.py DATA_DIR   (DATA_DIR holds bt/ and rev/ from fetch_data.sh)
"""

import contextlib
import io
import runpy
import statistics as st
from pathlib import Path

with contextlib.redirect_stdout(io.StringIO()):
    ns = runpy.run_path(str(Path(__file__).with_name("fullmodel_replay.py")))
rows, live, gw, pos, shrunk, undamp, damp, topn = [
    ns[k] for k in ("rows", "live", "gw", "pos", "shrunk", "undamp", "damp", "topn")
]


def replay(K, fw_new):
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
        new = old
        base = rs * rm * pp * tw
        a, b = shrunk(p, g, K), shrunk(p, g, 3)
        if base > 0 and old > 0 and a is not None:
            form = st.mean(
                gw[p].get(h, {"pts": 0})["pts"] for h in range(g - 4, g)
            )  # approx FPL form
            nrs = rs + tw * (
                (fw_new * form + (1 - fw_new) * a) - (0.15 * form + 0.85 * b)
            )  # swap the stored blend for the new one
            new = damp(max(nrs, 0) * rm * pp * tw * undamp(old) / base)
        out.append(
            dict(
                g=g,
                p=p,
                name=r["web_name"],
                pos=r["position_short"],
                new=new,
                act=s["total_points"],
            )
        )
    return out


for K, fw in ((3, 0.15), (3, 0.0), (15, 0.0), (3, 0.3)):
    R = replay(K, fw)
    for lbl, kw in (("top-30", dict(n=30)), ("by position", dict(n=0, by_pos=True))):
        sel = topn(R, "new", **kw)
        per = [st.mean(x["act"] for x in sel if x["g"] == g) for g in (6, 7, 8)]
        print(
            f" K={K:2} form={fw:.2f} {lbl:12} "
            f"avg actual {st.mean(x['act'] for x in sel):.2f} "
            f"(GW6 {per[0]:.2f}, GW7 {per[1]:.2f}, GW8 {per[2]:.2f}) act/pred "
            f"{st.mean(x['act'] for x in sel) / st.mean(x['new'] for x in sel):.2f}"
        )
