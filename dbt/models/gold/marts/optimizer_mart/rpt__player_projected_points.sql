{{ config(materialized='view') }}

{% set n_gws = var('optimizer_planning_gws') %}
{% set offsets = range(0, n_gws) %}

-- Forward-looking per-player points projection feeding the squad optimizer
-- (scripts/optimizer/optimize_squad.py, Phase 8). Deliberately a stable "player -> projected
-- points" interface, decoupled from how those points are actually computed: the optimizer just
-- reads next_{{ n_gws }}_gws_total_points and doesn't care whether the formula behind it is this
-- starting heuristic, a refined version of it, or eventually a proper ML model - only this model
-- needs to change, not the optimizer or its constraints/tests.
--
-- Recency signal: COALESCE(NULLIF(form, 0), blended_season_ppg, points_per_game) - pre-GW1,
-- form is 0 for everyone so this falls back to a multi-season blend (see season_blend CTE
-- below); once real gameweek data lands, form (a live rolling rate) takes over automatically,
-- and this model's output improves with zero code changes needed here. Same fallback pattern
-- rpt__captaincy_comparison uses, still just points_per_game there - not changed in that model
-- since captaincy calls are a different, much shorter-horizon judgment than a squad pick.
--
-- season_blend (added 2026-08-21): previously the pre-GW1 fallback was dim__players.
-- points_per_game alone - FPL's own points/game for whichever season is "last completed",
-- i.e. exactly one season of history. Blending the last 3 seasons (points-per-90, weighted
-- toward the most recent via optimizer_season_blend_weight_1/2/3) is more robust for a player
-- coming off an injury-shortened or otherwise unusually short season, where that one season
-- alone would be misleading. Falls back to points_per_game itself for a player with no
-- season-history rows at all (a genuinely new player who's never played a full FPL season).
--
-- Per-gameweek breakdown, not a blended average (changed 2026-08-19): optimizer_planning_gws
-- (default 3, deliberately NOT 5+ - anything can change over a longer horizon, and a squad
-- pick only needs to reason about the next few weeks) individual gameweek columns
-- (next_gw_points, next_gw_plus_1_points, next_gw_plus_2_points, ... one per offset up to
-- optimizer_planning_gws - 1), each using that specific gameweek's own fixture difficulty
-- (1 + (3 - difficulty) *
-- optimizer_fixture_difficulty_swing) rather than an averaged one - a blended average across
-- multiple weeks hid genuinely different fixtures (an easy one followed by a hard one
-- averaging out to "medium") behind a single number. A double gameweek (two fixtures in one
-- gameweek) sums both fixtures' contributions; a blank gameweek (no fixture) contributes 0.
-- Column names use "next_gw"/"next_gw_plus_N" rather than literal gameweek numbers on purpose
-- - which absolute gameweek is "next" changes every week, so a column named e.g. "gw1_points"
-- would silently mean something different (or become wrong) each time this is queried after a
-- deadline passes. next_gw_number/next_gw_plus_N_number columns carry the actual gameweek
-- number for reference.
--
-- Reliability multiplier: multiplicative, NOT additive flat points on top of recency_signal.
-- points_per_game/form already ARE the empirical outcome of a player's historical
-- penalty-taking, bonus-earning, and defensive actions during the games they played - adding
-- those back as separate flat point bonuses double-counts the same points (caught live: an
-- early version of this pushed B.Fernandes to 9.57 projected points/gw, well above any real
-- estimate, purely from double-counting his own already-reflected penalty/bonus history).
-- Small multiplicative nudges avoid that. Centered on 1.0, not a one-way ratchet - a second
-- bug caught the same day: an earlier version only ever added (1 + bonus-if-true, 0
-- otherwise), which could only push projections upward. Each signal now moves the multiplier
-- up if met, DOWN by the same amount if not:
--   - Penalty duty (optimizer_penalty_reliability_bonus, default +/-5%): a durable, hard-to-
--     regress scoring route.
--   - Defensive contribution (optimizer_defensive_reliability_bonus, default +/-5%): clearing
--     the real FPL 2026/27 defensive contribution threshold (flat +2pts/match rule - see
--     project_fpl_analytics_scoring_rules memory), position-specific per the real rule (DEF
--     10+ combined CBIT, MID/FWD 12+ CBIT+recoveries). Deliberately NOT opponent-adjusted
--     (e.g. "a weaker team defends more") - considered, but not modeled confidently with
--     what's in this project's data today.
--   - Bonus-points track record (optimizer_bonus_reliability_bonus, default +/-5%): last
--     season's bonus_per_90 clearing optimizer_bonus_per_90_threshold.
--   - Club-strength adjustment for recently-transferred players (optimizer_club_strength_weight,
--     default 5% per point of strength above/below league average) - added 2026-08-19: a
--     player who performed well at a weaker club and has recently_joined_club a stronger one
--     is plausibly likely to do *better*, not just "unknown." Only active for
--     recently_joined_club players (see dim__players) - compares the new club's
--     strength_overall_home/away average against the league average. Deliberately does NOT
--     know which club the player came from (not available in this project's data), so
--     this is a real but imperfect proxy: it rewards/penalizes based
--     on the new club's strength alone, not the actual size of the move.
--
-- Sample-size shrinkage (added 2026-08-19, caught with real data): points_per_game is a raw
-- average with zero regard for how many minutes it's based on. Confirmed live: "Benitez"
-- (Crystal Palace GKP) had the single highest points_per_game of any goalkeeper (7.0) purely
-- from 90 minutes - one match - while genuine nailed-on starters like Raya (37 games, 4.4
-- PPG) ranked far lower on the raw rate alone. A keeper who's played one match isn't more
-- reliable than one who's played all season; the optimizer was picking noise. Fixed with a
-- standard shrinkage estimator: recency_signal is blended toward that position's baseline
-- rate (the average points_per_game among *established* players at that position - see
-- trust_weight below), weighted by trust_weight. A player at trust_weight 0 shrinks fully to
-- the position baseline; a player at trust_weight 1 keeps their own rate essentially
-- unchanged. This does not use "form" the same way for the post-GW1 case - once form is live
-- and non-zero, minutes/starts accumulate fast enough (weekly) that shrinkage naturally fades
-- out within a few gameweeks without further changes.
--
-- trust_weight (starts leg added 2026-08-21, caught live): minutes alone can't tell a
-- nailed-on starter apart from a rotation player who cleared optimizer_reliable_minutes
-- mostly through late-sub cameos. Confirmed: Isidor cleared 900 minutes on just 11 starts
-- (Sunderland's actual first-choice striker, Brobbey, had 22 - nearly double), and the
-- resulting inflated per-90 rate on his smaller, start-light sample was being fully trusted.
-- trust_weight is now the MINIMUM of the minutes ratio, the starts ratio, and the price-rank
-- factor below (all capped at 1) - a player needs to clear every bar to be fully trusted, not
-- just one.
--
-- Price-rank leg (added 2026-08-21): even after the starts leg,
-- Isidor still edged out Brobbey - his smaller sample's rate was still tempered but not
-- tempered *enough*. FPL's own price is itself a signal this project already has and wasn't
-- using: prices are set (and move) based substantially on expected role/output, so within the
-- same club and position, the cheaper player being priced below a team-mate is the market's
-- own assessment that they're less nailed-on - independent of, not just a restatement of,
-- minutes/starts (Brobbey £6.0m vs Isidor £5.5m at the same club and position is exactly this
-- case).
--
-- career_leg is capped, not excluded, for recently_joined_club players (added 2026-08-28,
-- caught live): the career_leg's minutes come from fct__player_season_history, which - same
-- limitation reliability_multiplier's own club-strength comment already flags - has no
-- per-season club attribution, so it can't tell "3000 minutes at this club" apart from "3000
-- minutes at whichever club(s) they were at before this summer's move." Confirmed: Awoniyi (0
-- starts, one 20-minute cameo for new club Coventry) was still trust_weight = 1.0 purely off
-- his old Nottingham Forest minutes, projecting HIGHER (5.76) than Barry (4.25 pts, a real
-- 78-minute GW1 start for his actual club, Everton) - a nailed-on player at the wrong club was
-- beating an actually-nailed-on player at the right one. A first fix attempt excluded
-- career_leg entirely for recently_joined_club players - overcorrected the other way,
-- confirmed live: Awoniyi's season_leg alone (0 starts) floored trust_weight at exactly 0.0,
-- zeroing his projection outright even though he's a proven top-flight scorer, just unproven
-- at THIS club. Capping at optimizer_non_top_priced_trust_cap (same cap the price-rank leg
-- already uses) instead of excluding is the middle ground actually shipped: full trust (1.0)
-- now requires the season_leg ALONE to clear the bar (their new-club role has to be earned via
-- actual minutes/starts, same as a rookie's would - the season_leg's bar already prorates down
-- early in the season via season_progress, so this isn't a full-season wait), but career_leg
-- still contributes real, capped credit below full trust rather than being thrown away - their
-- old club's minutes are still genuine evidence of ability, just not of a role at the new one.
--
-- Only applies when minutes/starts don't already fully establish the player, though (fixed
-- 2026-08-21, real regression caught live): the first version capped anyone who wasn't
-- literally the single most-expensive player at their own position for their own club, which
-- wrongly hit every established player at a squad fielding more than one proven starter in
-- the same broad position - Ødegaard (comfortably established by minutes/starts alone) got
-- capped at 0.6 purely because Arsenal's Saka costs more; same for Calafiori and Mbeumo.
-- "My club also has another expensive, good player at my position" says nothing about
-- whether *I* start - price only gets a say for players minutes/starts alone leave
-- ambiguous, as a tie-breaker/amplifier on that existing uncertainty, not as an independent
-- veto over a player who's already clearly nailed-on.

WITH next_gameweek AS (
    SELECT gameweek
    FROM {{ ref('slvr__events') }}
    WHERE is_next
),

team_fixtures AS (
    SELECT
        f.team_h_id AS team_id,
        f.team_h_difficulty AS fixture_difficulty,
        f.gameweek
    FROM {{ ref('fct__fixtures') }} AS f

    UNION ALL

    SELECT
        f.team_a_id AS team_id,
        f.team_a_difficulty AS fixture_difficulty,
        f.gameweek
    FROM {{ ref('fct__fixtures') }} AS f
),

team_gw_multiplier AS (
    -- Per team, per gameweek: sum of (1 + (3 - difficulty) * swing) across every fixture that
    -- team has that gameweek - naturally 0 rows (COALESCEd to 0 downstream) for a blank
    -- gameweek, and a sum of two terms for a double gameweek.
    SELECT
        tf.team_id,
        tf.gameweek,
        SUM(1 + (3 - tf.fixture_difficulty) * {{ var('optimizer_fixture_difficulty_swing') }})
            AS fixture_multiplier_sum
    FROM team_fixtures AS tf
    GROUP BY tf.team_id, tf.gameweek
),

team_strength AS (
    SELECT
        team_id,
        (strength_overall_home + strength_overall_away) / 2.0 AS team_strength
    FROM {{ ref('dim__teams') }}
),

league_avg_strength AS (
    SELECT AVG(team_strength) AS avg_strength
    FROM team_strength
),

fixture_xgc AS (
    -- One row per team per fixture played: that team's expected goals conceded in it.
    -- MAX over its players who got minutes, because xGC is a team figure every player on
    -- the pitch carries - the keeper, who plays the full match, holds the whole of it.
    -- The team is taken from the fixture (was_home), not from the player's current club, so
    -- a player who has moved since doesn't carry his old team's defending over.
    SELECT
        CASE WHEN p.was_home THEN f.team_h_id ELSE f.team_a_id END AS team_id,
        f.fixture_id,
        MAX(p.expected_goals_conceded) AS xgc
    FROM {{ ref('fct__player_gameweek_performance') }} AS p
    INNER JOIN {{ ref('fct__fixtures') }} AS f ON f.fixture_id = p.fixture_id
    WHERE p.minutes > 0
    GROUP BY 1, 2
),

league_xgc AS (
    SELECT AVG(xgc) AS avg_xgc
    FROM fixture_xgc
),

team_defence AS (
    -- Each team's xGC per match, shrunk toward the league average as though it had also
    -- played optimizer_clean_sheet_prior_matches average matches (see dbt_project.yml).
    -- Every team gets a row, including before GW1 (no fixtures yet): avg_xgc is then NULL
    -- and the clean-sheet leg in with_reliability falls back to 0 rather than guessing.
    SELECT
        t.team_id,
        lx.avg_xgc,
        (
            COUNT(fx.fixture_id) * COALESCE(AVG(fx.xgc), lx.avg_xgc)
            + {{ var('optimizer_clean_sheet_prior_matches') }} * lx.avg_xgc
        ) / (COUNT(fx.fixture_id) + {{ var('optimizer_clean_sheet_prior_matches') }})
            AS shrunk_xgc
    FROM {{ ref('dim__teams') }} AS t
    CROSS JOIN league_xgc AS lx
    LEFT JOIN fixture_xgc AS fx ON fx.team_id = t.team_id
    GROUP BY t.team_id, lx.avg_xgc
),

season_rank AS (
    SELECT
        player_id,
        total_points,
        minutes,
        ROW_NUMBER() OVER (PARTITION BY player_id ORDER BY season_name DESC) AS season_rank
    FROM {{ ref('fct__player_season_history') }}
),

season_weighted AS (
    SELECT
        player_id,
        -- Points per 90 minutes, not FPL's own total/games_played definition of points_per_game
        -- - games_played isn't in this project's data per season, and per-90 is already the
        -- basis this model uses elsewhere (bonus_per_90, defensive_contribution_per_90), so
        -- every season's rate is on the same footing.
        (total_points / GREATEST(minutes / 90.0, 1)) AS season_ppg,
        -- Recency weight multiplied by that season's own minutes (added 2026-08-21, caught
        -- live) - a fixed recency-only weight let a tiny-sample season distort the blend as
        -- much as a full one. Confirmed: Osula's 2024/25 was 19 points from just 124 minutes
        -- (a ~14 pts/90 outlier, likely one hot substitute cameo) and was getting the same
        -- fixed 25% weight a real season would; Thiago's 2024/25 (167 minutes, an
        -- injury-hit near-write-off of a season) was diluting his otherwise excellent, nearly
        -- full-season 2025/26 for no good reason. Weighting by minutes as well means a
        -- season's influence on the blend now scales with how much it was actually played,
        -- not just how recent it was.
        (
            CASE season_rank
                WHEN 1 THEN {{ var('optimizer_season_blend_weight_1') }}
                WHEN 2 THEN {{ var('optimizer_season_blend_weight_2') }}
                WHEN 3 THEN {{ var('optimizer_season_blend_weight_3') }}
            END * GREATEST(minutes, 1)
        ) AS weight
    FROM season_rank
    WHERE season_rank <= 3
),

