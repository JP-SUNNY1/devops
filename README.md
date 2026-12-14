# DevOps Task

A small web service taken from source code to a deployed, observable state:
containerised, built and released by a pipeline, provisioned with Terraform,
run on Kubernetes, and monitored with Prometheus, Loki and Grafana.

| Step | What | Where |
|------|------|-------|
| 1 | Web service, tests, hardened image, Compose | [`apps/`](apps), [`docker-compose.yml`](docker-compose.yml) |
| 2 | CI/CD with GitHub Actions | [`.github/workflows/`](.github/workflows) |
| 3 | Terraform for AWS | [`terraform/`](terraform) |
| 4 | Kubernetes manifests | [`k8s/`](k8s) |
| 5 | Observability stack | [`docker-compose.monitoring.yml`](docker-compose.monitoring.yml), [`observability/`](observability) |
| 6 | Server health check script | [`scripts/system_health.sh`](scripts/system_health.sh) |
| 7 | Documentation | this file, [`docs/GUIDE.md`](docs/GUIDE.md) |

**Bonus items**, all run on the test server and documented under
[Bonus items](#bonus-items):

| Bonus item | Where |
|------------|-------|
| Helm chart | [`charts/devops-task/`](charts/devops-task) |
| Tracing with OpenTelemetry and Tempo | [`apps/go/internal/tracing/`](apps/go/internal/tracing), [`k8s/monitoring/tempo.yaml`](k8s/monitoring/tempo.yaml) |
| Monitoring stack on Kubernetes (kube-prometheus-stack) | [`k8s/monitoring/`](k8s/monitoring), [`scripts/k8s-stack-up.sh`](scripts/k8s-stack-up.sh) |
| Image signing with Cosign | [`scripts/ci/sign-image.sh`](scripts/ci/sign-image.sh), [`scripts/ci/verify-image.sh`](scripts/ci/verify-image.sh) |
| Ansible playbook for hardening and the health check | [`ansible/`](ansible) |
| Health script webhook (Slack or Discord) | [`scripts/system_health.sh`](scripts/system_health.sh) |
| SBOM and build provenance on every released image | [`release.yml`](.github/workflows/release.yml) |

Not done: Alertmanager routing to Slack or Discord. Alerts are evaluated and
visible in Grafana, but nobody is notified; the steps to add it are in
[`docs/BONUS-GUIDE.md`](docs/BONUS-GUIDE.md).

> **AWS is emulated.** I do not have an AWS account, so everything that
> targets AWS (Terraform, ECR, IAM, SSM, CloudWatch Logs, the EC2 instance)
> runs against [Floci](https://github.com/floci-io/floci) 2.6.0, an
> open-source AWS emulator. The Terraform code and the pipeline are written
> for real AWS and contain no emulator-specific resources; the few places
> where the emulator needs different handling are marked `EMULATOR ONLY` in
> the code and listed in [What the emulator changes](#what-the-emulator-changes).
> Nothing here has been run against a real AWS account, and I say so again
> wherever it matters.

## Contents

- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Run the app and the observability stack](#run-the-app-and-the-observability-stack)
- [Run the tests](#run-the-tests)
- [Step 1: application and container](#step-1-application-and-container)
- [Step 2: CI/CD](#step-2-cicd)
- [Step 3: Terraform](#step-3-terraform)
- [Step 4: Kubernetes](#step-4-kubernetes)
- [Step 5: observability](#step-5-observability)
- [Step 6: health check script](#step-6-health-check-script)
- [Bonus items](#bonus-items)
- [Design decisions](#design-decisions)
- [Deployment and rollback strategy](#deployment-and-rollback-strategy)
- [Security considerations](#security-considerations)
- [Monthly AWS cost estimate](#monthly-aws-cost-estimate)
- [What I would improve with more time](#what-i-would-improve-with-more-time)
- [AI tool usage](#ai-tool-usage)

## Architecture

### Delivery: commit to running container

```mermaid
flowchart LR
  dev([Developer]) -->|pull request| ci

  subgraph gha[GitHub Actions]
    ci[CI<br/>lint · tests · coverage<br/>hadolint · shellcheck<br/>build · Trivy scan]
    build[Build once<br/>amd64 + arm64<br/>tags: sha-…, semver<br/>sign with Cosign]
    stg[Deploy staging<br/>verify signature<br/>smoke test]
    prod[Deploy production<br/>verify signature<br/>smoke test]
    ci -->|merge to main| build --> stg --> prod
  end

  build -->|OIDC role, push| ecr[(Amazon ECR<br/>immutable tags)]

  subgraph aws[AWS account]
    ecr
    ssm[Systems Manager<br/>Run Command]
    subgraph ec2[EC2 instance per environment]
      deploy[app-deploy<br/>pre-flight · swap<br/>health check · rollback]
      app[app container]
      deploy --> app
    end
    cwl[(CloudWatch Logs)]
    ssm --> deploy
    ecr -->|instance role, pull| deploy
    app -->|awslogs driver| cwl
  end

  stg -->|OIDC role| ssm
  prod -->|OIDC role| ssm
  user([Users]) -->|HTTP 8080| app
```

### Kubernetes

```mermaid
flowchart LR
  client([Client]) --> ing[Ingress<br/>Traefik]
  ing --> svc[Service<br/>ClusterIP :80]
  svc --> p1[Pod 1]
  svc --> p2[Pod 2]
  hpa[HPA<br/>CPU 70%, 2–6 pods] -. scales .-> dep[Deployment<br/>rolling update<br/>maxUnavailable 0]
  dep --> p1
  dep --> p2
  pdb[PodDisruptionBudget<br/>minAvailable 1] -. protects .-> dep
  cm[ConfigMap] --> p1
  cm --> p2
  sec[Secret] --> p1
  sec --> p2
```

### Observability

```mermaid
flowchart LR
  subgraph internal[internal Docker network: no route in or out]
    app[app<br/>/metrics]
    ne[Node Exporter<br/>host metrics]
    ca[cAdvisor<br/>container metrics]
    prom[(Prometheus<br/>15 days)]
    alloy[Alloy<br/>log collector]
    loki[(Loki<br/>7 days)]
    prom -->|scrape| app
    prom -->|scrape| ne
    prom -->|scrape| ca
    alloy -->|push| loki
  end
  docker[[Docker API<br/>all container logs]] --> alloy
  graf[Grafana<br/>dashboards as code] -->|query| prom
  graf -->|query| loki
  you([You]) -->|localhost:3000| graf
  you -->|localhost:8080| app
```

## Prerequisites

| Tool | Version used | Needed for |
|------|--------------|------------|
| Docker Engine with the Compose plugin | Engine 29.8, Compose 5.5 | everything |
| GNU Make, Bash, curl, jq | any recent | the `make` targets and scripts |
| Terraform | 1.17.3 | Step 3 |
| k3d and kubectl | k3d 5.9.0, kubectl 1.37 | Step 4 |
| Go 1.27, Node.js 26 | optional | running tests outside Docker |

Linters, the scanner and the AWS CLI run from pinned container images, so
they do not need to be installed. `make help` lists every task.

## Run the app and the observability stack

```bash
git clone https://github.com/JP-SUNNY1/devops.git
cd devops

# 1. Settings. .env is git-ignored.
cp .env.example .env
#    Set a Grafana password, and a token that enables the fault-injection
#    endpoint used by the demo traffic:
sed -i "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=$(openssl rand -base64 24 | tr -d '/+=')|" .env
sed -i "s|^DEBUG_TOKEN=.*|DEBUG_TOKEN=$(openssl rand -hex 16)|" .env

# 2. Start the app and the six monitoring services.
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build
#    (the same thing: make up)

# 3. Try it.
curl http://localhost:8080/
# {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
curl http://localhost:8080/health
curl http://localhost:8080/metrics

# 4. Produce some traffic, including an error spike, for the dashboards.
./scripts/generate-load.sh -d 300 -s
```

**Grafana:** <http://localhost:3000>. Log in with `GRAFANA_ADMIN_USER` and
`GRAFANA_ADMIN_PASSWORD` from your `.env` (`grep GRAFANA .env`). The
Application dashboard opens as the home page; Host and Containers are in the
*DevOps Task* folder. Compose refuses to start if the password is not set,
so there is no `admin/admin` fallback.

Only the app (`8080`) and Grafana (`3000`) are published to the host.
Prometheus, Loki, Alloy, Node Exporter and cAdvisor are reachable only from
inside the internal Docker network.

```bash
docker compose up -d --build        # only the app
docker compose --profile node up -d # also the Node.js version, on port 8081
make down                           # stop everything, keep the data volumes
```

## Run the tests

```bash
make test         # Go: gofmt, vet, unit tests · Node: ESLint, unit tests
make lint         # hadolint for both Dockerfiles, shellcheck for every script
make lint-go      # golangci-lint, same version and config as CI
make test-health  # 39 checks of system_health.sh
make scan         # build both images and fail on CRITICAL vulnerabilities
make tf-fmt       # terraform fmt and validate for every stack
```

Current results: Go coverage 69.6% (`cmd/server`), 88.9% (`config`), 96.2%
(`server`); Node 17 tests, 99.3% line coverage; Trivy reports 0 CRITICAL
findings in both images.

## Step 1: application and container

The service exists in two languages with the same behaviour, so the same
contract can be compared across stacks:

- **[`apps/go`](apps/go)** (Go 1.27, standard library `net/http`) is the
  primary service. It is the one that goes through every later step:
  pipeline, registry, EC2, Kubernetes, monitoring.
- **[`apps/node`](apps/node)** (Node.js 26, Express 5) is a second
  implementation with its own tests and Dockerfile. CI lints, tests, builds
  and scans it on every pull request; it is not pushed or deployed.

| Endpoint | Response |
|----------|----------|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"<version>"}` |
| `GET /health` | `200 {"status":"ok"}`; `503 {"status":"shutting_down"}` once shutdown has begun |
| `GET /metrics` | Prometheus format: `http_requests_total`, `http_request_errors_total`, `http_request_duration_seconds` (histogram), `http_requests_in_flight`, `app_info` |
| `GET /debug/fail` | Deliberate `500` for the observability demo. Returns `404` unless `DEBUG_TOKEN` is set, and `403` without the matching `X-Debug-Token` header |

| Variable | Default | Meaning |
|----------|---------|---------|
| `PORT` | `8080` | port to listen on |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn` or `error` |
| `APP_ENV` | `development` | environment name, added to every log line and to `app_info` |
| `SHUTDOWN_TIMEOUT` | `10s` | how long in-flight requests get to finish after SIGTERM |
| `DEBUG_TOKEN` | empty | enables `/debug/fail` when set |

Behaviour worth knowing:

- **Logs** are one JSON object per line on stdout, with `level`, `msg`,
  `method`, `path`, `route`, `status`, `duration_ms` and a `request_id` that
  is also returned in the `X-Request-Id` header.
- **Metric labels use the route pattern, not the URL.** A request for
  `/page-123` is counted as `path="unmatched"`, so a scanner requesting
  random URLs cannot create an unbounded number of time series. `/health`
  and `/metrics` are not counted: probes and scrapes would otherwise drown
  out real traffic.
- **Graceful shutdown:** on SIGTERM the service starts answering `/health`
  with 503, stops accepting new connections, lets in-flight requests finish,
  and exits 0. Measured: the container stops in about 0.3 s.

### Image

| | Go | Node.js |
|---|---|---|
| Final image size | **30.6 MB** | **261 MB** |
| Runtime base | `gcr.io/distroless/static-debian13:nonroot` | `gcr.io/distroless/nodejs26-debian13:nonroot` |
| Build stage | `golang:1.27.5-alpine3.25` | `node:26.15.0-alpine3.25` |

The Go image was 20.7 MB up to version 1.1.0. The OpenTelemetry SDK and its
exporter, compiled into the binary for [tracing](#request-tracing-opentelemetry-and-tempo),
added 10 MB in 1.2.0.

The Node image is large because the distroless Node base alone is 247 MB
(the `node` binary is 153 MB); the application and its dependencies add
about 7 MB.

Both Dockerfiles:

- are **multi-stage**: compilers and dev dependencies stay in the build stage;
- **pin base images by tag and digest**, so a rebuild cannot silently pick up
  a different base;
- run as the **non-root** user `65532`, with no shell and no package manager
  in the final image;
- define a **`HEALTHCHECK`**. Distroless has no `curl`, so the Go binary has
  a `healthcheck` subcommand and the Node image runs a small script;
- carry **OCI labels** (source, version, revision, created);
- use an allow-list **`.dockerignore`**: everything is excluded, then only
  the files the build needs are let back in.

[`docker-compose.yml`](docker-compose.yml) runs the service on port 8080
with a health check, `restart: unless-stopped`, CPU, memory and PID limits,
a read-only root filesystem, all Linux capabilities dropped, and log
rotation.

## Step 2: CI/CD

Three workflows in [`.github/workflows/`](.github/workflows):

| Workflow | Trigger | What it does |
|----------|---------|--------------|
| [`ci.yml`](.github/workflows/ci.yml) | pull request, and called by the release | all checks |
| [`release.yml`](.github/workflows/release.yml) | push to `main` | checks → build → staging → production |
| [`deploy.yml`](.github/workflows/deploy.yml) | called by the release, or started by hand | release one tag to one environment |

**On a pull request** (`ci.yml`), these jobs run in parallel:

1. **Go:** `gofmt`, `go vet`, `golangci-lint`, unit tests with the race
   detector, coverage in the job summary and as an artifact.
2. **Node:** `npm ci`, ESLint, unit tests with coverage.
3. **Static checks:** hadolint, shellcheck on every script, the health
   script's tests, `terraform fmt` and `validate`, Kubernetes manifests
   and the Helm chart rendered and checked against the API schema
   (kubeconform, `helm lint`), `promtool` on the alert rules, `ansible-lint`
   on the playbook, and `docker compose config`.
4. **Image** (both services): build, then Trivy. A report lists HIGH and
   CRITICAL findings; a second pass **fails the job on any CRITICAL finding
   that has a fix available**.

**On a push to `main`** (`release.yml`):

1. The same checks, by calling `ci.yml`, so nothing is released that a pull
   request would have rejected.
2. **One multi-arch build** (`linux/amd64`, `linux/arm64`) with BuildKit
   layer caching in the GitHub Actions cache. The Dockerfile compiles on the
   runner's own CPU and cross-compiles Go for the target, so no QEMU
   emulation is needed. An SBOM and build provenance are attached.
3. **Push to ECR** with credentials obtained through **GitHub OIDC**. No AWS
   key is stored in GitHub.
4. **Sign the image** with Cosign, keyless. See
   [Image signing with Cosign](#image-signing-with-cosign).
5. **Deploy to staging**, then **production**. Each deployment first
   **verifies the signature**, then releases through AWS SSM Run Command,
   followed by a smoke test and a rollback path. See
   [Deployment and rollback strategy](#deployment-and-rollback-strategy).

### Image tags

Never `latest`. Every build is tagged by
[`scripts/ci/image-tags.sh`](scripts/ci/image-tags.sh):

- `sha-<7 characters>`: always. It identifies the exact commit and is the
  tag that gets deployed.
- `<VERSION>`, for example `1.0.0`: the semantic version from the
  [`VERSION`](VERSION) file, the first time that version is built.

The ECR repository has **immutable tags**, so a version can be published
only once; bumping `VERSION` in a pull request is what makes a release. A
build of an unchanged version reports itself as `1.0.0+<sha>` (semver build
metadata), so two different builds never claim to be the same version.

### Secrets and variables

No secret is hardcoded. With a real AWS account the pipeline needs **no
secrets at all**, only variables:

| Name | Kind | Example | Purpose |
|------|------|---------|---------|
| `DEPLOY_ENABLED` | repository variable | `true` | switches pushing and deploying on. Without it the release workflow runs the checks and the build, then stops, so a fork stays green |
| `AWS_REGION` | repository variable | `us-east-1` | region |
| `AWS_DEPLOY_ROLE_ARN` | repository variable | `arn:aws:iam::<account>:role/devops-task-github-deploy` | role assumed through OIDC (Terraform output `github_deploy_role_arn`) |
| `ECR_REPOSITORY` | repository variable | `devops-task/go` | repository name (Terraform output `ecr_repository_name`) |
| `APP_URL` | variable in each environment (`staging`, `production`) | `http://<address>:8080` | address the smoke test calls |

Only when the target is the emulator, which is reachable solely through an
SSH tunnel:

| Name | Kind | Purpose |
|------|------|---------|
| `AWS_ENDPOINT_URL` | repository variable | `http://localhost:4566`; its presence selects the emulator path |
| `TUNNEL_USER` | repository variable | restricted account on the server |
| `TUNNEL_FORWARDS` | variable in each environment | ports forwarded through the tunnel: the emulator API and that environment's app port |
| `TUNNEL_HOST` | **secret** | server address. Not sensitive in itself, but a secret is masked in logs, and the logs of a public repository are public |
| `TUNNEL_KNOWN_HOSTS` | **secret** | the server's SSH host key; the tunnel refuses any other key |
| `TUNNEL_SSH_PRIVATE_KEY` | **secret** | key of the restricted account, which may forward three named ports and nothing else |

With the emulator, `APP_URL` is a `localhost` address reached through the
tunnel, so the smoke test does not publish where the server is. The setup is
described in [`docs/server-setup.md`](docs/server-setup.md).

GitHub environments `staging` and `production` must exist. Adding required
reviewers to `production` turns the last job into a manual approval.

Supply-chain hygiene in the pipeline itself: every action is pinned to a
full commit SHA, workflows default to `permissions: contents: read`,
`id-token: write` is granted only to the jobs that need AWS, checkouts do
not persist credentials, tool versions are pinned, and
[Dependabot](.github/dependabot.yml) proposes updates for all of the pins.

### What was verified

Before the workflows ran on GitHub, the parts that could fail were run
locally against the emulator:

- `actionlint` passes on all workflows.
- The multi-arch build was pushed with the same BuildKit settings and
  inspected: one OCI index with `linux/amd64`, `linux/arm64` and two
  attestation manifests. Pushing the same tag again was refused: *"cannot be
  overwritten because the tag is immutable"*.
- The deploy script, smoke test and rollback ran through SSM. Output:
  [`deploy-success.txt`](docs/evidence/deploy-success.txt),
  [`deploy-rejected.txt`](docs/evidence/deploy-rejected.txt),
  [`deploy-rolled-back.txt`](docs/evidence/deploy-rolled-back.txt),
  [`deploy-manual-rollback.txt`](docs/evidence/deploy-manual-rollback.txt).

Then the workflows ran on GitHub, against the emulator on the test server:

| What | Run | Result |
|------|-----|--------|
| Pull request checks, first run ([#7](https://github.com/JP-SUNNY1/devops/pull/7)) | [49273814403](https://github.com/JP-SUNNY1/devops/actions/runs/49273814403) | all five jobs green; Trivy found no CRITICAL in either image |
| First release, on merging #7 | [49274146148](https://github.com/JP-SUNNY1/devops/actions/runs/49274146148) | multi-arch image pushed as `sha-b7daad4`, deployed to staging, then production |
| Release of 1.1.0 ([#9](https://github.com/JP-SUNNY1/devops/pull/9)) | [49301137418](https://github.com/JP-SUNNY1/devops/actions/runs/49301137418) | tags `sha-5f01208` and `1.1.0` pushed; both environments answer `"version":"1.1.0"`. Excerpt: [`pipeline-release.txt`](docs/evidence/pipeline-release.txt) |
| Broken image released to staging by hand | [49300406120](https://github.com/JP-SUNNY1/devops/actions/runs/49300406120) | red on purpose: the smoke test **on the instance** failed, the deploy script rolled back by itself and the previous version kept serving |
| Good image released to staging by hand, with an expected version it cannot report | [49303792343](https://github.com/JP-SUNNY1/devops/actions/runs/49303792343) | red on purpose: the smoke test **from the runner** failed, the workflow's rollback step released the previous image again |
| Release of 1.2.0 with tracing ([#13](https://github.com/JP-SUNNY1/devops/pull/13)) | [49339016639](https://github.com/JP-SUNNY1/devops/actions/runs/49339016639) | tags `sha-1382247` and `1.2.0` pushed; both environments answer `"version":"1.2.0"` |
| First signed release ([#15](https://github.com/JP-SUNNY1/devops/pull/15)) | [49344725326](https://github.com/JP-SUNNY1/devops/actions/runs/49344725326) | image signed and verified in the build job; staging and production each verified the signature before releasing |
| Unsigned image released to staging by hand | [49346242368](https://github.com/JP-SUNNY1/devops/actions/runs/49346242368) | red on purpose: *"no signatures found"*, the release step was skipped and staging kept its version. Excerpt: [`cosign.txt`](docs/evidence/cosign.txt) |

Excerpts of both failed runs are in
[`pipeline-rollback.txt`](docs/evidence/pipeline-rollback.txt). Between them
they exercise the two rollback layers described under
[Deployment and rollback strategy](#deployment-and-rollback-strategy).

GitHub deletes run logs after 90 days, which is why the excerpts are kept in
the repository. Pull requests #1 to #6 have no checks: they were merged
before the workflow file existed, since the pipeline arrived with #7.

## Step 3: Terraform

Three small stacks instead of one, because they change at different speeds
and a mistake in one should not be able to touch the others:

| Stack | State | Creates |
|-------|-------|---------|
| [`terraform/bootstrap`](terraform/bootstrap) | local (it creates the bucket the others use) | S3 state bucket: versioned, encrypted, public access blocked, `prevent_destroy` |
| [`terraform/shared`](terraform/shared) | `s3://…/shared/terraform.tfstate` | ECR repository, GitHub OIDC provider, deploy role |
| [`terraform/app`](terraform/app) | `s3://…/app/<environment>/terraform.tfstate` | security group, log group, instance role and profile, EC2 instance |

What the requirements map to:

- **EC2 in a VPC:** the default VPC and its first subnet, or `vpc_id` and
  `subnet_id` if given.
- **Security group exposing only required ports:** inbound is the app port
  from `allowed_ingress_cidrs` and nothing else. There is **no SSH rule**;
  administration goes through SSM. Outbound is HTTPS only.
- **Least-privilege instance profile, no static keys:** the instance role
  can pull from the one ECR repository, write to the one log group, and
  talk to SSM. IMDSv2 is required, with a hop limit of 1.
- **User data installs Docker and runs the container:** it installs two
  scripts, [`bootstrap.sh`](scripts/ec2/bootstrap.sh) (Docker) and
  [`deploy.sh`](scripts/ec2/deploy.sh) (the release logic), then runs the
  first release. The pipeline later calls that same `deploy.sh`.
- **Logs to CloudWatch Logs with retention:** Docker's `awslogs` driver
  writes to `/devops-task/<environment>/app`; retention is 7 days in
  staging and 30 in production.
- **Remote state in S3 with locking:** S3 native locking
  (`use_lockfile = true`). No DynamoDB table is needed since Terraform 1.10.
- **Staging and production:** one code base, two variable files
  ([`staging.tfvars`](terraform/app/envs/staging.tfvars),
  [`production.tfvars`](terraform/app/envs/production.tfvars)) and two
  separate state files. They differ in instance size, log level, log
  retention and detailed monitoring.

### Run it

```bash
make floci-up                 # start the emulator on localhost:4566
make tf-bootstrap             # state bucket (once)
make tf-shared                # ECR repository, OIDC provider, deploy role
make ecr-push                 # build and push the first image (VERSION)
make tf-plan  ENV=staging     # or ENV=production
make tf-apply ENV=staging

make deploy   ENV=staging TAG=1.0.0   # release a tag through SSM
make rollback ENV=staging             # release the previous tag again
make tf-destroy ENV=staging
make floci-down               # remove the emulator and everything in it
```

For a real account, copy
[`aws.s3.tfbackend.example`](terraform/backend-config/aws.s3.tfbackend.example),
set your bucket name, and run the same `terraform` commands without
sourcing `terraform/floci.env`.

### Evidence

- Plan: [`terraform-production-plan.txt`](docs/evidence/terraform-production-plan.txt), `Plan: 9 to add, 0 to change, 0 to destroy.`
- Apply, followed by a second plan that reports no changes:
  [`terraform-production-apply.txt`](docs/evidence/terraform-production-apply.txt),
  `Apply complete! Resources: 9 added, 0 changed, 0 destroyed.`
- State objects and log groups: [`terraform-state.txt`](docs/evidence/terraform-state.txt)
- Locking was tested by placing a lock object by hand: `terraform plan`
  failed with *"Error acquiring the state lock"* and worked again once it
  was removed.

### What the emulator changes

| Area | Real AWS | Floci |
|------|----------|-------|
| EC2 instance | a virtual machine with systemd | a Docker container without systemd. `bootstrap.sh` starts `dockerd` directly when systemd is absent |
| ECR address | `<account>.dkr.ecr.<region>.amazonaws.com/<name>` | `localhost:4566/<account>/<region>/<name>`, plain HTTP. `deploy.sh` builds either form |
| IAM | policies are enforced | policies are stored but **not enforced**. The least-privilege policies are written for real AWS and could not be proven by a denied request |
| OIDC | STS verifies the token and the role's trust policy | STS accepts any token. The pipeline performs the same exchange, but the restriction to this repository's branch and environments is not tested |
| Reaching the API | public AWS endpoints | the emulator has no authentication and controls the host's Docker, so it listens on loopback only and CI reaches it through an SSH tunnel |
| Public address | the instance's public IP, port 8080 | a host port (30000 and up) forwarded to the container |

Each of these is isolated in one place and marked `EMULATOR ONLY`:
`scripts/ec2/bootstrap.sh`, `scripts/ec2/deploy.sh`,
`scripts/ci/open-tunnel.sh`, `scripts/ci/assume-role-emulator.sh`,
`.github/buildkitd-emulator.toml` and `terraform/floci.env`.

## Step 4: Kubernetes

Manifests are in [`k8s/`](k8s), organised with Kustomize: a
[`base`](k8s/base) and three overlays ([`local`](k8s/overlays/local),
[`staging`](k8s/overlays/staging), [`production`](k8s/overlays/production)).

| Requirement | Implementation |
|-------------|----------------|
| Deployment, at least 2 replicas | 2 (3 in production), spread across nodes |
| Rolling update | `maxSurge: 1`, `maxUnavailable: 0`, `minReadySeconds: 5` |
| Liveness and readiness on `/health` | plus a startup probe, so a slow start is not mistaken for a hang |
| Requests and limits | requests 50m CPU / 32Mi, limits 250m CPU / 128Mi |
| Service and Ingress | ClusterIP Service, Ingress for `devops-task.localhost` |
| ConfigMap and Secret | ConfigMap generated by Kustomize (a change rolls the pods). The Secret is generated from a git-ignored `secret.env`; **no secret value is committed** |
| `securityContext` | non-root user 65532, read-only root filesystem, all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp. The namespace enforces the `restricted` Pod Security Standard |
| HPA on CPU | 70% average, 2 to 6 pods (3 to 12 in production) |

Also included: a PodDisruptionBudget, so a node drain cannot take down every
pod at once, and a ServiceAccount without an API token.

### Run it

```bash
make k8s-up      # k3d cluster (1 server, 2 agents), build, import, apply
curl -H 'Host: devops-task.localhost' http://127.0.0.1:8088/
kubectl -n devops-task get deploy,pods,svc,ingress,hpa,pdb
make k8s-down
```

### Zero-downtime rolling update and rollback

[`scripts/k8s-rollout-demo.sh`](scripts/k8s-rollout-demo.sh) sends requests
through the Ingress continuously while it updates the Deployment to a new
version and then rolls it back, and fails if a single request does not
return 200.

```console
$ ./scripts/k8s-rollout-demo.sh 1.0.1
==> rolling update to 1.0.1

$ kubectl -n devops-task set image deployment/devops-task app=devops-task-go:1.0.1
deployment.apps/devops-task image updated

$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out

$ curl -s -H Host: devops-task.localhost http://127.0.0.1:8088/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.1"}

==> rollback

$ kubectl -n devops-task rollout undo deployment/devops-task
deployment.apps/devops-task rolled back

$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
deployment "devops-task" successfully rolled out

$ curl -s -H Host: devops-task.localhost http://127.0.0.1:8088/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

==> requests sent during the update and the rollback: 655
==> failed requests (anything but HTTP 200):          0
==> responses per version:
      1.0.0    367
      1.0.1    288
PASS: zero failed requests
```

Full output: [`k8s-rollout.txt`](docs/evidence/k8s-rollout.txt). Resources
and the pod's security context: [`k8s-resources.txt`](docs/evidence/k8s-resources.txt).

Why no request fails:

1. `maxUnavailable: 0`: an old pod is removed only after a new one is ready.
2. The readiness probe keeps a new pod out of the Service until it answers.
3. `preStop: sleep 5`: a pod being removed keeps serving for five seconds
   while the ingress controller stops sending it traffic.
4. On SIGTERM the app finishes in-flight requests before it exits.

### What I would change for EKS in production

- **Ingress:** AWS Load Balancer Controller with an ALB, TLS from ACM, and
  WAF in front, instead of Traefik on localhost.
- **Images:** pulled from ECR by digest. The staging and production
  overlays already point at ECR.
- **Secrets:** External Secrets Operator reading AWS Secrets Manager,
  authorised through IRSA or EKS Pod Identity. The staging and production
  overlays deliberately contain no Secret for that reason.
- **Nodes:** managed node groups or Karpenter across three availability
  zones, with topology spread on zone, not just on hostname.
- **Scaling:** the cluster needs metrics-server for the HPA (k3d ships it);
  for a real service I would scale on requests per second rather than CPU.
- **Network:** NetworkPolicies with default deny, pods in private subnets,
  security groups for pods where needed.
- **Delivery:** Argo CD or Flux applying the overlays (GitOps), instead of
  `kubectl apply` from a pipeline.
- **Observability:** kube-prometheus-stack, and Alloy as a DaemonSet shipping
  to Loki or CloudWatch.
- **Cluster itself:** provisioned with Terraform, private API endpoint,
  control-plane logging, and a version upgrade policy.

## Step 5: observability

All six components, pinned, defined in
[`docker-compose.monitoring.yml`](docker-compose.monitoring.yml):

| Component | Image | Role | Reachable from the host |
|-----------|-------|------|-------------------------|
| Prometheus | `prom/prometheus:v3.17.0` | scrapes and stores metrics, evaluates alerts | no |
| Grafana | `grafana/grafana:13.4.0` | dashboards | **yes, port 3000** |
| Loki | `grafana/loki:3.7.11` | stores logs | no |
| Alloy | `grafana/alloy:v1.22.1` | collects container logs | no |
| Node Exporter | `prom/node-exporter:v1.13.1` | host metrics | no |
| cAdvisor | `ghcr.io/google/cadvisor:v0.61.1` | per-container metrics | no |

The monitoring network is declared `internal: true`: Docker gives it no
gateway, so its containers cannot be reached from the host and cannot call
out. Grafana and the app are attached to a second, ordinary network for
their published ports.

### Metrics and retention

Prometheus scrapes the app, Node Exporter, cAdvisor and the monitoring
stack itself every 15 seconds
([`prometheus.yml`](observability/prometheus/prometheus.yml)).
**Retention is explicit:** `--storage.tsdb.retention.time=15d` and
`--storage.tsdb.retention.size=2GB`, whichever is reached first. Fifteen
days answers "how did this look last week"; the size cap protects the disk
if cardinality grows unexpectedly.

### Logs, labels and cardinality

Alloy ([`config.alloy`](observability/alloy/config.alloy)) asks the Docker
API which containers exist, tails all of them, and pushes to Loki. New
containers are picked up without any configuration change.

In Loki every distinct combination of label values is a separate stream
with its own index entry and chunks, so labels must have few possible
values. The pipeline therefore splits the fields in two:

| Field | Stored as | Why |
|-------|-----------|-----|
| `service`, `container`, `project` | label | a handful of values, and what you select first |
| `level` | label | four values, and the first thing you filter on |
| `route`, `status`, `method` | structured metadata | filterable, but not indexed, so they cannot multiply streams |
| `request_id` | structured metadata | unique per request; as a label it would create one stream per request |

The result for the app is **three streams** (info, warn, error), and both
required filters work:

```logql
{service="app", level="error"}
{service="app"} | route="/debug/fail" | status="500"
```

**Retention is explicit:** `retention_period: 168h` (7 days) in
[`loki-config.yml`](observability/loki/loki-config.yml), enforced by the
compactor (`retention_enabled: true`; without it the period is ignored).

### Dashboards

Data sources and dashboards are provisioned from files in
[`observability/grafana`](observability/grafana); nothing is created by
hand in the UI.

**Application**: request rate, error rate, p50/p95/p99 latency, firing
alerts, and the app's logs for the same time range. This is the dashboard
with the Loki panels next to the metrics. The screenshot was taken during a
generated error spike.

![Application dashboard](docs/screenshots/application.png)

The latency percentiles are flat lines because the local service answers in
well under a millisecond: every request falls into the first histogram
bucket (up to 1 ms), and the quantile is interpolated inside it.

**Host**: CPU by mode, load, memory, swap, disk usage per mount point, disk
I/O, network.

![Host dashboard](docs/screenshots/host.png)

**Containers**: per-container CPU, memory and network, with **memory and
CPU relative to each container's limit**, CPU throttling, and the logs of
the selected containers.

![Containers dashboard](docs/screenshots/containers.png)

### Alerts

Eight rules in
[`alerts.yml`](observability/prometheus/rules/alerts.yml); the first four
are the required ones. `for` is how long a condition must hold before the
alert fires: it trades detection speed for fewer false alarms.

| Alert | Condition | `for` | Reasoning |
|-------|-----------|-------|-----------|
| `AppDown` | `up{job="app"} == 0` | 1m | Four consecutive failed scrapes. Long enough to ignore a restart or one lost scrape, short enough that an outage is noticed within about a minute |
| `HighErrorRate` | 5xx share over 5 minutes above 5%, and more than 0.1 req/s | 5m | 5% is far above the normal near-zero rate and clearly user-visible. The traffic floor stops one failed request out of two at night from reading as "50%". Five minutes filters a single bad deploy attempt that rolled back by itself |
| `HostDiskUsageHigh` | a real filesystem above 80% | 10m | Disk fills slowly, so there is no need to react in seconds; ten minutes ignores a temporary file or an image pull. 80% leaves time to clean up before the 90% range where writes begin to fail |
| `ContainerMemoryNearLimit` | working set above 90% of the container's limit | 5m | Working set is what the kernel compares with the limit before an OOM kill. 90% for five minutes is sustained pressure, not a garbage-collection sawtooth |
| `HighLatencyP95` | p95 above 500 ms | 10m | Warning only: slow is not down. Ten minutes avoids firing on one slow dependency call |
| `HostDiskWillFillIn4Hours` | linear prediction reaches zero free space in 4 hours | 15m | Catches a runaway log long before 80%. Four hours is enough for a person to react |
| `HostMemoryHigh` | less than 10% memory available | 10m | Uses `MemAvailable`, so page cache does not count as used |
| `MonitoringTargetDown` | any other scrape target down | 5m | Missing monitoring data should itself be visible |

Every alert carries a `summary`, a `description` and a `runbook` annotation
with the first thing to check. The alerts are visible in Prometheus and in
the Alerts panel of the Application dashboard; they are **not routed
anywhere**, because Alertmanager is not part of this submission (see
[improvements](#what-i-would-improve-with-more-time)).

### Host access of Node Exporter, cAdvisor and Alloy

These three read data that belongs to the host, so they need mounts that
ordinary containers do not. Each one is read-only.

| Container | Access | Why |
|-----------|--------|-----|
| Node Exporter | `pid: host` | `/proc` must show the host's processes and load, not the container's |
| | `/` mounted at `/host`, read-only, `rslave` | disk usage of the host's filesystems; `rslave` makes later mounts visible |
| cAdvisor | `/` at `/rootfs`, read-only | the host's `/proc`, to match container processes to network statistics |
| | `/var/run`, read-only | the Docker socket: container names, labels, limits |
| | `/sys`, read-only | the cgroup tree holding CPU and memory counters |
| | `/var/lib/docker`, read-only | container metadata |
| Alloy | `/var/run/docker.sock`, read-only mount | list containers and stream their logs |

Decisions and their cost:

- **cAdvisor runs without `privileged: true` and without `/dev/kmsg`**,
  although its documentation suggests both. I tested it: on a cgroup v2 host
  the mounts above are enough for CPU, memory and network metrics. What is
  given up is the OOM-kill event counter and per-container disk usage. All
  capabilities are dropped as well.
- **Access to the Docker socket is equivalent to root on the host**, even
  through a read-only mount (the mount flag protects the socket file, not
  the API). That is why cAdvisor and Alloy publish no port and sit on a
  network with no route in or out. In production I would put a socket proxy
  that allows only read calls between them and Docker.
- **Node Exporter and host networking.** The task asks for every component
  except Grafana to be on an internal Docker network. Node Exporter
  therefore has its own network namespace, and its network panels show that
  namespace's interface, not the host's physical network cards. CPU, memory,
  disk and load are unaffected, because they come from `/proc` and the
  mounted root. The usual alternative is `network_mode: host` with the
  exporter bound to a private address; I chose to follow the isolation
  requirement and document the limitation. Host network traffic per
  container is still visible on the Containers dashboard.

### Walkthrough: an error spike appears on the Application dashboard

1. **How bad, and since when?** The *Error rate (5xx)* tile and graph give
   the share of failing requests and the minute it started. *Firing alerts*
   and the *Alerts* table show whether `HighErrorRate` is pending or firing.
2. **Which requests?** *Requests by status code* shows which code is rising.
   *Request rate by route* shows whether one route or all of them are
   affected. One route points at code or a dependency of that route; all
   routes point at the process, the container or the host.
3. **What changed?** The *Version* tile shows the running build. A version
   that changed at the start of the spike points at the release;
   `history.log` on the instance and the pipeline run confirm it.
4. **Read the errors.** The logs row covers the same time range, so there is
   nothing to line up by hand. *Log lines by level* shows the red bars
   growing with the spike; *Errors and warnings* lists the lines themselves.
   Each has `msg`, `route`, `status` and `request_id`.
5. **Follow one request.** Paste a `request_id` into the *Log search* box:
   both log panels now show every line of that single request. In Explore,
   narrow further:
   `{service="app"} | status="500" | route="/debug/fail"`, or count by route:
   `sum by (route) (count_over_time({service="app"} | status="500" [1m]))`.
6. **Rule out the surroundings.** *Containers*: is the app near its memory
   limit, CPU-throttled, restarting? *Host*: is a disk full, memory
   exhausted, load above the core count?
7. **Act.** If a release caused it, roll back (`make rollback`, or run the
   Deploy workflow with the previous tag) and investigate afterwards.

In the screenshot above the answer comes at step 4: every error line reads
`"msg":"simulated failure triggered through the debug endpoint"` on route
`/debug/fail`, which is exactly what the load generator did.

## Step 6: health check script

[`scripts/system_health.sh`](scripts/system_health.sh) reports CPU usage,
memory usage, disk usage of every mounted filesystem, load average and the
five processes using the most memory, and appends a timestamped entry to
`health_log.txt`.

```bash
./scripts/system_health.sh                             # defaults
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85 # warning thresholds
./scripts/system_health.sh --json                      # one JSON object per line
./scripts/system_health.sh --help
```

```console
===== 2026-12-14T10:37:20+0000 host=a18729982235 status=HEALTHY =====
CPU usage:     8.5% (warn 90%, critical 97%)
Memory usage:  44.8% (6622 MB of 14780 MB; warn 85%, critical 95%)
Load average:  3.50 2.66 2.07 (1, 5, 15 min; 12 CPU cores)
Disk usage (warn 80%, critical 90%):
   75%    168143 MB of   238220 MB  ext4     /etc/hosts
Top 5 processes by memory:
      PID  USER          MEM%    RSS_MB  COMMAND
      477  root           0.6        97  dockerd
      510  root           0.3        47  containerd
     4628  root           0.1        19  containerd-shim
     4650  65532          0.0         9  server
     4606  root           0.0         4  docker-proxy
```

(Captured on the emulated EC2 instance, which is a container; that is why
its only real mount point is `/etc/hosts`. JSON form:
[`system-health-sample.json`](docs/evidence/system-health-sample.json).)

| Requirement | Implementation |
|-------------|----------------|
| Thresholds via flags, with defaults | `--cpu 90`, `--mem 85`, `--disk 80` warn; `--cpu-crit 97`, `--mem-crit 95`, `--disk-crit 90` are critical. Each also has an environment variable |
| `[WARNING]` messages | one line per exceeded threshold, `[CRITICAL]` above the critical one |
| Exit codes | `0` healthy, `1` warning, `2` critical, and `3` when the check itself could not run (bad option, missing tool, unwritable log) |
| Log rotation | built in: when the log exceeds `--max-size-kb` (1024) it becomes `.1`, older files shift, and at most `--keep` (5) are kept |
| `set -euo pipefail`, shellcheck, `--help` | yes; shellcheck reports nothing |
| JSON | `--json`; strings are escaped and the output is validated with `jq` in the tests |

Details that matter on a real server: CPU usage is measured between two
samples of `/proc/stat`, not taken from the since-boot average; memory uses
`MemAvailable`, so page cache is not counted as used; pseudo-filesystems
(tmpfs, overlay, squashfs) are skipped; a lock file stops two overlapping
runs from rotating at the same moment; and an unreachable webhook never
changes the exit code.

**Tests:** [`scripts/tests/system_health_test.sh`](scripts/tests/system_health_test.sh),
39 checks of options, exit codes, text and JSON output, and rotation. They
run in CI.

**Bonus, chat alerts:** set `HEALTH_WEBHOOK_URL` to a Slack or Discord
incoming-webhook URL and a message is sent whenever the result is warning or
critical. The URL is read from the environment only.

### Every 5 minutes

A systemd service and timer in [`deploy/systemd`](deploy/systemd):

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo install -m 0644 deploy/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

The service runs as a throw-away unprivileged user (`DynamicUser`) with a
read-only view of the system, and writes to `/var/log/system-health/`. Exit
code 1 is treated as a successful run with a finding; 2 and 3 mark the unit
as failed, so `systemctl --failed` shows them. The units pass
`systemd-analyze verify` and run on the Ubuntu 24.04 test server: the timer
fires every five minutes and the service exits 0 as a dynamic user.

A cron alternative is in [`deploy/cron/system-health`](deploy/cron/system-health):

```cron
*/5 * * * * root /usr/local/bin/system_health.sh --quiet --log-file /var/log/system-health/health_log.txt
```

## Bonus items

Five of the optional items are implemented. Each one was run on the test
server, not only written; the evidence is linked from each part.

### Helm chart

[`charts/devops-task/`](charts/devops-task) packages the same Deployment,
Service, Ingress, HPA, PodDisruptionBudget, ServiceAccount and ConfigMap as
the Kustomize base, plus an optional `ServiceMonitor`.

```bash
helm upgrade --install devops-task charts/devops-task \
  --namespace devops-task --create-namespace \
  --values charts/devops-task/values-production.yaml \
  --set image.tag=1.2.0 \
  --rollback-on-failure --wait
```

- **Three values files**: defaults for a local cluster, and
  `values-staging.yaml` and `values-production.yaml` that change only what
  differs (image repository, replicas, HPA range, log level, host).
- **No secret in the chart.** It refers to a Secret that must already exist
  (`existingSecret`), so no secret value can end up in a values file.
- **A changed ConfigMap rolls the pods**, through a checksum annotation on
  the pod template. Without it, a configuration change would wait for the
  next image change to take effect.
- `replicas` is left out of the Deployment when autoscaling is on, so an
  upgrade does not fight the HPA.
- **CI** runs `helm lint` and renders the chart with each values file
  through kubeconform, and fails if the chart's `appVersion` drifts from
  the `VERSION` file. Locally: `make helm-lint`.

The chart is what installs the application in the cluster described below.

### Request tracing (OpenTelemetry and Tempo)

The Go service creates one span per request with the OpenTelemetry SDK and
sends it over OTLP/HTTP to wherever `OTEL_EXPORTER_OTLP_ENDPOINT` points.

- **Off by default.** With the variable empty, no exporter is created and
  nothing is sent. Staging and production on EC2 run this way, because
  there is no trace backend next to them.
- **Spans are named after the route**, `GET /`, never after the raw path,
  for the same cardinality reason as the metrics labels. Unknown paths
  share one name, `GET unmatched`.
- **`/health` and `/metrics` are not traced.** Probes and scrapes would
  otherwise be most of the data.
- **Logs and traces share an id.** Every access log line carries
  `trace_id`, and the span carries the `request.id` that the client
  receives in `X-Request-ID`.
- An incoming W3C `traceparent` header is honoured, so the service joins a
  trace started by a caller.
- Export failures are logged as warnings and never fail a request.

The cost is 10 MB of image size. One request, from its log line to its
trace, on the cluster below
([`k8s-stack.txt`](docs/evidence/k8s-stack.txt)):

```text
{"msg":"http_request","method":"GET","route":"/","status":200,"duration_ms":0.046,
 "request_id":"b8d123993b575c4997980ef953216709","trace_id":"afc5288feacee4ea776ec81117700354"}

resource: deployment.environment.name=local, service.version=1.2.0, service.name=devops-task
span:     name=GET / kind=SPAN_KIND_SERVER
          request.id=b8d123993b575c4997980ef953216709
          http.response.status_code=200
```

![One trace in Grafana, from Tempo](docs/screenshots/k8s-trace.png)

### Monitoring stack on Kubernetes

[`scripts/k8s-stack-up.sh`](scripts/k8s-stack-up.sh) (`make k8s-stack-up`)
creates a k3d cluster with one server and two agents and installs, in
order:

1. **kube-prometheus-stack**, pinned to chart 96.2.1: the Prometheus
   Operator, Prometheus, Grafana, node exporter and kube-state-metrics.
   Values: [`kube-prometheus-stack-values.yaml`](k8s/monitoring/kube-prometheus-stack-values.yaml).
2. **Tempo** 3.1.2 as one StatefulSet with a volume and 72 hours of
   retention: [`tempo.yaml`](k8s/monitoring/tempo.yaml).
3. The application's **alert rules** as a `PrometheusRule`
   ([`prometheusrule.yaml`](k8s/monitoring/prometheusrule.yaml)) and its
   **dashboard**.
4. **The application, from the Helm chart**, with its `ServiceMonitor` on
   and tracing pointed at Tempo.

It needs about 2.5 GB of memory and is a separate cluster from the one
`make k8s-up` creates for Step 4.

Choices:

- **Control-plane targets that k3s does not expose are switched off**
  (scheduler, controller manager, etcd, kube-proxy), with their rules.
  Left on, they would be permanently "down" and the list of firing alerts
  would never read zero.
- **The dashboard is derived, not copied.** A jq filter
  ([`dashboard.jq`](k8s/monitoring/dashboard.jq)) turns the Compose
  stack's Application dashboard into the Kubernetes one: the job label
  changes, and the log panels (there is no Loki in the cluster) are
  replaced by a table of recent traces. One source, so the two cannot
  drift apart.
- **Grafana's password is generated at install time** and exists only as a
  Secret in the cluster. Anonymous access and sign-up are off.
- **The Kubernetes API is published on the machine itself only**
  (`--api-port 127.0.0.1:…`). k3d's default is every address.
- **Alertmanager is off**, and so are the rules that would complain about
  its absence.

State of the cluster on the test server
([`k8s-stack.txt`](docs/evidence/k8s-stack.txt)): 21 of 21 scrape targets
up, both application pods among them; the three application rules loaded
and healthy; no alert firing; traces arriving in Tempo.

![The Application dashboard in the cluster's Grafana](docs/screenshots/k8s-application.png)

### Image signing with Cosign

**Signing** happens in the release's build job, right after the push
([`sign-image.sh`](scripts/ci/sign-image.sh)). It is *keyless*: the job's
GitHub OIDC token is exchanged at Sigstore for a certificate that is valid
for a few minutes and names this workflow. The signature is stored in the
registry next to the image and recorded in Sigstore's public transparency
log. There is no signing key to store, rotate or leak.

**Verification** is the first step of every deployment
([`verify-image.sh`](scripts/ci/verify-image.sh)). It passes only for a
signature whose certificate was issued by GitHub's OIDC issuer to

```text
https://github.com/JP-SUNNY1/devops/.github/workflows/release.yml@refs/heads/main
```

An image built anywhere else, or by any other workflow or branch, stops
the job before anything changes on the instance.

- **The digest is signed, not the tag.** A tag is a name; the digest is
  the content. For the multi-arch image it is the digest of the index,
  which lists each platform image by its own digest.
- **Signing is idempotent.** Cosign keeps signatures under a tag derived
  from the image digest, and this repository's tags are immutable, so the
  registry refuses a second signature on the same digest. The script
  verifies first and skips an image that is already signed. This came out
  of a rehearsal against a throwaway repository, before the first real run.
- Images published before signing existed (`1.0.0` to `1.2.0`) can no
  longer be deployed through the workflow. Automatic rollback is not
  affected: it returns to the image that was running.

Proof, from the pipeline ([`cosign.txt`](docs/evidence/cosign.txt)): the
[first signed release](https://github.com/JP-SUNNY1/devops/actions/runs/49344725326)
signed, verified and deployed to both environments; a
[manual deployment of an unsigned image](https://github.com/JP-SUNNY1/devops/actions/runs/49346242368)
failed with *"no signatures found"*, its release step was skipped, and
staging kept serving its version.

On the emulator the registry speaks plain HTTP on localhost, so Cosign is
told to allow that. The flag is set only when `AWS_ENDPOINT_URL` is set;
real ECR never needs it.

### Ansible playbook

[`ansible/`](ansible) has one playbook with two roles
([details](ansible/README.md)):

- **`hardening`**: automatic security updates; SSH with password login off
  and root by key only; fail2ban; `ufw` dropping everything inbound except
  a list of ports; conservative kernel network settings.
- **`health_check`**: installs `scripts/system_health.sh` with its systemd
  timer, from the files already in this repository.

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml
cp inventory.example.ini inventory.ini     # git-ignored
ansible-playbook site.yml --check --diff   # dry run
ansible-playbook site.yml                  # apply; a second run reports changed=0
```

It is written so that it **cannot lock its user out**: it refuses to turn
passwords off for a login user without an authorized key, and it opens the
allowed ports before switching the firewall on.

How it was tested:

| Where | What | Result |
|-------|------|--------|
| Throwaway Ubuntu 24.04 container | the full role, SSH included | before, the server offers `publickey,password`; after, only `publickey`; key login still works; second run `changed=0`. [`ansible-container-test.txt`](docs/evidence/ansible-container-test.txt) |
| The same container | a login user without a key | the playbook stops with a clear message and changes nothing |
| The test server | everything except SSH (`hardening_manage_ssh=false`: its owner keeps password login) | dry run clean, first run `changed=7`, second run `changed=0`; a new SSH login and every published application still work. [`ansible-server-run.txt`](docs/evidence/ansible-server-run.txt) |

One thing the playbook does **not** solve: ports that Docker publishes
bypass `ufw`, because Docker writes its own firewall rules ahead of it. On
the test server those ports are filtered in Docker's `DOCKER-USER` chain
([`docs/server-setup.md`](docs/server-setup.md)).

### Not done: Alertmanager routing

Alert rules are evaluated in both stacks and visible in Grafana, but
nothing sends a message. [`docs/BONUS-GUIDE.md`](docs/BONUS-GUIDE.md)
describes how to add Alertmanager with a Slack or Discord receiver; it has
not been run.

## Design decisions

- **Two services, one of them primary.** Go is the deployed service: a
  single static binary gives a 30.6 MB image with no runtime to patch. The
  Node version shows the same contract in a second stack without doubling
  the infrastructure.
- **Distroless over Alpine.** No shell and no package manager means less to
  exploit and fewer findings to triage. The cost is no `curl` for health
  checks and no `docker exec` shell for debugging; the health check is built
  into the binary instead.
- **Metrics by route pattern, logs with `level` as the only extra label.**
  Both choices exist to keep cardinality bounded, in Prometheus and in Loki.
- **Build once, promote the same image.** Staging and production receive
  the identical image digest. Rebuilding per environment would mean
  production runs something staging never tested.
- **Deploy by SSM, not SSH.** No inbound port, no key to distribute, every
  command is logged by AWS, and access is an IAM permission that can be
  scoped to tagged instances.
- **The release logic lives on the instance, in one script.** First boot,
  the pipeline and a person at a terminal all run the same `app-deploy`, so
  there is one code path to test. The pipeline only triggers it and checks
  the result.
- **Three Terraform stacks, one state file per environment.** A plan for
  staging cannot read or change production's state.
- **S3 native state locking** instead of a DynamoDB table: one resource less
  to create and pay for.
- **Kustomize first, a Helm chart beside it.** The manifests need
  per-environment patches, not templating, so Step 4 is plain Kustomize.
  The [Helm chart](#helm-chart) was added as the bonus item and earns its
  place where packaging matters: one `helm upgrade --install` with a few
  `--set` flags installs the app next to the monitoring stack, and Helm
  rolls a failed upgrade back by itself. Both produce the same kinds of
  objects, and CI renders and schema-checks both.
- **A separate Compose file for monitoring.** The app can run alone, and the
  two files read more easily than one file with profiles.
- **Tool versions pinned everywhere**, with Dependabot to move them.
  Reproducible builds first, freshness through reviewed pull requests.
- **One `Makefile` as the entry point**, running the same pinned tools CI
  runs, so "works locally" and "passes CI" mean the same thing.

## Deployment and rollback strategy

**The flow.** A merge to `main` runs the checks, builds one image, and
releases it to staging and then to production. A release is one command on
the instance, `app-deploy <tag>`, started through SSM Run Command.

**What `app-deploy` does** ([`scripts/ec2/deploy.sh`](scripts/ec2/deploy.sh)):

1. Logs in to ECR with the instance role and pulls the image. If the tag
   cannot be pulled, it stops; the running version is untouched.
2. **Pre-flight:** starts the new image next to the running one, without a
   published port, and waits for its health check. If it never becomes
   healthy, it stops; the running version is untouched and **no user ever
   reached the bad build**.
3. **Swap:** replaces the running container with the new image.
4. **Health check and smoke test** of `GET /health` on the real port.
5. **Automatic rollback:** if step 4 fails, it starts the previous image
   again and verifies it.

Exit codes tell the pipeline what happened: `0` released, `1` failed and
the previous version is serving, `2` failed and nothing healthy is running.

**The pipeline adds a second check from outside**
([`scripts/smoke-test.sh`](scripts/smoke-test.sh)): it calls the public
address, and requires `/health` to be ok and `/` to report exactly the
version that was just built. If that fails, the pipeline sends
`app-deploy --rollback`.

**Manual rollback** is a release of an older tag, through the same path:

```bash
make rollback ENV=production              # the tag that ran before this one
make deploy   ENV=production TAG=sha-3f2a9c1   # any earlier tag
```

or the *Deploy* workflow in GitHub with the environment and tag, and
optionally the version the app must report afterwards. Because tags are
immutable and ECR keeps the last 30 images, an old tag is always the image
it was.

**All four outcomes were exercised** against the emulated production
instance:

| Scenario | Result | Evidence |
|----------|--------|----------|
| good image | released, smoke test passed | [`deploy-success.txt`](docs/evidence/deploy-success.txt) |
| image that never becomes healthy | rejected at pre-flight, previous version kept | [`deploy-rejected.txt`](docs/evidence/deploy-rejected.txt) |
| image healthy in pre-flight but not serving | swapped, failed the check, **rolled back automatically** | [`deploy-rolled-back.txt`](docs/evidence/deploy-rolled-back.txt) |
| `make rollback` | previous tag released again | [`deploy-manual-rollback.txt`](docs/evidence/deploy-manual-rollback.txt) |

Both automatic rollbacks, the one on the instance and the one sent by the
pipeline, were then triggered on purpose in GitHub runs against staging:
[`pipeline-rollback.txt`](docs/evidence/pipeline-rollback.txt).

**Honest limits.** With one instance per environment, the swap in step 3 is
a brief interruption (about a second): the old container must release the
port before the new one binds it. Zero-downtime on EC2 needs two instances
behind a load balancer, or a local reverse proxy; the Kubernetes setup in
Step 4 does achieve it. Database migrations are out of scope: the service
is stateless.

## Security considerations

**Image and runtime**

- Non-root user, distroless base, read-only root filesystem, all
  capabilities dropped, `no-new-privileges`, CPU, memory and PID limits, in
  Compose, on EC2 and in Kubernetes alike.
- Base images pinned by digest; Trivy fails the pipeline on CRITICAL.
- The fault-injection endpoint is off unless a token is configured, and
  compares the token in constant time.

**Secrets**

- None in the repository. `.env`, `secret.env`, keys and Terraform state are
  git-ignored; only `.example` files are committed.
- Grafana's admin password must come from the environment; Compose fails
  without it. Sign-up and anonymous access are disabled.
- No long-lived AWS keys anywhere: GitHub uses OIDC, the instance uses its
  role, and the instance metadata service requires IMDSv2.
- `terraform/floci.env` contains `test`/`test`. Those are not credentials;
  the emulator accepts any value.

**AWS**

- Instance role: pull from one repository, write to one log group, SSM.
- Deploy role: push to one repository, send one SSM document to instances
  tagged with this project. Its trust policy accepts only this repository's
  `main` branch and its `staging` and `production` environments.
- Security group: the app port in, HTTPS out, no SSH.
- State bucket: versioned, encrypted, public access blocked.
- ECR: immutable tags, scan on push, lifecycle policy.

**Pipeline**

- Actions pinned to commit SHAs; minimal `permissions`; a pull request
  cannot obtain AWS credentials or push an image.
- Released images are signed with Cosign, keyless, and every deployment
  verifies that the signature was made by this repository's release
  workflow on `main` before anything changes on the instance.

**Server**

- The [Ansible playbook](#ansible-playbook) turns on automatic security
  updates, fail2ban and a default-deny firewall, and (where enabled) turns
  SSH password login off.

**Monitoring**

- One published port. Everything else is on a network with no gateway.
- cAdvisor is not privileged.

**Known weaknesses**

- **The app is served over plain HTTP** and the security group allows
  `0.0.0.0/0`. A real deployment puts an ALB with a certificate in front
  and restricts the instance to the load balancer's security group.
- **Egress is HTTPS to anywhere.** VPC endpoints for ECR, SSM and CloudWatch
  Logs would let it be closed entirely.
- **The Docker socket** is mounted into cAdvisor and Alloy (see above).
- **On the emulator, IAM and OIDC restrictions are not enforced**, so those
  policies are reviewed, not proven.
- **The signature is verified by the pipeline, not by the instance.**
  Someone with access to the instance or to SSM could still run an unsigned
  image. Verifying inside `app-deploy`, or with an admission policy in
  Kubernetes, would close that.
- **The test server still accepts SSH password login**, at its owner's
  choice; the part of the playbook that turns it off was tested in a
  container.
- **Grafana of the Kubernetes stack is on the internet over plain HTTP**,
  protected by its login only. Acceptable for a demo with a random
  password; a real one sits behind TLS and single sign-on.

## Monthly AWS cost estimate

For `us-east-1`, on-demand, running all month (730 hours). These are list
prices as I know them and **have not been checked against a bill**, since
this ran on an emulator; treat them as a rough order of magnitude and
confirm with the AWS Pricing Calculator.

| Item | Staging (`t3.micro`) | Production (`t3.small`) |
|------|---------------------:|------------------------:|
| EC2 instance | $7.60 | $15.20 |
| EBS gp3, 30 GB | $2.40 | $2.40 |
| Public IPv4 address | $3.65 | $3.65 |
| Detailed monitoring | – | $2.10 |
| CloudWatch Logs, about 1 GB ingested | $0.50 | $0.50 |
| **Per environment** | **≈ $14** | **≈ $24** |

Shared: ECR storage for 30 small images and the S3 state bucket together
cost a few cents. Data transfer out is free for the first 100 GB.

**Total: roughly $38 a month for both environments**, or about $24 for
production alone. The largest lever is the instance: a one-year Savings
Plan or a `t4g` (arm64) instance, which the multi-arch image already
supports, each cut the EC2 line by 20 to 40%. Stopping staging outside
working hours saves about two thirds of its cost.

For comparison, the EKS variant described in Step 4 starts near $73 a month
for the control plane alone, plus nodes, a load balancer (about $16) and
usually a NAT gateway (about $32): it is the right choice for many services,
not for one.

## What I would improve with more time

1. **Alert delivery.** Alertmanager with a Slack or Discord receiver,
   grouping and inhibition. Today alerts fire but nobody is told. The steps
   are written down in [`docs/BONUS-GUIDE.md`](docs/BONUS-GUIDE.md).
2. **TLS and a load balancer** in front of the instance, and two instances
   so that a release on EC2 is zero-downtime.
3. **Signature verification where the image runs**: inside `app-deploy` on
   the instance and as an admission policy in the cluster, not only in the
   pipeline.
4. **A run against real AWS**, to prove the IAM and OIDC policies with a
   denied request and to correct the cost estimate with a bill.
5. **Logs in the cluster**, with Loki and Alloy as a DaemonSet, so the
   Kubernetes dashboard can go from a trace to its log lines. Today that
   link exists only by copying the `trace_id`.
6. **SLO-based alerts** (multi-window burn rate) instead of a fixed 5%
   threshold.
7. **A Docker socket proxy** for cAdvisor and Alloy.
8. **Policy checks in CI**: tfsec or Checkov for Terraform, Kyverno or
   Conftest for the manifests, and a plan posted on pull requests.
9. **A larger histogram resolution** below 1 ms, or native histograms, so
   latency percentiles are meaningful for a service this fast.
10. **Sampling for traces.** Every request is traced today, which is right
    for a demo and too much for real traffic.
11. **The Node service** through the same release path, if it were to be
    more than a comparison.

## AI tool usage

I built this with **Claude Code** (Anthropic's coding agent) as a pair
programmer, and used it heavily: it wrote the first version of most of the
code, configuration and this documentation.

What was mine: the choices that shaped the result (Go as the primary
service with a Node counterpart, distroless images, ECR, SSM for
deployments, k3d, Kustomize, and using the Floci emulator because I have no
AWS account), and reviewing the work as it went.

How it was kept honest: nothing is in this README because it sounded right.
Every command shown here was run, and the output is in
[`docs/evidence`](docs/evidence) and [`docs/screenshots`](docs/screenshots).
Several things the assistant produced were wrong the first time and were
found by running them: a flaky shutdown test, a deploy script that failed
inside the emulated instance, a rollout demo that printed the wrong version,
and eight linter findings in the Go code. The commit history shows those
fixes.

The bonus items went the same way. Run against the real thing, the tracing
exporter posted to the wrong path and Tempo answered 404; a second
signature on an image was refused by the registry's immutable tags; the
Ansible dry run failed on a machine without the packages; CI could not
resolve an Ansible module that resolved locally; and the cluster's API port
turned out to be open to the internet. Each has its own commit.

[`docs/GUIDE.md`](docs/GUIDE.md) is the walkthrough of how each part works
and why it is built that way, written so that I can explain every part of
this submission.

## Repository layout

```text
apps/go, apps/node        the two services, each with tests and a Dockerfile
docker-compose.yml        the app
docker-compose.monitoring.yml   the six monitoring services
observability/            Prometheus, Loki, Alloy and Grafana configuration
terraform/                bootstrap, shared and app stacks
k8s/                      Kustomize base and overlays
k8s/monitoring/           kube-prometheus-stack values, Tempo, rules, dashboard filter
charts/devops-task/       the Helm chart
ansible/                  hardening and health check playbook
scripts/                  deploy, CI helpers, health check, demos
deploy/                   systemd units and cron entry for the health check
floci/                    the AWS emulator used instead of an AWS account
.github/                  workflows, composite action, Dependabot
docs/                     guide, evidence, screenshots
```
