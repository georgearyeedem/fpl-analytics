-- Prior-seasons summary (payload -> 'history_past') from the same element-summary response
-- brnz__player_gameweek_history already reads payload -> 'history' from - the raw JSON has
-- carried this the whole time, it just hadn't been modeled yet (confirmed 2026-08-21: the FPL
-- site's own player pages show several seasons of history, this project only surfaced the
-- current one). One row per player per past season.

WITH latest_snapshot AS (
    SELECT DISTINCT ON (player_id)
        player_id,
        payload
    FROM {{ source('bronze', 'element_summary') }}
    ORDER BY player_id, fetched_at DESC
),

seasons AS (
    SELECT
        player_id,
        JSONB_ARRAY_ELEMENTS(payload -> 'history_past') AS season
    FROM latest_snapshot
)

SELECT
    player_id,
    season ->> 'season_name' AS season_name,
    (season ->> 'element_code')::INT AS element_code,
    (season ->> 'start_cost')::INT AS start_cost_raw,
    (season ->> 'end_cost')::INT AS end_cost_raw,
    (season ->> 'total_points')::INT AS total_points,
    (season ->> 'minutes')::INT AS minutes,
    (season ->> 'starts')::INT AS starts,
    (season ->> 'goals_scored')::INT AS goals_scored,
    (season ->> 'assists')::INT AS assists,
    (season ->> 'clean_sheets')::INT AS clean_sheets,
    (season ->> 'goals_conceded')::INT AS goals_conceded,
    (season ->> 'own_goals')::INT AS own_goals,
    (season ->> 'penalties_saved')::INT AS penalties_saved,
    (season ->> 'penalties_missed')::INT AS penalties_missed,
    (season ->> 'yellow_cards')::INT AS yellow_cards,
    (season ->> 'red_cards')::INT AS red_cards,
    (season ->> 'saves')::INT AS saves,
    (season ->> 'bonus')::INT AS bonus,
    (season ->> 'bps')::INT AS bps,
    (season ->> 'influence')::NUMERIC AS influence,
    (season ->> 'creativity')::NUMERIC AS creativity,
    (season ->> 'threat')::NUMERIC AS threat,
    (season ->> 'ict_index')::NUMERIC AS ict_index,
    (season ->> 'clearances_blocks_interceptions')::INT AS clearances_blocks_interceptions,
    (season ->> 'recoveries')::INT AS recoveries,
    (season ->> 'tackles')::INT AS tackles,
    (season ->> 'defensive_contribution')::INT AS defensive_contribution,
    (season ->> 'expected_goals')::NUMERIC AS expected_goals,
    (season ->> 'expected_assists')::NUMERIC AS expected_assists,
    (season ->> 'expected_goal_involvements')::NUMERIC AS expected_goal_involvements,
    (season ->> 'expected_goals_conceded')::NUMERIC AS expected_goals_conceded
FROM seasons