season_blend AS (
    -- Weight-normalized, not a flat weighted sum - so a player with only 1-2 seasons of
    -- history (a young player, or one who wasn't in the game yet) isn't diluted toward 0 just
    -- for lacking older seasons; their blend is still a proper weighted average of what they
    -- do have.
    SELECT
        player_id,
        SUM(season_ppg * weight) / SUM(weight) AS blended_season_ppg
    FROM season_weighted
    GROUP BY player_id
),

team_position_price_rank AS (
    -- Price rank among SAME-club SAME-position team-mates, used downstream only as a tie-breaker
    -- cap for players whose minutes/starts leave their role ambiguous (see player_trust). Ranked
    -- only among team-mates who are actually PLAYING this season (>= 1 start this season), so a
    -- benched pricier team-mate doesn't skew it (added 2026-10-16): a more
    -- expensive team-mate who never starts says nothing about who is first choice - e.g. Doku
    -- (£7.4m, 0 Man City starts) should not inflate a cheaper, actually-playing mid's rank. A
    -- player who isn't playing themselves gets a NULL rank here (never = 1, so never uncapped by
    -- this leg), but the role guards already restrain them regardless.
    SELECT
        player_id,
        CASE
            WHEN COALESCE(starts, 0) >= 1
                THEN RANK() OVER (
                    PARTITION BY team_id, position_short, (COALESCE(starts, 0) >= 1)
                    ORDER BY price DESC
                )
        END AS price_rank
    FROM {{ ref('dim__players') }}
),

