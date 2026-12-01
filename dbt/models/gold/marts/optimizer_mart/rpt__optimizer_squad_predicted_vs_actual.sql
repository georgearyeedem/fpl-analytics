{{ config(materialized='view') }}

-- Player-level counterpart to rpt__optimizer_predicted_vs_actual (which is squad-level,
-- one row per gameweek). One row per player the 'optimizer' account (the AI team) actually
-- fielded in a gameweek: the projection stored for that player before the deadline vs what
-- they scored.
--
-- Reworked 2026-11-09. This used to take its predictions from rpt__optimizer_squad_pick, the
-- optimizer's from-scratch "ideal squad" for the gameweek, joined to the account's actual
-- picks with a FULL OUTER JOIN. The account can only make a transfer or two a week, so the
-- two squads diverge: in GW10 the report mixed in 4 players the account never owned (with
-- predictions and no actuals) and left 8 fielded players with actuals and no prediction.
-- The squad-level report documents the same divergence (its pick_* columns, 2026-09-22).
--
-- Now both sides are the same 15 players:
--   * predicted_points: the player's next_gw_points from rpt__player_projection_history,
--     latest capture for that gameweek. Every capture for gameweek N is taken before N's
--     deadline by construction (see that model), so this is the final pre-deadline view.
--   * predicted_effective_points: predicted_points x the multiplier actually fielded
--     (0 bench, 1 starter, 2 captain, 3 triple captain), so it lines up with
--     actual_effective_points (points_contributed) and sums to the predicted XI score.
-- The projection history starts 2026-09-23 (GW6). For GW1-5 the old source,
-- rpt__optimizer_squad_pick, still supplies a prediction for any fielded player it also
-- picked; prediction_source says which source a row used (NULL = no prediction found).
-- Like the squad-level pick_* columns, auto-substitutions are not modelled: a benched
-- player's effective points are 0 on both sides.

WITH actual AS (
    SELECT
        player_id,
        gameweek,
        web_name,
        player_team_name AS team_name,
        position_short,
        multiplier,
        is_captain,
        player_gameweek_points AS actual_points,
        points_contributed AS actual_effective_points
    FROM {{ ref('fct__my_team_gameweek_picks') }}
    WHERE team_label = 'optimizer'
),

history AS (
    SELECT DISTINCT ON (player_id, next_gw_number)
        player_id,
        next_gw_number AS gameweek,
        next_gw_points
    FROM {{ ref('rpt__player_projection_history') }}
    ORDER BY player_id, next_gw_number, captured_on DESC
),

squad_pick AS (
    SELECT
        player_id,
        gameweek,
        next_gw_points
    FROM {{ source('gold_external', 'rpt__optimizer_squad_pick') }}
),

joined AS (
    SELECT
        a.*,
        COALESCE(h.next_gw_points, sp.next_gw_points) AS predicted_points,
        CASE
            WHEN h.next_gw_points IS NOT NULL THEN 'projection_history'
            WHEN sp.next_gw_points IS NOT NULL THEN 'optimizer_squad_pick'
        END AS prediction_source
    FROM actual AS a
    LEFT JOIN history AS h ON h.player_id = a.player_id AND h.gameweek = a.gameweek
    LEFT JOIN squad_pick AS sp ON sp.player_id = a.player_id AND sp.gameweek = a.gameweek
)

SELECT
    player_id,
    gameweek,
    web_name,
    team_name,
    position_short,
    multiplier > 0 AS is_starting,
    multiplier,
    is_captain,
    predicted_points,
    predicted_points * multiplier AS predicted_effective_points,
    actual_points,
    actual_effective_points,
    actual_effective_points - predicted_points * multiplier AS points_difference,
    prediction_source
FROM joined
ORDER BY gameweek, player_id
