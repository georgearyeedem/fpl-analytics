{{ config(materialized='view') }}

{% set n_gws = var('optimizer_planning_gws') %}
{% set offsets = range(0, n_gws) %}

-- Player-level view of the optimizer's most recent pick (gold_external.rpt__optimizer_squad_pick,
-- scripts/optimizer/optimize_squad.py) - the optimizer's-own-squad counterpart to
-- rpt__my_squad_projected (your actual squad), same column names/shape so the two are directly
-- comparable side by side. Built 2026-08-19 in response to "there should be a report for the
-- optimizer just like rpt__my_squad_projected" - gold_external.rpt__optimizer_squad_pick already
-- had all this data (it's historized by gameweek, unlike this view which always shows the latest),
-- but its raw column names/shape didn't match rpt__my_squad_projected, and it was missing the
-- per-gameweek *squad-level* totals (squad_total_effective_next_gw_points etc.) that
-- rpt__my_squad_projected has - added here via window functions.
--
-- Not a source of new numbers - captain/vice-captain doubling is already applied to
-- effective_points/effective_next_gw*_points by optimize_squad.py's write_to_db(), so this view
-- doesn't recompute that logic (rpt__my_squad_projected does, since the active draft squad is unshaped
-- raw input; the optimizer's pick already comes shaped).

WITH latest_pick AS (
    SELECT *
    FROM {{ source('gold_external', 'rpt__optimizer_squad_pick') }}
    WHERE gameweek = (SELECT MAX(gameweek) FROM {{ source('gold_external', 'rpt__optimizer_squad_pick') }})
)

SELECT
    player_id,
    gameweek,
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
    squad_total_price,
    budget AS squad_budget,
    squad_remaining_budget,
    squad_total_effective_points
    {% for offset in offsets %}
        {% set col = "next_gw" if offset == 0 else "next_gw_plus_" ~ offset %}
        , SUM(effective_{{ col }}_points) OVER () AS squad_total_effective_{{ col }}_points
    {% endfor %}
FROM latest_pick
ORDER BY is_starting DESC, position_short, projected_points DESC
