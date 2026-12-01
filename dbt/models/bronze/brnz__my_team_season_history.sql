-- Latest snapshot per team_id, not just overall - two team IDs can be ingested (FPL_TEAM_ID,
-- optional AI_TEAM_ID).
WITH latest_snapshot AS (
    SELECT DISTINCT ON (team_id)
        team_id,
        payload
    FROM {{ source('bronze', 'entry_history') }}
    ORDER BY team_id, fetched_at DESC
),

seasons AS (
    SELECT
        team_id,
        JSONB_ARRAY_ELEMENTS(payload -> 'past') AS season
    FROM latest_snapshot
)

SELECT
    team_id,
    season ->> 'season_name' AS season_name,
    (season ->> 'total_points')::INT AS total_points,
    (season ->> 'rank')::BIGINT AS overall_rank,
    (season ->> 'rank_percentage')::NUMERIC AS rank_percentage
FROM seasons
