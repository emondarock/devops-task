#!/usr/bin/env bash
# Rolling update and rollback under continuous traffic. Needs the kind cluster from the README,
# with devops-task:1.0.0 and 1.1.0 loaded and `kubectl apply -k k8s` already done.
set -euo pipefail

k() { kubectl --context "${KUBE_CONTEXT:-kind-devops-task}" "$@"; }
trap 'k delete pod loadgen --ignore-not-found --wait=false >/dev/null' EXIT

run() {
  echo "\$ kubectl $*"
  k "$@"
}

# Calls the Service about 20 times a second and counts answers per version, plus failures.
k run loadgen --image=devops-task:1.0.0 --command -- python -u -c '
import collections, json, signal, sys, time, urllib.request
seen = collections.Counter()
def report(*_):
    print(json.dumps(dict(seen)), flush=True)
    sys.exit(0)
signal.signal(signal.SIGTERM, report)
while True:
    try:
        with urllib.request.urlopen("http://devops-task.devops-task.svc", timeout=2) as r:
            seen[json.load(r)["version"]] += 1
    except Exception:
        seen["failed"] += 1
    if sum(seen.values()) % 100 == 0:
        print(json.dumps(dict(seen)), flush=True)
    time.sleep(0.05)
' >/dev/null
k wait --for=condition=Ready pod/loadgen --timeout=60s >/dev/null
sleep 5

run -n devops-task set image deployment/devops-task app=devops-task:1.1.0
run -n devops-task rollout status deployment/devops-task --timeout=180s
sleep 10
run -n devops-task get pods -o wide
run -n devops-task rollout history deployment/devops-task
run -n devops-task rollout undo deployment/devops-task
run -n devops-task rollout status deployment/devops-task --timeout=180s
sleep 10
run -n devops-task get deployment devops-task -o 'jsonpath={.spec.template.spec.containers[0].image}{"\n"}'

echo "Requests seen by the load generator, by version:"
k logs loadgen --tail=1
