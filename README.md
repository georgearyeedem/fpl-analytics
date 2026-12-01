# FPL Analytics

A Fantasy Premier League data pipeline: pulls data into Postgres, models it with dbt, picks a
squad with a MILP optimizer, reports through dbt Charts dashboards, and (optionally)
orchestrates itself with Airflow and streams changes through Kafka via Debezium CDC.

If you're new to any of the technologies here, read **[Concepts, in plain English](#concepts-in-plain-english)**
below before diving into setup — it explains what dbt, Docker, Kafka, and Debezium each actually
do and why this project uses them. For a deeper architectural write-up (with diagrams), see
[`ARCHITECTURE.md`](ARCHITECTURE.md) / [`ARCHITECTURE.html`](ARCHITECTURE.html).

**What's not included.** Some optional enrichment sources (third-party player statistics) are not part
of this repository: their ingestion scripts and the dbt models built on them have been left out.
Everything here runs on the public FPL API alone.

## Concepts, in plain English

**Docker / Docker Compose** — Docker packages an application together with everything it needs
to run (its own tiny operating system slice) into a *container*, so it behaves identically on
any machine instead of depending on what's already installed locally. Docker Compose is a tool
for describing several containers that work together — here, a database, a message broker, etc.
— in one file (`docker-compose.yml`) and starting them all with one command.

**Postgres** — a relational (SQL) database. This project uses it as the one place all data lives:
raw landed JSON, transformed tables, everything.

**Schema** — inside one Postgres database, a *schema* is a named folder for tables. This project
uses one schema per stage of processing (`bronze`, `silver`, `gold_star`, `gold_marts`) so you
can tell at a glance how raw or how refined a table is, just from which schema it's in.

**dbt (data build tool)** — takes data that already exists in a database and transforms it using
plain SQL `SELECT` statements, which dbt turns into views/tables and runs in the right dependency
order. It doesn't fetch data from anywhere — that's a separate job (here, `scripts/ingestion/ingest.py`).
dbt's value is in the ceremony around the SQL: it tracks which models depend on which, lets you
add automated tests (`unique`, `not_null`, custom checks), and generates documentation.

**Medallion architecture** — a common way to organize dbt models into layers of increasing
refinement: **bronze** (data as landed, barely touched) → **silver** (cleaned, deduplicated,
consistent types) → **gold** (business-ready). It's a naming convention and a discipline, not a
dbt feature — nothing enforces it except consistency.

**Star schema** — a way of organizing the `gold_star` schema specifically: one central **fact
table** per event/measurement (here, `fct__player_gameweek_performance` — one row per player per
gameweek, with points/minutes/price) surrounded by **dimension tables** (`dim__players`,
`dim__teams` — descriptive attributes you'd filter or group by). Named for the shape of the
diagram: a fact table in the middle with dimension tables radiating out from it. `gold_marts`
sits on top of `gold_star` — purpose-built `rpt__*` report views, one schema you'd actually query
or put in a dashboard, kept separate from the star tables underneath.

**Kafka** — a message broker: a durable, ordered log that one program can write events to and
other programs can read from, independently and at their own pace. Producers don't need to know
who's consuming; consumers can join late and still read from the beginning if they want. Data is
organized into named **topics** (this project has one topic per source table).

**Kafka Connect** — a plugin runtime that sits next to Kafka and does the boring, repetitive part
of getting data in and out of it, so you don't hand-write that plumbing yourself. A **source
connector** plugin pulls data into Kafka; a **sink connector** plugin pushes data out of Kafka
into somewhere else. This project runs one of each, inside the single `fpl-kafka-connect`
container.

**CDC (Change Data Capture) / Debezium** — CDC means capturing every row-level change (insert/
update/delete) a database makes, as it happens, rather than periodically re-querying a table.
**Debezium** is the specific open-source Kafka Connect *source* connector this project uses to do
that: it reads Postgres's write-ahead log (the internal record every database already keeps for
crash recovery) and turns each change into a Kafka message. Debezium only works against a
database — it can't watch a REST API, which is why the FPL API is *polled* by a Python script
rather than captured by CDC (see `ARCHITECTURE.md` §2 for more).

**JDBC sink connector** — the Kafka Connect plugin on the other end of this project's pipeline:
reads messages off a Kafka topic and writes them into a target database (JDBC is Java's standard
database-connection interface, hence the name).

With those in hand, the one-sentence version of this whole project: *a Python script polls the
FPL API into Postgres, dbt reshapes that data through bronze → silver → gold_star → gold_marts,
and an optional
Kafka/Debezium pipeline demonstrates streaming those same changes to a second database in real
time.*

## Stack

