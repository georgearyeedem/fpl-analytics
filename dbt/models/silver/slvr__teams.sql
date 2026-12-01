SELECT
    team_id,
    team_name,
    short_name,
    strength,
    strength_overall_home,
    strength_overall_away,
    strength_attack_home,
    strength_attack_away,
    strength_defence_home,
    strength_defence_away,
    played,
    win,
    draw,
    loss,
    points,
    league_position
FROM {{ ref('brnz__teams') }}
