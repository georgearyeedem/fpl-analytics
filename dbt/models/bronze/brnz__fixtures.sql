WITH latest_snapshot AS (
    SELECT payload
    FROM {{ source('bronze', 'fixtures') }}
    ORDER BY fetched_at DESC
    LIMIT 1
),

fixtures AS (
    SELECT JSONB_ARRAY_ELEMENTS(payload) AS fixture
    FROM latest_snapshot
)

SELECT
    (fixture ->> 'id')::INT AS fixture_id,
    (fixture ->> 'event')::INT AS event_id,
    (fixture ->> 'team_h')::INT AS team_h_id,
    (fixture ->> 'team_a')::INT AS team_a_id,
    (fixture ->> 'team_h_score')::INT AS team_h_score,
    (fixture ->> 'team_a_score')::INT AS team_a_score,
    (fixture ->> 'team_h_difficulty')::INT AS team_h_difficulty,
    (fixture ->> 'team_a_difficulty')::INT AS team_a_difficulty,
    (fixture ->> 'kickoff_time')::TIMESTAMPTZ AS kickoff_time,
    (fixture ->> 'finished')::BOOLEAN AS finished,
    (fixture ->> 'started')::BOOLEAN AS started,
    (fixture ->> 'minutes')::INT AS minutes
FROM fixtures
