{{ config(materialized='view') }}

-- Player-level: your actual squad's predicted points for a gameweek (from
-- my_squad_projected_snapshot - see that snapshot's comment for why this needs to be
-- historized rather than read live from rpt__my_squad_projected) vs what each player
-- actually scored once that gameweek was played (fct__my_team_gameweek_picks,
-- team_label = 'real'). Correctly only has predictions (no actuals) until GW1 is played -
-- built 2026-08-19, ahead of GW1 (2026-08-21).
--
-- For a given player+gameweek, the snapshot may hold more than one historical version
-- (the prediction can change day to day as form/fixtures update before the gameweek is
-- played) - DISTINCT ON keeps only the most recent one, i.e. the final prediction right
-- before that gameweek happened.

WITH predicted AS (
    SELECT DISTINCT ON (player_id, next_gw_number)
        player_id,
        web_name,
        team_name,
        position_short,
        next_gw_number AS gameweek,
        next_gw_points AS predicted_points,
        effective_next_gw_points AS predicted_effective_points,
        is_starting,
        is_captain AS predicted_is_captain
    FROM {{ ref('my_squad_projected_snapshot') }}
    ORDER BY player_id, next_gw_number, dbt_valid_from DESC
),

actual AS (
    SELECT
        player_id,
        gameweek,
        web_name,
        player_gameweek_points AS actual_points,
        points_contributed AS actual_effective_points,
        is_captain AS actual_is_captain
    FROM {{ ref('fct__my_team_gameweek_picks') }}
    WHERE team_label = 'real'
)

SELECT
    COALESCE(p.player_id, a.player_id) AS player_id,
    COALESCE(p.gameweek, a.gameweek) AS gameweek,
    COALESCE(p.web_name, a.web_name) AS web_name,
    p.team_name,
    p.position_short,
    p.is_starting,
    p.predicted_is_captain,
    p.predicted_points,
    p.predicted_effective_points,
    a.actual_points,
    a.actual_effective_points,
    a.actual_is_captain,
    a.actual_effective_points - p.predicted_effective_points AS points_difference
FROM predicted AS p
FULL OUTER JOIN actual AS a ON p.player_id = a.player_id AND p.gameweek = a.gameweek
ORDER BY gameweek, player_id
