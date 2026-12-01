SELECT
    team_id,
    gameweek,
    player_id,
    squad_position,
    multiplier,
    is_captain,
    is_vice_captain,
    active_chip,
    gameweek_points,
    ROUND(bank / 10.0, 1) AS bank,
    ROUND(squad_value / 10.0, 1) AS squad_value,
    transfers_made,
    transfer_cost,
    points_on_bench
FROM {{ ref('brnz__my_team_picks') }}
