{{ config(materialized='view') }}

-- Captaincy comparison for the upcoming gameweek: pairs each attacking player with their next
-- fixture's difficulty and ranks them with an explicit captaincy_score/captaincy_rank, rather
-- than leaving the reader to eyeball fixture_difficulty vs points_per_game themselves.
--
-- Recency signal: COALESCE(NULLIF(form, 0), points_per_game) — once real gameweek data exists,
-- `form` (a live, rolling rate stat) takes over automatically; pre-GW1, when form is correctly
-- 0 for everyone, it falls back to `points_per_game`. Deliberately NOT total_points here: as a
-- cumulative season total, total_points unfairly favours players who logged more minutes rather
-- than the ones who scored efficiently — points_per_game is a rate stat, comparable across
-- players regardless of minutes played, and is what real FPL managers lean on pre-GW1 in the
-- absence of any current-season form to go on.
--
-- fixture_difficulty is 1 (easiest) to 5 (hardest); (6 - fixture_difficulty) inverts it so
-- higher is always better in the score. The recency-signal weight vs fixture ease's implicit
-- 1x is a starting heuristic, not a tuned model — recency/form should dominate once real
-- gameweek data exists, but reasonable people could weight this differently. Tunable via dbt
-- vars (dbt_project.yml) rather than editing this file:
-- `dbt build --vars '{captaincy_recency_weight: 3}'`.
--
-- penalty_bonus/defensive_bonus: extra, more reliable avenues to points should increase
-- captaincy appeal beyond raw scoring form, so they're added as flat bonuses rather than folded
-- into recency_signal (which would blur "how good generally" with "how many ways can they
-- score"):
--   - penalty_bonus: captaincy_penalty_bonus (default 2) if this player is their club's
--     primary penalty taker (penalties_order = 1) — live, current-season squad-role info, no
--     pre-GW1 caveat.
--   - defensive_bonus: captaincy_defensive_bonus (default 2) if defensive_contribution_per_90
--     already clears captaincy_defensive_contribution_threshold (default 12 — the real FPL
--     MID/FWD defensive contribution threshold; only change this var if FPL itself changes the
--     rule). Default bonus size matches the actual in-game point value (2pts/match). Pre-GW1
--     this reads from last season's rate (same caveat as points_per_game); self-corrects once
--     real minutes accumulate this season.
-- Expect this score to become genuinely meaningful (not just a fixture-difficulty tiebreak
-- padded with bonuses) once GW1 data lands.
WITH next_gameweek AS (
    SELECT gameweek
    FROM {{ ref('slvr__events') }}
    WHERE is_next
),

next_fixture AS (
    SELECT
        f.team_h_id AS team_id,
        f.team_h_difficulty AS fixture_difficulty,
        f.team_a_name AS opponent_name,
        TRUE AS is_home
    FROM {{ ref('fct__fixtures') }} AS f
    INNER JOIN next_gameweek AS ng ON f.gameweek = ng.gameweek

    UNION ALL

    SELECT
        f.team_a_id AS team_id,
        f.team_a_difficulty AS fixture_difficulty,
        f.team_h_name AS opponent_name,
        FALSE AS is_home
    FROM {{ ref('fct__fixtures') }} AS f
    INNER JOIN next_gameweek AS ng ON f.gameweek = ng.gameweek
),

scored AS (
    SELECT
        p.player_id,
        p.web_name,
        p.team_name,
        p.position_short,
        p.price,
        p.form,
        p.points_per_game,
        p.total_points,
        p.penalties_order,
        p.defensive_contribution_per_90,
        nf.opponent_name,
        nf.is_home,
        nf.fixture_difficulty,
        COALESCE(NULLIF(p.form, 0), p.points_per_game) AS recency_signal,
        (p.penalties_order = 1) AS is_penalty_taker,
        (COALESCE(p.defensive_contribution_per_90, 0) >= {{ var('captaincy_defensive_contribution_threshold') }})
            AS meets_defensive_contribution_threshold,
        CASE WHEN p.penalties_order = 1 THEN {{ var('captaincy_penalty_bonus') }} ELSE 0 END
            AS penalty_bonus,
        CASE
            WHEN COALESCE(p.defensive_contribution_per_90, 0) >= {{ var('captaincy_defensive_contribution_threshold') }}
                THEN {{ var('captaincy_defensive_bonus') }}
            ELSE 0
        END AS defensive_bonus
    FROM {{ ref('dim__players') }} AS p
    INNER JOIN next_fixture AS nf ON p.team_id = nf.team_id
    WHERE
        p.status = 'a'
        AND p.position_short IN ('MID', 'FWD')
),

with_score AS (
    SELECT
        *,
        (COALESCE(recency_signal, 0) * {{ var('captaincy_recency_weight') }})
        + (6 - fixture_difficulty) + penalty_bonus + defensive_bonus AS captaincy_score
    FROM scored
)

SELECT
    *,
    RANK() OVER (ORDER BY captaincy_score DESC) AS captaincy_rank
FROM with_score
ORDER BY captaincy_rank
