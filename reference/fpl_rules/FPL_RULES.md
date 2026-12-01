# FPL 2026/27 rules — authoritative reference

Derived from **`game_config_snapshot.json`** in this folder, fetched directly from the live
FPL API (`https://fantasy.premierleague.com/api/bootstrap-static/`'s `game_config`,
`element_types`, `game_settings`, and `chips` fields) — not scraped from the `/help/rules`
page, which is a JS SPA that doesn't render for automated fetching. This is the FPL game's own
structured config, the same data the official site itself runs on, so it's more reliable than
any secondary source. Snapshot timestamp is in the JSON file — re-run the fetch (see below) if
the season's rules ever look like they've changed, rather than trusting a stale copy.

**Re-fetch command** (from `fpl-analytics/`):
```python
python -c "
import requests, json
from datetime import datetime, timezone
data = requests.get('https://fantasy.premierleague.com/api/bootstrap-static/', timeout=15).json()
snapshot = {
    'fetched_at': datetime.now(timezone.utc).isoformat(),
    'source': 'https://fantasy.premierleague.com/api/bootstrap-static/',
    'game_config': data['game_config'],
    'element_types': data['element_types'],
    'game_settings': data['game_settings'],
    'chips': data['chips'],
}
json.dump(snapshot, open('reference/fpl_rules/game_config_snapshot.json', 'w'), indent=2)
"
```

## Squad rules (`game_config.rules` / `element_types`)

- Squad size: **15** (`squad_squadsize`), Starting XI: **11** (`squad_squadplay`)
- Budget: **£100.0m** (`squad_total_spend: 1000`, `ui_currency_multiplier: 10` → ÷10 for £m)
- Max **3** players from any one real club (`squad_team_limit`)
- Per-position squad/XI limits (`element_types[].squad_select` / `squad_min_play` /
  `squad_max_play`) — matches `SQUAD_POSITION_LIMITS`/`XI_POSITION_MIN`/`XI_POSITION_MAX` in
  `scripts/optimizer/optimize_squad.py`:

| Position | Squad count | XI min | XI max |
|---|---|---|---|
| GKP | 2 | 1 | 1 |
| DEF | 5 | 3 | 5 |
| MID | 5 | 2 | 5 |
| FWD | 3 | 1 | 3 |

- Transfers: 1 free transfer/week, rolls up to a cap of **5** banked
  (`transfers_cap: 20` is in the API's internal units — `max_extra_free_transfers: 4` beyond
  the 1 you always have is the actual "up to 5" figure), extra transfers cost -4pts
  (`transfers_sell_on_fee: 0.5` is the separate "sell for half the profit" rule, not the
  transfer-cost penalty — the -4pt hit itself isn't a `game_config` field, it's fixed game
  logic).
- Vice-captain is a real, API-level feature (`sys_vice_captain_enabled: true`) — if the
  captain doesn't play, the vice-captain's points double instead. Not just a UI convention.
- Chips: see `chips` array in the snapshot for the current season's chip windows/availability.

## Scoring table (`game_config.scoring`)

| Action | GKP | DEF | MID | FWD |
|---|---|---|---|---|
| 1-59 min played (`short_play`) | 1 | 1 | 1 | 1 |
| 60+ min played (`long_play`) | 2 | 2 | 2 | 2 |
| Goal (`goals_scored`) | **10** | 6 | 5 | 4 |
| Assist (`assists`) | 3 | 3 | 3 | 3 |
| Clean sheet (`clean_sheets`) | 4 | 4 | 1 | 0 |
| Every 2 goals conceded (`goals_conceded`) | -1 | -1 | 0 | 0 |
| Penalty save (`penalties_saved`) | 5 | — | — | — |
| Penalty miss (`penalties_missed`) | -2 | -2 | -2 | -2 |
| Yellow card (`yellow_cards`) | -1 | -1 | -1 | -1 |
| Red card (`red_cards`) | -3 | -3 | -3 | -3 |
| Own goal (`own_goals`) | -2 | -2 | -2 | -2 |
| Defensive contribution (`defensive_contribution`) | 0 | 2 | 2 | 2 |
| Bonus points (`bonus`) | per-match BPS ranking, see below | | | |

`saves: 1` in the raw config is a per-unit rate (every N saves, not exposed as N here —
cross-checked secondary sources put N at 3, i.e. every 3 saves = 1pt for GKP; not
API-confirmed structurally the way the table above is).

**Confirms exactly what the project's `project_fpl_analytics_scoring_rules` memory already
had** (GKP goal = 10pts, defensive contribution flat +2 for DEF/MID/FWD not GKP) — but this
file is now the authoritative, re-fetchable source; the memory was built from cross-checked
secondary sources since this API endpoint hadn't been located yet at the time.

### Defensive contribution thresholds — not exposed in this API response

`game_config.scoring.defensive_contribution` confirms flat **+2pts** for DEF/MID/FWD (0 for
GKP) but does **not** expose the CBIT threshold that triggers it. Per the
`project_fpl_analytics_scoring_rules` memory (cross-checked secondary sources, not yet
API-confirmed): **DEF need 10+** combined clearances+blocks+interceptions+tackles;
**MID/FWD need 12+** combined CBIT **+ ball recoveries**. Used in
`dbt/models/gold/marts/optimizer_mart/rpt__player_projected_points.sql`'s
`optimizer_defcon_threshold_def`/`optimizer_defcon_threshold_mid_fwd` vars. Re-verify against
real gameweek data once GW1 lands if any defensive-contribution point award ever looks wrong
against this assumed threshold.

## Bonus Points System (BPS)

Not present in `game_config` — BPS is a live per-match ranking system (top 3 BPS scorers in a
match get 3/2/1 bonus points), not a fixed lookup table exposable via static config. The
`project_fpl_analytics_scoring_rules` memory's BPS notes (2025/26 rework: CBI now 1 BPS per 3
actions, tackled players no longer lose BPS, GK saves flattened to 2 BPS each, penalty saves
7 BPS) remain secondary-sourced.
