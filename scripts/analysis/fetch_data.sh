#!/usr/bin/env bash
# Pull the inputs for the GW6-8 analysis scripts into DATA_DIR (default: ./analysis_data).
#   DATA_DIR/rev : FPL live points + AI/human team picks for GW6-8, and the stored projection snapshots
#   DATA_DIR/bt  : per-gameweek performance, prior-season totals and positions from the warehouse
# Needs the fpl-postgres container running and internet access for the FPL API.
set -euo pipefail

DATA_DIR="${1:-./analysis_data}"
: "${AI_TEAM_ID:?set AI_TEAM_ID}" "${FPL_TEAM_ID:?set FPL_TEAM_ID}"
PG_USER="${POSTGRES_USER:-fpl_user}"
PG_DB="${POSTGRES_DB:-fpl_analytics}"
mkdir -p "$DATA_DIR/rev" "$DATA_DIR/bt"

pg_csv() {  # pg_csv "<select ...>" <output file>
  docker exec fpl-postgres psql -U "$PG_USER" -d "$PG_DB" -c "\copy ($1) to stdout csv header" > "$2"
}

for gw in 6 7 8; do
  curl -sf "https://fantasy.premierleague.com/api/event/$gw/live/" > "$DATA_DIR/rev/live$gw.json"
  for team in "$AI_TEAM_ID" "$FPL_TEAM_ID"; do
    curl -sf "https://fantasy.premierleague.com/api/entry/$team/event/$gw/picks/" > "$DATA_DIR/rev/p${gw}_$team.json"
  done
done

pg_csv "select captured_on, captured_at, player_id, web_name, position_short, price, status, play_probability,
        trust_weight, next_gw_number, next_gw_points, next_3_gws_total_points
        from gold_marts.rpt__player_projection_history where captured_on >= '2026-09-25'" "$DATA_DIR/rev/proj.csv"

# The last stored pre-deadline snapshot for each GW.
pg_csv "select captured_at, player_id, web_name, team_name, position_short, price, play_probability, trust_weight,
        recency_signal, reliability_multiplier, is_penalty_taker, is_set_piece_taker, next_gw_number, next_gw_points
        from gold_marts.rpt__player_projection_history
        where (next_gw_number, to_char(captured_at, 'YYYY-MM-DD HH24:MI')) in
              ((6, '2026-10-01 18:05'), (7, '2026-10-16 12:26'), (8, '2026-10-23 17:02'))" "$DATA_DIR/rev/snap.csv"

pg_csv "select player_id, gameweek, total_points, minutes, goals_scored, assists, expected_goals, expected_assists
        from gold_star.fct__player_gameweek_performance" "$DATA_DIR/bt/gw.csv"
pg_csv "select player_id, season_name, total_points, minutes from gold_star.fct__player_season_history" "$DATA_DIR/bt/season.csv"
pg_csv "select player_id, web_name, position_short from gold_star.dim__players" "$DATA_DIR/bt/players.csv"

wc -l "$DATA_DIR"/rev/*.csv "$DATA_DIR"/bt/*.csv