player_season_xgi AS (
    -- This-season xG+xA per 90, built from the per-gameweek rows landed in
    -- fct__player_gameweek_performance (added 2026-09-07 alongside season_leg's own
    -- this-season minutes/starts) - an earned-chance rate, independent of whether those
    -- chances actually converted, so it's a lower-variance recency-adjacent signal than raw
    -- points/form for an early-season small sample. NULL (not 0) when a player has no
    -- current-season rows yet, so the COALESCE fallback to last season's rate in
    -- with_reliability below can tell "no current-season data" apart from "genuinely zero
    -- involvements over real minutes."
    SELECT
        player_id,
        SUM(expected_goal_involvements) / GREATEST(SUM(minutes) / 90.0, 1) AS xgi_per_90
    FROM {{ ref('fct__player_gameweek_performance') }}
    GROUP BY player_id
    HAVING SUM(minutes) > 0
),

career_minutes AS (
    -- Total minutes across EVERY recorded season, not just the current one (added
    -- 2026-08-21, caught live) - a separate sample-size axis from this-season minutes/
    -- starts. Confirmed: Cherki (1772 min, 19 starts this season - comfortably clears both
    -- bars) was fully trusted on the strength of one single debut season with zero track
    -- record behind it, outranking Semenyo (same club, same position - 4 straight seasons
    -- on record, more total points and a higher points_per_game last season, 202 vs 135)
    -- purely because Cherki's smaller minutes happened to convert to a hotter per-90 rate.
    --
    -- Originally built as a *count of season rows* instead of minutes - caught as wrong the
    -- same day, live: Wirtz and E.Le Fée (both marquee summer signings from abroad, proven
    -- elsewhere, and each played almost an ENTIRE season - 2374 and 2930 minutes - for their
    -- new club) each only have ONE recorded season in this data (FPL's own history_past only
    -- covers Premier League seasons, so a foreign career is invisible to it regardless of how
    -- proven the player actually is) and were wrongly capped exactly like Cherki, despite
    -- each having played a *full* season versus Cherki's roughly *half* one (1772 minutes).
    -- Season-row count couldn't tell "one complete season" apart from "one partial season" -
    -- summed career minutes can: it only cares how much evidence exists in total, regardless
    -- of how many rows it's spread across, so a single full season and a proven multi-year
    -- track record both clear the bar on their own terms.
    SELECT
        player_id,
        SUM(minutes) AS total_minutes
    FROM {{ ref('fct__player_season_history') }}
    GROUP BY player_id
),

career_appearances AS (
    -- Career games played (prior completed seasons) - a parallel establishment signal to
    -- career_minutes above (see optimizer_reliable_career_appearances). Total minutes
    -- under-count a season-long regular who is frequently substituted; appearances don't.
    -- Counted as FPL career starts, summed over prior seasons. FPL's history_past records only
    -- starts, so substitute appearances are not included. A player with no prior Premier League
    -- season simply isn't here (LEFT JOIN + COALESCE 0 downstream), same as career_minutes.
    SELECT
        player_id,
        SUM(starts) AS appearances
    FROM {{ ref('fct__player_season_history') }}
    GROUP BY player_id
),

season_progress AS (
    -- How many gameweeks have actually kicked off so far this season (deadline_time already
    -- passed), NOT how many are "finished" - GW1's deadline passes and its minutes start
    -- landing well before every GW1 fixture has been played, so gating on `finished` would
    -- lag a full gameweek behind the real, already-available sample. Added 2026-08-24, caught
    -- live: optimizer_reliable_minutes/starts (900/15) assume ~10 games in, so this-season
    -- minutes/starts couldn't clear either bar for ANYONE in the league until roughly GW10 -
    -- every single player showed is_established = false the moment FPL's bootstrap-static
    -- API reset minutes/starts from last season's carried-over totals to this season's real
    -- (tiny, GW1-only) numbers, and the optimizer's default candidate pool filter emptied
    -- out entirely (RuntimeError: 0 available players). effective_reliable_minutes/starts
    -- below prorate the bar down to what a nailed-on starter could actually have accumulated
    -- by now, rising back to the full 900/15 as the season goes on. GREATEST(...,1) guards
    -- divide-by-zero before GW1's deadline has even passed.
    SELECT
        COUNT(*) FILTER (WHERE deadline_time <= NOW()) AS gameweeks_started,
        -- How much of the rate comes from FPL's own `form` field - ramps from 0 at GW1 (form is
        -- a single game's score, pure noise) up to optimizer_form_max_weight by
        -- optimizer_form_trust_gameweeks gameweeks played.
        --
        -- Capped at optimizer_form_max_weight (0.15) since 2026-09-23; it used to ramp all the
        -- way to 1.0, so from GW5 the rate WAS form and nothing else. Back-tested that day
        -- over GW3-5 (567 player-weeks, players who then played 60+ minutes): pure form was
        -- the least accurate predictor of the next week's points (mean absolute error 2.77),
        -- worse than the season rate, the xG-adjusted season rate, or any blend. Form covers
        -- ~4 games, so one blank or one haul inside the window swings it hard - Tavernier's
        -- window dropped his 10-point GW1 and put him below Scott despite 3 goals to 1 and
        -- 2.5x the xGI. The rest of the rate is now the xG-adjusted season rate (see
        -- shrunk_season_rate) - 15% form was measured as costing nothing in accuracy (2.563
        -- vs 2.561) while keeping the rate responsive to a change of role.
        {{ var('optimizer_form_max_weight') }} * LEAST(
            1.0,
            COUNT(*) FILTER (WHERE deadline_time <= NOW())
                / {{ var('optimizer_form_trust_gameweeks') }}::NUMERIC
        ) AS form_weight,
        GREATEST(
            LEAST(
                {{ var('optimizer_reliable_minutes') }},
                COUNT(*) FILTER (WHERE deadline_time <= NOW()) * 90
            ),
            1
        ) AS effective_reliable_minutes,
        GREATEST(
            LEAST(
                {{ var('optimizer_reliable_starts') }},
                COUNT(*) FILTER (WHERE deadline_time <= NOW())
            ),
            1
        ) AS effective_reliable_starts
    FROM {{ ref('slvr__events') }}
),

player_season_leg AS (
    -- This-season minutes/starts ratio, factored out of player_trust below (added
    -- 2026-08-28) so team_position_dominant_teammate can reuse the same number without
    -- recomputing it inline a second time.
    SELECT
        p.player_id,
        p.team_id,
        p.position_short,
        LEAST(
            p.minutes / sp.effective_reliable_minutes::NUMERIC,
            COALESCE(p.starts, 0) / sp.effective_reliable_starts::NUMERIC
        ) AS season_leg
    FROM {{ ref('dim__players') }} AS p
    CROSS JOIN season_progress AS sp
),

flagged_gameweeks AS (
    -- (player, gameweek) pairs where FPL flagged the player (status not 'a') at some point from
    -- optimizer_injury_absence_days_before days before that gameweek's deadline up to the next
    -- deadline. Feeds recent_starts.excused. Only the flagged snapshots are scanned.
    SELECT DISTINCT h.player_id, e.gameweek
    FROM {{ ref('slvr__player_price_history') }} AS h
    INNER JOIN {{ ref('slvr__events') }} AS e
        ON h.fetched_at >= e.deadline_time
            - INTERVAL '{{ var("optimizer_injury_absence_days_before") }} days'
    LEFT JOIN {{ ref('slvr__events') }} AS nxt ON nxt.gameweek = e.gameweek + 1
    WHERE h.status <> 'a'
        AND h.fetched_at < COALESCE(nxt.deadline_time, e.deadline_time + INTERVAL '7 days')
),

