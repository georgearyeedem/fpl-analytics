-- One row per player per gameweek squad selection. Correctly empty until GW1 is played (only
-- gameweeks already played get landed at all — see entry_picks source description).
-- Field names (picks[].element/position/multiplier/is_captain/is_vice_captain,
-- entry_history.*, active_chip) are corroborated against a real, actively-maintained community
-- project that parses this exact endpoint (vaastav/Fantasy-Premier-League's top_managers.py),
-- not directly observed from a live payload — the endpoint 404s for every team until a
-- gameweek is actually played, so there's nothing live to check against yet. Worth a real
-- spot-check once GW1 finishes and this model gets its first real rows.
-- Latest snapshot per (team_id, gameweek), not just per gameweek - two team IDs can be
-- ingested (FPL_TEAM_ID, optional AI_TEAM_ID), each with their own picks for the same
-- gameweek number.
WITH latest_snapshot AS (
    SELECT DISTINCT ON (team_id, gameweek)
        team_id,
        gameweek,
        payload
    FROM {{ source('bronze', 'entry_picks') }}
    ORDER BY team_id, gameweek, fetched_at DESC
),

picks AS (
    SELECT
        team_id,
        gameweek,
        payload -> 'entry_history' AS gw_summary,
        payload ->> 'active_chip' AS active_chip,
        JSONB_ARRAY_ELEMENTS(payload -> 'picks') AS pick
    FROM latest_snapshot
)

SELECT
    team_id,
    gameweek,
    (pick ->> 'element')::INT AS player_id,
    (pick ->> 'position')::INT AS squad_position,
    (pick ->> 'multiplier')::INT AS multiplier,
    (pick ->> 'is_captain')::BOOLEAN AS is_captain,
    (pick ->> 'is_vice_captain')::BOOLEAN AS is_vice_captain,
    active_chip,
    (gw_summary ->> 'points')::INT AS gameweek_points,
    (gw_summary ->> 'bank')::INT AS bank,
    (gw_summary ->> 'value')::INT AS squad_value,
    (gw_summary ->> 'event_transfers')::INT AS transfers_made,
    (gw_summary ->> 'event_transfers_cost')::INT AS transfer_cost,
    (gw_summary ->> 'points_on_bench')::INT AS points_on_bench
FROM picks
