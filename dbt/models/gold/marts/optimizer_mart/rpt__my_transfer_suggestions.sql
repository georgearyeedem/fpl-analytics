{{ config(materialized='view') }}

-- For each player in your real squad (both team_id's tracked here - real and, if AI_TEAM_ID is
-- set, optimizer - see gold/star/dim__my_team.team_label), the top 3 affordable same-position
-- upgrades available in the wider player pool - "given my squad + budget, what transfers are
-- worth making" (Phase 6's "not yet built" transfer-planning ask, built 2026-08-19).
-- Deliberately NOT a second MILP re-optimization like scripts/optimizer/optimize_squad.py -
-- that solves "best 15 from scratch"; this solves "smallest useful change to the 15 I already
-- have", a different and genuinely simpler question that doesn't need a solver.
--
-- Sources from rpt__my_current_squad (changed 2026-08-24, caught live) - previously sourced
-- from rpt__my_squad_projected, the pre-GW1 manual squad-builder squad
-- (int_active_squad), which wasn't tied to a real FPL team_id at all and would have silently
-- drifted the moment a real transfer was made through the FPL app without the squad-builder UI
-- being updated to match. rpt__my_current_squad is your real, live squad (only correctly
-- populated once a gameweek has actually been played, same as its own source).
--
-- points_improvement_after_hit / worth_it_after_hit (added 2026-08-24, prompted by "the -4
-- point transfer cost should be taken into account"): a transfer beyond your free_transfers_
-- available for that team's next deadline (rpt__my_free_transfers) costs -4 points. Every
-- suggestion is evaluated independently per outgoing player though (you might make several
-- transfers at once, or none) - there's no way to know from here which specific suggestion(s)
-- you'll actually spend your free transfer(s) on, so this surfaces both figures
-- (points_improvement assuming it's free, points_improvement_after_hit assuming it costs one)
-- plus free_transfers_available for context, rather than guessing an ordinal assignment across
-- suggestions.
--
-- Budget for a single transfer = bank (your real, actual unspent budget, from
-- rpt__my_current_squad) + the outgoing player's real FPL SELL price (changed 2026-09-18,
-- caught live: this previously assumed the outgoing player's full current price
-- came back on sale, and suggested Kayode -> Bogle for the optimizer team at £0.0m bank - Kayode
-- was bought at £4.5m and had risen to £4.6m, so he actually sells for £4.5m and £4.6m Bogle
-- was unaffordable). FPL's rule: if the price has risen since purchase you keep half the rise,
-- rounded down to £0.1m; if it has fallen you get the lower current price.
--
-- purchase_price and sell_price come from rpt__my_squad_sell_prices (extracted there
-- 2026-09-22 so the squad builder's budget display reads the same numbers rather than growing
-- a second copy of an FPL rule) - see that model for how a purchase price is recovered and
-- what it can't cover.
--
-- Candidates are restricted to is_established (same risk filter the squad optimizer itself
-- uses - "will they even get minutes" matters as much as their projected rate) and status = 'a'
-- (available, not injured/suspended/doubtful). The real FPL max-3-per-club rule is enforced
-- explicitly below, not left implicit - a same-club swap never changes that club's count, but a
-- cross-club swap needs the incoming player's club to have room once the outgoing player's slot
-- is freed.

WITH my_squad AS (
    SELECT
        cs.team_id,
        cs.team_label,
        cs.player_id,
        cs.web_name,
        pp.team_id AS club_id,
        pp.team_name AS club_name,
        pp.position_short,
        pp.price,
        sell.purchase_price,
        sell.sell_price,
        pp.next_3_gws_total_points AS projected_points,
        cs.bank
    FROM {{ ref('rpt__my_current_squad') }} AS cs
    INNER JOIN {{ ref('rpt__player_projected_points') }} AS pp ON cs.player_id = pp.player_id
    INNER JOIN {{ ref('rpt__my_squad_sell_prices') }} AS sell
        ON sell.team_id = cs.team_id AND sell.player_id = cs.player_id
),

squad_club_counts AS (
    SELECT
        team_id,
        club_id,
        COUNT(*) AS players_in_squad
    FROM my_squad
    GROUP BY team_id, club_id
),

candidates AS (
    SELECT
        pp.player_id,
        pp.web_name,
        pp.team_id AS club_id,
        pp.team_name AS club_name,
        pp.position_short,
        pp.price,
        pp.next_3_gws_total_points AS projected_points
    FROM {{ ref('rpt__player_projected_points') }} AS pp
    WHERE
        pp.status = 'a'
        AND pp.is_established
),

upgrades AS (
    SELECT
        s.team_id,
        s.team_label,
        s.player_id AS out_player_id,
        s.web_name AS out_web_name,
        s.club_name AS out_team_name,
        s.position_short,
        s.price AS out_price,
        s.purchase_price AS out_purchase_price,
        s.sell_price AS out_sell_price,
        s.projected_points AS out_projected_points,
        c.player_id AS in_player_id,
        c.web_name AS in_web_name,
        c.club_name AS in_team_name,
        c.price AS in_price,
        c.projected_points AS in_projected_points,
        c.projected_points - s.projected_points AS points_improvement,
        c.price - s.sell_price AS price_difference,
        ROW_NUMBER() OVER (
            PARTITION BY s.team_id, s.player_id
            ORDER BY c.projected_points - s.projected_points DESC
        ) AS suggestion_rank
    FROM my_squad AS s
    INNER JOIN candidates AS c ON c.position_short = s.position_short
    LEFT JOIN squad_club_counts AS occ ON occ.team_id = s.team_id AND occ.club_id = c.club_id
    WHERE
        c.projected_points > s.projected_points
        AND c.player_id NOT IN (SELECT player_id FROM my_squad AS ms WHERE ms.team_id = s.team_id)
        AND c.price <= s.sell_price + s.bank
        -- Max-3-per-club: a same-club swap never changes that club's count; a cross-club swap
        -- needs the incoming club to have room once the outgoing player's own slot is freed.
        AND (c.club_id = s.club_id OR COALESCE(occ.players_in_squad, 0) < 3)
)

SELECT
    u.team_id,
    u.team_label,
    u.out_player_id,
    u.out_web_name,
    u.out_team_name,
    u.position_short,
    u.out_price,
    u.out_purchase_price,
    u.out_sell_price,
    u.out_projected_points,
    u.in_player_id,
    u.in_web_name,
    u.in_team_name,
    u.in_price,
    u.in_projected_points,
    u.points_improvement,
    u.points_improvement - 4 AS points_improvement_after_hit,
    ft.free_transfers_available,
    (u.points_improvement - 4) > 0 AS worth_it_after_hit,
    u.price_difference,
    u.suggestion_rank
FROM upgrades AS u
LEFT JOIN {{ ref('rpt__my_free_transfers') }} AS ft ON ft.team_id = u.team_id
WHERE u.suggestion_rank <= 3
ORDER BY u.team_id, u.out_player_id, u.suggestion_rank
