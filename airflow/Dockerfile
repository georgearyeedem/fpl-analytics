# Airflow image with the project's own ingestion deps (requirements.txt) plus dbt-postgres, so
# the DAG's tasks can run ingest.py/ingest_team.py/dbt build directly inside the container rather
# than shelling out to the host.
FROM apache/airflow:3.1.0-python3.12

COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt dbt-postgres
