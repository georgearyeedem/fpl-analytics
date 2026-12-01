SELECT
    fixture_id,
    event_id AS gameweek,
    team_h_id,
    team_a_id,
    team_h_score,
    team_a_score,
    team_h_difficulty,
    team_a_difficulty,
    kickoff_time,
    finished,
    started,
    minutes,
    CASE
        WHEN finished THEN 'finished'
        WHEN started THEN 'in_play'
        WHEN event_id IS NULL THEN 'postponed'
        ELSE 'upcoming'
    END AS fixture_status
FROM {{ ref('brnz__fixtures') }}