| Component | Version | Notes |
|---|---|---|
| dbt-core | 1.12.0 | |
| dbt-postgres | 1.11.0 | |
| PostgreSQL | 16 | runs in Docker, data persisted in a named volume |
| Python | 3.12.5 | virtual environment in `.venv/` |
| Kafka | 3.8.0 (KRaft mode) | optional `cdc` profile only |
| Debezium | 2.7.3.Final | optional `cdc` profile only, via Kafka Connect |
| PuLP + CBC | latest | squad optimizer's MILP solver |
| Apache Airflow | 3.1.0 | optional `airflow` profile only |
| dbt Charts (`dct`) | 0.8.0 (beta) | dashboards; own virtualenv, outside the project `.venv` |
| Metabase | v0.51.10 | retired 2026-09-16 — `bi` profile kept, not started |

## Layout

```
fpl-analytics/
├── .venv/                    # Python virtual environment (gitignored)
├── scripts/
│   ├── config.py              # shared settings (env vars), single source of truth
│   ├── bootstrap_db.py        # creates the empty tables dbt reads but other scripts fill (run once)
│   ├── run_pipeline.ps1       # Windows wrapper: ingest -> dbt build -> optimizer (see below)
│   ├── ingestion/
│   │   ├── ingest.py           # pulls public FPL API data into the bronze.* schema in Postgres
│   │   └── ingest_team.py      # pulls your own team + optional AI_TEAM_ID rival into bronze.*
│   ├── optimizer/
│   │   ├── optimize_squad.py                    # MILP squad/XI/captain picker -> rpt__optimizer_squad_pick
│   │   ├── compute_my_squad_effective_points.py # your real squad's substitution-aware points -> rpt__my_squad_effective_points
│   │   └── substitution.py                       # the auto-substitution rule the script above models
│   └── kafka/
│       ├── register_connectors.py   # registers the CDC connectors with Kafka Connect
│       └── kafka_lag_check.ps1      # reports sink lag per Kafka topic
├── dbt/                       # the dbt project
│   ├── models/
│   │   ├── bronze/             # brnz__* dedup views over the landed bronze.* tables
│   │   ├── silver/             # cleaned, conformed
│   │   └── gold/
│   │       ├── star/            # dim__*.sql / fct__*.sql -> gold_star schema
│   │       └── marts/<mart>/    # rpt__*.sql reports -> gold_marts schema
│   ├── macros/, seeds/, snapshots/, analyses/, tests/
│   └── dbt_project.yml
├── airflow/                    # optional orchestration profile (see ARCHITECTURE.md's Airflow section)
│   ├── dags/fpl_pipeline_dag.py # ingest -> dbt build -> effective points -> optimizer, daily 05:30
│   └── Dockerfile               # Airflow image + this project's own deps, so tasks run in-container
├── kafka/                      # optional Kafka/Debezium CDC stack (see ARCHITECTURE.md §4)
│   ├── connect/                 # Kafka Connect worker image (Debezium + JDBC sink plugins)
│   └── connectors/               # source/sink connector config templates (*.json.tmpl)
├── docker-compose.yml         # Postgres (+ optional `cdc`/`airflow`/`bi` profile services)
├── profiles.yml                # dbt connection config (uses env vars)
├── requirements.txt            # deps for the scripts/ (also present in .venv/)
├── .env.example                 # credential/config template
└── README.md
```

## First-time setup

### 1. Create the Postgres data volume

The volume is declared `external` in `docker-compose.yml` so that the database survives
`docker compose down` and container recreation. Create it once:

```bash
docker volume create fpl-postgres-data
```

### 2. Start the database

```bash
docker compose up -d
```

Verify it is accepting connections:

```bash
docker compose ps
docker exec fpl-postgres pg_isready -U fpl_user -d fpl_analytics
```

### 3. Create the Python environment

```bash
python -m venv .venv
source .venv/bin/activate        # Windows PowerShell: .\.venv\Scripts\Activate.ps1
pip install dbt-core==1.12.0 dbt-postgres==1.11.0 -r requirements.txt
```

### 4. Verify the dbt connection

```bash
cd dbt
dbt debug --profiles-dir ..
```

Expect `All checks passed!`.

### 5. Load data and build everything once

Optional: copy `.env.example` to `.env` and set `FPL_TEAM_ID` (and `AI_TEAM_ID`) to your own team's
ID. Everything builds without them; the reports about your own team stay empty. dbt doesn't read
`.env` itself, so load it into your shell first: `set -a; source .env; set +a` (macOS/Linux).

From the repo root, in this order:

```bash
python scripts/ingestion/ingest.py        # about 4 minutes: it fetches every player
python scripts/ingestion/ingest_team.py   # only if FPL_TEAM_ID is set
python scripts/bootstrap_db.py            # creates the empty tables some reports read
cd dbt && dbt build --profiles-dir .. && cd ..
python scripts/optimizer/optimize_squad.py
```

