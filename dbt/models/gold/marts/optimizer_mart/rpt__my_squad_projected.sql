{{ config(materialized='view') }}

{% set n_gws = var('optimizer_planning_gws') %}
{% set offsets = range(0, n_gws) %}
{% set points_col = "next_" ~ n_gws ~ "_gws_total_points" %}

-- Your actual 15-man squad (whichever draft squad is active - see int_active_squad), joined
-- against rpt__player_projected_points - lets you compare your real picks against what the
-- squad optimizer (scripts/optimizer/optimize_squad.py) would choose, without scanning all
-- ~560 players in rpt__player_projected_points to find your 15.
--
-- Not the real FPL API, on purpose: my_team_mart.rpt__my_current_squad (Phase 6) is the *real*
-- source for this once GW1 is played - the FPL API only publishes a manager's picks after a
-- gameweek happens, so there's no way to pull your actual pre-GW1 squad from the API at all.
-- The active draft squad is a manual bridge for exactly that pre-GW1 window, managed via the
-- squad-builder UI (Phase 11, 2026-08-20 - replaced the old seeds/my_squad.csv, which had no UI
-- and only ever supported one squad); switch to rpt__my_current_squad once real picks data
-- exists - this model can be retired at that point, not kept running alongside it.
--
-- Uses rpt__player_projected_points' {{ points_col }} (a multi-gameweek total, per
-- optimizer_planning_gws - 3 as of 2026-08-19, not a single-gameweek rate) as "projected
-- points" throughout - same horizon the optimizer itself maximizes, so this comparison is
-- apples-to-apples. Also carries through the individual next_gw/next_gw_plus_N breakdown
-- (added 2026-08-19) because the combined
-- total alone doesn't say which gameweek the points come from.
--
-- effective_points/effective_next_gw*_points (2026-08-19: real bench points modeled, not
-- flat 0): joined from gold_marts.rpt__my_squad_effective_points
-- (scripts/optimizer/compute_my_squad_effective_points.py) rather than computed inline
-- here - a bench player genuinely does contribute expected points (via FPL's real
-- automatic-substitution rule, whenever a starter blanks), a formation-aware,
-- probability-weighted calculation that isn't practical in plain SQL. See
-- scripts/optimizer/substitution.py for the actual auto-sub engine and captain/
-- vice-captain doubling logic (which now also correctly accounts for the *chance* a
-- captain blanks, not just their binary status).

WITH squad AS (
    SELECT
        pp.player_id,
        pp.web_name,
        pp.team_name,
        pp.position_short,
        pp.price,
        pp.status,
        ms.is_starting,
        ms.is_captain,
        ms.is_vice_captain,
        pp.{{ points_col }} AS projected_points,
        ep.effective_points
        {% for offset in offsets %}
            {% set col = "next_gw" if offset == 0 else "next_gw_plus_" ~ offset %}
            , pp.{{ col }}_number
            , pp.{{ col }}_points
            , ep.effective_{{ col }}_points
        {% endfor %}
    FROM {{ ref('int_active_squad') }} AS ms
    INNER JOIN {{ ref('rpt__player_projected_points') }} AS pp ON ms.player_id = pp.player_id
    INNER JOIN {{ source('gold_external', 'rpt__my_squad_effective_points') }} AS ep
        ON ms.player_id = ep.player_id
)

SELECT
    player_id,
    web_name,
    team_name,
    position_short,
    price,
    is_starting,
    is_captain,
    is_vice_captain,
    {% for offset in offsets %}
        {% set col = "next_gw" if offset == 0 else "next_gw_plus_" ~ offset %}
        {{ col }}_number,
        {{ col }}_points,
        effective_{{ col }}_points,
    {% endfor %}
    projected_points,
    effective_points,
    -- Squad-level totals, repeated on every row (window functions, no GROUP BY) so a plain
    -- `SELECT *` already shows them without a separate summary query. squad_total_price
    -- covers all 15 players (including bench); squad_total_effective_points is your expected
    -- score across all {{ n_gws }} gameweeks, XI+captain plus each bench player's real
    -- auto-substitution expected value (see effective_points' own comment above -
    -- squad_total_effective_next_gw*_points break that same total down per individual
    -- gameweek.
    SUM(price) OVER () AS squad_total_price,
    {{ var('fpl_squad_budget') }} AS squad_budget,
    {{ var('fpl_squad_budget') }} - SUM(price) OVER () AS squad_remaining_budget,
    SUM(effective_points) OVER () AS squad_total_effective_points
    {% for offset in offsets %}
        {% set col = "next_gw" if offset == 0 else "next_gw_plus_" ~ offset %}
        , SUM(effective_{{ col }}_points) OVER () AS squad_total_effective_{{ col }}_points
    {% endfor %}
FROM squad
ORDER BY is_starting DESC, position_short, projected_points DESC
