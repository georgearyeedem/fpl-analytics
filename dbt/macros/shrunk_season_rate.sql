{#
    The non-form part of a player's rate (added 2026-09-23): this season's xG-adjusted
    points per appearance (player_form.xg_adjusted_ppg), shrunk toward `prior` as though
    the player had also played optimizer_season_prior_games games at that prior rate.

    `prior` is the caller's own fallback chain - past seasons first. With no appearances
    yet it returns the prior unchanged; as appearances build, this season takes over.

    Why shrink at all: five games of this season, even xG-adjusted, is thin. Back-tested
    2026-09-23 over GW3-5 against the next week's points: shrinking toward past seasons with
    3 prior games gave mean absolute error 2.56, against 2.63 unshrunk, 2.66 for past seasons
    alone and 2.77 for FPL's form. Stronger shrinkage (5, 8 prior games) was worse again, so
    3 is where the evidence pointed, not a round number.

    Expects `pf` (player_form) to be in scope.
#}
{% macro shrunk_season_rate(prior) %}
    (
        (
            pf.apps * COALESCE(pf.xg_adjusted_ppg, ({{ prior }}))
            + {{ var('optimizer_season_prior_games') }} * ({{ prior }})
        ) / (pf.apps + {{ var('optimizer_season_prior_games') }})
    )
{% endmacro %}
