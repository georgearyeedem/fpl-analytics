{% snapshot my_squad_projected_snapshot %}

{{
    config(
        target_schema='gold_marts',
        unique_key='player_id',
        strategy='check',
        check_cols=[
            'next_gw_number', 'next_gw_points', 'effective_next_gw_points',
            'is_starting', 'is_captain', 'is_vice_captain'
        ],
        tags=['daily'],
    )
}}

-- Historizes rpt__my_squad_projected's player-level GW-specific prediction, added
-- 2026-08-19 - built 2 days ahead of GW1 (2026-08-21) specifically so it exists. Without
-- this, rpt__my_squad_projected always shows the *live* "next gameweek" prediction
-- (recomputed fresh every dbt run) with no permanent record - the moment GW1 is played,
-- "next_gw_number" silently becomes 2, and GW1's prediction would be gone before it could
-- ever be compared against GW1's real result. Mirrors how
-- gold_marts.rpt__optimizer_squad_pick already solves the identical problem for the
-- optimizer's own picks (a Python-written, gameweek-keyed table) - this is the equivalent
-- for your actual squad (the active draft squad), using dbt's native snapshot feature instead
-- since there's no Python script already writing this one.
--
-- check_cols on next_gw_number is deliberate, not incidental: that value changes every
-- single week purely because "next gameweek" advances, so it alone guarantees a new
-- snapshot row gets created each week even if nothing else about a player's projection
-- changed - exactly the weekly cadence this needs.
--
-- Run as its own step, NOT inside the main `dbt build` (changed 2026-09-16): both
-- run_pipeline.ps1 and the Airflow DAG `--exclude` it from the main build and run
-- `dbt build --select my_squad_projected_snapshot` after
-- compute_my_squad_effective_points.py. rpt__my_squad_projected INNER JOINs the table that
-- script rewrites, and dbt can't see that dependency - inside the main build this captured
-- the previous run's effective points under the new next_gw_number (after a 9-day pipeline
-- gap it recorded GW4's numbers as GW5's prediction). Still tagged 'daily' below
-- (dbt_project.yml's project-wide +tags: ["daily"] only applies under models:, not
-- snapshots:) so it stays discoverable by that selector.

    SELECT
        player_id,
        web_name,
        team_name,
        position_short,
        price,
        is_starting,
        is_captain,
        is_vice_captain,
        next_gw_number,
        next_gw_points,
        effective_next_gw_points
    FROM {{ ref('rpt__my_squad_projected') }}

{% endsnapshot %}
