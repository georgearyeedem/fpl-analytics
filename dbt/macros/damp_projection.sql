{#
    Shrinks the part of a projection above optimizer_projection_damp_threshold by
    optimizer_projection_damp_factor. Added 2026-09-22 after the GW1-5 review: measured
    against the real squad's own historized predictions (my_squad_projected_snapshot vs
    actuals, 55 player-gameweeks), projections came in at 97% of predicted in the 3-6 band
    but only 82% at 6-10 and 73% at 10+ - the error is concentrated in the big numbers, not
    spread evenly. The optimizer is most exposed to it, because it picks the highest
    projections: its own picked XIs returned 68% of predicted over GW1-5 (270 vs 397),
    against 90% for the real squad.

    Why a threshold plus a factor, rather than one flat multiplier: a flat multiplier would
    pull the mid-range down too, and the mid-range is already accurate. Both observed bands
    fit the same line - 6.9 predicted -> 5.7 actual and 17.0 -> 12.4 both imply a threshold
    near 3 with roughly two-thirds of the excess kept.

    This is a monotonic transform, so it barely reorders players. What it changes is the
    SIZE of the gaps - which is what the optimizer weighs against price, and what a -4
    transfer hit is judged against.

    What this does NOT fix: the optimizer's own picks stay over-predicted even under heavy
    damping (back-tested on GW1-5 picked XIs: 68% of predicted undamped, 79% at factor 0.75,
    still only 87% at 0.60, where the real squad would already be over-corrected to 110%).
    That residual is selection bias - picking the maximum of 500-odd noisy estimates favours
    whichever players are most overestimated this week, and no per-player curve can undo it.
    Fixing it needs selection-side work (penalise uncertainty when choosing, not after), so
    it is deliberately left alone here rather than papered over with a smaller factor that
    would wreck the real squad's calibration.
#}
{% macro damp_projection(expr) %}
    CASE
        WHEN ({{ expr }}) > {{ var('optimizer_projection_damp_threshold') }}
            THEN {{ var('optimizer_projection_damp_threshold') }}
                + (({{ expr }}) - {{ var('optimizer_projection_damp_threshold') }})
                * {{ var('optimizer_projection_damp_factor') }}
        ELSE ({{ expr }})
    END
{% endmacro %}
