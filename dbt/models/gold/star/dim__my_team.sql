-- One row per team_id (2026-08-19: FPL_TEAM_ID and optional AI_TEAM_ID both land here now,
-- see ingest_team.py). career_summary is grouped BY team_id and joined on it below - a plain
-- CROSS JOIN (correct when there was only ever one team) would cross-multiply every team
-- against every other team's career summary once a second team_id exists.
WITH career_summary AS (
    SELECT
        team_id,
        COUNT(*) AS seasons_played,
        MAX(total_points) AS best_season_points,
        MIN(rank_percentage) AS best_season_rank_percentage
    FROM {{ ref('slvr__my_team_season_history') }}
    GROUP BY team_id
)

SELECT
    t.team_id,
    {{ team_label('t.team_id') }} AS team_label,
    t.team_name,
    t.overall_points,
    t.overall_rank,
    t.current_gameweek_points,
    t.current_gameweek_rank,
    t.current_event,
    t.bank,
    t.squad_value,
    t.last_deadline_total_transfers,
    t.started_event,
    c.seasons_played,
    c.best_season_points,
    c.best_season_rank_percentage
FROM {{ ref('slvr__my_team') }} AS t
LEFT JOIN career_summary AS c ON t.team_id = c.team_id
