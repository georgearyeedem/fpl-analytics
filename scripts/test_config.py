"""Unit tests for scripts/config.py's Settings defaults.

Settings' field defaults (os.environ.get(...)) are evaluated once, when the dataclass
body executes at module import — not per-instance. Settings() called again later in the
same process would NOT pick up an env var changed after import. Tests here reload the
module after patching the environment to exercise that real behavior rather than being
fooled by Python's module cache.
"""

import importlib

import config
import pytest


def _reload_config():
    return importlib.reload(config)


def test_settings_defaults_when_env_unset(monkeypatch):
    # A real local .env (e.g. FPL_TEAM_ID for Phase 6) would otherwise get re-loaded
    # into os.environ on reload regardless of delenv below — block that so this test
    # reflects "nothing set" rather than "whatever's in this developer's .env file."
    monkeypatch.setattr("dotenv.load_dotenv", lambda *args, **kwargs: None)
    for var in [
        "POSTGRES_HOST",
        "POSTGRES_PORT",
        "POSTGRES_DB",
        "POSTGRES_USER",
        "POSTGRES_PASSWORD",
        "BRONZE_SCHEMA",
        "SINK_POSTGRES_DB",
        "SINK_POSTGRES_USER",
        "SINK_POSTGRES_PASSWORD",
        "KAFKA_CONNECT_URL",
        "FPL_TEAM_ID",
        "AI_TEAM_ID",
    ]:
        monkeypatch.delenv(var, raising=False)

    reloaded = _reload_config()

    assert reloaded.settings.postgres_host == "127.0.0.1"
    assert reloaded.settings.postgres_port == "5432"
    assert reloaded.settings.postgres_db == "fpl_analytics"
    assert reloaded.settings.postgres_user == "fpl_user"
    assert reloaded.settings.postgres_password == "fpl_password"
    assert reloaded.settings.bronze_schema == "bronze"
    assert reloaded.settings.sink_postgres_db == "fpl_analytics_sink"
    assert reloaded.settings.sink_postgres_user == "fpl_sink_user"
    assert reloaded.settings.kafka_connect_url == "http://127.0.0.1:8083"
    assert reloaded.settings.fpl_team_id == ""
    assert reloaded.settings.ai_team_id == ""


def test_settings_reads_env_overrides(monkeypatch):
    monkeypatch.setenv("POSTGRES_HOST", "db.example.test")
    monkeypatch.setenv("BRONZE_SCHEMA", "custom_bronze")

    reloaded = _reload_config()

    assert reloaded.settings.postgres_host == "db.example.test"
    assert reloaded.settings.bronze_schema == "custom_bronze"


def test_settings_is_frozen():
    # dataclass(frozen=True) — settings must not be mutable at runtime, since
    # scripts/kafka and scripts/ingestion share a single settings object.
    with pytest.raises(Exception):
        config.settings.postgres_host = "mutated"
