{{ config(materialized='view') }}

-- How many free transfers each team (real + optimizer) has available for its NEXT deadline -
-- built 2026-08-24, prompted by rpt__my_transfer_suggestions not accounting for the -4pt hit
-- on any transfer beyond the free ones. Nothing in bootstrap-static/entry exposes a
-- free-transfer count directly (that field only lives on the authenticated /my-team/ endpoint,
-- which ingest_team.py deliberately doesn't call - see its module docstring on FPL's bot
-- detection) - reconstructed instead from public data already landed here: each gameweek's
-- transfers_made and transfer_cost (slvr__my_team_gameweek_history) tell you exactly how many
-- of that gameweek's transfers were free vs paid (transfer_cost / 4 = paid transfers, the rest
-- were free), which is enough to walk the same rolling-bank rule FPL itself applies.
--
-- Rule (2026/27, confirmed via reference/fpl_rules/FPL_RULES.md - see
-- [[project-fpl-analytics-scoring-rules]] memory): 1 free transfer granted per gameweek,
-- unused ones roll over up to a cap of fpl_max_banked_free_transfers (5).
--
-- A Wildcard or Free Hit gameweek CARRIES the bank over unchanged - unlimited transfers that
-- gameweek, none of them charged against free transfers, and NO +1 granted for it either
-- (corrected 2026-09-22, and again confirmed against a real FPL account; first caught
-- 2026-09-18). The count is held, not advanced. Previously this granted the usual +1 on a chip
-- gameweek, which ran the real team one too high from its GW3 wildcard onwards: the app showed
-- 2 free transfers for GW5 against this model's 3, and 1 for GW6 against this model's 2.
-- Worked through for the real team with the corrected rule: enters GW2 with 1, spends it (0),
-- +1 for GW3 (1), GW3 is the wildcard so GW4 still enters with 1, no transfers in GW4 so +1
-- for GW5 (2 - matches the app), both spent in GW5 (0), +1 for GW6 (1 - matches the app).
--
-- Season-start base case: every team enters GW2 with exactly 1 free transfer, not 2 - GW1 is
-- initial squad selection (no transfer market), so it doesn't itself bank a rollover.
-- ASSUMPTION, not yet verified against real data (only GW1 has been played as of 2026-08-24) -
-- matches every public description of the rule, but worth rechecking directly against the FPL
-- app once GW3's count is known, in case this project's teams' actual free-transfer count
-- disagrees with what this model predicts.

WITH RECURSIVE gw_activity AS (
    SELECT
        h.team_id,
        h.gameweek,
        h.transfers_made,
        -- transfer_cost is in points (multiples of 4); dividing back out how many of this
        -- gameweek's transfers were paid, so the remainder tells us how many were free.
        COALESCE(h.transfer_cost, 0) / 4 AS paid_transfers,
        p.active_chip
    FROM {{ ref('slvr__my_team_gameweek_history') }} AS h
    LEFT JOIN (
        SELECT DISTINCT team_id, gameweek, active_chip
        FROM {{ ref('slvr__my_team_picks') }}
    ) AS p ON p.team_id = h.team_id AND p.gameweek = h.gameweek
),

max_gw AS (
    SELECT team_id, MAX(gameweek) AS last_played_gameweek
    FROM gw_activity
    GROUP BY team_id
),

free_transfer_chain (team_id, gameweek, free_transfers_available) AS (
    SELECT DISTINCT team_id, 2, 1
    FROM gw_activity

    UNION ALL

    SELECT
        c.team_id,
        c.gameweek + 1,
        CASE
            -- Chip gameweek: bank carried over untouched, and no +1 for it (see above).
            WHEN gt.active_chip IN ('wildcard', 'freehit') THEN c.free_transfers_available
            ELSE LEAST(
                {{ var('fpl_max_banked_free_transfers') }},
                GREATEST(
                    0,
                    c.free_transfers_available
                    - GREATEST(gt.transfers_made - gt.paid_transfers, 0)
                ) + 1
            )
        END
    FROM free_transfer_chain AS c
    INNER JOIN gw_activity AS gt ON gt.team_id = c.team_id AND gt.gameweek = c.gameweek
)

SELECT
    ftc.team_id,
    ftc.gameweek AS next_gameweek,
    ftc.free_transfers_available
FROM free_transfer_chain AS ftc
INNER JOIN max_gw AS mg
    ON mg.team_id = ftc.team_id AND ftc.gameweek = mg.last_played_gameweek + 1
