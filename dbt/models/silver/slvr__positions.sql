SELECT
    element_type_id,
    position_name,
    position_short,
    squad_min_play,
    squad_max_play,
    squad_select
FROM {{ ref('brnz__positions') }}
