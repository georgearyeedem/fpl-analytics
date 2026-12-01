{{ config(materialized='view') }}

-- Prior-seasons record per player - the same "Previous Seasons" table the FPL site itself
-- shows on a player's page (Pts, minutes, goals, assists, xG/xA, defensive contribution, ...),
-- one row per player per season, newest season first. Joined to dim__players for name/team/
-- position so this is usable standalone in Metabase without a second lookup.

SELECT
    h.player_id,
    p.web_name,
    p.team_name,
    p.position_short,
    h.season_name,
    h.start_price,
    h.end_price,
    h.total_points,
    h.minutes,
    h.starts,
    h.goals_scored,
    h.assists,
    h.clean_sheets,
    h.goals_conceded,
    h.own_goals,
    h.penalties_saved,
    h.penalties_missed,
    h.yellow_cards,
    h.red_cards,
    h.saves,
    h.bonus,
    h.bps,
    h.influence,
    h.creativity,
    h.threat,
    h.ict_index,
    h.clearances_blocks_interceptions,
    h.recoveries,
    h.tackles,
    h.defensive_contribution,
    h.expected_goals,
    h.expected_assists,
    h.expected_goal_involvements,
    h.expected_goals_conceded
FROM {{ ref('fct__player_season_history') }} AS h
INNER JOIN {{ ref('dim__players') }} AS p ON p.player_id = h.player_id
ORDER BY h.player_id, h.season_name DESC