recent_starts AS (
    -- Whether a player started EVERY one of their own last optimizer_recent_starts_gameweeks
    -- gameweeks (added 2026-09-16, caught live: Konsa). season_leg's starts bar is
    -- starts >= gameweeks_started (up to 15), so a player who missed the first games of a
    -- season can't clear it until ~GW17 no matter how many he starts afterwards - Konsa joined
    -- Arsenal, played 0 and 11 minutes in GW1-2, then started GW3 and GW4 (90 min each) and
    -- was still capped at trust_weight 0.6 via recently_joined_club, projecting 1.48 for GW5
    -- off ~34-starts-a-season history. This is the "proven at THIS club" evidence that cap
    -- has been waiting for, so it lifts it - see player_trust.
    --
    -- "Their own last N gameweeks" = the N most recent gameweeks with a row for them.
    -- fct__player_gameweek_performance has a row per fixture their team played (0 minutes
    -- included), so a blank gameweek is skipped rather than counted as a missed start, and a
    -- double gameweek counts as started if they started either fixture.
    --
    -- starter_run_form (added same day, caught live: Konsa still projected 2.33 vs
    -- Calafiori 5.67 once trusted): points per fixture over the player's current unbroken
    -- run of started gameweeks, capped at the last optimizer_form_trust_gameweeks - the same
    -- window FPL's own `form` roughly covers. FPL's `form` averages over the team's matches,
    -- including the ones before this player won the shirt (Konsa: 0 and 1 points for GW1-2,
    -- form 2.8, against 4 and 6 in his two starts). Only used in place of `form` for players
    -- player_trust lifts via this recent-starts leg - see player_form.
    SELECT
        player_id,
        COUNT(*) FILTER (WHERE recency_rank <= {{ var('optimizer_recent_starts_gameweeks') }})
            = {{ var('optimizer_recent_starts_gameweeks') }}
            AND BOOL_AND(started) FILTER (WHERE recency_rank <= {{ var('optimizer_recent_starts_gameweeks') }})
            AS started_all_recent,
        -- Same test, but a gameweek missed through injury does not break the run (added
        -- 2026-11-23; Belloumi: started GW9 and GW11, missed GW10 with a
        -- hamstring). An excused gameweek (see by_gameweek.excused) is skipped like a blank
        -- one, at most optimizer_recent_starts_max_excused of them, so a long-term absentee
        -- isn't lifted off starts from months ago. Only the not-recently-joined lift path in
        -- player_trust uses this; the recently_joined_club path keeps started_all_recent.
        -- Validated by trust_replay.py rule C2: picks identical to C, and the 8 extra lifted
        -- player-weeks scored 2.50 against 1.26 projected.
        COUNT(*) FILTER (
            WHERE NOT excused
                AND recency_rank <= {{ var('optimizer_recent_starts_gameweeks') }}
                    + {{ var('optimizer_recent_starts_max_excused') }}
                AND counted_rank <= {{ var('optimizer_recent_starts_gameweeks') }}
        ) = {{ var('optimizer_recent_starts_gameweeks') }}
            AND BOOL_AND(started) FILTER (
                WHERE NOT excused
                    AND recency_rank <= {{ var('optimizer_recent_starts_gameweeks') }}
                        + {{ var('optimizer_recent_starts_max_excused') }}
                    AND counted_rank <= {{ var('optimizer_recent_starts_gameweeks') }}
            )
            AS started_all_recent_excusing_injury,
        SUM(gameweek_points) FILTER (WHERE in_starter_run)
            / NULLIF(SUM(fixtures) FILTER (WHERE in_starter_run), 0)::NUMERIC AS starter_run_form
    FROM (
        SELECT
            *,
            recency_rank < COALESCE(first_non_start_rank, recency_rank + 1)
                AND recency_rank <= {{ var('optimizer_form_trust_gameweeks') }}
                AS in_starter_run
        FROM (
            SELECT
                *,
                MIN(recency_rank) FILTER (WHERE NOT started) OVER (PARTITION BY player_id)
                    AS first_non_start_rank,
                -- Rank among the player's NON-excused gameweeks only (meaningful where
                -- excused is false) - see started_all_recent_excusing_injury.
                ROW_NUMBER() OVER (PARTITION BY player_id, excused ORDER BY gameweek DESC)
                    AS counted_rank
            FROM (
                SELECT
                    f.player_id,
                    f.gameweek,
                    SUM(COALESCE(f.starts, 0)) > 0 AS started,
                    SUM(COALESCE(f.total_points, 0)) AS gameweek_points,
                    COUNT(*) AS fixtures,
                    ROW_NUMBER() OVER (PARTITION BY f.player_id ORDER BY f.gameweek DESC) AS recency_rank,
                    -- Excused = played 0 minutes AND FPL flagged him (status not 'a') at some
                    -- point from optimizer_injury_absence_days_before days before that
                    -- gameweek's deadline up to the next deadline. FPL often flags only AFTER
                    -- the missed game (Belloumi: GW10 deadline 11-06 still 'a', flagged 'd'
                    -- 11-11 to 11-20), hence the window rather than the status at the
                    -- deadline. A fit player who was simply dropped is never flagged.
                    -- Flags come from flagged_gameweeks (one pass over the flagged snapshots;
                    -- a per-row EXISTS into the price history took over 10 minutes).
                    COALESCE(SUM(f.minutes), 0) = 0 AND BOOL_OR(fg.player_id IS NOT NULL) AS excused
                FROM {{ ref('fct__player_gameweek_performance') }} AS f
                LEFT JOIN flagged_gameweeks AS fg
                    ON fg.player_id = f.player_id AND fg.gameweek = f.gameweek
                GROUP BY f.player_id, f.gameweek
            ) AS by_gameweek
        ) AS with_first_break
    ) AS with_run
    GROUP BY player_id
),

