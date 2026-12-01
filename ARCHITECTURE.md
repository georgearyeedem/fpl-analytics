# FPL Analytics — Architecture

> **Audience:** anyone curious how the pieces fit together.
> **Scope:** what each component is, why it's here, and how data moves through the system —
> from the FPL API to a dbt-modeled star schema, plus an optional CDC/streaming exercise.
> For day-to-day commands, see `README.md`.

---

## 0. The one-paragraph mental model

A Python script polls the public FPL REST API and lands the raw JSON responses directly into a
Postgres **`bronze`** schema (Postgres is a real database — `fpl-postgres`, **DB**), one
append-only timestamped snapshot per run — landing straight into `bronze` rather than a
separate "raw" schema is deliberate: CDC pipelines commonly land data directly into `bronze`,
with no separate raw staging schema in between — this project follows that convention rather
than inventing an extra stage. dbt then shapes that landed data through the rest of a
**medallion architecture**: further `bronze`-layer models (typed, deduplicated "latest
snapshot" views, living in the *same* `bronze` schema as the landing tables but prefixed
`brnz__` so the names don't collide) → `silver` (cleaned, conformed) → `gold`, split into two
schemas: `gold_star` (`dim__*`/`fct__*` models) and `gold_marts` (purpose-built `rpt__*`
reports on top of the star schema) — which is what you'd actually query for analysis.
Everything above runs with a single `docker compose up -d`.

Two optional profiles sit on top of the everyday stack. **`airflow`** schedules and runs it
(`fpl_pipeline` DAG: ingest → dbt build → compute my squad's effective points → snapshot my
squad's projection → squad
optimizer) — Airflow itself is a workflow tool, not a database, but it keeps its own separate
metadata database (`fpl-airflow-postgres`, **DB**) for DAG/task history. A second, unrelated
profile, **`cdc`**, adds a small Kafka + Debezium pipeline that streams row-level changes out of
the source Postgres into a second, independent Postgres (`fpl-postgres-sink`, **DB**) — a
hobby-scale rehearsal of a real CDC pipeline (Postgres/Oracle → Kafka → data warehouse). Both are
off by default; plain `docker compose up -d` starts the source Postgres and the squad builder.

**Dashboards are dbt Charts boards** (`dbt/charts/*.yml`) — YAML + SQL versioned next to the
dbt models they query via `ref()`, served by the `dct` CLI only while you're looking (`dct serve`)
or rendered to static HTML/PDF/PNG. No container, no always-on process. They replaced Metabase
on 2026-09-16; the **`bi`** profile, its Metabase service and the
`metabase-data` volume (an embedded H2 database, **DB**) are kept but no longer started.

**ELT vs. ETL — both patterns exist in this project, in different places:**
- **ELT** (ingestion → medallion): raw JSON is *loaded* into `bronze` first; dbt *transforms*
  it afterward, in place, inside the same database. Transform happens after load.
- **ETL** (squad optimizer / substitution engine, `scripts/optimizer/`): player projections are
  *extracted* from `gold_marts`, *transformed* outside the database (Python — a MILP solver /
  the auto-substitution engine), then the result is *loaded* back as a new table. Transform
  happens before load.

```
                    ┌──────────────── everyday stack (docker compose up -d) ── [ELT] ───────────┐
                    │                                                                             │
  FPL REST API ──►  │  scripts/ingestion/ingest.py ──► Postgres [DB] (fpl-postgres), bronze       │
  (bootstrap-static, │  (Python, polls on demand,       bronze.bootstrap_static  (landed JSONB)   │
   fixtures,         │   append-only snapshots)         bronze.fixtures          (landed JSONB)   │
   element-summary)  │                                  bronze.element_summary   (landed JSONB)   │
                    │                                            │                                │
                    │                                            ▼  dbt: brnz__* (dedup/type)     │
                    │                        bronze.brnz__*  ──►  silver.*  ──►  gold_star.*      │
                    │                                     (still fpl-postgres [DB] throughout)    │
                    │                                                                 │           │
                    │                                                                 ▼           │
                    │                                                          gold_marts.rpt__*  │
                    │                                                                 │           │
                    │                                                                 ▼           │
                    │                                        dbt Charts boards (dbt/charts/)      │
                    │                                        dct serve :8765 — not a container    │
                    │                                                                             │
                    └─────────────────────────────────────────────────────────────────────────────┘

           ┌── optional airflow profile: schedules the everyday stack ─────────────────────────┐
           │  fpl_pipeline DAG, daily 05:30, webserver localhost:8081 — all tasks read/write    │
           │  the single fpl-postgres [DB] above:                                               │
           │                                                                                     │
           │  ingest_public_data + ingest_my_team ──► dbt_build ──► compute_my_squad_          │
           │       [ELT]                                 [ELT]      effective_points ──► snapshot_my_squad ──► optimize_squad │
           │                                                             [ETL]                              [ETL]   │
           │                                                    (extract gold_marts → transform  │
           │                                                     via solver → load result back)  │
           │  dbt_build excludes my_squad_projected_snapshot; snapshot_my_squad runs it after   │
           │  compute_my_squad_effective_points, whose output table it reads.                   │
           └─────────────────────────────────────────────────────────────────────────────────────┘

                    ┌────────── optional cdc profile (docker compose --profile cdc up -d) ─────┐
                    │                                                                          │
  Postgres source ──┼─► Debezium source connector ─► Kafka topics ─► JDBC sink connector ─►    │
  [DB] (fpl-postgres,│   (fpl-kafka-connect)          (fpl-kafka)      (fpl-kafka-connect)       │
   bronze.* via WAL)│                                                         │                │
                    │                                                         ▼                │
                    │                                    Postgres sink [DB] (fpl-postgres-sink) │
                    └──────────────────────────────────────────────────────────────────────────┘
```

`[DB]` marks a real database. `[ELT]`/`[ETL]` mark which transform pattern a stage follows —
see the explainer above. `ARCHITECTURE.html` draws the same system as one map that plays six
routes step by step: the daily run, editing a draft squad, dashboards, the
CDC stream, a failed task and a CDC sink outage.

Not drawn above: `ingest_team.py` lands the tracked teams beside `ingest.py`.

---

## 1. Components and their role

Grouped by lane, same structure as the unified diagram above.

**Ingestion, medallion & reporting**

| Component | What it is | Role here |
|---|---|---|
| FPL public API | Unauthenticated REST API | Source of truth for players, teams, fixtures, gameweeks. Polled, not pushed — see §2. |
| `scripts/ingestion/ingest.py` | Python (`requests`, `psycopg2`) | Fetches `bootstrap-static`, `fixtures`, `element-summary/{id}`; lands each as a raw JSONB snapshot straight into `bronze`. |
| **Postgres — source (`fpl-postgres`)** `[DB]` | Relational database, Docker | Holds `bronze` (landing + dbt's `brnz__*` views) → `silver` → `gold_star`/`gold_marts` schemas. The system of record for this project. |
| dbt | SQL transformation tool — not a database | Builds `brnz__*` dedup views on top of the landed `bronze` tables, then `silver` and `gold_star`/`gold_marts` on top of those. |
| dbt Charts (`dct`) | Dashboard CLI, own virtualenv — not a container | Boards in `dbt/charts/` (YAML + SQL, `ref()` to the models) on `gold_star`/`gold_marts`. `dct serve` (`localhost:8765`) only while you're looking; `dct render` to static files. Replaced Metabase 2026-09-16. |
| Metabase (`fpl-metabase`) | BI tool, Docker (`bi` profile) — **retired, not started** | Kept (service, profile and `metabase-data` volume) but unused since 2026-09-16. Own settings in an embedded H2 database `[DB]` inside the container. `localhost:3001`. |

**Squad / prediction** `[ETL]`

| Component | What it is | Role here |
|---|---|---|
| `scripts/optimizer/compute_my_squad_effective_points.py` | Python | Extracts projections from `gold_marts`, runs the real FPL auto-substitution rule, writes the result back as a new table. Reads whichever draft squad is active (see squad-builder below). |
| `scripts/optimizer/optimize_squad.py` | Python, MILP (PuLP) | Picks the best 15-man squad/XI/captain under real constraints, writes its pick back to `gold_marts` keyed by gameweek. |
| Squad builder (`fpl-squad-builder`) | FastAPI + plain HTML/JS (Sortable.js), Docker (always on) | Drag-and-drop UI for editing draft squads — writes `public.draft_squads`/`draft_squad_players`, replacing `seeds/my_squad.csv` (Phase 11). Exactly one squad is "active" at a time; dbt's `int_active_squad` reads whichever one that is. `localhost:8090`. |

**Orchestration**

| Component | What it is | Role here |
|---|---|---|
| Airflow (`fpl-airflow`) | Workflow orchestrator, Docker (`airflow` profile) — not a database | Runs the `fpl_pipeline` DAG on a schedule (daily 05:30): ingest → dbt build → compute my squad's effective points → snapshot my squad's projection → squad optimizer. `localhost:8081`. |
| **Postgres — Airflow metadata (`fpl-airflow-postgres`)** `[DB]` | Relational database, Docker (`airflow` profile) | Airflow's own internal state (DAG runs, task history, connections) — completely separate from `fpl-postgres`. Holds none of this project's FPL data. |

Docker Compose profiles (`default`, `airflow`, `bi`, `cdc`) keep day-to-day work light —
`docker compose up -d` starts the source Postgres and the squad builder; each profile opts into
one optional stack (`bi` is retired — kept, not started). See §1.1 for the full container list.

**CDC (optional profile)**

| Component | What it is | Role here |
|---|---|---|
| Kafka (`fpl-kafka`) | Distributed log / broker, KRaft mode (no Zookeeper) — not a database | The streaming backbone the CDC exercise runs on. |
| Kafka Connect (`fpl-kafka-connect`) | Connector runtime — not a database | Hosts both the Debezium source connector and the JDBC sink connector as plugins. |
| Debezium Postgres connector | CDC **source** connector | Reads the source Postgres's write-ahead log via logical replication and emits one event per row change. |
| Confluent JDBC sink connector | Kafka Connect **sink** connector | Consumes those change events and writes them into the sink Postgres. |
| **Postgres — sink (`fpl-postgres-sink`)** `[DB]` | Second, independent relational database, Docker | Stands in for "some other system downstream" — a warehouse, another service, anything that isn't the source DB. |
| Kafbat UI (`fpl-kafbat-ui`) | Web UI, community fork of kafka-ui | Browse topics/messages/consumer-group lag and connector status without the CLI. `localhost:8080`. |
| kcat | CLI (run via Docker, not installed locally) | Ad hoc message reads/produces from a terminal — the scriptable alternative to the UI. See §4.7. |

`[DB]` marks every row that is an actual database — 4 of the 15 components above; the rest are
tools/services that read or write one.

### 1.1 Containers by profile

What's actually running, and which `docker compose --profile <name> up -d` turns it on:

| Container | DB? | Profile | Port | Role |
|---|---|---|---|---|
| `fpl-postgres` | `[DB]` | default (always on) | 5432 | Source of truth — `bronze`/`silver`/`gold_star`/`gold_marts`. |
| `fpl-airflow-postgres` | `[DB]` | `airflow` | 5434 | Airflow's own metadata DB, separate from `fpl-postgres`. |
| `fpl-airflow` | — | `airflow` | 8081 | Webserver + scheduler + triggerer (standalone mode), runs `fpl_pipeline`. |
| `fpl-metabase` | — | `bi` | 3001 | **Retired 2026-09-16, not started** — dashboards moved to dbt Charts (no container). Kept with its embedded H2 database `[DB]` volume. |
| `fpl-squad-builder` | — | default (always on) | 8090 | Drag-and-drop draft-squad UI (Phase 11). Writes `public.draft_squads`/`draft_squad_players`. |
| `fpl-postgres-sink` | `[DB]` | `cdc` | 5433 | CDC sink database. |
| `fpl-kafka` | — | `cdc` | 29092 | Broker, KRaft mode. |
| `fpl-kafka-connect` | — | `cdc` | 8083 | Debezium source connector + JDBC sink connector. |
| `fpl-kafbat-ui` | — | `cdc` | 8080 | Web console for Kafka topics/messages/connector status. |

`[DB]` marks a real database — 3 of the 9 containers above; the rest are tools/services. Profiles
are independent and combinable — e.g. `docker compose --profile airflow --profile cdc up -d`
runs both.

On a machine with 8GB of RAM, leaving optional-profile containers running "just in case" after a one-off task caused real instability — not just
slowness, but Docker Desktop engine crashes and mid-`dbt build` DNS failures once free RAM dropped
under ~1GB. `scripts/stop_optional_containers.ps1` stops every `cdc`/`airflow`/`bi` container in
one command, leaving only `fpl-postgres` + `fpl-squad-builder` (the always-on default set) —
meant to be run right after finishing with whichever optional stack was started, not just before a
reboot.

---

## 2. Why polling, not streaming, for the FPL API

Debezium and Kafka Connect solve **change data capture** — watching a database's transaction
log for row-level changes. They cannot watch a REST API; there is no log to read. So the
API-polling boundary is fixed at `scripts/ingestion/ingest.py`, and CDC only ever starts *after* that data
already lives in Postgres. This is also why the streaming exercise below points at Postgres, not
at the FPL API directly — that's the architecturally correct place for it, and it's the same
shape a real CDC pipeline takes: CDC watches *your own* database, not somebody else's API.

---

## 3. dbt & the medallion architecture

`bronze` is a schema with two kinds of tables in it, not one:

- **Landing tables** (`bronze.bootstrap_static`, `bronze.fixtures`, `bronze.element_summary`) —
  written directly by `ingest.py`, outside dbt entirely. Whole API responses as JSONB, one row
  per fetch, append-only. This is the raw material.
- **dbt bronze models** (`models/bronze/`, views, prefixed `brnz__` — e.g. `brnz__players.sql`)
  — read the landing tables and flatten/type them into one row per entity, deduplicated to the
  latest snapshot. The `brnz__` prefix exists specifically so these views can live in the same
  `bronze` schema as the landing tables without a name collision.

Above that:

- **silver** (`models/silver/`, views, schema `silver`, prefixed `slvr__` — e.g.
  `slvr__players.sql`) — cleaned, conformed versions of the bronze entities. Still one concept
  per model, no cross-entity joins yet.
- **gold** (`models/gold/`) — split into two dbt folders that land in two separate Postgres
  schemas (2026-08-19), matching a common dbt convention (confirmed against a reference
  project's layout, no business content copied) and making the split visible in the database
  itself, not just the dbt folder layout:
  - `gold/star/` (tables, schema `gold_star`) — every `dim__*`/`fct__*` model, full stop, even
    one only a single mart actually reads (e.g. `dim__my_team`, `fct__my_team_gameweek_picks` -
    moved here from `gold/marts/my_team_mart/` on 2026-08-19, since where a dim/fact lives
    shouldn't depend on how many marts happen to read it). One row per entity/event, no
    report-specific shaping.
  - `gold/marts/<mart_name>/` (views, schema `gold_marts`, `rpt__` prefix) — **only** `rpt__*`
    analysis outputs built on top of `gold_star`, one subdirectory per mart; no dims/facts live
    here. E.g. `optimizer_mart/rpt__player_projected_points`
    (feeds `scripts/optimizer/optimize_squad.py`'s MILP squad optimizer) and `optimizer_mart/rpt__my_squad_projected` (your actual squad vs. the
    optimizer's pick). This is what you'd actually query or build a dashboard against.

A custom `generate_schema_name` macro (`macros/generate_schema_name.sql`) makes these land as
clean `bronze`/`silver`/`gold` schemas in Postgres instead of dbt's default
`<target_schema>_bronze` naming.

**Why not call the landing tables something other than `bronze`, to avoid the two-things-one-
schema situation entirely?** Because that's the common convention: CDC lands directly into
`bronze`, and a further `brnz__`-prefixed dbt layer sits in the same schema doing exactly this
kind of latest-snapshot dedup. Introducing a separate "raw" schema would be inventing a stage
that doesn't exist in that convention.

---

## 4. The `cdc` profile — Postgres → Kafka → Postgres

### 4.1 Why it's a separate profile, not the default

Kafka + Kafka Connect + a second Postgres is real infrastructure — several extra containers and
a noticeably heavier `docker compose up`. None of it is needed to run dbt day to day, so it's
gated behind `docker compose --profile cdc up -d --build`. Plain `docker compose up -d` never
touches it.

### 4.2 Enabling logical replication

Debezium's Postgres connector needs `wal_level=logical` on the source database — Postgres
defaults to `replica`, which doesn't expose enough information for CDC. This is set via the
`command:` override on the `postgres` service in `docker-compose.yml`; harmless to leave in
place even when the `cdc` profile is never started.

### 4.3 The source connector (`kafka/connectors/postgres-source.json.tmpl`)

Watches `bronze.bootstrap_static`, `bronze.fixtures`, `bronze.element_summary` — the landing
tables only, not any future `brnz__*` dbt views — via the `pgoutput` logical decoding plugin
(Postgres's built-in one — no extra extension to install, unlike Oracle's LogMiner-based
approach). Two things worth calling out because they're not the "quick tutorial" defaults:

- **`column.include.list`** — an explicit allow-list of exactly which columns get streamed,
  rather than "whatever the table has today." This is the same technique used at scale for
  narrowing what leaves a source system — there, it's how sensitive columns get excluded before
  they ever reach a topic; here, on a 3-column landing table, it's mostly a discipline habit,
  but a real one: if you later add a column to a landing table that shouldn't stream, it's
  excluded by default instead of leaking in silently.
- **Message size** — `bronze.bootstrap_static` lands as one ~1.7MB JSON blob per snapshot, well
  over Kafka's 1MB default message cap. `KAFKA_MESSAGE_MAX_BYTES` (broker) and
  `CONNECT_PRODUCER_MAX_REQUEST_SIZE` / `CONNECT_CONSUMER_MAX_PARTITION_FETCH_BYTES` (Connect
  worker) are all raised to 10MB in `docker-compose.yml` to accommodate it.

### 4.4 The masking pattern (documented, not wired in)

A CDC pipeline handling real customer data typically hashes or masks identifying columns
before they leave the source system, since raw PII shouldn't sit in a Kafka topic that other
services can subscribe to — e.g. a Single Message Transform (SMT) that replaces a
login/email/ID column with a one-way hash, so the sensitive value never reaches a downstream
topic in plaintext. That's usually a custom SMT jar built in-house.

FPL data has no sensitive columns, so nothing here is masked — but the open-source equivalent,
if a column ever needed it, is Kafka Connect's built-in `MaskField` SMT (ships with Kafka
Connect core, no extra plugin):

```json
"transforms": "mask,unwrap,route",
"transforms.mask.type": "org.apache.kafka.connect.transforms.MaskField$Value",
"transforms.mask.fields": "some_sensitive_column",
"transforms.mask.replacement": "REDACTED"
```

Inserted before `unwrap` in the transform chain (see §4.5), so it operates on the raw
before/after row shape rather than the flattened one.

### 4.5 The sink connector (`kafka/connectors/postgres-sink.json.tmpl`)

Two details that aren't obvious from a plain "Kafka Connect JDBC sink" tutorial:

- **`ExtractNewRecordState` (the `unwrap` transform) is mandatory.** Debezium doesn't emit a
  flat row — it emits an envelope (`before`, `after`, `op`, `source`, `ts_ms`). Without unwrapping
  it first, the JDBC sink would try to create columns literally named `before`/`after`/etc.
  instead of the actual table columns.
- **`RegexRouter` (the `route` transform) strips the topic prefix** so `fpl.bronze.fixtures`
  becomes the sink table `sink_fixtures` instead of a table literally named with dots in it.

### 4.6 Running it

```powershell
docker compose --profile cdc up -d --build       # builds the Connect image, starts everything
python scripts\kafka\register_connectors.py      # registers both connectors via the Connect REST API
```

Check connector health:

```bash
curl http://localhost:8083/connectors/fpl-postgres-source/status
curl http://localhost:8083/connectors/fpl-postgres-sink/status
```

Then run `scripts/ingestion/ingest.py` as normal — new rows in `bronze.*` show up in
`fpl-postgres-sink` (port `5433`) within seconds, with no re-registration needed.

### 4.7 Reading the pipeline — Kafbat UI, kcat, and lag checks

Three ways to look inside the pipeline, roughly in order of how often you'd reach for them:

- **Kafbat UI** (`fpl-kafbat-ui`, part of the `cdc` profile) — a web console at
  `localhost:8080` for browsing topics, reading individual messages, checking consumer-group
  lag, and viewing connector status, all without touching a terminal. The maintained community
  fork of the now-source-available `kafka-ui` project. Start here.
- **kcat** (formerly `kafkacat`) — the CLI tool for ad hoc message reads when you want something
  scriptable or don't want to open a browser. Not installed locally; run it via Docker against
  the broker's host-mapped port (`29092`):

  ```bash
  # list topics and partitions
  docker run --rm -it edenhill/kcat:1.7.1 -b host.docker.internal:29092 -L

  # read the last 5 messages on a topic
  docker run --rm -it edenhill/kcat:1.7.1 -b host.docker.internal:29092 \
    -t fpl.bronze.fixtures -C -o -5 -e
  ```
- **`scripts/kafka/kafka_lag_check.ps1`** — a small script that reports topic head offset vs. the sink
  connector's committed offset (lag) per topic, so you can confirm the sink has caught up
  without opening the UI. Adapted from a common pattern for checking Debezium/Kafka Connect sink
  lag — that approach uses `kcat -L` with baseline-delta tracking across many partitions on a
  real cluster; this is the hobby-scale equivalent, shelling out to the `kafka-*` CLI tools
  already bundled in the `fpl-kafka` container instead of requiring a local kcat install.

  ```powershell
  .\scripts\kafka\kafka_lag_check.ps1
  ```

### 4.8 Resilience — sink outages and WAL retention (tested live, 2026-08-18)

Two failure modes worth understanding, since this pipeline is meant to survive a hobby machine
being unplugged, asleep, or half-restarted rather than a pristine always-on cluster.

**Sink (`fpl-postgres-sink`) goes down.** Tested live: stopped the sink container, ran a real
`ingest.py` against the source, then watched what happened. The **source side is unaffected** —
Debezium keeps reading the source's WAL via its replication slot and publishing to Kafka
regardless of whether the sink is reachable; Kafka just buffers the messages. The **sink
connector's task**, however, exhausts the JDBC sink connector's built-in retry (`max.retries`/
`retry.backoff.ms`, both left at their defaults) and goes `FAILED` with a connection exception.
Critically, **Kafka Connect does not self-heal this** — bringing the sink container back up
alone does *not* revive the task; it sits `FAILED` until something explicitly calls the
`/restart` REST endpoint. That something is `scripts/kafka/connector_healthcheck.py`: it checks
every registered connector's status and restarts (`includeTasks=true&onlyFailed=true`) anything
`FAILED`, and is a no-op both when Kafka Connect isn't reachable at all (the `cdc` profile being
off — the common case) and when everything's already healthy, so it's safe to run unconditionally
on a schedule rather than only reactively. Verified end-to-end: after running the script, the
sink task returned to `RUNNING` and fully caught up — row counts matched exactly between source
and sink on every table affected during the outage, confirming zero data loss (Kafka's own
buffering did the actual work; the script just tells the stalled consumer to try again).
It can be scheduled (for example every 10 minutes) — no
`WakeToRun`, unlike the daily ingestion/backup jobs, since it's not worth waking a sleeping
laptop for an optional profile's housekeeping.

**Source (`fpl-postgres`) goes down instead.** Postgres retains WAL for an inactive replication
slot rather than recycling it, so no data is lost while Debezium is disconnected — it resumes
exactly where it left off once the source comes back. The risk here is unbounded WAL growth if
the outage is long enough, so `max_slot_wal_keep_size=1GB` was added to the `postgres` service's
command args (`docker-compose.yml`, alongside the existing `wal_level=logical` etc.). Past that
cap, Postgres drops the slot's oldest retained WAL and the slot becomes invalid — the source
connector would need to be re-registered (a full re-snapshot) to recover. An acceptable tradeoff
at this hobby scale: bounded disk usage beats an unbounded one, and a re-snapshot is cheap here
(the landing tables aren't large).

---

## 5. How this differs from a live, at-scale CDC pipeline

Worth knowing what's simplified here, in case the comparison to a larger system comes up:

- **Source database**: Postgres logical replication (`pgoutput`) here vs. Oracle LogMiner
  elsewhere — different plugin, same Debezium concept (read the transaction log, don't query the
  table).
- **Serialization**: plain JSON with embedded schema here, vs. Avro + a schema registry once
  many independent producers and consumers share the same topics — Avro is more compact and
  enforces schema compatibility across all of them, but needs a registry service to run. Skipped
  here to keep the container count down.
- **Config management**: two static JSON files registered by a one-off script here, vs.
  Jinja2-templated connector configs deployed via Ansible once the same connector shape repeats
  across dozens of tables — not worth it for three tables.
- **Masking**: documented but unused here (§4.4) vs. a custom hashing SMT applied to real PII in
  systems that handle it.
- **Scale**: one broker, one partition per topic, no replication — fine for a laptop, not for
  durability guarantees under real failure conditions.

None of these gaps matter for learning the core mechanism — source connector reads a WAL, sink
connector writes a table, Kafka is the durable pipe in between. That mechanism is identical at
both scales.
