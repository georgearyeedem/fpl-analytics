# Projection analysis scripts

One-off validation scripts (GW6-8 review, shrinkage backtest, full-model replay). They are not
part of the pipeline. `fetch_data.sh` and `review.py` read `AI_TEAM_ID` and `FPL_TEAM_ID` from the
environment.

```bash
./fetch_data.sh ./analysis_data            # FPL API + fpl-postgres extracts -> rev/ and bt/
python review.py ./analysis_data/rev       # calibration, AI/human XI + captain results, price bands
python band.py ./analysis_data/rev         # £5.5-7m over-projection breakdown by leg and flag
python backtest_shrink.py ./analysis_data/bt   # rate-leg-only K / prior / form grid
python bt_k.py ./analysis_data/bt              # wider K sweep of the same harness
python fullmodel_replay.py ./analysis_data     # stored projections replayed with a new K
python replay_form.py ./analysis_data          # replay with K and form weight varied together
```

Snapshot times (GW6 10-01 18:05, GW7 10-16 12:26, GW8 10-23 17:02) and the GW range are
hard-coded. Change them in `fetch_data.sh`, `review.py` and the GW loops to review later weeks.
`analysis_data/` is git-ignored.
