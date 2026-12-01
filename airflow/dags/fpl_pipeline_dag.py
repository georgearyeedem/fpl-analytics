"""One DAG: ingestion -> dbt build, replacing scripts/run_pipeline.ps1's job long-term.

Runs inside the `fpl-airflow` container (see docker-compose.yml's
`airflow` profile), which mounts the whole repo at /opt/project and has requirements.txt +
dbt-postgres installed directly in the image - no host .venv involved.

Schedule: 05:30 daily. The Windows Task Scheduler job (scripts/run_pipeline.ps1) is disabled, so this
DAG is the only scheduler. Start it with `docker compose --profile airflow up -d --build`.
"""

from datetime import datetime, timedelta

from airflow import DAG
from airflow.providers.standard.operators.bash import BashOperator

PROJECT_DIR = "/opt/project"

with DAG(
    dag_id="fpl_pipeline",
    description=(
        "Ingest public + personal FPL data, dbt build, compute my squad's effective "
        "points, snapshot my squad's projection, then run the squad optimizer."
    ),
    schedule="30 5 * * *",
    start_date=datetime(2026, 8, 19),
    catchup=False,
    tags=["fpl"],
    # Retries: the Mac sleeps overnight when on battery, freezing a run mid-ingest so Airflow
    # fails it (seen 10-22/23/25/26). Backing off 20 -> 40 -> 80 -> 120 min gives the run until
    # ~10:00 to land once the Mac is awake. Each task is safe to re-run: ingest appends a new
    # fetched_at snapshot and downstream reads the latest one; dbt build is idempotent.
    default_args={
        "retries": 4,
        "retry_delay": timedelta(minutes=20),
        "retry_exponential_backoff": True,
        "max_retry_delay": timedelta(hours=2),
    },
) as dag:
    ingest = BashOperator(
        task_id="ingest_public_data",
        # python -u: unbuffered stdout, so print() output streams into the task log live
        # instead of sitting in Python's block buffer (piped stdout isn't a tty) until it fills
        # or the process exits - matters here since ingest.py's per-player loop runs for minutes.
        bash_command=f"python -u {PROJECT_DIR}/scripts/ingestion/ingest.py",
    )

    ingest_team = BashOperator(
        task_id="ingest_my_team",
        bash_command=f"python -u {PROJECT_DIR}/scripts/ingestion/ingest_team.py",
    )

    dbt_build = BashOperator(
        task_id="dbt_build",
        bash_command=(
            # --no-use-colors: dbt's ANSI color codes render as raw escape-sequence noise
            # ([0m etc.) in Airflow's log viewer/log files, which aren't a terminal - plain text
            # is actually more readable there, not less.
            # my_squad_projected_snapshot is excluded here and run by its own task after
            # compute_my_squad_effective_points - see snapshot_my_squad below.
            f"dbt --no-use-colors build --select tag:daily "
            f"--exclude my_squad_projected_snapshot "
            f"--project-dir {PROJECT_DIR}/dbt --profiles-dir {PROJECT_DIR}"
        ),
    )

    compute_my_squad_effective_points = BashOperator(
        task_id="compute_my_squad_effective_points",
        # Real bench points, not flat 0 (2026-08-19) - see
        # scripts/optimizer/substitution.py's module docstring for the actual FPL
        # auto-sub rule this models. Must run *after* dbt_build (needs
        # gold_marts.rpt__player_projected_points) and *before* anything reads
        # rpt__my_squad_projected (a dbt VIEW that INNER JOINs this script's output
        # table - the same "Python writes, dbt view reads" dependency
        # rpt__my_optimizer_projected already has on optimize_squad.py/
        # rpt__optimizer_squad_pick). On a truly first-ever run, dbt_build will error on
        # rpt__my_squad_projected specifically (the table doesn't exist yet) while still
        # successfully building everything else this script needs - a second dbt_build
        # after this task completes resolves it, same pre-existing bootstrap quirk the
        # optimizer/rpt__my_optimizer_projected pairing already has.
        bash_command=(
            "python -u "
            f"{PROJECT_DIR}/scripts/optimizer/compute_my_squad_effective_points.py"
        ),
    )

    snapshot_my_squad = BashOperator(
        task_id="snapshot_my_squad",
        # Must run *after* compute_my_squad_effective_points: the snapshot reads
        # rpt__my_squad_projected, a view that INNER JOINs the table that task rewrites.
        # dbt orders the snapshot after the model it ref()s but can't see that model's
        # dependency on a Python-written table, so inside dbt_build it captured the
        # *previous* run's effective points under the *new* next_gw_number - hidden on a
        # daily cadence, but after the 2026-09-07 -> 09-16 gap it recorded GW4's numbers
        # as GW5's prediction.
        bash_command=(
            f"dbt --no-use-colors build --select my_squad_projected_snapshot "
            f"--project-dir {PROJECT_DIR}/dbt --profiles-dir {PROJECT_DIR}"
        ),
    )

    optimize = BashOperator(
        task_id="optimize_squad",
        # Keyed by gameweek in gold_marts.rpt__optimizer_squad_pick (see write_to_db()'s
        # docstring) - each scheduled run replaces only the current gameweek's rows, so
        # past weeks' picks accumulate for a week-to-week predicted-vs-actual comparison.
        bash_command=f"python -u {PROJECT_DIR}/scripts/optimizer/optimize_squad.py",
    )

    (
        ingest
        >> ingest_team
        >> dbt_build
        >> compute_my_squad_effective_points
        >> snapshot_my_squad
        >> optimize
    )
