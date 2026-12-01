"""Sweep K further (up to 80) in the simplified rate-leg backtest, split by tune/check
gameweeks.

Usage: python bt_k.py DATA_DIR/bt
"""

import contextlib
import io
import runpy
import sys
from pathlib import Path

sys.argv = ["backtest_shrink.py", sys.argv[1]]
with contextlib.redirect_stdout(io.StringIO()):
    ns = runpy.run_path(str(Path(__file__).with_name("backtest_shrink.py")))
ev = ns["evaluate"]
for pr in ("own", "mix"):
    for fw in (0.15, 0):
        print(f"prior={pr} form={fw}")
        for K in (3, 6, 10, 15, 25, 40, 80):
            r = [ev(K, pr, fw, g) for g in (range(3, 6), range(6, 9), range(3, 9))]
            print(
                f"  K={K:2}: top-30 avg actual  GW3-5 {r[0]['top_act']:.2f} "
                f"| GW6-8 {r[1]['top_act']:.2f} | all {r[2]['top_act']:.2f} "
                f"; top-30 act/pred all {r[2]['top_ratio']:.2f} "
                f"; corr all {r[2]['corr']:.3f}"
            )
