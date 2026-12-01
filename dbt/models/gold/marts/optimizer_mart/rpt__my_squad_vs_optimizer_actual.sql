{{ config(materialized='view') }}

-- One row per gameweek: your real squad's actual scored points (team_label = 'real') vs the
-- optimizer account's actual scored points (team_label = 'optimizer') - both real results,
-- once a gameweek is actually played. Built 2026-08-19, ahead of GW1 (2026-08-21) - correctly
-- empty until then, same pattern as every other pre-GW1 model in this project (self-corrects
-- automatically once fct__my_team_gameweek_picks has real rows for both teams, no reshaping
-- needed).
--
-- Distinct from rpt__optimizer_predicted_vs_actual, which compares the optimizer against
-- *itself* (its own prediction vs. its own real-world result) - this report is real vs. real,
-- your actual squad against the optimizer's actual squad, with neither side being a
-- projection.
--
-- transfer_cost is surfaced separately per team, not folded into the "before hits" figures -
-- keeps hit-adjusted net score (what should count toward a genuine end-of-season total)
-- distinguishable from the raw squad performance before any transfer strategy is factored in.
WITH real_actual AS (
    SELECT
        gameweek,
        SUM(points_contributed) AS real_points_before_hits,
        -- Same value on every row for a given team/gameweek (a team-level stat, not
        -- per-player) - MAX() just collapses the duplicates, not a real aggregation.
        MAX(transfer_cost) AS real_transfer_cost,
        MAX(CASE WHEN is_captain THEN web_name END) AS real_captain
    FROM {{ ref('fct__my_team_gameweek_picks') }}
    WHERE team_label = 'real'
    GROUP BY gameweek
),

optimizer_actual AS (
    SELECT
        gameweek,
        SUM(points_contributed) AS optimizer_points_before_hits,
        MAX(transfer_cost) AS optimizer_transfer_cost,
        MAX(CASE WHEN is_captain THEN web_name END) AS optimizer_captain
    FROM {{ ref('fct__my_team_gameweek_picks') }}
    WHERE team_label = 'optimizer'
    GROUP BY gameweek
)

SELECT
    COALESCE(r.gameweek, o.gameweek) AS gameweek,
    r.real_points_before_hits,
    r.real_transfer_cost,
    r.real_points_before_hits - COALESCE(r.real_transfer_cost, 0) AS real_points_after_hits,
    r.real_captain,
    o.optimizer_points_before_hits,
    o.optimizer_transfer_cost,
    o.optimizer_points_before_hits - COALESCE(o.optimizer_transfer_cost, 0)
        AS optimizer_points_after_hits,
    o.optimizer_captain,
    (o.optimizer_points_before_hits - COALESCE(o.optimizer_transfer_cost, 0))
    - (r.real_points_before_hits - COALESCE(r.real_transfer_cost, 0))
        AS optimizer_minus_real
FROM real_actual AS r
FULL OUTER JOIN optimizer_actual AS o ON r.gameweek = o.gameweek
ORDER BY gameweek
