"""Unit tests for scripts/ingestion/common.py's retry/backoff logic.

Mocks requests.Session.get rather than hitting the live FPL API.
"""

from unittest.mock import MagicMock, patch

import pytest
import requests
from common import MAX_RETRIES, fetch_json


def _mock_session_returning(responses):
    """responses: side effects (return value/exception) for successive .get() calls."""
    session = MagicMock()
    session.get.side_effect = responses
    return session


def _response(payload=None, status_code=200):
    response = MagicMock()
    response.status_code = status_code
    if status_code < 400:
        response.raise_for_status.return_value = None
    else:
        response.raise_for_status.side_effect = requests.HTTPError(
            f"{status_code} error"
        )
    response.json.return_value = payload
    return response


def test_fetch_json_returns_payload_on_first_success():
    session = _mock_session_returning([_response({"id": 1})])

    result = fetch_json(session, "https://example.test/x")

    assert result == {"id": 1}
    assert session.get.call_count == 1


def test_fetch_json_retries_after_transient_failure_then_succeeds():
    session = _mock_session_returning(
        [
            requests.ConnectionError("boom"),
            _response({"id": 2}),
        ]
    )

    with patch("common.time.sleep") as mock_sleep:
        result = fetch_json(session, "https://example.test/x")

    assert result == {"id": 2}
    assert session.get.call_count == 2
    mock_sleep.assert_called_once()


def test_fetch_json_raises_after_exhausting_retries():
    session = _mock_session_returning([requests.ConnectionError("boom")] * MAX_RETRIES)

    with patch("common.time.sleep"):
        with pytest.raises(RuntimeError, match="after 3 attempts"):
            fetch_json(session, "https://example.test/x")

    assert session.get.call_count == MAX_RETRIES


def test_fetch_json_does_not_retry_on_success():
    session = _mock_session_returning([_response({"ok": True})])

    with patch("common.time.sleep") as mock_sleep:
        fetch_json(session, "https://example.test/x")

    mock_sleep.assert_not_called()


def test_fetch_json_allow_404_returns_none_without_retry():
    session = _mock_session_returning([_response(status_code=404)])

    with patch("common.time.sleep") as mock_sleep:
        result = fetch_json(session, "https://example.test/x", allow_404=True)

    assert result is None
    assert session.get.call_count == 1
    mock_sleep.assert_not_called()


def test_fetch_json_404_without_allow_404_raises_after_retries():
    session = _mock_session_returning([_response(status_code=404)] * MAX_RETRIES)

    with patch("common.time.sleep"):
        with pytest.raises(RuntimeError, match="after 3 attempts"):
            fetch_json(session, "https://example.test/x")

    assert session.get.call_count == MAX_RETRIES
