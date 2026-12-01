-- One row per player per gameweek in my squad, joined against the shared star for player
-- identity and actual gameweek performance. Correctly empty until GW1 is played — see
-- slvr__my_team_picks/brnz__my_team_picks for why (the API doesn't publish picks for a
-- gameweek until it's been played).
SELECT
    p.team_id,
    {{ team_label('p.team_id') }} AS team_label,
    p.gameweek,
    p.player_id,
    dp.web_name,
    dp.team_name AS player_team_name,
    dp.position_short,
    p.squad_position,
    p.multiplier,
    p.is_captain,
    p.is_vice_captain,
    p.active_chip,
    fgp.total_points AS player_gameweek_points,
    fgp.total_points * p.multiplier AS points_contributed,
    p.gameweek_points AS team_gameweek_points,
    p.bank,
    p.squad_value,
    p.transfers_made,
    p.transfer_cost,
    p.points_on_bench
FROM {{ ref('slvr__my_team_picks') }} AS p
LEFT JOIN {{ ref('dim__players') }} AS dp ON p.player_id = dp.player_id
LEFT JOIN {{ ref('fct__player_gameweek_performance') }} AS fgp
    ON p.player_id = fgp.player_id AND p.gameweek = fgp.gameweek
