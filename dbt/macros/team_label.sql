{% macro team_label(team_id_column) -%}
    -- Maps a team_id column to a readable label ('real'/'optimizer') using the
    -- real_team_id/ai_team_id vars (dbt_project.yml, sourced from FPL_TEAM_ID/AI_TEAM_ID) -
    -- one place to define this so dim__my_team, fct__my_team_gameweek_picks,
    -- rpt__my_current_squad, and rpt__optimizer_predicted_vs_actual all agree on it.
    CASE
        WHEN {{ team_id_column }} = NULLIF('{{ var("real_team_id") }}', '')::INT THEN 'real'
        WHEN {{ team_id_column }} = NULLIF('{{ var("ai_team_id") }}', '')::INT THEN 'optimizer'
        ELSE 'unknown'
    END
{%- endmacro %}
