SELECT
    team_id,
    gameweek,
    points,
    total_points,
    gameweek_rank,
    overall_rank,
    ROUND(bank / 10.0, 1) AS bank,
    ROUND(squad_value / 10.0, 1) AS squad_value,
    transfers_made,
    transfer_cost,
    points_on_bench
FROM {{ ref('brnz__my_team_gameweek_history') }}
