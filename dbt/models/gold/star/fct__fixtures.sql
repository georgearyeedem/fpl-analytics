SELECT
    f.fixture_id,
    f.gameweek,
    f.team_h_id,
    th.team_name AS team_h_name,
    th.short_name AS team_h_short_name,
    f.team_a_id,
    ta.team_name AS team_a_name,
    ta.short_name AS team_a_short_name,
    f.team_h_score,
    f.team_a_score,
    f.team_h_difficulty,
    f.team_a_difficulty,
    f.kickoff_time,
    f.fixture_status
FROM {{ ref('slvr__fixtures') }} AS f
LEFT JOIN {{ ref('slvr__teams') }} AS th ON f.team_h_id = th.team_id
LEFT JOIN {{ ref('slvr__teams') }} AS ta ON f.team_a_id = ta.team_id
