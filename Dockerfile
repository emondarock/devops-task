ARG BASE=python:3.13.18-alpine3.25@sha256:b47659d21a60135f52f162f9a9234784dcef99bdbaf6cd57c8486bfd0eddb29d

# hadolint ignore=DL3006
FROM ${BASE} AS build
WORKDIR /build
RUN python -m venv /venv
COPY app/requirements.txt .
RUN /venv/bin/pip install --no-cache-dir --disable-pip-version-check -r requirements.txt \
    && /venv/bin/pip uninstall -y pip

# hadolint ignore=DL3006
FROM ${BASE}
# pip is not needed at runtime; removing it drops its CVEs from the scan.
RUN pip uninstall -y pip \
    && adduser -D -H -u 10001 app
WORKDIR /app
COPY --from=build /venv /venv
COPY app/main.py .

ARG VERSION=dev
ARG REVISION=unknown
LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="FastAPI service for the DevOps assessment" \
      org.opencontainers.image.source="https://github.com/emondarock/devops-task" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"
ENV PATH="/venv/bin:$PATH" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION="${VERSION}"

# Numeric, so Kubernetes runAsNonRoot can verify it.
USER 10001:10001
EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null "http://127.0.0.1:${PORT:-8080}/health" || exit 1
# Exec form: Python is PID 1 and receives SIGTERM directly.
CMD ["python", "main.py"]
