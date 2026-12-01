{{ config(materialized='view') }}

-- Best differentials: low ownership, high projected upside relative to the position's own
-- pool - and whether they'd actually improve either of your tracked squads.
--
-- Reworked 2026-09-07 (was: raw `form` + selected_by_percent threshold only, and never used
-- rpt__player_projected_points at all despite that being this project's real projection
-- model). Ranking now uses next_gw_points/next_3_gws_total_points - a fixture-aware,
-- trust-weighted projection - rather than a single noisy recent-form number. Also NOT
-- meaningful pre-GW1 for the same reason the old version wasn't: is_established/trust_weight
-- need real minutes to mean anything.
--
-- points_above_position_average: this differential's next_gw_points minus the average
-- next_gw_points among ESTABLISHED players (is_established, same "trust the rate" gate the
-- optimizer itself uses) at the same position - a real baseline, not an arbitrary form cutoff,
-- so "good differential" means "genuinely projects above the position's going rate", not just
-- "had one good recent game."
--
-- would_upgrade_squad / upgrade_for_team_id / points_improvement: cross-referenced against
-- rpt__my_transfer_suggestions (already computes "in_player vs my weakest same-position
-- starter, budget/club-limit checked") - answers "does this low-owned player actually solve a
-- problem I have," not just "is this player good in the abstract." A differential can be
-- excellent and still not show up here if you can't afford them or already own better - that's
-- correct, not a bug: this column is about actionable impact on YOUR squad specifically.
--
-- Ownership threshold is a dbt var (dbt_project.yml) - override per-run rather than editing
-- this file, e.g. `dbt build --select rpt__best_differentials --vars '{differential_max_ownership: 5}'`.
WITH my_current_squad AS (
    -- Official team name (dim__my_team), not team_label ('real'/'optimizer') - added
    -- 2026-09-08. STRING_AGG, not a plain boolean/single name - a player could in principle be
    -- owned by both tracked teams at once, and this shouldn't silently pick one.
    SELECT
        cs.player_id,
        STRING_AGG(mt.team_name, ', ' ORDER BY mt.team_name) AS owned_by_team_names
    FROM {{ ref('rpt__my_current_squad') }} AS cs
    INNER JOIN {{ ref('dim__my_team') }} AS mt ON mt.team_id = cs.team_id
    GROUP BY cs.player_id
),

position_baseline AS (
    SELECT
        position_short,
        AVG(next_gw_points) AS avg_next_gw_points
    FROM {{ ref('rpt__player_projected_points') }}
    WHERE is_established
    GROUP BY position_short
),

best_upgrade AS (
    -- Best (highest points_improvement) suggestion per incoming player, across either tracked
    -- team - a differential might solve a problem on one team but not the other. Official
    -- team_name (dim__my_team), not team_label's internal 'real'/'optimizer' tag - same fix
    -- as owned_by_team_names above (2026-09-08).
    SELECT DISTINCT ON (ts.in_player_id)
        ts.in_player_id,
        ts.team_id AS upgrade_for_team_id,
        mt.team_name AS upgrade_for_team_name,
        ts.out_web_name AS upgrade_replaces_web_name,
        ts.points_improvement
    FROM {{ ref('rpt__my_transfer_suggestions') }} AS ts
    INNER JOIN {{ ref('dim__my_team') }} AS mt ON mt.team_id = ts.team_id
    ORDER BY ts.in_player_id, ts.points_improvement DESC
)

SELECT
    p.player_id,
    p.web_name,
    p.team_name,
    p.position_short,
    p.price,
    p.form,
    p.selected_by_percent,
    p.total_points,
    pp.next_gw_points,
    pp.next_3_gws_total_points,
    ROUND(pp.next_gw_points - pb.avg_next_gw_points, 2) AS points_above_position_average,
    (m.player_id IS NOT NULL) AS is_in_my_team,
    m.owned_by_team_names,
    (bu.in_player_id IS NOT NULL) AS would_upgrade_squad,
    bu.upgrade_for_team_name,
    bu.upgrade_replaces_web_name,
    bu.points_improvement
FROM {{ ref('dim__players') }} AS p
INNER JOIN {{ ref('rpt__player_projected_points') }} AS pp ON p.player_id = pp.player_id
LEFT JOIN position_baseline AS pb ON p.position_short = pb.position_short
LEFT JOIN my_current_squad AS m ON p.player_id = m.player_id
LEFT JOIN best_upgrade AS bu ON p.player_id = bu.in_player_id
WHERE
    p.status = 'a'
    AND p.selected_by_percent < {{ var('differential_max_ownership') }}
ORDER BY points_above_position_average DESC
