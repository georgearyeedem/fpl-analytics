-- One row per team_id (its latest snapshot) - not just one row overall. Two team IDs can be
-- ingested (FPL_TEAM_ID, optional AI_TEAM_ID - see ingest_team.py), so "latest" must be scoped
-- per team, not global (a global LIMIT 1 would silently drop whichever team wasn't fetched
-- most recently).
SELECT DISTINCT ON (team_id)
    (payload ->> 'id')::INT AS team_id,
    payload ->> 'name' AS team_name,
    (payload ->> 'summary_overall_points')::INT AS overall_points,
    (payload ->> 'summary_overall_rank')::BIGINT AS overall_rank,
    (payload ->> 'summary_event_points')::INT AS current_gameweek_points,
    (payload ->> 'summary_event_rank')::BIGINT AS current_gameweek_rank,
    (payload ->> 'current_event')::INT AS current_event,
    (payload ->> 'last_deadline_bank')::INT AS last_deadline_bank,
    (payload ->> 'last_deadline_value')::INT AS last_deadline_value,
    (payload ->> 'last_deadline_total_transfers')::INT AS last_deadline_total_transfers,
    (payload ->> 'started_event')::INT AS started_event
FROM {{ source('bronze', 'entry') }}
ORDER BY team_id, fetched_at DESC
