WITH latest_snapshot AS (
    SELECT payload
    FROM {{ source('bronze', 'bootstrap_static') }}
    ORDER BY fetched_at DESC
    LIMIT 1
),

elements AS (
    SELECT JSONB_ARRAY_ELEMENTS(payload -> 'elements') AS element
    FROM latest_snapshot
)

SELECT
    (element ->> 'id')::INT AS player_id,
    (element ->> 'team')::INT AS team_id,
    (element ->> 'element_type')::INT AS element_type_id,
    element ->> 'first_name' AS first_name,
    element ->> 'second_name' AS second_name,
    element ->> 'web_name' AS web_name,
    (element ->> 'now_cost')::INT AS now_cost,
    (element ->> 'total_points')::INT AS total_points,
    (element ->> 'event_points')::INT AS event_points,
    (element ->> 'points_per_game')::NUMERIC AS points_per_game,
    (element ->> 'form')::NUMERIC AS form,
    (element ->> 'selected_by_percent')::NUMERIC AS selected_by_percent,
    (element ->> 'minutes')::INT AS minutes,
    (element ->> 'starts')::INT AS starts,
    (element ->> 'goals_scored')::INT AS goals_scored,
    (element ->> 'assists')::INT AS assists,
    (element ->> 'clean_sheets')::INT AS clean_sheets,
    (element ->> 'goals_conceded')::INT AS goals_conceded,
    (element ->> 'own_goals')::INT AS own_goals,
    (element ->> 'penalties_saved')::INT AS penalties_saved,
    (element ->> 'penalties_missed')::INT AS penalties_missed,
    (element ->> 'yellow_cards')::INT AS yellow_cards,
    (element ->> 'red_cards')::INT AS red_cards,
    (element ->> 'saves')::INT AS saves,
    (element ->> 'bonus')::INT AS bonus,
    (element ->> 'bps')::INT AS bps,
    (element ->> 'ict_index')::NUMERIC AS ict_index,
    (element ->> 'influence')::NUMERIC AS influence,
    (element ->> 'creativity')::NUMERIC AS creativity,
    (element ->> 'threat')::NUMERIC AS threat,
    (element ->> 'expected_goals')::NUMERIC AS expected_goals,
    (element ->> 'expected_assists')::NUMERIC AS expected_assists,
    (element ->> 'expected_goal_involvements')::NUMERIC AS expected_goal_involvements,
    (element ->> 'expected_goals_conceded')::NUMERIC AS expected_goals_conceded,
    element ->> 'status' AS status,
    element ->> 'news' AS news,
    (element ->> 'chance_of_playing_next_round')::INT AS chance_of_playing_next_round,
    (element ->> 'chance_of_playing_this_round')::INT AS chance_of_playing_this_round,
    (element ->> 'in_dreamteam')::BOOLEAN AS in_dreamteam,
    (element ->> 'clearances_blocks_interceptions')::INT AS clearances_blocks_interceptions,
    (element ->> 'defensive_contribution')::INT AS defensive_contribution,
    (element ->> 'defensive_contribution_per_90')::NUMERIC AS defensive_contribution_per_90,
    (element ->> 'penalties_order')::INT AS penalties_order,
    (element ->> 'corners_and_indirect_freekicks_order')::INT AS corners_and_indirect_freekicks_order,
    (element ->> 'direct_freekicks_order')::INT AS direct_freekicks_order,
    -- ep_next/ep_this deliberately NOT ingested (tried, then reverted 2026-09-07): confirmed
    -- live these are identical to `form` for every player checked (Saka/Haaland/B.Fernandes
    -- all had ep_next == ep_this == form == points_per_game exactly) - not an independent
    -- projection at all, just a restated copy of a field already ingested above. Ingesting it
    -- would only invite a future comparison against this project's own model that's actually
    -- circular (comparing against a copy of one of the model's own inputs).
    -- When this player joined their *current* club - not previously landed. Feeds
    -- dim__players.recently_joined_club: last season's points_per_game/form are attached to
    -- the player regardless of which club earned them, so a player who transferred mid-window
    -- can have a projection based on a different team's context entirely (confirmed with real
    -- data 2026-08-19: Mbeumo's team_join_date is 2025-07-21, so his
    -- last-season points/minutes were earned at Brentford, not Man Utd).
    (element ->> 'team_join_date')::DATE AS team_join_date
FROM elements
