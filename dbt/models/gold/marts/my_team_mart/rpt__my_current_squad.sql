{{ config(materialized='view') }}

-- Each team's most recent gameweek's 15-player squad. Correctly empty until GW1 is played —
-- FPL's picks endpoint (fct__my_team_gameweek_picks' source) only publishes a gameweek's squad
-- once that gameweek has actually been played; there's no legitimate way to see it before
-- then (the /my-team/ endpoint that would show pre-deadline squads is protected by FPL's
-- bot detection and isn't accessible from a script — see ingest_team.py's module docstring).
-- "Most recent" is scoped per team_id (2026-08-19) - two teams (FPL_TEAM_ID, optional
-- AI_TEAM_ID) could in principle be at different gameweeks, so a single global MAX(gameweek)
-- would be wrong for whichever team isn't at that max.
SELECT *
FROM {{ ref('fct__my_team_gameweek_picks') }} AS p
WHERE
    p.gameweek = (
        SELECT MAX(gameweek)
        FROM {{ ref('fct__my_team_gameweek_picks') }} AS latest
        WHERE latest.team_id = p.team_id
    )
ORDER BY p.team_id, p.squad_position
