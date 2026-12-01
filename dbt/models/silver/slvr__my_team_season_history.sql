SELECT
    team_id,
    season_name,
    total_points,
    overall_rank,
    rank_percentage
FROM {{ ref('brnz__my_team_season_history') }}
