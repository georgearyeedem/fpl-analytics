-- One row per player per ingestion snapshot, with price/ownership diffed against the player's
-- own previous snapshot. cost_change_event/cost_change_start come straight from the FPL API and
-- reset each gameweek/season respectively; price_change/ownership_change here are computed
-- fetch-to-fetch instead, so they catch same-gameweek daily movement that cost_change_event
-- alone would miss if ingest.py runs more than once between gameweeks.
WITH snapshots AS (
    SELECT
        player_id,
        fetched_at,
        ROUND(now_cost / 10.0, 1) AS price,
        selected_by_percent,
        transfers_in_event,
        transfers_out_event,
        cost_change_event,
        cost_change_start,
        form,
        status,
        price_change_percent,
        -- Today's (offset 0) entry only - see brnz__player_snapshot_history's own comment on
        -- why this field is worth ingesting at all. offset 1/2 (tomorrow/day after) aren't
        -- pulled out here since this mart only acts on "is a move close right now."
        (
            SELECT (proj ->> 'likelihood')::INT
            FROM JSONB_ARRAY_ELEMENTS(price_change_projections) AS proj
            WHERE (proj ->> 'offset')::INT = 0
        ) AS price_change_likelihood
    FROM {{ ref('brnz__player_snapshot_history') }}
),

with_lag AS (
    SELECT
        *,
        LAG(price) OVER (PARTITION BY player_id ORDER BY fetched_at) AS prev_price,
        LAG(selected_by_percent) OVER (PARTITION BY player_id ORDER BY fetched_at) AS prev_selected_by_percent,
        LAG(fetched_at) OVER (PARTITION BY player_id ORDER BY fetched_at) AS prev_fetched_at
    FROM snapshots
)

SELECT
    player_id,
    fetched_at,
    prev_fetched_at,
    CASE
        WHEN prev_fetched_at IS NULL THEN NULL
        ELSE ROUND(EXTRACT(EPOCH FROM (fetched_at - prev_fetched_at)) / 86400.0, 2)
    END AS days_since_last_fetch,
    price,
    prev_price,
    price - prev_price AS price_change,
    CASE
        WHEN prev_price IS NULL THEN NULL
        WHEN price > prev_price THEN 'rise'
        WHEN price < prev_price THEN 'fall'
        ELSE 'none'
    END AS price_change_direction,
    selected_by_percent,
    prev_selected_by_percent,
    selected_by_percent - prev_selected_by_percent AS ownership_change,
    transfers_in_event,
    transfers_out_event,
    transfers_in_event - transfers_out_event AS net_transfers_event,
    cost_change_event,
    cost_change_start,
    form,
    status,
    price_change_percent,
    price_change_likelihood,
    CASE status
        WHEN 'a' THEN 'Available'
        WHEN 'i' THEN 'Injured'
        WHEN 'd' THEN 'Doubtful'
        WHEN 's' THEN 'Suspended'
        WHEN 'n' THEN 'Not available'
        WHEN 'u' THEN 'Unavailable'
    END AS status_description
FROM with_lag
ORDER BY player_id, fetched_at
