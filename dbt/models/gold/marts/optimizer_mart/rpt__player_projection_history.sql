{{
    config(
        materialized='incremental',
        incremental_strategy='delete+insert',
        unique_key=['player_id', 'next_gw_number', 'captured_on'],
        on_schema_change='append_new_columns',
    )
}}

-- Every player's projection, captured each time the pipeline runs (added 2026-09-23). The
-- foundation for improving the model week by week: without it, only the real squad's and
-- the optimizer's 15 players had their predictions saved, so the GW1-5 back-test had to be
-- rebuilt from raw match data, and a settings change (the top-end damping, the new rate)
-- couldn't be re-tested against what the model actually said at the time.
--
-- One row per player per day per upcoming gameweek. Re-running on the same day replaces
-- that day's rows (delete+insert on the key), so a manual re-run can't double-count.
--
-- A gameweek's rows are all captured BEFORE its deadline by construction: next_gw_number
-- only equals N while gameweek N is still upcoming. So "the prediction for GW N" is the row
-- with next_gw_number = N and the latest captured_on - no deadline logic needed.
--
-- model_config records the settings in force (the tunable vars that shape a projection),
-- and knowledge_overrides any user-supplied facts applied to that player
-- (seeds/player_knowledge_overrides.csv). Together they let a later back-test attribute an
-- accuracy change to the setting or override that caused it, rather than to the week.
-- Deliberately a JSON text column rather than one column per var: settings come and go, and
-- the history should keep the old ones readable without schema churn.

WITH overrides AS (
    SELECT
        player_id,
        STRING_AGG(field || '=' || value, ', ' ORDER BY field) AS knowledge_overrides
    FROM {{ ref('player_knowledge_overrides') }}
    WHERE expires_on IS NULL OR expires_on >= CURRENT_DATE
    GROUP BY player_id
)

SELECT
    (NOW() AT TIME ZONE 'UTC')::DATE AS captured_on,
    NOW() AS captured_at,
    pp.player_id,
    pp.web_name,
    pp.team_id,
    pp.team_name,
    pp.position_short,
    pp.price,
    pp.status,
    pp.play_probability,
    pp.trust_weight,
    pp.recency_signal,
    pp.reliability_multiplier,
    pp.is_penalty_taker,
    pp.is_set_piece_taker,
    pp.next_gw_number,
    pp.next_gw_points,
    pp.next_gw_plus_1_number,
    pp.next_gw_plus_1_points,
    pp.next_gw_plus_2_number,
    pp.next_gw_plus_2_points,
    pp.next_3_gws_total_points,
    o.knowledge_overrides,
    '{{ tojson({
        "optimizer_form_max_weight": var("optimizer_form_max_weight"),
        "optimizer_form_trust_gameweeks": var("optimizer_form_trust_gameweeks"),
        "optimizer_season_prior_games": var("optimizer_season_prior_games"),
        "optimizer_projection_damp_threshold": var("optimizer_projection_damp_threshold"),
        "optimizer_projection_damp_factor": var("optimizer_projection_damp_factor"),
        "optimizer_clean_sheet_weight": var("optimizer_clean_sheet_weight"),
        "optimizer_clean_sheet_prior_matches": var("optimizer_clean_sheet_prior_matches"),
        "optimizer_xgi_per_90_threshold": var("optimizer_xgi_per_90_threshold"),
        "optimizer_recent_starts_gameweeks": var("optimizer_recent_starts_gameweeks"),
        "optimizer_non_top_priced_trust_cap": var("optimizer_non_top_priced_trust_cap"),
        "optimizer_reliable_minutes": var("optimizer_reliable_minutes"),
        "optimizer_reliable_starts": var("optimizer_reliable_starts"),
        "optimizer_reliable_career_minutes": var("optimizer_reliable_career_minutes"),
    }, sort_keys=True) }}' AS model_config
FROM {{ ref('rpt__player_projected_points') }} AS pp
LEFT JOIN overrides AS o ON o.player_id = pp.player_id
