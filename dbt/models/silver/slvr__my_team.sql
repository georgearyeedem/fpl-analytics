SELECT
    team_id,
    team_name,
    overall_points,
    overall_rank,
    current_gameweek_points,
    current_gameweek_rank,
    current_event,
    ROUND(last_deadline_bank / 10.0, 1) AS bank,
    ROUND(last_deadline_value / 10.0, 1) AS squad_value,
    last_deadline_total_transfers,
    started_event
FROM {{ ref('brnz__my_team') }}
