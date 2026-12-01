{{ config(materialized='view') }}

-- One row per gameweek: what the optimizer predicted its own squad would score that
-- gameweek specifically (effective_next_gw_points - not the combined multi-gameweek
-- total also on this row, see rpt__optimizer_squad_pick's schema.yml) vs what the
-- 'optimizer' team_label account (AI_TEAM_ID) actually scored, once that gameweek is
-- played. Correctly empty until GW1 is played and AI_TEAM_ID is configured (.env).
--
-- transfer_cost is surfaced separately, not folded into actual_points_before_hits -
-- the optimizer's prediction doesn't model transfer decisions or hit costs at all, so
-- comparing it against a hit-adjusted actual would conflate "was the projection
-- accurate" with "was the transfer strategy good".
--
-- WHICH COLUMN MEASURES WHAT (pick_* added 2026-09-22, after the GW1-5 review):
--   * predicted_points vs pick_actual_points - the only fair accuracy check. Both sides are
--     the SAME 15 players: what the optimizer picked, against what those players actually
--     scored. Use pick_points_difference to judge the projection model.
--   * predicted_points vs actual_points_before_hits - NOT an accuracy check, despite reading
--     like one. The optimizer picks a squad from scratch every gameweek; the real AI_TEAM_ID
--     account can only make a transfer or two a week, so the two squads diverge immediately.
--     Measured 2026-09-22 over GW1-5: the account held 100% of the picked squad in GW1, then
--     20%, 27%, 27%, 13%. The -45 to -57 point "misses" in GW3-5 are mostly that divergence,
--     not the model being wrong. Kept because tracking the account's own real score still
--     matters (actual_points_after_hits is the number that counts toward a season total).
--
-- pick_actual_points scores the picked STARTING XI with the captain doubled. Deliberately
-- simple, and both simplifications overstate it slightly against a real FPL score: no
-- auto-substitutions (a benched player never replaces a starter who didn't play), and no
-- vice-captain fallback (the captain is doubled even if they played 0 minutes).
WITH predicted AS (
    SELECT
        gameweek,
        SUM(effective_next_gw_points) AS predicted_points,
        MAX(CASE WHEN is_captain THEN web_name END) AS predicted_captain
    FROM {{ source('gold_external', 'rpt__optimizer_squad_pick') }}
    GROUP BY gameweek
),

pick_actual AS (
    -- What the optimizer's OWN picked XI actually scored that gameweek - the like-for-like
    -- side of predicted_points. A double gameweek has one fixture row per match, so SUM
    -- covers both.
    SELECT
        p.gameweek,
        SUM(f.total_points * CASE WHEN p.is_captain THEN 2 ELSE 1 END) AS pick_actual_points,
        COUNT(DISTINCT p.player_id) FILTER (WHERE f.minutes > 0) AS pick_starters_played
    FROM {{ source('gold_external', 'rpt__optimizer_squad_pick') }} AS p
    INNER JOIN {{ ref('fct__player_gameweek_performance') }} AS f
        ON f.player_id = p.player_id AND f.gameweek = p.gameweek
    WHERE p.is_starting
    GROUP BY p.gameweek
),

actual AS (
    SELECT
        gameweek,
        SUM(points_contributed) AS actual_points_before_hits,
        -- Same value on every row for a given team/gameweek (a team-level stat, not
        -- per-player) - MAX() just collapses the duplicates, not a real aggregation.
        MAX(transfer_cost) AS transfer_cost,
        MAX(CASE WHEN is_captain THEN web_name END) AS actual_captain
    FROM {{ ref('fct__my_team_gameweek_picks') }}
    WHERE team_label = 'optimizer'
    GROUP BY gameweek
)

SELECT
    COALESCE(p.gameweek, a.gameweek) AS gameweek,
    p.predicted_points,
    p.predicted_captain,
    pa.pick_actual_points,
    pa.pick_starters_played,
    pa.pick_actual_points - p.predicted_points AS pick_points_difference,
    a.actual_points_before_hits,
    a.transfer_cost,
    a.actual_points_before_hits - COALESCE(a.transfer_cost, 0) AS actual_points_after_hits,
    a.actual_captain,
    (a.actual_points_before_hits - COALESCE(a.transfer_cost, 0)) - p.predicted_points
        AS points_difference
FROM predicted AS p
FULL OUTER JOIN actual AS a ON p.gameweek = a.gameweek
LEFT JOIN pick_actual AS pa ON pa.gameweek = COALESCE(p.gameweek, a.gameweek)
ORDER BY gameweek
