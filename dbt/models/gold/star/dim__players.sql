SELECT
    p.player_id,
    p.web_name,
    p.first_name,
    p.second_name,
    p.team_id,
    t.team_name,
    t.short_name AS team_short_name,
    pos.position_name,
    pos.position_short,
    p.price,
    p.status,
    CASE p.status
        WHEN 'a' THEN 'Available'
        WHEN 'i' THEN 'Injured'
        WHEN 'd' THEN 'Doubtful'
        WHEN 's' THEN 'Suspended'
        WHEN 'n' THEN 'Not available'
    END AS status_label,
    p.news,
    p.total_points,
    p.event_points,
    p.points_per_game,
    p.form,
    p.selected_by_percent,
    p.minutes,
    -- Same stale-until-GW1 carryover as minutes/total_points (see comment below) - used
    -- alongside minutes by rpt__player_projected_points' shrinkage estimator as a second,
    -- independent reliability signal: a player can clear the minutes threshold on a handful
    -- of starts plus a lot of late-sub cameos, which "how many minutes" alone can't
    -- distinguish from a genuinely nailed-on starter (confirmed live 2026-08-21 - Isidor
    -- cleared optimizer_reliable_minutes on 11 starts while Sunderland's actual first-choice
    -- striker, Brobbey, had 22).
    p.starts,
    p.goals_scored,
    p.assists,
    p.clean_sheets,
    p.goals_conceded,
    p.own_goals,
    p.penalties_saved,
    p.penalties_missed,
    p.yellow_cards,
    p.red_cards,
    p.saves,
    p.bonus,
    p.bps,
    p.ict_index,
    p.influence,
    p.creativity,
    p.threat,
    p.expected_goals,
    p.expected_assists,
    p.expected_goal_involvements,
    p.expected_goals_conceded,
    p.chance_of_playing_next_round,
    p.chance_of_playing_this_round,
    p.in_dreamteam,
    p.clearances_blocks_interceptions,
    -- Same stale-until-GW1 carryover as total_points (confirmed 2026-08-17: e.g. "Anderson"
    -- shows minutes=3332, defensive_contribution=515 pre-season, while event_points/form are
    -- correctly 0) — not a per-match threshold flag, and not reset for the new season yet.
    p.defensive_contribution,
    p.defensive_contribution_per_90,
    -- 1 = primary penalty taker for their club; null = not on penalty duty. This is live,
    -- current-season squad-role info (not a stale season-cumulative stat like the fields
    -- above) — reflects the club's *current* penalty-taking hierarchy, updated whenever it
    -- changes, so no pre-GW1 caveat needed here.
    p.penalties_order,
    -- Corner/indirect-freekick and direct-freekick taking order, same shape as
    -- penalties_order (1 = primary taker, null = not on that duty). Not currently used as a
    -- reliability_multiplier leg in rpt__player_projected_points - see that model's own
    -- comment for the planned addition.
    p.corners_and_indirect_freekicks_order,
    p.direct_freekicks_order,
    p.team_join_date,
    -- True if this player joined their *current* club on/after player_transfer_window_start_date
    -- - a real, data-backed signal (added 2026-08-19) that last-season stats like
    -- points_per_game/form may have been earned at a *different* club, not the one they're now
    -- projected against. A fixed date, not a rolling "within N days of today" window (see
    -- dbt_project.yml comment for why: a rolling window silently stops flagging a summer
    -- transfer once enough days pass, even though the player's last-season stats still reflect
    -- their old club for as long as this season's data hasn't accumulated). Confirmed with real
    -- data: Mbeumo's team_join_date is 2025-07-21, so his prior-season points/minutes reflect
    -- Brentford, not Man Utd. Deliberately not adjusting any number - we have no way to know
    -- whether a transfer makes a player better or worse - just an honest caveat flag (see
    -- rpt__player_projected_points).
    (p.team_join_date >= '{{ var("player_transfer_window_start_date") }}'::DATE)
        AS recently_joined_club,
    -- points per million: the standard FPL "value" metric, guarded against price=0.
    -- NOT meaningful before GW1: the API doesn't reset total_points for the new season until
    -- GW1 kicks off, so pre-season this is carrying over last season's final total (confirmed
    -- 2026-08-17: total_points / points_per_game ~= last season's game count for sampled
    -- players) rather than 0. event_points/form are correctly 0 pre-season; total_points isn't.
    -- Once GW1 data lands this will self-correct with no model change needed.
    CASE WHEN p.price > 0 THEN ROUND(p.total_points / p.price, 2) END AS points_per_million
FROM {{ ref('slvr__players') }} AS p
LEFT JOIN {{ ref('slvr__teams') }} AS t ON p.team_id = t.team_id
LEFT JOIN {{ ref('slvr__positions') }} AS pos ON p.element_type_id = pos.element_type_id