For the "my squad" reports, open http://localhost:8090, create a draft squad, fill it and make it
active, then run `python scripts/optimizer/compute_my_squad_effective_points.py`. The scheduled
pipeline needs an active draft squad too.

## Day-to-day usage

Start the database (if not already running):

```bash
docker compose up -d
```

This only starts `postgres` + `squad-builder` (the two services with no `profiles:` entry) -
the `cdc`/`airflow`/`bi` services below stay off unless you explicitly ask for them with
`--profile`. They use a lot of memory, so once you're done with one of those
optional stacks, stop it again rather than leaving it running - `restart: unless-stopped` means
it'll otherwise persist across Docker Desktop restarts too. `.\scripts\stop_optional_containers.ps1`
stops all three optional profiles' services in one go (safe to re-run; doesn't touch data).

Activate the virtual environment:

```powershell
.\.venv\Scripts\Activate.ps1
```

Run dbt from the project directory:

```powershell
cd dbt
dbt run   --profiles-dir ..
dbt test  --profiles-dir ..
dbt build --profiles-dir ..   # run + test in one pass
```

### Ingesting FPL data

Lands raw API responses directly into the `bronze` schema (Postgres), one append-only snapshot
per run — safe to re-run any time, e.g. before setting your team each gameweek:

```powershell
.\.venv\Scripts\Activate.ps1
python scripts\ingestion\ingest.py                  # bootstrap-static + fixtures + all players' history
python scripts\ingestion\ingest.py --skip-history   # just bootstrap-static + fixtures (fast)
python scripts\ingestion\ingest.py --players 1,2,3  # only these player IDs, for testing
```

Your own team (requires `FPL_TEAM_ID` set — see Configuration below):

```powershell
python scripts\ingestion\ingest_team.py
```

### Optimal Squad & your real squad's projected points

Both require `dbt build` to have run first (they read `gold_marts.rpt__player_projected_points`)
and both write their own table back into `gold_marts`, which the corresponding dbt VIEW
(`rpt__my_optimizer_projected` / `rpt__my_squad_projected`) then reads — same "Python writes, dbt
view reads" pattern in both cases:

```powershell
python scripts\optimizer\optimize_squad.py                      # MILP squad/XI/captain pick -> rpt__optimizer_squad_pick
python scripts\optimizer\compute_my_squad_effective_points.py   # your active draft squad, substitution-aware -> rpt__my_squad_effective_points
```

Or run the whole daily sequence (ingest -> dbt build -> effective points -> optimizer) in one go
with `scripts\run_pipeline.ps1` on Windows.

### Optional: Airflow orchestration

Runs the same daily sequence as `run_pipeline.ps1`, as a proper DAG (`fpl_pipeline`, scheduled
05:30) instead of a script — see `ARCHITECTURE.md`'s Airflow section. Off by default.

```powershell
docker compose --profile airflow up -d --build
```

Webserver at `localhost:8081`. First run generates an admin password inside the container —
retrieve it with:

```bash
docker exec fpl-airflow cat /opt/airflow/persistent/simple_auth_manager_passwords.json.generated
```

### Dashboards (dbt Charts)

Boards are YAML + SQL files in `dbt/charts/`, versioned next to the dbt models they query via
`ref()` (they replaced Metabase). The connection reuses the dbt
profile (`dbt/dbt_charts.yml`), so there are no extra credentials.

`dct` lives in its own virtualenv, outside the project's `.venv` (its dbt dependencies would
otherwise clash with the project's pins):

Pinned to 0.8.0, the version the boards were built against - dct is in beta, so a newer release
may behave differently. On Windows:

```powershell
python -m venv ..\_dct-venv
..\_dct-venv\Scripts\python.exe -m pip install "dbt-charts[postgresql]==0.8.0"
```

On macOS:

```bash
python3 -m venv ../_dct-venv
../_dct-venv/bin/python -m pip install "dbt-charts[postgresql]==0.8.0"
```

Then, from `dbt/`, on Windows:

```powershell
..\..\_dct-venv\Scripts\dct.exe serve --port 8765     # live, with working filters
..\..\_dct-venv\Scripts\dct.exe render charts/squad_overview.yml --format html   # static file
```

On macOS:

```bash
../../_dct-venv/bin/dct serve --port 8765     # live, with working filters
../../_dct-venv/bin/dct render charts/squad_overview.yml --format html   # static file
```

Boards: `predicted_vs_actual` (your squad and the optimizer account, gameweek by gameweek) and
`squad_overview` (both squads projected, per-player predicted vs actual, transfer suggestions).
`dct serve` only runs while you're looking — nothing stays up in the background, and it has to
be restarted after a reboot.

Metabase (the `bi` Compose profile) is kept in `docker-compose.yml` with its data volume, but is
no longer started or used.

### Optional: Kafka/Debezium CDC stack

