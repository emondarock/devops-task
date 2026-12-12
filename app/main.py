import json
import logging
import os
import sys
import time
from datetime import UTC, datetime

import uvicorn
from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

PORT = int(os.getenv("PORT", "8080"))
LOG_LEVEL = os.getenv("LOG_LEVEL", "info").upper()
APP_ENV = os.getenv("APP_ENV", "local")
APP_VERSION = os.getenv("APP_VERSION", "dev")

LABELS = ["method", "path", "status"]
REQUESTS = Counter("http_requests_total", "HTTP requests", LABELS)
ERRORS = Counter("http_errors_total", "HTTP requests that returned 5xx", LABELS)
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency",
    ["method", "path"],
    buckets=(0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
)

_STANDARD_ATTRS = set(logging.makeLogRecord({}).__dict__) | {"message", "color_message", "taskName"}


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        entry = {
            "timestamp": datetime.fromtimestamp(record.created, UTC).isoformat(),
            "level": record.levelname.lower(),
            "logger": record.name,
            "environment": APP_ENV,
            "message": record.getMessage(),
        }
        # Anything passed through `extra=` becomes its own field.
        entry.update({k: v for k, v in record.__dict__.items() if k not in _STANDARD_ATTRS})
        if record.exc_info:
            entry["exception"] = self.formatException(record.exc_info)
        return json.dumps(entry, default=str)


handler = logging.StreamHandler(sys.stdout)
handler.setFormatter(JsonFormatter())
logging.basicConfig(level=LOG_LEVEL, handlers=[handler], force=True)
log = logging.getLogger("app")

app = FastAPI(title="DevOps Task", version=APP_VERSION)


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    error = None
    try:
        response = await call_next(request)
    except Exception as exc:
        error = exc
        response = JSONResponse({"detail": "Internal Server Error"}, status_code=500)
    duration = time.perf_counter() - start

    # The route template, not the raw URL, so label cardinality stays bounded.
    route = request.scope.get("route")
    path = route.path if route else "unmatched"
    status = response.status_code
    REQUESTS.labels(request.method, path, status).inc()
    LATENCY.labels(request.method, path).observe(duration)
    if status >= 500:
        ERRORS.labels(request.method, path, status).inc()

    log.log(
        logging.ERROR if status >= 500 else logging.INFO,
        "request",
        exc_info=error,
        extra={"method": request.method, "path": path, "status": status, "duration_ms": round(duration * 1000, 2)},
    )
    return response


@app.get("/")
def root():
    return {"message": "Hello from DevOps Task!", "status": "running", "version": APP_VERSION}


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


# Deliberate failure for trying out dashboards and alerts. Never registered in staging or production.
if APP_ENV == "local":

    @app.get("/debug/error")
    def debug_error():
        raise RuntimeError("deliberate error from /debug/error")


if __name__ == "__main__":
    # uvicorn handles SIGTERM: stops accepting, then waits for in-flight requests.
    # log_config=None keeps its logs on our JSON handler; the middleware replaces its access log.
    log.info("starting", extra={"port": PORT, "version": APP_VERSION})
    uvicorn.run(app, host="0.0.0.0", port=PORT, log_config=None, access_log=False, timeout_graceful_shutdown=20)
