#!/bin/bash
# Usage: deploy.sh <image-tag>
# Replaces the running container and goes back to the previous image if /health fails.
# shortcut: one host, so there are a few seconds of downtime; use two targets behind a load balancer to avoid it.
set -euo pipefail

TAG=${1:?usage: deploy.sh <image-tag>}
# shellcheck source=/dev/null
source "${ENV_FILE:-/etc/devops-task.env}"
NAME=app
IMAGE="$REPOSITORY:$TAG"

run() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    -p 80:8080 -e APP_ENV="$APP_ENV" \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --memory 256m --cpus 0.5 --stop-timeout 30 \
    --log-driver awslogs --log-opt awslogs-region="$REGION" \
    --log-opt awslogs-group="$LOG_GROUP" --log-opt awslogs-stream="$NAME-$(date +%s)" \
    "$1" >/dev/null
}

healthy() {
  for _ in $(seq 1 "${HEALTH_ATTEMPTS:-30}"); do
    curl -fsS -m 2 http://127.0.0.1/health >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

aws ecr get-login-password --region "$REGION" |
  docker login --username AWS --password-stdin "${REPOSITORY%%/*}" >/dev/null
docker pull -q "$IMAGE" # fails here, before the running container is touched

previous=$(docker inspect -f '{{.Config.Image}}' "$NAME" 2>/dev/null || true)

if run "$IMAGE" && healthy; then
  echo "deployed $IMAGE"
  docker image prune -af --filter "until=168h" >/dev/null
  exit 0
fi

echo "health check failed for $IMAGE" >&2
docker logs --tail 20 "$NAME" >&2 || true
if [[ -n $previous ]]; then
  echo "rolling back to $previous" >&2
  run "$previous"
  healthy && echo "rollback healthy" >&2 || echo "ROLLBACK ALSO UNHEALTHY" >&2
fi
exit 1