A small hobby-scale pipeline that streams changes out of the source Postgres into a second,
independent Postgres via Debezium + Kafka Connect — see `ARCHITECTURE.md` §4 for the full
explanation, and the Concepts section above if the terms are new. Off by default; doesn't affect
normal dbt work.

```powershell
docker compose --profile cdc up -d --build     # Kafka, Kafka Connect, and a sink Postgres
.\.venv\Scripts\Activate.ps1
python scripts\kafka\register_connectors.py    # registers the source + sink connectors
```

Sink Postgres is reachable at `localhost:5433` (user `fpl_sink_user` / db `fpl_analytics_sink`).
Connect's REST API is at `localhost:8083` (e.g. `curl http://localhost:8083/connectors`).
Kafbat UI (browse topics/messages/connector status) is at `localhost:8080`. Check sink lag with:

```powershell
.\scripts\kafka\kafka_lag_check.ps1
```

### Avoiding `--profiles-dir` on every command

Set the environment variable once per shell session:

```powershell
$env:DBT_PROFILES_DIR = "C:\path\to\fpl-analytics"
```

Then plain `dbt run` / `dbt test` work without the flag.

### Linting

```powershell
pip install -r requirements-dev.txt
ruff check scripts/                    # Python
ruff format scripts/                   # auto-fix formatting
cd dbt && sqlfluff lint models/        # SQL, once real models exist
```

Configs: `pyproject.toml` (`[tool.ruff]`) for Python, `dbt/.sqlfluff` for SQL.

## Configuration

All connection details and the landing schema name are read from environment variables, with
sane defaults baked in everywhere (`docker-compose.yml`, `profiles.yml`, `scripts/config.py`) —
so `.env` is optional for local dev; copy `.env.example` to `.env` only if you want to override
something. `scripts/config.py` is the single place Python code reads these from (both
`ingest.py` and `register_connectors.py` import it), so e.g. renaming the landing schema is one
edit, not a hunt through several files.

| Variable | Default | Used by |
|---|---|---|
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` / `POSTGRES_PORT` | `fpl_user` / `fpl_password` / `fpl_analytics` / `5432` | source Postgres |
| `BRONZE_SCHEMA` | `bronze` | landing schema name — also templated into the CDC connector configs |
| `FPL_TEAM_ID` | *(none)* | your FPL entry ID — `ingest_team.py`, `dbt` (`team_label` macro), Airflow |
| `AI_TEAM_ID` | *(none, optional)* | a second FPL entry mirroring the optimizer's picks each gameweek, for real-vs-predicted comparison — same consumers as `FPL_TEAM_ID` |
| `SINK_POSTGRES_USER` / `SINK_POSTGRES_PASSWORD` / `SINK_POSTGRES_DB` | `fpl_sink_user` / `fpl_sink_password` / `fpl_analytics_sink` | `cdc` profile sink Postgres |
| `KAFKA_CONNECT_URL` | `http://localhost:8083` | `cdc` profile, `register_connectors.py` |

These are local-development-only credentials for containers bound to `localhost`, which is why
the defaults are committed rather than treated as secrets.

## Database connection details

| Field | Value |
|---|---|
| Host | `localhost` |
| Port | `5432` |
| Database | `fpl_analytics` |
| User | `fpl_user` |
| Password | `fpl_password` |
| Schema | `public` (dbt/ingestion schemas: `bronze`, `silver`, `gold_star`, `gold_marts`) |

Connection string:

```
postgresql://fpl_user:fpl_password@localhost:5432/fpl_analytics
```

### Querying directly

Via `psql` inside the container (no local client needed):

```bash
docker exec -it fpl-postgres psql -U fpl_user -d fpl_analytics
```

Useful commands once connected: `\dt <schema>.*` (tables in a schema), `\dv` (views), `\q` (quit).

Via DBeaver: new PostgreSQL connection using the details above.

## Managing the container

```bash
docker compose up -d      # start
docker compose stop       # stop, keep the container
docker compose down       # stop and remove the container (data survives in the volume)
docker compose logs -f    # follow logs
docker compose restart    # restart
```

The container is set to `restart: unless-stopped`, so it comes back automatically after a
Docker or machine restart.

> **Data loss warning:** `docker compose down` is safe — data lives in the external
> `fpl-postgres-data` volume. Only `docker volume rm fpl-postgres-data` destroys the data.

## Troubleshooting

**`dbt debug` fails to connect** — check the container is up (`docker compose ps`) and healthy
(`docker exec fpl-postgres pg_isready -U fpl_user -d fpl_analytics`).

**Port 5432 already in use** — another Postgres is running. Either stop it, or set
`POSTGRES_PORT` in `.env` to a free port and reconnect on that port.

**`external volume not found`** — run `docker volume create fpl-postgres-data` (see first-time setup).
