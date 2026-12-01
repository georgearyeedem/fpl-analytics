{{ config(materialized='view') }}

-- Transfer targets ranked by value, within an optional price ceiling.
-- points_per_million is stale pre-GW1 (carries over last season's total — see dim__players'
-- inline comment): treat this as a rough last-season baseline, not a current-form signal,
-- until GW1 data lands and it self-corrects.
--
-- is_in_my_team: whether this player is in my most recent gameweek's squad — filter with
-- WHERE NOT is_in_my_team to exclude players you already own. Correctly false for everyone
-- pre-GW1 (see rpt__best_differentials' inline comment for why).
--
-- transfer_max_price is a dbt var (dbt_project.yml, default 100 = effectively unfiltered) —
-- override per-run rather than editing this file, e.g.
-- `dbt build --vars '{transfer_max_price: 6.5}'`.
WITH my_current_squad AS (
    SELECT DISTINCT player_id
    FROM {{ ref('rpt__my_current_squad') }}
)

SELECT
    p.player_id,
    p.web_name,
    p.team_name,
    p.position_short,
    p.price,
    p.total_points,
    p.points_per_million,
    p.selected_by_percent,
    p.status,
    (m.player_id IS NOT NULL) AS is_in_my_team
FROM {{ ref('dim__players') }} AS p
LEFT JOIN my_current_squad AS m ON p.player_id = m.player_id
WHERE
    p.status = 'a'
    AND p.price <= {{ var('transfer_max_price') }}
ORDER BY p.points_per_million DESC NULLS LAST
