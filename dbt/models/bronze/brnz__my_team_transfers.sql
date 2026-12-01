-- One row per transfer ever made. Correctly empty until the first transfer is made.
-- Field names (element_in/element_out/*_cost/event/time) are corroborated against a real,
-- actively-maintained community project that parses this exact endpoint (vaastav/
-- Fantasy-Premier-League), not directly observed from a live payload — no team anywhere has
-- made a transfer yet this preseason to verify against. Worth a real spot-check once this
-- project's own team makes its first transfer.
-- Latest snapshot per team_id, not just overall - two team IDs can be ingested (FPL_TEAM_ID,
-- optional AI_TEAM_ID).
WITH latest_snapshot AS (
    SELECT DISTINCT ON (team_id)
        team_id,
        payload
    FROM {{ source('bronze', 'entry_transfers') }}
    ORDER BY team_id, fetched_at DESC
),

transfers AS (
    SELECT
        team_id,
        JSONB_ARRAY_ELEMENTS(payload) AS transfer
    FROM latest_snapshot
)

SELECT
    team_id,
    (transfer ->> 'element_in')::INT AS player_in_id,
    (transfer ->> 'element_in_cost')::INT AS player_in_cost,
    (transfer ->> 'element_out')::INT AS player_out_id,
    (transfer ->> 'element_out_cost')::INT AS player_out_cost,
    (transfer ->> 'event')::INT AS gameweek,
    (transfer ->> 'time')::TIMESTAMPTZ AS transferred_at
FROM transfers
