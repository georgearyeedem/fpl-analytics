"""Tables for draft squads (public.draft_squads and related), created by bootstrap_db.py."""

DDL = """
CREATE TABLE IF NOT EXISTS public.draft_squads (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- At most one active squad at a time, enforced by the database, not just the API's
-- activate-endpoint logic - a partial unique index over rows where is_active is true.
CREATE UNIQUE INDEX IF NOT EXISTS draft_squads_one_active
    ON public.draft_squads (is_active)
    WHERE is_active;

-- Which chip (if any) this squad plans to play - a planner toggle, not a real chip-usage
-- tracker (this app has no gameweek-by-gameweek transfer history, so it can't enforce FPL's
-- real "once per season" chip rules). NULL = no chip planned. wildcard/free_hit are
-- label-only here (both are about unlimited transfers, which this app doesn't model);
-- bench_boost/triple_captain do change the "Projected" summary in the UI.
ALTER TABLE public.draft_squads ADD COLUMN IF NOT EXISTS active_chip TEXT
    CHECK (active_chip IN ('wildcard', 'free_hit', 'bench_boost', 'triple_captain'));

CREATE TABLE IF NOT EXISTS public.draft_squad_players (
    squad_id INTEGER NOT NULL REFERENCES public.draft_squads(id) ON DELETE CASCADE,
    player_id INTEGER NOT NULL,
    is_starting BOOLEAN NOT NULL DEFAULT false,
    is_captain BOOLEAN NOT NULL DEFAULT false,
    is_vice_captain BOOLEAN NOT NULL DEFAULT false,
    bench_order INTEGER,
    PRIMARY KEY (squad_id, player_id)
);

-- What this player cost when added to this squad (in £m, same units as
-- rpt__player_projected_points.price) - the budget check compares against THIS, not today's
-- live price, so a price rise on a player you already hold doesn't read as "over budget"
-- (real FPL: your bank only moves on actual transfers). Stamped in api.py at insert time
-- (PUT /api/squads/{id}, create_squad's seed_from_real): the live price if this is a newly-added player_id, or the prior
-- purchase_price carried forward if it was already in the squad.
ALTER TABLE public.draft_squad_players ADD COLUMN IF NOT EXISTS purchase_price NUMERIC;

-- Which gameweek the currently planned chip applies to (added 2026-08-24 as
-- free_hit_gameweek - Free Hit should organically revert the squad once that gameweek is
-- over, same as real FPL; it covers every chip, each played for one specific gameweek,
-- not an indefinite state - a chip label that never cleared after its gameweek would keep
-- suppressing hit costs, or showing e.g. "Bench Boost active", for every later transfer
-- indefinitely). NULL unless active_chip is set. Compared against silver.slvr__events'
-- is_next gameweek on every squad read - once active_chip_gameweek is no longer that
-- upcoming gameweek, its deadline has passed and the plan is over.
ALTER TABLE public.draft_squads DROP COLUMN IF EXISTS free_hit_gameweek;
ALTER TABLE public.draft_squads ADD COLUMN IF NOT EXISTS active_chip_gameweek INTEGER;

-- The squad as it stood the moment Free Hit was turned on - what it reverts back to, either
-- when the plan is manually cancelled (chip toggled off again) or organically once
-- active_chip_gameweek has passed. Same shape as draft_squad_players; one full snapshot per
-- squad_id, overwritten each time Free Hit is (re)activated. Free Hit only - the other three
-- chips don't touch squad membership, just their own active_chip_gameweek label.
CREATE TABLE IF NOT EXISTS public.draft_squad_free_hit_snapshot (
    squad_id INTEGER NOT NULL REFERENCES public.draft_squads(id) ON DELETE CASCADE,
    player_id INTEGER NOT NULL,
    is_starting BOOLEAN NOT NULL DEFAULT false,
    is_captain BOOLEAN NOT NULL DEFAULT false,
    is_vice_captain BOOLEAN NOT NULL DEFAULT false,
    bench_order INTEGER,
    PRIMARY KEY (squad_id, player_id)
);

-- Same purchase_price column as draft_squad_players: without this, a Free Hit
-- round-trip (activate, then revert - either manually cancelled or organic once its
-- gameweek passes) restored every player with purchase_price NULL, silently losing the
-- cost basis this squad had before Free Hit was ever turned on - and worse, a NULL
-- purchase_price then crashed validate_players' budget_price() on the next save (it
-- assumed a player_id present in the purchase-price map always has a non-null value).
ALTER TABLE public.draft_squad_free_hit_snapshot ADD COLUMN IF NOT EXISTS purchase_price NUMERIC;
"""
