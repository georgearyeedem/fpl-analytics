{{ config(materialized='view') }}

-- Whichever draft squad currently has is_active = true in public.draft_squads (managed via
-- the squad-builder UI, scripts/squad_builder/). Replaces seeds/my_squad.csv (Phase 11,
-- 2026-08-20) as the single source of "your real squad" - rpt__my_squad_projected and
-- compute_my_squad_effective_points.py both key off "whichever squad is active" rather than
-- a specific squad_id, so switching which draft is active doesn't require touching either.
-- A partial unique index on draft_squads.is_active guarantees at most one row qualifies here.

SELECT
    dsp.player_id,
    dsp.is_starting,
    dsp.is_captain,
    dsp.is_vice_captain,
    dsp.bench_order
FROM {{ source('app_state', 'draft_squad_players') }} AS dsp
INNER JOIN {{ source('app_state', 'draft_squads') }} AS ds
    ON dsp.squad_id = ds.id
WHERE ds.is_active = true