team_position_dominant_teammate AS (
    -- Whether a same-club, same-position teammate has clearly captured the shirt THIS
    -- season - added 2026-08-28, caught live: Sessegnon (17 min, 0 starts this GW1) still
    -- projected above Robinson (81 min, the actual GW1 starter and Fulham's captain) at the
    -- same club and position, because Sessegnon's own established career_leg (a proven
    -- multi-season veteran) auto-granted trust_weight = 1.0 regardless of either player's
    -- actual GW1 minutes - the exact same career-overrides-live-evidence pattern the
    -- recently_joined_club fix above addressed, just without a club change involved this
    -- time. Same two-sided threshold to avoid early-season noise flipping this on a
    -- near-tie (a 81-vs-78 minute gap shouldn't cap anyone): this player's OWN season_leg
    -- must be clearly low (< optimizer_dominant_teammate_backup_ceiling, i.e. they
    -- genuinely haven't been playing) AND some teammate's season_leg must be clearly high
    -- (>= optimizer_dominant_teammate_starter_floor, i.e. someone else genuinely has been).
    -- Both bars must clear before GW1's deadline has even passed (season_leg is 0 for
    -- everyone pre-season), so this can't fire before there's real minutes to compare.
    SELECT
        psl.player_id,
        MAX(rival.season_leg) FILTER (WHERE rival.player_id != psl.player_id)
            >= {{ var('optimizer_dominant_teammate_starter_floor') }}
            AS has_dominant_teammate
    FROM player_season_leg AS psl
    LEFT JOIN player_season_leg AS rival
        ON rival.team_id = psl.team_id AND rival.position_short = psl.position_short
    GROUP BY psl.player_id
),

player_trust AS (
    -- One trust_weight per player, computed once here rather than re-derived inline wherever
    -- it's used.
    --
    -- base_trust is the GREATEST of two independent legs (changed 2026-08-24, caught live
    -- alongside season_progress above): the season_leg (this-season minutes AND starts,
    -- against the prorated effective_reliable_minutes/starts from season_progress) and the
    -- career_leg (total career minutes across every recorded season, against the fixed
    -- optimizer_reliable_career_minutes bar). GREATEST rather than LEAST-ing career_minutes
    -- in as a third leg (the pre-2026-08-24 shape) - a proven veteran should be trusted on
    -- their track record alone even in GW1 with 0 minutes so far this season; requiring BOTH
    -- legs to clear would keep every established player locked out for the same reason the
    -- fixed 900/15 bar did. Price-rank is still a TIE-BREAKER for players base_trust already
    -- leaves uncertain, NOT an independent veto over them (fixed 2026-08-21, caught live -
    -- real regression). An earlier version capped anyone who wasn't literally the single
    -- most-expensive player at their own position for their own club, full stop - which
    -- wrongly hit every genuinely established player at a squad that fields more than one
    -- proven starter in the same broad position (Ødegaard capped purely because Arsenal's
    -- Saka costs more). Price only gets a say when base_trust alone doesn't already fully
    -- establish the player - a player who clears every base_trust bar is trusted regardless
    -- of a pricier team-mate, since "my club also has another expensive, good player at my
    -- position" says nothing about whether *I* start.
    SELECT
        p.player_id,
        CASE
            -- career_leg alone can't auto-grant full trust (1.0) - only season_leg can - for
            -- two situations where old/career evidence is known to be a poor proxy for
            -- CURRENT role certainty: recently_joined_club (their career minutes may be
            -- entirely at a different club) and has_dominant_teammate (a same-club,
            -- same-position rival has clearly captured the shirt this season - see
            -- team_position_dominant_teammate's own comment: Sessegnon/Robinson, caught live
            -- 2026-08-28). Otherwise unchanged: either leg clearing 1.0 auto-grants full trust.
            WHEN (
                CASE WHEN p.recently_joined_club OR outpaced.flag THEN psl.season_leg
                    ELSE GREATEST(psl.season_leg, career_leg.ratio)
                END
            ) >= 1.0 THEN 1.0
            -- Started every one of their last optimizer_recent_starts_gameweeks gameweeks:
            -- that IS the current-role evidence the recently_joined_club cap waits for, so
            -- recency lifts the cap here even while season_leg can't reach 1.0 yet (see
            -- recent_starts' own comment - Konsa, 2026-09-16). Still gated on career_leg
            -- clearing its bar too, so only a proven player gets full trust off a short
            -- recent run - not a debutant with two starts and no history. Deliberately not
            -- extended to outpaced.flag: that flag needs this player's season_leg below the
            -- backup ceiling, which a player starting every recent game won't be for long.
            WHEN lifted.flag THEN 1.0
            ELSE LEAST(
                -- Capped, not excluded, for both situations above - base_trust still includes
                -- career_leg (old evidence is still real evidence of ABILITY, just not of a
                -- CURRENT role) but is additionally capped at optimizer_non_top_priced_trust_cap
                -- regardless of price_rank. Added 2026-08-28, caught live twice: Awoniyi (0
                -- starts, one 20-minute cameo for new club Coventry, recently_joined_club) was
                -- trust_weight = 1.0 purely off his old Nottingham Forest career minutes,
                -- projecting HIGHER (5.76) than Barry (4.25 pts, a real 78-minute GW1 start for
                -- his actual club, Everton). Sessegnon (17 min, 0 starts this GW1, same club
                -- all along - not recently_joined_club) was still trust_weight = 1.0 purely off
                -- his own established career_leg, projecting HIGHER than Robinson (81 minutes,
                -- Fulham's actual GW1 starter and captain, at the same club and position) - the
                -- exact same career-overrides-live-evidence pattern, just without a club change
                -- involved. A first attempt at the Awoniyi fix excluded career_leg entirely for
                -- recently_joined_club players, which overcorrected - Awoniyi's season_leg
                -- alone (0 starts) floored trust_weight at exactly 0.0, zeroing his projection
                -- outright despite being a proven top-flight scorer, just unproven at THIS
                -- club. Capping (not excluding) is the middle ground: still gets credit for a
                -- real track record, just not full trust until they actually start games here.
                CASE
                    WHEN p.recently_joined_club OR outpaced.flag THEN LEAST(
                        GREATEST(psl.season_leg, career_leg.ratio),
                        {{ var('optimizer_non_top_priced_trust_cap') }}
                    )
                    ELSE GREATEST(psl.season_leg, career_leg.ratio)
                END,
                CASE WHEN tpr.price_rank = 1 THEN 1.0 ELSE {{ var('optimizer_non_top_priced_trust_cap') }} END,
                1.0
            )
        END AS trust_weight,
        lifted.flag AS lifted_by_recent_starts,
        rs.starter_run_form
    FROM {{ ref('dim__players') }} AS p
    CROSS JOIN season_progress AS sp
    LEFT JOIN team_position_price_rank AS tpr ON p.player_id = tpr.player_id
    LEFT JOIN career_minutes AS cm ON p.player_id = cm.player_id
    LEFT JOIN career_appearances AS ca ON p.player_id = ca.player_id
    -- Plain joins, not CROSS JOIN LATERAL (simplified 2026-08-28, code-review) - both
    -- season_leg and tpd are already exactly one row per player_id (player_season_leg's own
    -- SELECT, team_position_dominant_teammate's own GROUP BY), so a LATERAL's per-row
    -- correlated re-probe bought nothing here beyond what a regular join already does.
    -- season_leg reused from player_season_leg (previously recomputed inline a second time
    -- via its own LATERAL) - one formula, not two copies that could silently drift apart.
    LEFT JOIN player_season_leg AS psl ON psl.player_id = p.player_id
    LEFT JOIN team_position_dominant_teammate AS tpd ON tpd.player_id = p.player_id
    LEFT JOIN recent_starts AS rs ON rs.player_id = p.player_id
    CROSS JOIN LATERAL (
        -- The GREATER of the minutes-based and games-based career ratios: a proven ever-present
        -- clears on games even when frequent substitutions hold his total minutes below the
        -- minutes bar (Cherki - see career_appearances / optimizer_reliable_career_appearances).
        -- Capped to 1.0 downstream in the trust CASE, so a value > 1 here is fine.
        SELECT GREATEST(
            COALESCE(cm.total_minutes, 0) / {{ var('optimizer_reliable_career_minutes') }}::NUMERIC,
            COALESCE(ca.appearances, 0) / {{ var('optimizer_reliable_career_appearances') }}::NUMERIC
        ) AS ratio
    ) AS career_leg
    CROSS JOIN LATERAL (
        -- has_dominant_teammate alone would fire the moment ANY rival clears the starter
        -- floor, even for a player who's ALSO clearly playing themselves (two genuinely
        -- co-starting players, e.g. a back four's two full-backs at different positions
        -- happening to share the broad "DEF" bucket) - gating on this player's OWN season_leg
        -- also being low (< optimizer_dominant_teammate_backup_ceiling) keeps this a real
        -- "I've lost my spot" signal, not a false positive from sharing a position bucket
        -- with an also-nailed teammate (same caution the price_rank leg's own comment
        -- documents for exactly this failure mode).
        SELECT COALESCE(tpd.has_dominant_teammate, FALSE)
            AND psl.season_leg < {{ var('optimizer_dominant_teammate_backup_ceiling') }}
            AS flag
    ) AS outpaced
    CROSS JOIN LATERAL (
        -- The recent-starts lift (see the WHEN lifted.flag branch above and recent_starts'
        -- own comment): gated on career_leg too, so only a proven player gets full trust off
        -- a short recent run, not a debutant with two starts and no history.
        --
        -- Second path (added 2026-11-23, Belloumi): a player at the SAME club who started each
        -- of his last optimizer_recent_starts_gameweeks gameweeks and has a season_leg of at
        -- least optimizer_recent_starts_min_season_leg is a regular starter, so the price-rank
        -- cap (0.6) no longer applies to him, even with no Premier League career to clear
        -- career_leg (promoted clubs' regulars: Belloumi, Hull, 9/11 starts, was projected
        -- 2.38 at 5.5 points a game). Validated by scripts/analysis/trust_replay.py (rule C,
        -- GW6-11 stored projections): top-30 4.14 -> 4.18, by-position 4.30 -> 4.34, deep
        -- 6/20/20/12 3.86 -> 3.95, <= £5.5m top-40 3.78 -> 3.99; the 105 lifted player-weeks
        -- went from projected 1.82 to 2.71 against 3.14 actual. The season_leg gate (0.6) sits
        -- above optimizer_dominant_teammate_backup_ceiling (0.4), so this path never meets
        -- outpaced.flag.
        -- The second path skips gameweeks missed through injury (started_all_recent_excusing_injury).
        SELECT (
                p.recently_joined_club
                AND COALESCE(rs.started_all_recent, FALSE)
                AND career_leg.ratio >= 1.0
            )
            OR (
                NOT p.recently_joined_club
                AND COALESCE(rs.started_all_recent_excusing_injury, FALSE)
                AND psl.season_leg >= {{ var('optimizer_recent_starts_min_season_leg') }}
            )
            AS flag
    ) AS lifted
),

active_overrides AS (
    -- One row per player: the set-piece overrides still in force (see
    -- seeds/player_knowledge_overrides.csv). NULL for any field not overridden.
    SELECT
        player_id,
        MIN(value) FILTER (WHERE field = 'penalties_order') AS penalties_order,
        MIN(value) FILTER (WHERE field = 'corners_and_indirect_freekicks_order')
            AS corners_and_indirect_freekicks_order,
        MIN(value) FILTER (WHERE field = 'direct_freekicks_order')
            AS direct_freekicks_order
    FROM {{ ref('player_knowledge_overrides') }}
    WHERE expires_on IS NULL OR expires_on >= CURRENT_DATE
    GROUP BY player_id
),

effective_set_pieces AS (
    -- Who actually takes penalties and set pieces at each club RIGHT NOW (added 2026-09-23). The model used to credit only
    -- whoever FPL lists as 1st choice, without checking whether he could play. Bournemouth's
    -- 1st and 2nd-choice penalty takers (Kroupi Jr, Kluivert) were both injured, so
    -- Tavernier, 3rd on the list, was the man on the spot - and was being docked -5% for
    -- NOT taking penalties.
    --
    -- The effective taker is the highest-listed player who is available: status 'a', or
    -- doubtful ('d') at 75%+ to play - a 75% player is still likely to be on the pitch and
    -- keep the duty. A player's own fitness is priced in separately by play_probability, so
    -- this only decides who holds the duty. The same rule applies to corners/indirect free
    -- kicks and to direct free kicks, which form the set-piece leg.
    --
    -- The orders are FPL's own, except where seeds/player_knowledge_overrides.csv says
    -- otherwise (added 2026-09-23 - see that seed's own description). An override is
    -- applied as (value - 0.5), so "1" there outranks FPL's own 1: Le Fée overridden to
    -- first-choice penalties stays the taker even once FPL's listed 1st choice (Diarra)
    -- is fit again. Expired overrides are ignored.
    SELECT
        player_id,
        penalties_order IS NOT NULL
        AND penalties_order = MIN(penalties_order) FILTER (WHERE is_available)
            OVER (PARTITION BY team_id) AS is_effective_penalty_taker,
        (
            corners_and_indirect_freekicks_order IS NOT NULL
            AND corners_and_indirect_freekicks_order
            = MIN(corners_and_indirect_freekicks_order) FILTER (WHERE is_available)
                OVER (PARTITION BY team_id)
        )
        OR (
            direct_freekicks_order IS NOT NULL
            AND direct_freekicks_order
            = MIN(direct_freekicks_order) FILTER (WHERE is_available)
                OVER (PARTITION BY team_id)
        ) AS is_effective_set_piece_taker
    FROM (
        SELECT
            p.player_id,
            p.team_id,
            COALESCE(o.penalties_order - 0.5, p.penalties_order) AS penalties_order,
            COALESCE(
                o.corners_and_indirect_freekicks_order - 0.5,
                p.corners_and_indirect_freekicks_order
            ) AS corners_and_indirect_freekicks_order,
            COALESCE(o.direct_freekicks_order - 0.5, p.direct_freekicks_order)
                AS direct_freekicks_order,
            p.status = 'a'
            OR (p.status = 'd' AND COALESCE(p.chance_of_playing_next_round, 0) >= 75)
                AS is_available
        FROM {{ ref('dim__players') }} AS p
        LEFT JOIN active_overrides AS o ON o.player_id = p.player_id
    ) AS availability
),

season_to_date AS (
    -- This season's points per appearance, with actual goals and assists swapped for
    -- expected ones (added 2026-09-23). Finishing is the noisiest part of a player's
    -- return, so it's replaced by the chances he actually got: points - (goals x goal
    -- points + assists x 3) + (xG x goal points + xA x 3). Everything else - appearance,
    -- clean sheets, bonus, defensive contributions - stays as actually scored.
    -- Goal points per position are FPL 2026/27's own (reference/fpl_rules/FPL_RULES.md):
    -- GKP 10, DEF 6, MID 5, FWD 4; an assist is 3 everywhere.
    --
    -- Per appearance (a fixture with minutes > 0), not per 90 - it projects a match, and a
    -- per-90 rate would inflate a substitute's cameo into a full game. Back-tested
    -- 2026-09-23 against the next week's points: mean absolute error 2.63, against 2.77 for
    -- FPL's form and 2.77 for the unadjusted season rate.
    SELECT
        f.player_id,
        COUNT(*) FILTER (WHERE f.minutes > 0) AS apps,
        (
            SUM(f.total_points) FILTER (WHERE f.minutes > 0)
            - SUM(
                f.goals_scored * gp.goal_points + f.assists * 3
            ) FILTER (WHERE f.minutes > 0)
            + SUM(
                f.expected_goals * gp.goal_points + f.expected_assists * 3
            ) FILTER (WHERE f.minutes > 0)
        )::NUMERIC / NULLIF(COUNT(*) FILTER (WHERE f.minutes > 0), 0) AS xg_adjusted_ppg
    FROM {{ ref('fct__player_gameweek_performance') }} AS f
    INNER JOIN (
        SELECT
            player_id,
            CASE position_short
                WHEN 'GKP' THEN 10 WHEN 'DEF' THEN 6 WHEN 'MID' THEN 5 ELSE 4
            END AS goal_points
        FROM {{ ref('dim__players') }}
    ) AS gp ON gp.player_id = f.player_id
    GROUP BY f.player_id
),

player_form AS (
    -- The `form` this model actually uses: FPL's own, except for players lifted by the
    -- recent-starts leg, who use their starter_run_form instead (see recent_starts' own
    -- comment - FPL's form still averages in the matches before they won the shirt). One
    -- definition shared by position_baseline and signals, so the two can't drift apart.
    -- Also carries season_to_date's xG-adjusted rate for shrunk_season_rate.
    SELECT
        p.player_id,
        CASE
            WHEN pt.lifted_by_recent_starts AND pt.starter_run_form IS NOT NULL
                THEN pt.starter_run_form
            ELSE p.form
        END AS form,
        COALESCE(std.apps, 0) AS apps,
        std.xg_adjusted_ppg
    FROM {{ ref('dim__players') }} AS p
    INNER JOIN player_trust AS pt ON p.player_id = pt.player_id
    LEFT JOIN season_to_date AS std ON std.player_id = p.player_id
),

position_baseline AS (
    -- Established players only (trust_weight >= 1.0 - see player_trust above) so this
    -- baseline isn't itself skewed by the same small-sample noise it exists to correct for -
    -- a half-season breakout player shouldn't pull the position average up any more than a
    -- one-game hot streak should. Filters on player_trust.trust_weight rather than the raw
    -- minutes/starts/career_minutes thresholds directly (changed 2026-08-24, alongside the
    -- season_progress/player_trust rework above) so this stays the same "established"
    -- definition everywhere in this model rather than a second copy that would've stayed
    -- stuck on the un-prorated fixed bar. Not gated on price_rank - that signal is about role
    -- certainty, not sample size, and this baseline only needs the latter. own_rate (see
    -- signals' own comment) reused here rather than the raw NULLIF(form,0) cutover, so the
    -- baseline itself isn't distorted by the same single-game form noise it's meant to
    -- correct other players' projections against.
    SELECT
        p.position_short,
        AVG(
            COALESCE(
                -- p.form IS NOT NULL AND sp.gameweeks_started > 0, not NULLIF(p.form, 0) IS
                -- NOT NULL - see signals' own comment below (own_rate) for the full story on
                -- why a genuine 0.0 form shouldn't be treated the same as "no data yet".
                CASE WHEN pf.form IS NOT NULL AND sp.gameweeks_started > 0 THEN
                    (sp.form_weight * pf.form)
                    + ((1 - sp.form_weight) * {{ shrunk_season_rate(
                        "COALESCE(sb.blended_season_ppg, p.points_per_game)"
                    ) }})
                END,
                sb.blended_season_ppg,
                p.points_per_game
            )
        ) AS baseline_recency_signal
    FROM {{ ref('dim__players') }} AS p
    CROSS JOIN season_progress AS sp
    INNER JOIN player_trust AS pt ON p.player_id = pt.player_id
    INNER JOIN player_form AS pf ON p.player_id = pf.player_id
    LEFT JOIN season_blend AS sb ON p.player_id = sb.player_id
    WHERE pt.trust_weight >= 1.0
    GROUP BY p.position_short
),

signals AS (
    SELECT
        p.*,
        pt.trust_weight,
        -- Shrink toward the position baseline based on trust_weight - see inline model
        -- comment for why (caught live: a 1-game keeper outranking every established starter
        -- on raw points_per_game alone).
        --
        -- own_rate (added 2026-08-24, after GW2 predictions came out low)
        -- blends form with the multi-season blend/position baseline/points_per_game,
        -- weighted by form_weight - how many gameweeks have actually kicked off so far this
        -- season (season_progress), ramping 0 at GW1 up to 1 by
        -- optimizer_form_trust_gameweeks. Previously form was used at full weight the
        -- instant it went nonzero (NULLIF(form,0) COALESCE cutover) - but with only 1
        -- gameweek played, FPL's own `form` field IS that single game's score, a wildly
        -- noisy n=1 sample. Confirmed: Haaland/B.Fernandes/Mbeumo/Wirtz (all blanked for 2
        -- appearance-only points in GW1) crashed to near the bottom of the player pool,
        -- while a single-game 16-point outlier (Hinshelwood) topped it - trust_weight's own
        -- shrinkage-to-baseline doesn't help here, since these are all trust_weight = 1.0
        -- (fully established) players, where that shrinkage term contributes zero blending.
        -- own_rate is a genuinely different axis from trust_weight (which is about
        -- play-time/role certainty, not the sample size behind the rate itself) - both
        -- still combine below via the existing trust_weight blend toward the position
        -- baseline.
        --
        -- pb.baseline_recency_signal, not just points_per_game, as the prior when
        -- blended_season_ppg is null (added same day, caught live testing the fix above:
        -- Tzolakis, a backup keeper with zero prior-season history, still projected #1 in
        -- the entire pool and got picked as the optimizer's captain) - dim__players.
        -- points_per_game resets each season exactly like form/minutes do (confirmed:
        -- identical to form for every player checked), so for a player with no season
        -- history to blend toward, points_per_game is JUST as noisy an n=1 sample as form
        -- is, and the form_weight blend above was a no-op (blending a number with itself).
        -- A true unknown (no track record at all) is better represented by the position's
        -- going rate than by their own single fluky game.
        --
        -- p.form IS NOT NULL AND sp.gameweeks_started > 0, not NULLIF(p.form, 0) IS NOT NULL
        -- (fixed 2026-08-28, caught live checking why "data should pick up a role change over
        -- time" wouldn't actually hold): NULLIF(form, 0) treats a form of exactly 0.0 as "no
        -- data" and discards it - correct pre-season (form really is a placeholder 0 for
        -- everyone before any games are played) but wrong once the season is under way: a
        -- player who's stopped getting minutes will have their rolling form genuinely settle
        -- at 0.0, which IS the real signal ("they're not scoring because they're not
        -- playing") - discarding it here would silently fall back to their rosier season/
        -- career blend at exactly the point the real data should start overriding it.
        -- gameweeks_started > 0 distinguishes the two cases directly (whether real matches
        -- have actually happened yet) instead of inferring it from the value itself.
        (
            pt.trust_weight * COALESCE(
                CASE WHEN pf.form IS NOT NULL AND sp.gameweeks_started > 0 THEN
                    (sp.form_weight * pf.form)
                    + ((1 - sp.form_weight) * {{ shrunk_season_rate(
                        "COALESCE(sb.blended_season_ppg, pb.baseline_recency_signal,"
                        ~ " p.points_per_game)"
                    ) }})
                END,
                sb.blended_season_ppg,
                pb.baseline_recency_signal,
                p.points_per_game
            )
        )
        + ((1 - pt.trust_weight) * COALESCE(pb.baseline_recency_signal, 0))
            AS recency_signal,
        -- Per-90 rate, same basis as the already-existing defensive_contribution_per_90,
        -- so both rate stats are on a comparable footing.
        CASE WHEN p.minutes > 0 THEN p.bonus / (p.minutes / 90.0) ELSE 0 END AS bonus_per_90,
        -- The EFFECTIVE taker, not just whoever FPL lists first (changed 2026-09-23 - see
        -- effective_set_pieces).
        esp.is_effective_penalty_taker AS is_penalty_taker,
        esp.is_effective_set_piece_taker,
        CASE
            WHEN p.position_short = 'DEF'
                THEN
                    COALESCE(p.defensive_contribution_per_90, 0)
                    >= {{ var('optimizer_defcon_threshold_def') }}
            WHEN p.position_short IN ('MID', 'FWD')
                THEN
                    COALESCE(p.defensive_contribution_per_90, 0)
                    >= {{ var('optimizer_defcon_threshold_mid_fwd') }}
            ELSE FALSE
        END AS meets_defensive_contribution_threshold
    FROM {{ ref('dim__players') }} AS p
    CROSS JOIN season_progress AS sp
    LEFT JOIN position_baseline AS pb ON p.position_short = pb.position_short
    LEFT JOIN season_blend AS sb ON p.player_id = sb.player_id
    LEFT JOIN player_trust AS pt ON p.player_id = pt.player_id
    LEFT JOIN effective_set_pieces AS esp ON esp.player_id = p.player_id
    LEFT JOIN player_form AS pf ON p.player_id = pf.player_id
),

{#- Per-position xGI bar (dbt_project.yml, optimizer_xgi_per_90_threshold). NULL for GKP,
    which has no xGI leg - see the var's own comment. -#}
{%- set xgi_threshold = var('optimizer_xgi_per_90_threshold') %}
{%- set xgi_threshold_sql %}
    CASE s.position_short
        WHEN 'DEF' THEN {{ xgi_threshold['DEF'] }}
        WHEN 'MID' THEN {{ xgi_threshold['MID'] }}
        WHEN 'FWD' THEN {{ xgi_threshold['FWD'] }}
    END
{%- endset %}

with_reliability AS (
    SELECT
        s.*,
        (s.bonus_per_90 >= {{ var('optimizer_bonus_per_90_threshold') }}) AS has_strong_bonus_record,
        COALESCE(s.is_effective_set_piece_taker, FALSE) AS is_set_piece_taker,
        -- This-season xgi_per_90 preferred over last season's expected_goal_involvements/
        -- minutes rate, same current-over-career preference the rest of this model uses -
        -- falls back to the season-level rate only when there's no current-season sample yet
        -- (pre-GW1, or a player with 0 minutes so far).
        COALESCE(
            pxgi.xgi_per_90,
            s.expected_goal_involvements / GREATEST(s.minutes / 90.0, 1)
        ) >= {{ xgi_threshold_sql }} AS has_strong_underlying_threat,
        ts.team_strength,
        las.avg_strength AS league_avg_strength,
        1
        + (CASE
            WHEN s.is_penalty_taker THEN {{ var('optimizer_penalty_reliability_bonus') }}
            ELSE -{{ var('optimizer_penalty_reliability_bonus') }}
        END)
        + (CASE
            WHEN s.meets_defensive_contribution_threshold THEN {{ var('optimizer_defensive_reliability_bonus') }}
            ELSE -{{ var('optimizer_defensive_reliability_bonus') }}
        END)
        + (CASE
            WHEN s.bonus_per_90 >= {{ var('optimizer_bonus_per_90_threshold') }}
                THEN {{ var('optimizer_bonus_reliability_bonus') }}
            ELSE -{{ var('optimizer_bonus_reliability_bonus') }}
        END)
        + (CASE
            WHEN COALESCE(s.is_effective_set_piece_taker, FALSE)
                THEN {{ var('optimizer_setpiece_reliability_bonus') }}
            ELSE -{{ var('optimizer_setpiece_reliability_bonus') }}
        END)
        + (CASE
            -- All positions, not gated to MID/FWD (gate added then reverted same day): defensive_contribution (defensive actions - CBIT) and
            -- xGI (attacking output - xG+xA) are independent signals, not a double-count - a
            -- defender can be good or bad at either regardless of the other (an attacking
            -- fullback like Calafiori vs a stay-home centre-back like Egan is exactly the
            -- distinction this leg exists to draw). A defender who genuinely creates no
            -- attacking threat correctly nets -5% here, same as they correctly do on the
            -- penalty-duty leg for not taking penalties - an honest reflection of their
            -- scoring profile, not an unfair ding. Judged against their OWN position's bar
            -- since 2026-09-22 (see optimizer_xgi_per_90_threshold): a flat 0.4 meant almost
            -- no defender could ever clear it, attacking full-backs included. Goalkeepers
            -- skip the leg entirely.
            WHEN s.position_short = 'GKP' THEN 0
            WHEN COALESCE(
                pxgi.xgi_per_90,
                s.expected_goal_involvements / GREATEST(s.minutes / 90.0, 1)
            ) >= {{ xgi_threshold_sql }}
                THEN {{ var('optimizer_xgi_reliability_bonus') }}
            ELSE -{{ var('optimizer_xgi_reliability_bonus') }}
        END)
        + (CASE
            -- Clean-sheet leg (added 2026-09-22 - see optimizer_clean_sheet_weight): how much
            -- better than average this GKP/DEF's own team is at not conceding chances, as a
            -- fraction of the league average xGC per match, times the weight. Positive for a
            -- tight defence, negative for a leaky one. Outfield MID/FWD get nothing - one
            -- clean-sheet point for a midfielder is too small to move this. 0 before GW1,
            -- when there is no xGC to measure yet.
            WHEN s.position_short IN ('GKP', 'DEF') AND td.avg_xgc > 0
                THEN ((td.avg_xgc - td.shrunk_xgc) / td.avg_xgc)
                    * {{ var('optimizer_clean_sheet_weight') }}
            ELSE 0
        END)
        + (CASE
            WHEN s.recently_joined_club
                THEN (ts.team_strength - las.avg_strength) * {{ var('optimizer_club_strength_weight') }}
            ELSE 0
        END)
            AS reliability_multiplier,
        -- Play probability (added 2026-08-21, caught live): Ekitiké - "Achilles injury,
        -- unknown return date", chance_of_playing_next_round 0 - was still projected 5.49
        -- points for the next gameweek, because nothing here previously discounted by chance
        -- of playing at all; only scripts/optimizer/substitution.py's auto-sub engine applied
        -- it, and only for players already in your own squad. A 0% chance of playing means a
        -- true expected value near 0, not "their normal rate as if fully fit" - this model's
        -- job is an honest projection for every player, so it needs to live here, not just
        -- downstream for the few consumers that happened to add their own discount.
        -- COALESCE(next_round, this_round, 100): next_round preferred, not this_round (fixed
        -- 2026-08-28, caught live - see below); 100 (fully fit) when neither is set, i.e. no
        -- doubt at all. Applied uniformly to every gameweek in the window, not just the next
        -- one - an "unknown return date" injury has no published signal it clears up in 2-3
        -- weeks, so assuming continued absence is the safer default until FPL actually
        -- publishes a change.
        --
        -- Originally this_round-first (this_round often null pre-GW1/between fixtures even
        -- when next_round is already published, e.g. "Knock - 75% chance of playing" with
        -- this_round null) - caught wrong live: Matheus Nunes had chance_of_playing_this_round
        -- = 100 (NOT null - a stale leftover, since FPL's own "current event" pointer stays on
        -- the just-finished gameweek right up until the next one's deadline passes - confirmed
        -- against bootstrap-static's events[].is_current directly) and
        -- chance_of_playing_next_round = 75 with real injury news dated the day before
        -- ("Unspecified injury - 75% chance of playing") - play_probability used the stale 100
        -- and the real 75% doubt was silently dropped. next_round is the correct one to prefer
        -- generally, not just today: this model's own next_gameweek CTE is next_gw (slvr__events.
        -- is_next), which by construction always matches FPL's own "next" event - so
        -- chance_of_playing_next_round is always the field describing THAT gameweek,
        -- regardless of where FPL's "current event" pointer happens to sit at query time.
        COALESCE(s.chance_of_playing_next_round, s.chance_of_playing_this_round, 100) / 100.0
            AS play_probability
    FROM signals AS s
    LEFT JOIN team_strength AS ts ON s.team_id = ts.team_id
    LEFT JOIN player_season_xgi AS pxgi ON pxgi.player_id = s.player_id
    LEFT JOIN team_defence AS td ON td.team_id = s.team_id
    CROSS JOIN league_avg_strength AS las
)

SELECT
    r.player_id,
    r.web_name,
    r.team_id,
    r.team_name,
    r.position_short,
    r.price,
    r.status,
    -- dim__players already computes this label from status via a CASE statement - reused
    -- here rather than duplicated, per its own inline comment (a/i/d/s -> Available/Injured/
    -- Doubtful/Suspended). status itself is kept too - scripts/optimizer/optimize_squad.py
    -- filters on the raw code (WHERE status = 'a'), not the label.
    r.status_label,
    -- Used by scripts/optimizer/substitution.py's auto-sub expected-points engine
    -- (added 2026-08-19) as the play-probability proxy for "will this starter blank" -
    -- None means "no doubt" (100%), otherwise a 0-100 FPL-published percentage.
    r.chance_of_playing_this_round,
    r.chance_of_playing_next_round,
    r.recently_joined_club,
    r.minutes,
    -- True if trust_weight clears 1.0 - i.e. minutes AND starts AND career_minutes all
    -- clear their own reliability bars (see trust_weight above) - the optimizer itself
    -- filters candidates on this (added 2026-08-19, after a 1-minute
    -- player still got shrunk to a plausible-*looking* projection): shrinkage makes an
    -- unproven player's number defensible relative to their own limited sample, but
    -- doesn't address squad-selection *risk* - an established player is safer regardless
    -- of how reasonable their shrunk number looks, since "will they even play" matters as
    -- much as "what's their rate if they do." Not applied inside this model (this model's
    -- job is honest projections for every player, established or not) - applied
    -- downstream by the optimizer instead.
    --
    -- Fixed 2026-08-21 (code review, caught live): this used to be minutes alone
    -- (r.minutes >= optimizer_reliable_minutes), which drifted from trust_weight's fuller
    -- bar once the starts and career_minutes legs were added - a player could clear
    -- minutes but fail starts/career_minutes (Isidor-style rotation risk) and still be
    -- treated as a safe "established" candidate by the optimizer's filter, even though
    -- trust_weight itself already knew better.
    r.trust_weight >= 1.0 AS is_established,
    r.recency_signal,
    r.is_penalty_taker,
    r.bonus_per_90,
    r.has_strong_bonus_record,
    r.meets_defensive_contribution_threshold,
    r.is_set_piece_taker,
    r.has_strong_underlying_threat,
    r.team_strength,
    r.league_avg_strength,
    r.reliability_multiplier,
    r.play_probability,
    r.trust_weight,
    {% for offset in offsets %}
        {% set col = "next_gw" if offset == 0 else "next_gw_plus_" ~ offset %}
        (ng.gameweek + {{ offset }}) AS {{ col }}_number,
        -- Play-probability- AND trust_weight-discounted - the honest expected value, and
        -- what every consumer should read by default (the optimizer's own selection, the
        -- squad-builder pool cards, Metabase). NOT what compute_my_squad_effective_points.py's
        -- substitution engine reads, though - see {{ col }}_points_if_fit below.
        --
        -- trust_weight factor added 2026-08-21, caught live: shrinkage only ever discounted
        -- the *rate* (recency_signal blends toward the position baseline), never the actual
        -- likelihood of getting minutes at all - so an unproven player still landed near the
        -- position AVERAGE once shrunk, which is far too generous for someone with almost no
        -- evidence they can hold down minutes. Confirmed: Mheuka (Chelsea) - 1 total point
        -- from 1 minute, in each of his only two seasons on record - was still projecting a
        -- normal-looking forward score. trust_weight is reused here as a second, separate
        -- discount (distinct from its role blending the rate above): an unproven player is
        -- uncertain on *two* axes - how trustworthy their own rate is, AND how much game
        -- time they'll actually get - and multiplying by the same underlying confidence
        -- signal for both is a reasonable way to reflect that compounded uncertainty rather
        -- than only ever softening the rate while still assuming a normal squad role.
        ROUND(
            {{ damp_projection(
                "r.recency_signal * r.reliability_multiplier * r.play_probability * r.trust_weight"
                ~ " * COALESCE(gw" ~ offset ~ ".fixture_multiplier_sum, 0)"
            ) }},
            2
        ) AS {{ col }}_points,
        -- _if_fit still applies trust_weight (a squad-role question, relevant regardless of
        -- fitness-day status) - only play_probability (the fitness-specific discount
        -- substitution.py's own scenario branching needs to apply itself) is left out here.
        ROUND(
            {{ damp_projection(
                "r.recency_signal * r.reliability_multiplier * r.trust_weight"
                ~ " * COALESCE(gw" ~ offset ~ ".fixture_multiplier_sum, 0)"
            ) }},
            2
        ) AS {{ col }}_points_if_fit,
    {% endfor %}
    -- Sum of the DAMPED per-gameweek values above, not the raw rate times the combined
    -- fixture multiplier: damping each gameweek and then adding is not the same as damping
    -- the combined total (one threshold crossing, not three), and every consumer that adds
    -- the per-gameweek columns up must get the same number as this one.
    ROUND(
        {% for offset in offsets %}
            {{ damp_projection(
                "r.recency_signal * r.reliability_multiplier * r.play_probability * r.trust_weight"
                ~ " * COALESCE(gw" ~ offset ~ ".fixture_multiplier_sum, 0)"
            ) }}{{ " + " if not loop.last }}
        {% endfor %},
        2
    ) AS next_{{ n_gws }}_gws_total_points
FROM with_reliability AS r
CROSS JOIN next_gameweek AS ng
{% for offset in offsets %}
    LEFT JOIN team_gw_multiplier AS gw{{ offset }}
        ON r.team_id = gw{{ offset }}.team_id AND gw{{ offset }}.gameweek = ng.gameweek + {{ offset }}
{% endfor %}
