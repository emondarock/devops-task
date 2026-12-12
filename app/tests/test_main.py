import json
import logging

from fastapi.testclient import TestClient

from main import JsonFormatter, app

client = TestClient(app)


def metric(name: str) -> str:
    return "\n".join(line for line in client.get("/metrics").text.splitlines() if line.startswith(name))


def test_root_returns_message_status_and_version():
    response = client.get("/")
    assert response.status_code == 200
    assert response.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": "dev",
    }


def test_health():
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


def test_metrics_expose_request_count_and_latency_histogram():
    client.get("/health")
    assert 'http_requests_total{method="GET",path="/health",status="200"}' in metric("http_requests_total")
    assert 'path="/health"' in metric("http_request_duration_seconds_bucket")


def test_unknown_paths_share_one_label():
    client.get("/no-such-page-123")
    body = client.get("/metrics").text
    assert 'path="unmatched",status="404"' in body
    assert "no-such-page-123" not in body


def test_unhandled_exception_is_a_500_and_counted_as_error():
    @app.get("/test-boom")
    def boom():
        raise RuntimeError("boom")

    assert client.get("/test-boom").status_code == 500
    assert 'http_errors_total{method="GET",path="/test-boom",status="500"} 1.0' in metric("http_errors_total")


def test_logs_are_json_with_request_fields():
    record = logging.makeLogRecord({"name": "app", "levelname": "INFO", "msg": "request", "path": "/", "status": 200})
    line = json.loads(JsonFormatter().format(record))
    assert line["level"] == "info"
    assert line["message"] == "request"
    assert line["path"] == "/"
    assert line["status"] == 200
    assert line["environment"] == "local"
    assert line["timestamp"].endswith("+00:00")
