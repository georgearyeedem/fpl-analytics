WITH latest_snapshot AS (
    SELECT payload
    FROM {{ source('bronze', 'bootstrap_static') }}
    ORDER BY fetched_at DESC
    LIMIT 1
),

events AS (
    SELECT JSONB_ARRAY_ELEMENTS(payload -> 'events') AS event_row
    FROM latest_snapshot
)

SELECT
    (event_row ->> 'id')::INT AS event_id,
    event_row ->> 'name' AS event_name,
    (event_row ->> 'deadline_time')::TIMESTAMPTZ AS deadline_time,
    (event_row ->> 'average_entry_score')::INT AS average_entry_score,
    (event_row ->> 'highest_score')::INT AS highest_score,
    (event_row ->> 'finished')::BOOLEAN AS finished,
    (event_row ->> 'is_previous')::BOOLEAN AS is_previous,
    (event_row ->> 'is_current')::BOOLEAN AS is_current,
    (event_row ->> 'is_next')::BOOLEAN AS is_next,
    (event_row ->> 'most_selected')::INT AS most_selected_player_id,
    (event_row ->> 'most_transferred_in')::INT AS most_transferred_in_player_id,
    (event_row ->> 'most_captained')::INT AS most_captained_player_id,
    (event_row ->> 'most_vice_captained')::INT AS most_vice_captained_player_id,
    (event_row ->> 'transfers_made')::BIGINT AS transfers_made
FROM events
