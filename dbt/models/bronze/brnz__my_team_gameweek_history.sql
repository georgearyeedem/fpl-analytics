-- One row per gameweek already played this season, from entry_history's "current" array.
-- Correctly empty until GW1 is played.
-- Latest snapshot per team_id, not just overall - two team IDs can be ingested (FPL_TEAM_ID,
-- optional AI_TEAM_ID).
WITH latest_snapshot AS (
    SELECT DISTINCT ON (team_id)
        team_id,
        payload
    FROM {{ source('bronze', 'entry_history') }}
    ORDER BY team_id, fetched_at DESC
),

gameweeks AS (
    SELECT
        team_id,
        JSONB_ARRAY_ELEMENTS(payload -> 'current') AS gw
    FROM latest_snapshot
)

SELECT
    team_id,
    (gw ->> 'event')::INT AS gameweek,
    (gw ->> 'points')::INT AS points,
    (gw ->> 'total_points')::INT AS total_points,
    (gw ->> 'rank')::BIGINT AS gameweek_rank,
    (gw ->> 'overall_rank')::BIGINT AS overall_rank,
    (gw ->> 'bank')::INT AS bank,
    (gw ->> 'value')::INT AS squad_value,
    (gw ->> 'event_transfers')::INT AS transfers_made,
    (gw ->> 'event_transfers_cost')::INT AS transfer_cost,
    (gw ->> 'points_on_bench')::INT AS points_on_bench
FROM gameweeks
