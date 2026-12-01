-- Unlike the other brnz__ models, this one deliberately keeps every snapshot rather than
-- deduping to the latest fetch — price/ownership movement over time is the whole point.
WITH snapshots AS (
    SELECT
        fetched_at,
        JSONB_ARRAY_ELEMENTS(payload -> 'elements') AS element
    FROM {{ source('bronze', 'bootstrap_static') }}
)

SELECT
    fetched_at,
    (element ->> 'id')::INT AS player_id,
    (element ->> 'now_cost')::INT AS now_cost,
    (element ->> 'selected_by_percent')::NUMERIC AS selected_by_percent,
    (element ->> 'transfers_in_event')::INT AS transfers_in_event,
    (element ->> 'transfers_out_event')::INT AS transfers_out_event,
    (element ->> 'cost_change_event')::INT AS cost_change_event,
    (element ->> 'cost_change_start')::INT AS cost_change_start,
    (element ->> 'form')::NUMERIC AS form,
    element ->> 'status' AS status,
    -- FPL's own price-move projection (added 2026-09-08) - progress toward a
    -- threshold as a percent (100+ = a rise/fall is imminent) per day out (offset 0/1/2), plus
    -- a likelihood tier (1-3). Genuinely independent of net_transfers_event below - FPL
    -- computes this from their own full transfer-market view, not just what's derivable from
    -- these periodic public snapshots, unlike ep_next (tried and reverted the same day -
    -- that one really was just a copy of `form`, confirmed live; this one isn't - the two
    -- numbers diverge for real players and price_change_projections is structured as a
    -- genuine forward projection, not a restated existing field).
    (element ->> 'price_change_percent')::NUMERIC AS price_change_percent,
    (element -> 'price_change_projections') AS price_change_projections
FROM snapshots
