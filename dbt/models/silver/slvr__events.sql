SELECT
    event_id AS gameweek,
    event_name,
    deadline_time,
    average_entry_score,
    highest_score,
    finished,
    is_previous,
    is_current,
    is_next,
    most_selected_player_id,
    most_transferred_in_player_id,
    most_captained_player_id,
    most_vice_captained_player_id,
    transfers_made
FROM {{ ref('brnz__events') }}
