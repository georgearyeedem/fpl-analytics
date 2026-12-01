WITH latest_snapshot AS (
    SELECT payload
    FROM {{ source('bronze', 'bootstrap_static') }}
    ORDER BY fetched_at DESC
    LIMIT 1
),

teams AS (
    SELECT JSONB_ARRAY_ELEMENTS(payload -> 'teams') AS team
    FROM latest_snapshot
)

SELECT
    (team ->> 'id')::INT AS team_id,
    team ->> 'name' AS team_name,
    team ->> 'short_name' AS short_name,
    (team ->> 'strength')::INT AS strength,
    (team ->> 'strength_overall_home')::INT AS strength_overall_home,
    (team ->> 'strength_overall_away')::INT AS strength_overall_away,
    (team ->> 'strength_attack_home')::INT AS strength_attack_home,
    (team ->> 'strength_attack_away')::INT AS strength_attack_away,
    (team ->> 'strength_defence_home')::INT AS strength_defence_home,
    (team ->> 'strength_defence_away')::INT AS strength_defence_away,
    (team ->> 'played')::INT AS played,
    (team ->> 'win')::INT AS win,
    (team ->> 'draw')::INT AS draw,
    (team ->> 'loss')::INT AS loss,
    (team ->> 'points')::INT AS points,
    (team ->> 'position')::INT AS league_position
FROM teams
