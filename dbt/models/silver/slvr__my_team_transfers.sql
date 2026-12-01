SELECT
    team_id,
    player_in_id,
    ROUND(player_in_cost / 10.0, 1) AS player_in_cost,
    player_out_id,
    ROUND(player_out_cost / 10.0, 1) AS player_out_cost,
    gameweek,
    transferred_at
FROM {{ ref('brnz__my_team_transfers') }}
