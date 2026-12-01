# fpl_analytics (dbt project)

This is the dbt project itself. For setup, day-to-day commands, and connection details, see the
repo root:

- `../README.md` — setup, running dbt/ingestion, troubleshooting
- `../ARCHITECTURE.md` — what each component is and why (dbt medallion layers, Postgres, the
  optional Kafka/Debezium CDC stack)

Quick reference, run from this directory:

```powershell
dbt debug --profiles-dir ..
dbt run   --profiles-dir ..
dbt test  --profiles-dir ..
```
