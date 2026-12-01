WITH latest_snapshot AS (
    SELECT DISTINCT ON (player_id)
        player_id,
        payload
    FROM {{ source('bronze', 'element_summary') }}
    ORDER BY player_id, fetched_at DESC
),

history AS (
    SELECT
        player_id,
        JSONB_ARRAY_ELEMENTS(payload -> 'history') AS gw
    FROM latest_snapshot
)

SELECT
    player_id,
    (gw ->> 'round')::INT AS gameweek,
    (gw ->> 'fixture')::INT AS fixture_id,
    (gw ->> 'opponent_team')::INT AS opponent_team_id,
    (gw ->> 'was_home')::BOOLEAN AS was_home,
    (gw ->> 'kickoff_time')::TIMESTAMPTZ AS kickoff_time,
    (gw ->> 'total_points')::INT AS total_points,
    (gw ->> 'minutes')::INT AS minutes,
    (gw ->> 'starts')::INT AS starts,
    (gw ->> 'goals_scored')::INT AS goals_scored,
    (gw ->> 'assists')::INT AS assists,
    (gw ->> 'clean_sheets')::INT AS clean_sheets,
    (gw ->> 'goals_conceded')::INT AS goals_conceded,
    (gw ->> 'own_goals')::INT AS own_goals,
    (gw ->> 'penalties_saved')::INT AS penalties_saved,
    (gw ->> 'penalties_missed')::INT AS penalties_missed,
    (gw ->> 'yellow_cards')::INT AS yellow_cards,
    (gw ->> 'red_cards')::INT AS red_cards,
    (gw ->> 'saves')::INT AS saves,
    (gw ->> 'bonus')::INT AS bonus,
    (gw ->> 'bps')::INT AS bps,
    (gw ->> 'influence')::NUMERIC AS influence,
    (gw ->> 'creativity')::NUMERIC AS creativity,
    (gw ->> 'threat')::NUMERIC AS threat,
    (gw ->> 'ict_index')::NUMERIC AS ict_index,
    -- Per-gameweek underlying-quality metrics (added alongside their already-ingested
    -- season-level equivalents in brnz__players) - these feed a rolling recency signal in
    -- rpt__player_projected_points that's lower-variance than FPL's own points-based `form`
    -- for small early-season samples, since xG/xA/defensive_contribution are earned-chance
    -- metrics rather than a single game's actual (noisier) points outcome.
    (gw ->> 'expected_goals')::NUMERIC AS expected_goals,
    (gw ->> 'expected_assists')::NUMERIC AS expected_assists,
    (gw ->> 'expected_goal_involvements')::NUMERIC AS expected_goal_involvements,
    (gw ->> 'expected_goals_conceded')::NUMERIC AS expected_goals_conceded,
    (gw ->> 'defensive_contribution')::INT AS defensive_contribution,
    (gw ->> 'value')::INT AS value_raw,
    (gw ->> 'transfers_balance')::INT AS transfers_balance,
    (gw ->> 'selected')::BIGINT AS selected,
    (gw ->> 'transfers_in')::INT AS transfers_in,
    (gw ->> 'transfers_out')::INT AS transfers_out
FROM history
