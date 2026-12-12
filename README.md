# DevOps Task

A small FastAPI service taken from source to a monitored deployment: Docker, GitHub Actions, Terraform on AWS, Kubernetes, and a Prometheus/Grafana/Loki stack.

| Endpoint | Purpose |
|---|---|
| `GET /` | `{"message": "Hello from DevOps Task!", "status": "running", "version": "..."}` |
| `GET /health` | Liveness and readiness |
| `GET /metrics` | Request count, error count, latency histogram |
| `GET /debug/error` | Always returns 500, for testing alerts. **Only exists when `APP_ENV=local`.** |

Configuration comes from `PORT`, `LOG_LEVEL`, `APP_ENV` and `APP_VERSION`. Logs are JSON on stdout.

**Image size:** 103 MB on disk, 24.7 MB compressed (`python:3.13-alpine`, pinned by digest).

## Contents

- [Architecture](#architecture)
- [Run locally](#run-locally)
- [Tests](#tests)
- [Observability](#observability)
- [Health script](#health-script)
- [Terraform](#terraform)
- [CI/CD](#cicd)
- [Kubernetes](#kubernetes)
- [Design decisions](#design-decisions)
- [Deployment and rollback strategy](#deployment-and-rollback-strategy)
- [Security considerations](#security-considerations)
- [Cost estimate](#cost-estimate)
- [What I would improve with more time](#what-i-would-improve-with-more-time)
- [Use of AI tools](#use-of-ai-tools)

## Architecture

### Commit to EC2

```mermaid
flowchart LR
  dev[Commit / PR] --> pr[PR checks: ruff, pytest, hadolint, shellcheck, Trivy]
  pr -->|merge to main| build[Build amd64 + arm64]
  build -->|GitHub OIDC| ecr[(Amazon ECR)]
  ecr --> ssm[SSM Run Command]
  ssm --> ec2[EC2: deploy.sh]
  ec2 --> smoke{/health OK?}
  smoke -->|yes| done[Release done]
  smoke -->|no| back[Previous image restored]
  ec2 --> cw[(CloudWatch Logs)]
```

### Kubernetes (local kind cluster)

```mermaid
flowchart LR
  img[docker build] -->|kind load| node[kind node]
  k[kubectl apply -k k8s] --> dep[Deployment, 2 replicas]
  cm[ConfigMap + Secret] --> dep
  hpa[HPA] -->|CPU via metrics-server| dep
  ing[Ingress] --> svc[Service] --> dep
```

### Observability

```mermaid
flowchart LR
  app[app /metrics] --> prom[(Prometheus)]
  node[Node Exporter: host] --> prom
  cad[cAdvisor: containers] --> prom
  logs[stdout of all containers] --> alloy[Grafana Alloy] --> loki[(Loki)]
  prom --> graf[Grafana]
  loki --> graf
  prom --> alerts[Alert rules]
```

## Run locally

**Prerequisites:** Docker with Compose v2. For other sections: Python 3.12+, Terraform 1.10+, AWS CLI, `kind`, `kubectl`.

App only:

```bash
docker compose up -d --build
curl http://localhost:8080/
```

App and observability stack:

```bash
cp .env.example .env    # then set GRAFANA_ADMIN_PASSWORD
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build
```

Open Grafana at <http://localhost:3000> and sign in with the values from `.env`. The **Application**, **Host** and **Containers** dashboards are under *Dashboards*; alert rules are under *Alerting → Alert rules*.

Stop everything with `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down` (add `-v` to delete stored data).

## Tests

```bash
python -m venv .venv
. .venv/bin/activate          # PowerShell: .venv\Scripts\Activate.ps1
pip install -r app/requirements-dev.txt
cd app && pytest --cov=main && ruff check .
```

Shell script self-checks (Linux):

```bash
bash scripts/test_deploy.sh
bash scripts/test_system_health.sh
```

## Observability

### Dashboards

![Application dashboard](docs/screenshots/application.png)
![Host dashboard](docs/screenshots/host.png)
![Containers dashboard](docs/screenshots/containers.png)

The screenshots were taken on Docker Desktop, so the "host" is its Linux VM, which explains the unusual mount points. The Containers dashboard has a name filter; it is set to this project in the screenshot.

### An error spike appears. How do you find the cause?

To reproduce one: `for i in $(seq 200); do curl -s localhost:8080/debug/error >/dev/null; sleep 0.5; done`

1. **Application dashboard, error rate:** note when the spike started and how large it is.
2. **Errors per second by path:** find which endpoint is failing. Check request rate and latency: did traffic jump, or did requests slow down first?
3. **App error logs panel** (same view, same time range): read the method, path, status and exception. Expanding a line shows the full stack trace.
4. **Containers and Host dashboards:** check memory against its limit, CPU, and disk at the same timestamp.
5. **Compare with releases:** if the spike starts with a deploy, roll back (see below).
6. **Explore → Loki** for wider queries, for example `{service="app", level="error"} | path="/debug/error"`.

### Log labels

Loki labels are `service`, `container` and `level`: each has only a handful of values. `path` and `status` are stored as structured metadata, so they can be filtered without creating a new stream for every value. In Prometheus, `path` is the route template and unknown URLs are all `unmatched`, so scanners cannot inflate cardinality.

### Alerts

| Alert | Condition | `for` | Reasoning |
|---|---|---|---|
| `AppInstanceDown` | scrape fails | 1m | Four failed scrapes: longer than a restart or deploy |
| `HighErrorRate` | over 5% 5xx, and over 0.1 req/s | 2m | The traffic floor stops one failure on an idle service from alerting |
| `HostDiskUsageHigh` | over 80%, writable filesystems | 10m | Leaves time to act; ignores short spikes from builds |
| `ContainerMemoryNearLimit` | over 90% of limit | 5m | Sustained pressure, before an OOM kill |

`AppInstanceDown` and `HighErrorRate` were triggered in testing; the disk and memory alerts were not. There is no Alertmanager, so alerts show in Prometheus and Grafana but notify nobody.

**Retention:** Prometheus 15 days, Loki 7 days.

### Host access granted

Only Grafana (on `127.0.0.1:3000`) and the app (`8080`) are published. The rest use an internal network with no route in or out.

| Component | Access | Why |
|---|---|---|
| Node Exporter | host network and PID namespaces, `/` read-only | Real host network, process and filesystem metrics. It listens only on the internal bridge address, has a read-only root filesystem and no capabilities |
| cAdvisor | `/`, `/sys`, `/var/run`, `/var/lib/docker`, `/dev/disk`, all read-only | Container cgroup and filesystem statistics. Not privileged |
| Alloy | Docker socket | Discover containers and read their logs |

The Docker socket is powerful even when mounted `:ro`, since API calls still work. A socket proxy limited to read endpoints would be the next step. `/var/run` gives cAdvisor the same socket.

## Health script

```bash
bash scripts/system_health.sh                     # text report, appended to ./health_log.txt
bash scripts/system_health.sh --json              # one JSON object per line
bash scripts/system_health.sh --disk 80 --cpu 90 --mem 85 --critical 95
bash scripts/system_health.sh --help
```

Exit codes: `0` healthy, `1` warning, `2` critical, `3` usage or runtime error. The log rotates at 5 MB and keeps five old files. Linux only.

Run every 5 minutes with systemd (a cron line is in the service file):

```bash
sudo install -m 755 scripts/system_health.sh /usr/local/bin/
sudo install -m 644 scripts/systemd/system_health.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system_health.timer
```

## Terraform

| Path | Creates |
|---|---|
| `terraform/bootstrap` | S3 state bucket, ECR repository, GitHub OIDC provider (once per account, local state) |
| `terraform/` | EC2, security group, IAM roles, CloudWatch log group (once per environment) |

**Using another AWS account or repository:** change the bucket name in `terraform/envs/*.s3.tfbackend` and `github_subject_prefix` in `terraform/variables.tf`.

```bash
cd terraform
terraform -chdir=bootstrap init && terraform -chdir=bootstrap apply

# First boot runs image 0.1.0, so push it before applying.
REPO=$(terraform -chdir=bootstrap output -raw repository_url)
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin "${REPO%/*}"
docker build --build-arg VERSION=0.1.0 -t "$REPO:0.1.0" .. && docker push "$REPO:0.1.0"

terraform init -backend-config=envs/staging.s3.tfbackend
terraform plan -var-file=envs/staging.tfvars -out=tfplan
terraform apply tfplan
```

For production, use `terraform init -reconfigure -backend-config=envs/production.s3.tfbackend` and `-var-file=envs/production.tfvars`. Only staging has been applied.

Destroy with `terraform destroy -var-file=envs/staging.tfvars`. Before destroying `bootstrap`, empty the versioned state bucket.

Evidence: [plan](docs/evidence/terraform-staging-plan.txt), [staging apply](docs/evidence/terraform-staging-apply.txt), [bootstrap apply](docs/evidence/terraform-bootstrap-apply.txt), [running staging environment](docs/evidence/aws-staging.txt), [destroy](docs/evidence/terraform-destroy.txt).

**The AWS resources have been destroyed after testing**, so the Release workflow is disabled. To run it again, apply Terraform, update the repository variables and enable the workflow.

## CI/CD

| Workflow | Trigger | Steps |
|---|---|---|
| [`pr.yml`](.github/workflows/pr.yml) | pull request | ruff, pytest (coverage at least 90%), hadolint, shellcheck, script self-checks, image build, Trivy (fails on CRITICAL) |
| [`release.yml`](.github/workflows/release.yml) | push to `main` | the PR checks again, multi-arch build with layer cache, push to ECR, deploy over SSM, smoke test, rollback |

**No secrets are stored in GitHub.** AWS access uses OIDC. These repository *variables* are required (*Settings → Secrets and variables → Actions → Variables*):

| Variable | Value |
|---|---|
| `AWS_REGION` | `ap-southeast-1` |
| `AWS_DEPLOY_ROLE_ARN` | Terraform output `deploy_role_arn` |
| `INSTANCE_ID` | Terraform output `instance_id` |
| `APP_URL` | Terraform output `app_url` |

Evidence: [a successful release run](docs/evidence/release-run.txt), [a failed deploy rolling back](docs/evidence/rollback.txt).

## Kubernetes

```bash
kind create cluster --name devops-task
docker build --build-arg VERSION=1.0.0 -t devops-task:1.0.0 .
docker build --build-arg VERSION=1.1.0 -t devops-task:1.1.0 .
kind load docker-image devops-task:1.0.0 devops-task:1.1.0 --name devops-task

cp k8s/secret.env.example k8s/secret.env    # set a real value; the file is gitignored
kubectl apply -k k8s/metrics-server         # needed by the HPA
kubectl apply -k k8s
kubectl -n devops-task rollout status deployment/devops-task

kubectl -n devops-task port-forward service/devops-task 8081:80
```

The Ingress needs an ingress controller, which a bare kind cluster does not have, so use the port-forward.

**Secrets:** Kustomize generates the Secret from the gitignored `k8s/secret.env`, so no value is committed. The app does not read it yet; it shows the mechanism.

### Zero-downtime update and rollback

```bash
kubectl -n devops-task set image deployment/devops-task app=devops-task:1.1.0
kubectl -n devops-task rollout status deployment/devops-task
kubectl -n devops-task rollout undo deployment/devops-task
```

[`scripts/k8s_rollout_demo.sh`](scripts/k8s_rollout_demo.sh) runs these under continuous traffic. Result: 625 requests answered by 1.0.0, 575 by 1.1.0, **none failed**. Full commands and output: [k8s-rollout.txt](docs/evidence/k8s-rollout.txt).

It works because `maxUnavailable: 0` keeps both old pods until new ones are ready, and a 5-second `preStop` pause lets the Service stop routing to a pod before it receives SIGTERM.

The HPA (2 to 5 replicas at 70% CPU) was confirmed to read metrics; it was not load-tested into scaling.

### What would change on EKS

- **Ingress:** AWS Load Balancer Controller with an ALB and an ACM certificate.
- **Secrets:** AWS Secrets Manager with External Secrets Operator or the Secrets Store CSI driver.
- **Node scaling:** Karpenter or EKS Auto Mode; nodes across three zones.
- **AWS permissions:** IAM roles for service accounts or EKS Pod Identity, never node-wide credentials.
- **Availability:** a PodDisruptionBudget and topology spread constraints.
- **Delivery:** images from ECR, deployed by GitOps (Argo CD or Flux).

## Design decisions

**Alpine, not distroless.** Alpine has a shell and `wget`, which makes the HEALTHCHECK and debugging simple, and the Trivy scan found no CRITICAL or HIGH issues. Distroless would have a smaller attack surface but needs more work for a Python app.

**Single EC2 instance, not ECS or EKS.** It is what the task asks for and the cheapest to run. The cost is a few seconds of downtime per deploy and one point of failure. For real production I would pick ECS Fargate behind a load balancer: rolling deploys and automatic rollback without running a cluster. EKS is worth it only with many services.

**SSM, not SSH.** No port 22, no key pair, no SSH secret in GitHub, and every command is recorded by AWS.

**Tags.** Each image gets the full commit SHA (exact source) and a version `<VERSION>.<run number>` (readable). ECR tags are immutable, so a tag always means the same image. Deploys use the SHA; `latest` is not used.

**Secrets.** CI uses short-lived OIDC credentials; EC2 uses its instance role; Grafana and Kubernetes values come from gitignored files.

**Log labels.** See [Log labels](#log-labels).

## Deployment and rollback strategy

**To production safely:**

1. A pull request must pass lint, tests and the image scan.
2. Merging to `main` deploys to **staging** automatically.
3. `deploy.sh` pulls the image before touching the running container, starts it, and polls `/health` for 30 seconds.
4. The pipeline then checks `/health` again from outside.
5. Promotion to production is **not automated**: apply the production environment and run `deploy.sh <same SHA>` there, so the image tested in staging is the one released. A GitHub environment with a required reviewer is the next step.

**Rollback:**

- **Automatic:** a failed health check restores the previous image; the pipeline fails so someone notices.
- **Manual:** run `/usr/local/bin/deploy.sh <previous SHA>` through SSM, or `bash scripts/ssm_run.sh <instance-id> "/usr/local/bin/deploy.sh <previous SHA>"`.
- **Permanent fix:** revert the commit so `main` matches what is running.
- **Kubernetes:** `kubectl rollout undo`.

## Security considerations

- **Secrets:** none in git; no long-lived AWS keys in GitHub or on the server.
- **Image scanning:** Trivy fails the build on CRITICAL; ECR also scans on push. Actions are pinned by commit SHA.
- **IAM:** the instance can pull one repository, write one log group and be managed by SSM. The deploy role can be assumed only by this repository's `main` branch and can run commands only on its own instance.
- **Instance:** IMDSv2 with hop limit 1, so containers cannot read instance credentials; encrypted disk.
- **Network:** inbound port 80 only, outbound 443 only.
- **Containers:** non-root, read-only filesystem and no capabilities in Compose, EC2 and Kubernetes; the namespace enforces the `restricted` Pod Security Standard.

**Known gaps:** traffic is plain HTTP, and `/metrics` is reachable on the public port. Both would be fixed by a load balancer with TLS that does not route `/metrics`. The pipeline scans an amd64 build before the multi-arch build, so the pushed arm64 image is not scanned in CI.

## Cost estimate

Rough monthly figures for `ap-southeast-1`, from approximate list prices; confirm with the AWS Pricing Calculator.

| Item | Current design (one t3.small) | Highly available (two, behind an ALB) |
|---|---|---|
| EC2 | $19 | $39 |
| Public IPv4 | $4 | $11 |
| EBS gp3 | $1 | $2 |
| Load balancer | - | $25 |
| ECR, CloudWatch Logs (few GB), S3 | $3 | $5 |
| **Total** | **about $27** | **about $82** |

Data transfer and a hosted monitoring stack are not included.

## What I would improve with more time

- Load balancer with TLS, two instances or ECS Fargate, and no public `/metrics`
- Automated, approved promotion to production
- Scan the exact multi-arch image that is pushed; add SBOM and Cosign signing
- Alertmanager routing to Slack
- Docker socket proxy for Alloy and cAdvisor
- Terraform `fmt`, `validate` and a security scan in the PR checks
- Run the monitoring stack on Kubernetes

## Use of AI tools

I used Claude (Claude Code) for planning. I reviewed the plan and made the decisions. Following that plan, Claude wrote the code, configuration and documentation, and I reviewed every step of the work manually.
