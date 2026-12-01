WITH latest_snapshot AS (
    SELECT payload
    FROM {{ source('bronze', 'bootstrap_static') }}
    ORDER BY fetched_at DESC
    LIMIT 1
),

element_types AS (
    SELECT JSONB_ARRAY_ELEMENTS(payload -> 'element_types') AS element_type
    FROM latest_snapshot
)

SELECT
    (element_type ->> 'id')::INT AS element_type_id,
    element_type ->> 'singular_name' AS position_name,
    element_type ->> 'singular_name_short' AS position_short,
    (element_type ->> 'squad_min_play')::INT AS squad_min_play,
    (element_type ->> 'squad_max_play')::INT AS squad_max_play,
    (element_type ->> 'squad_select')::INT AS squad_select
FROM element_types
