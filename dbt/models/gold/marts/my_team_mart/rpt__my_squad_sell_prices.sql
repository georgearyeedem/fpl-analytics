{{ config(materialized='view') }}

-- What each player in each tracked squad (real + optimizer) would actually sell for right now.
-- Extracted 2026-09-22 from rpt__my_transfer_suggestions, which grew this logic on 2026-09-18
-- (see that model's own comment for the Kayode -> Bogle case that prompted it) - the squad
-- builder's budget display needs the same numbers, and two copies of an FPL rule would drift.
--
-- FPL's rule: sell price = what you paid, plus HALF of any rise since, rounded down to £0.1m.
-- A price fall costs you the full drop, so a fallen player sells at today's price.
--
-- purchase_price per (team, player): the cost of the player's most recent transfer IN to that
-- team (slvr__my_team_transfers - FPL records the exact figure), else their price at the team's
-- started_event gameweek (i.e. the original squad, bought before any transfers were made),
-- else today's price, which sells at exactly today's price and so falls back to "no rule
-- applied" for that player alone. Real purchase prices can't be read directly: FPL only
-- exposes them on the authenticated /my-team/ endpoint, which is blocked for scripted access
-- (see scripts/ingestion/ingest_team.py).
--
-- Known gap: a Free Hit's temporary transfers are in the transfer history too, so a player
-- bought during a Free Hit who is ALSO in the reverted squad would take the Free Hit price.

WITH latest_transfer_in AS (
    SELECT DISTINCT ON (team_id, player_in_id)
        team_id,
        player_in_id AS player_id,
        player_in_cost
    FROM {{ ref('slvr__my_team_transfers') }}
    ORDER BY team_id, player_in_id, transferred_at DESC
),

starting_price AS (
    -- Price at the team's first gameweek; a double gameweek has one row per fixture, so take
    -- the earliest fixture's.
    SELECT DISTINCT ON (t.team_id, f.player_id)
        t.team_id,
        f.player_id,
        f.price
    FROM {{ ref('dim__my_team') }} AS t
    INNER JOIN {{ ref('fct__player_gameweek_performance') }} AS f ON f.gameweek = t.started_event
    ORDER BY t.team_id, f.player_id, f.kickoff_time
)

SELECT
    cs.team_id,
    cs.team_label,
    cs.player_id,
    cs.web_name,
    pp.price,
    COALESCE(lti.player_in_cost, sp.price, pp.price) AS purchase_price,
    ROUND(
        CASE
            WHEN pp.price > COALESCE(lti.player_in_cost, sp.price, pp.price)
                THEN COALESCE(lti.player_in_cost, sp.price, pp.price)
                    + FLOOR(
                        ROUND((pp.price - COALESCE(lti.player_in_cost, sp.price, pp.price)) * 10) / 2
                    ) / 10.0
            ELSE pp.price
        END,
        1
    ) AS sell_price
FROM {{ ref('rpt__my_current_squad') }} AS cs
INNER JOIN {{ ref('rpt__player_projected_points') }} AS pp ON pp.player_id = cs.player_id
LEFT JOIN latest_transfer_in AS lti ON lti.team_id = cs.team_id AND lti.player_id = cs.player_id
LEFT JOIN starting_price AS sp ON sp.team_id = cs.team_id AND sp.player_id = cs.player_id
