{{ config(materialized='view') }}

-- Price-change watch: players whose ownership/transfer momentum suggests a price move is
-- close, before the price itself has actually moved. Fully meaningful right now (unlike the
-- other rpt__ models in this mart) — it runs off real preseason ingestion snapshots already
-- landed, not anything that needs GW1 to have happened.
--
-- is_in_my_team: whether this player is in my most recent gameweek's squad — see
-- rpt__best_differentials' inline comment for why it's correctly false for everyone pre-GW1.
WITH latest AS (
    SELECT DISTINCT ON (player_id) *
    FROM {{ ref('slvr__player_price_history') }}
    ORDER BY player_id, fetched_at DESC
),

my_current_squad AS (
    -- Official team name (dim__my_team), not team_label - see rpt__best_differentials' own
    -- comment for why (same fix, applied here 2026-09-08 too).
    SELECT
        cs.player_id,
        STRING_AGG(mt.team_name, ', ' ORDER BY mt.team_name) AS owned_by_team_names
    FROM {{ ref('rpt__my_current_squad') }} AS cs
    INNER JOIN {{ ref('dim__my_team') }} AS mt ON mt.team_id = cs.team_id
    GROUP BY cs.player_id
),

joined AS (
    SELECT
        l.*,
        p.web_name,
        p.team_name,
        p.position_short,
        (m.player_id IS NOT NULL) AS is_in_my_team,
        m.owned_by_team_names
    FROM latest AS l
    INNER JOIN {{ ref('dim__players') }} AS p ON l.player_id = p.player_id
    LEFT JOIN my_current_squad AS m ON l.player_id = m.player_id
    WHERE p.status = 'a'
)

SELECT
    player_id,
    web_name,
    team_name,
    position_short,
    price,
    selected_by_percent,
    ownership_change,
    net_transfers_event,
    cost_change_event,
    days_since_last_fetch,
    price_change_percent,
    price_change_likelihood,
    is_in_my_team,
    owned_by_team_names,
    -- net_transfers_event alone, not ownership_change AND net_transfers_event (fixed
    -- 2026-08-28, caught live - real bug: "why no cole palmer, i can see he has had lots of
    -- transfers"). Palmer had net_transfers_event = 287,586 (higher than Gvardiol's 164,803,
    -- which WAS flagged) but ownership_change read exactly 0.0 between the two most recent
    -- polls specifically - selected_by_percent only publishes in coarse 0.1% increments and
    -- had already ticked up +3.5% a couple of polls earlier the same day, so the point-to-
    -- point delta the old rule gated on just happened to land on a flat poll. net_transfers_event
    -- is FPL's own running total for the event (gameweek) - a direct, much less noisy
    -- momentum signal than a single snapshot-to-snapshot ownership tick, and it's also
    -- broadly what FPL's real price-change algorithm itself keys off. Threshold
    -- (price_watch_net_transfers_threshold, 75000) chosen from the actual distribution
    -- (p90 ~49.5k, p95 ~104.7k, p99 ~248.5k, max ~426k as of 2026-08-28) - comfortably above
    -- ordinary week-to-week churn, catches genuine standouts (currently ~23 rising + ~18
    -- falling) without flooding the list.
    -- cost_change_event, not price_change_direction (fixed 2026-08-28; e.g. Calafiori
    -- went 5.5 -> 5.6 and had already risen). price_change_direction only compares the two MOST RECENT polls - it
    -- correctly read 'none' for Calafiori (5.6 -> 5.6, no change between those two specific
    -- polls) even though his price genuinely already moved earlier in this event and has
    -- since settled, because a price change that happens between two EARLIER polls in the
    -- same event is invisible to a comparison that only looks at the latest pair - the exact
    -- same "single flat poll hides real movement" failure mode as net_transfers_event's own
    -- fix above, just for direction instead of magnitude. cost_change_event is FPL's own
    -- authoritative running total of price movement for the CURRENT event specifically
    -- (already ingested, already used the same way by fetch_season_start_prices'
    -- cost_change_start for the season-long equivalent) - confirmed against Calafiori
    -- directly: cost_change_event = 1 (+£0.1m already happened this event) even though his
    -- own price_change_direction read 'none'.
    -- price_change_likelihood checked before net_transfers_event (added 2026-09-08, after
    -- confirming this field is real, not a copy of an already-ingested one like
    -- ep_next turned out to be - see brnz__player_snapshot_history's own comment). SIGNED
    -- -5..+5, not a 1-3 confidence tier as first assumed - caught before shipping by checking
    -- the actual distribution live (Dorgu/Maguire/Buendía all had price_change_percent around
    -- -100 to -115 with likelihood -5, correctly a strong FALL signal, but the first version
    -- of this CASE required likelihood >= threshold for both directions and only used
    -- price_change_percent's sign to pick rise vs fall - which can never fire for a genuine
    -- faller since likelihood's own sign already matches percent's, so every real faller
    -- above was silently falling through to 'stable'). Sign now read directly off
    -- price_change_likelihood itself - no separate percent-sign check needed.
    CASE
        WHEN cost_change_event > 0 THEN 'rise'
        WHEN cost_change_event < 0 THEN 'fall'
        WHEN price_change_likelihood >= {{ var('price_watch_fpl_likelihood_threshold') }} THEN 'rising_candidate'
        WHEN price_change_likelihood <= -{{ var('price_watch_fpl_likelihood_threshold') }} THEN 'falling_candidate'
        WHEN price_change_likelihood IS NULL
            AND net_transfers_event >= {{ var('price_watch_net_transfers_threshold') }} THEN 'rising_candidate'
        WHEN price_change_likelihood IS NULL
            AND net_transfers_event <= -{{ var('price_watch_net_transfers_threshold') }} THEN 'falling_candidate'
        ELSE 'stable'
    END AS watch_status
FROM joined
WHERE
    COALESCE(cost_change_event, 0) != 0
    OR COALESCE(net_transfers_event, 0) != 0
    OR COALESCE(ownership_change, 0) != 0
    OR COALESCE(price_change_percent, 0) != 0
ORDER BY ABS(COALESCE(net_transfers_event, 0)) DESC
