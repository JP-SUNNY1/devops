# Step-by-step guide

This guide explains how the project was built, one step at a time: what
each part is, why it is there, which file holds it, and how to check that it
works. The [README](../README.md) is the reference for a reviewer; this is
the explanation for someone who wants to understand and rebuild it.

Read it in order. Each step builds on the one before.

- [0. The big picture](#0-the-big-picture)
- [1. The AWS emulator, Floci](#1-the-aws-emulator-floci)
- [2. The application and its container](#2-the-application-and-its-container)
- [3. Terraform: the AWS infrastructure](#3-terraform-the-aws-infrastructure)
- [4. CI/CD: the pipeline](#4-cicd-the-pipeline)
- [5. Kubernetes](#5-kubernetes)
- [6. Observability](#6-observability)
- [7. The health check script](#7-the-health-check-script)
- [8. Git workflow](#8-git-workflow)
- [9. Questions a reviewer may ask](#9-questions-a-reviewer-may-ask)

## 0. The big picture

The task is to take one tiny web service through everything a DevOps
engineer does with a real one:

1. **Package it** so it runs the same everywhere (a container image).
2. **Automate checking and releasing it** (a CI/CD pipeline).
3. **Create the servers it runs on from code** (Terraform).
4. **Run it on Kubernetes** as well, with safe updates.
5. **Make it observable**: metrics, logs, dashboards, alerts.
6. **Watch the server itself** (a health check script).
7. **Explain all of it** (documentation).

The service is deliberately trivial. The work is everything around it.

Words used throughout:

| Word | Meaning |
|------|---------|
| Image | a packaged filesystem with the program and everything it needs |
| Container | a running instance of an image |
| Registry | where images are stored (here: Amazon ECR) |
| Tag | a name for one version of an image, such as `1.0.0` or `sha-3f2a9c1` |
| Pipeline | the automated steps that run on every change |
| State (Terraform) | Terraform's record of what it has created |
| Rollback | going back to the previous working version |

## 1. The AWS emulator, Floci

**The problem.** Step 3 needs AWS, and there is no AWS account.

**The solution.** [Floci](https://github.com/floci-io/floci) is a program
that pretends to be AWS. It listens on port 4566 and answers the same API
calls AWS answers. Terraform and the AWS CLI do not know the difference:
they are simply told to talk to `http://localhost:4566` instead of Amazon.

That one setting is the environment variable `AWS_ENDPOINT_URL`, defined in
[`terraform/floci.env`](../terraform/floci.env). The Terraform code itself
contains nothing about Floci. Point it at a real account and it creates real
resources.

**What Floci does when asked for things:**

| You ask for | Floci does |
|-------------|------------|
| an S3 bucket | stores files in a Docker volume |
| an ECR repository | starts a real Docker registry container |
| an EC2 instance | starts a Docker container from an Amazon Linux image and runs your user data in it |
| an SSM command | runs the command inside that container |
| an IAM role | records it (but does not enforce its permissions) |
| CloudWatch Logs | stores the log lines |

**How it is started:** [`floci/docker-compose.yml`](../floci/docker-compose.yml).
Two details matter:

- The port is published as `127.0.0.1:4566`, not `0.0.0.0:4566`. Floci has
  no login and is given the Docker socket (it needs it to start
  "instances"), so anyone who can reach port 4566 controls the machine. It
  must only ever listen on loopback.
- The version is pinned (`floci/floci:2.6.0`), like every other image.

```bash
make floci-up     # start it
make floci-down   # remove it and everything it created
```

**Be honest about the limits.** An emulator proves that the code is valid
and that the flow works end to end. It does not prove that an IAM policy
denies what it should, because Floci does not enforce policies. The README
lists every such difference.

## 2. The application and its container

### 2.1 What the service does

Three endpoints: `/` returns a JSON greeting with the version, `/health`
says whether the service is alive, `/metrics` exposes numbers for
Prometheus. The primary implementation is Go
([`apps/go`](../apps/go)); a second one in Node.js
([`apps/node`](../apps/node)) behaves identically.

| File | Purpose |
|------|---------|
| `cmd/server/main.go` | starts the server, handles shutdown, and contains the `healthcheck` subcommand |
| `internal/config/config.go` | reads settings from environment variables and validates them |
| `internal/server/server.go` | the routes and the middleware (request id, logging, metrics, panic recovery) |
| `internal/server/metrics.go` | the Prometheus metrics |
| `internal/version/version.go` | version and commit, filled in at build time |

### 2.2 Four ideas in the code

**Configuration from the environment.** The same image runs in every
environment; only variables differ (`PORT`, `LOG_LEVEL`, `APP_ENV`). Invalid
values stop the service at start with a clear message, which is better than
a service that starts and misbehaves.

**Structured logs.** Every log line is one JSON object on stdout:

```json
{"time":"…","level":"INFO","msg":"http_request","method":"GET","route":"/","status":200,"duration_ms":0.07,"request_id":"57cf…"}
```

A machine can filter JSON by field (`status=500`); it cannot reliably do
that with free text. Logs go to stdout because in a container the platform
(Docker, Kubernetes) collects stdout; the application should not manage log
files.

**Graceful shutdown.** When a container is stopped it receives the signal
SIGTERM. A naive program dies instantly and drops the requests it was
serving. This one, on SIGTERM:

1. starts answering `/health` with 503, so load balancers stop sending traffic;
2. stops accepting new connections;
3. lets requests in progress finish (up to `SHUTDOWN_TIMEOUT`);
4. exits with code 0.

This is the reason updates can be zero-downtime later.

**Metrics.** Three are required: a request counter, an error counter, and a
latency histogram. A histogram counts how many requests fell into each
duration bucket (under 1 ms, under 5 ms, …), from which Prometheus can
estimate percentiles such as "95% of requests were faster than X".

One design choice: the `path` label on these metrics is the **route
pattern**, not the raw URL. Every unknown URL becomes `unmatched`. Each
distinct label value creates a new time series; if raw URLs were used, a bot
requesting random paths could create millions of series and exhaust
Prometheus. This problem is called *cardinality*, and it returns in step 6.

### 2.3 The Dockerfile, line by line

[`apps/go/Dockerfile`](../apps/go/Dockerfile) has two stages.

**Stage 1, build.** Starts from the Go compiler image and produces one
binary.

- `FROM … golang:1.27.5-alpine3.25@sha256:…`: the tag is for humans, the
  digest guarantees the exact bytes. A tag can be moved to a different
  image; a digest cannot.
- `COPY go.mod go.sum` and `go mod download` **before** copying the source.
  Docker caches each instruction's result. Dependencies change rarely, so
  this layer is reused and only the last step reruns when code changes.
- `CGO_ENABLED=0` builds a fully static binary that needs no system
  libraries. That is what allows the nearly empty final image.
- `GOOS=${TARGETOS} GOARCH=${TARGETARCH}` cross-compiles. The compiler runs
  on the build machine's own CPU and emits a binary for amd64 or arm64. That
  is why the multi-arch build needs no emulation.
- `-ldflags "-s -w -X …Version=${VERSION}"` strips debug data and stamps the
  version into the binary.

**Stage 2, runtime.** Starts from `distroless/static:nonroot` and copies in
the one binary.

- **Distroless** images contain no shell, no package manager, no utilities.
  An attacker who gets code execution finds nothing to work with, and a
  vulnerability scanner finds almost nothing to report.
- `USER 65532:65532`: not root. If the process is compromised it has no
  privileges inside the container.
- `HEALTHCHECK … CMD ["/server","healthcheck"]`: Docker runs this every 15
  seconds. There is no `curl` in the image, so the binary checks itself.
- `LABEL org.opencontainers.image.*`: standard metadata (source repository,
  version, commit) readable with `docker inspect`.
- `ENTRYPOINT ["/server"]` in list form, so the program is process 1 and
  receives SIGTERM directly. In shell form a shell would be process 1 and
  would not pass the signal on.

The result is **20.7 MB**. A single-stage build on the Go image would be
over 300 MB and would ship a compiler to production.

**`.dockerignore`** is written as an allow-list: `*` excludes everything,
then `!go.mod`, `!cmd/` and so on re-include what the build needs. A new
file (a `.env`, a key) can never be sent to the build by accident.

### 2.4 Compose

[`docker-compose.yml`](../docker-compose.yml) describes how to run the
container: port 8080, a health check, `restart: unless-stopped`, and limits
(half a CPU, 128 MB, 100 processes). It also sets `read_only: true`,
`cap_drop: [ALL]` and `no-new-privileges`. A limit is what stops one
misbehaving container from taking the whole machine down.

### 2.5 Check it

```bash
make test                 # unit tests
docker compose up -d --build
curl localhost:8080/
docker inspect --format '{{.State.Health.Status}}' devops-task-app-1   # healthy
docker compose stop app   # stops in well under a second, exit code 0
```

## 3. Terraform: the AWS infrastructure

Terraform is read before the pipeline, because the pipeline deploys to what
Terraform creates.

### 3.1 Ideas you need

**Infrastructure as code.** Instead of clicking in a console, you describe
what should exist in files. `terraform plan` shows what would change;
`terraform apply` makes it so. The description is reviewed and versioned
like any other code.

**State.** Terraform must remember what it created, so that next time it
can compare. That memory is the state file. If it lives on one laptop,
nobody else can work, and losing it means Terraform forgets everything. So
it is stored remotely, in an S3 bucket.

**Locking.** If two people run `apply` at once, they can corrupt the state.
A lock prevents this. Since Terraform 1.10 the S3 backend can lock by itself
(`use_lockfile = true`): it writes a small `.tflock` object and refuses to
start if one exists.

**Least privilege.** Every identity gets only the permissions it needs.
When something is compromised, the damage is limited to what it could do.

**Instance profile.** An EC2 instance gets AWS permissions through a role
attached to it, not through access keys saved in a file. The credentials
are temporary and rotate automatically.

### 3.2 Three stacks

| Stack | Why it is separate |
|-------|--------------------|
| [`bootstrap`](../terraform/bootstrap) | Creates the state bucket. It cannot store its own state in a bucket that does not exist yet, so its state is local. Run once. |
| [`shared`](../terraform/shared) | Things used by all environments: the ECR repository, and the role GitHub assumes. |
| [`app`](../terraform/app) | One environment: its security group, log group, instance role, instance. Applied once per environment with a different variable file and a different state file. |

Separate state files mean a mistake in staging cannot reach production.

### 3.3 What `terraform/app` creates

Read [`main.tf`](../terraform/app/main.tf) top to bottom:

1. **Security group**, the firewall. Inbound: only the app port. No SSH.
   Outbound: only HTTPS, which the instance needs to reach ECR, SSM and
   CloudWatch.
2. **Log group** `/devops-task/<env>/app` with a retention period. Without
   retention, logs are kept (and paid for) forever.
3. **Instance role** with three permissions: pull from this one ECR
   repository, write to this one log group, and the AWS-managed policy that
   lets SSM manage the instance.
4. **The instance.** The image (AMI) is looked up from a public SSM
   parameter that always points at the current Amazon Linux 2023, instead of
   a hardcoded id that goes stale. `http_tokens = "required"` forces IMDSv2,
   the protected form of the metadata service that hands out the role's
   credentials. The root disk is encrypted.
5. **User data**, the script that runs on first boot
   ([`user_data.sh.tftpl`](../terraform/app/templates/user_data.sh.tftpl)).
   It writes a small settings file, installs two scripts, and runs them:
   - [`bootstrap.sh`](../scripts/ec2/bootstrap.sh) installs and starts Docker;
   - [`deploy.sh`](../scripts/ec2/deploy.sh) (installed as `app-deploy`)
     pulls the image and starts the container.

The container is started with `--log-driver awslogs`, so Docker itself
sends the app's stdout to CloudWatch Logs using the instance role.

### 3.4 Staging and production

Same code, two variable files in [`terraform/app/envs`](../terraform/app/envs).
Production has a larger instance, `info` logging, 30 days of logs and
detailed monitoring; staging is smaller and keeps 7 days. The state key
contains the environment name, so the two never share a state file.

### 3.5 Run it

```bash
make floci-up
make tf-bootstrap           # creates the state bucket
make tf-shared              # ECR repository, OIDC provider, deploy role
make ecr-push               # the instance needs an image to start with
make tf-plan  ENV=staging   # read the plan before applying
make tf-apply ENV=staging
curl localhost:30000/       # Floci forwards a host port to the "instance"
```

Then run `make tf-plan ENV=staging` again. It must say **No changes**. A
plan that keeps wanting to change something means the code and reality
disagree, which is a bug.

## 4. CI/CD: the pipeline

### 4.1 Ideas you need

**CI (continuous integration):** every proposed change is checked
automatically before it is merged. **CD (continuous delivery):** every
merged change is built and released automatically.

**OIDC.** The pipeline must act in AWS. The old way is to store an AWS
access key as a GitHub secret: a long-lived password that works from
anywhere if it leaks. With OIDC, GitHub gives each job a signed token that
says "I am a job of repository X, on branch main". AWS is configured to
trust such tokens *for this repository only* and returns credentials valid
for 15 minutes. There is nothing stored and nothing to leak.

**Why SSM instead of SSH for deploying.** SSH needs an open port and a
private key that the pipeline must hold. SSM Run Command needs neither: the
instance runs an agent that calls out to AWS and asks "any commands for
me?". Permission to send a command is an IAM permission.

### 4.2 On a pull request: `ci.yml`

Four jobs in parallel. Each exists to catch one class of mistake:

| Job | Catches |
|-----|---------|
| Go | formatting, suspicious code (`vet`, `golangci-lint`), failing tests, data races |
| Node | lint errors, failing tests |
| Static | a bad Dockerfile (hadolint), shell bugs (shellcheck), invalid Terraform, Kubernetes manifests that do not match the API, broken alert rules |
| Image | an image that does not build, or contains a CRITICAL vulnerability (Trivy) |

A pull request **cannot** push an image or reach AWS: those jobs do not
exist in this workflow.

### 4.3 On a merge to main: `release.yml`

```
checks  →  build  →  deploy staging  →  deploy production
```

1. **Checks.** Calls `ci.yml` again, so the release is gated by exactly the
   same checks.
2. **Build.** One build for two CPU architectures. The layer cache is saved
   in the GitHub Actions cache, so unchanged layers are not rebuilt.
3. **Tag and push.** See below.
4. **Deploy** to staging, then to production, through
   [`deploy.yml`](../.github/workflows/deploy.yml).

**Tags.** [`scripts/ci/image-tags.sh`](../scripts/ci/image-tags.sh) decides
them:

- `sha-3f2a9c1` on every build. From a running container you can tell the
  exact commit.
- `1.0.0` (from the [`VERSION`](../VERSION) file) once, when that version is
  first built.
- never `latest`: it says nothing about what is inside and silently changes.

The repository's tags are *immutable*: once `1.0.0` exists it cannot be
replaced by different content. To release a new version you change
`VERSION` in a pull request.

### 4.4 What a deployment does

[`deploy.yml`](../.github/workflows/deploy.yml) has three important steps:

1. `scripts/deploy-via-ssm.sh <env> <tag>` finds the instance by its tags,
   sends the command `app-deploy <tag>` through SSM, waits, and prints the
   output.
2. `scripts/smoke-test.sh <url> <version>` calls the service from outside
   and checks that the new version is answering.
3. If the smoke test fails: `scripts/deploy-via-ssm.sh <env> --rollback`.

And `app-deploy` on the instance
([`scripts/ec2/deploy.sh`](../scripts/ec2/deploy.sh)) protects itself:

```
pull image ── fails ──► stop. Old version untouched.
    │
pre-flight: run the new image on the side, wait for healthy
    │            └─ never healthy ──► stop. Old version untouched.
swap the running container
    │
health check on the real port
    │            └─ fails ──► start the previous image again (rollback)
done
```

The pre-flight is the important idea: a broken build is discovered
**before** it replaces the working one.

### 4.5 The emulator and the tunnel

GitHub's runners are on the internet; Floci listens only on the server's
loopback address. The bridge is an SSH tunnel
([`scripts/ci/open-tunnel.sh`](../scripts/ci/open-tunnel.sh)): the runner
connects to the server by SSH and asks it to forward the runner's own
`localhost:4566` to the server's `localhost:4566`. From then on the runner
uses the emulator as if it were local.

The SSH account used for this can do nothing else: no shell, no commands,
and forwarding to that one port only. The server's host key is pinned, so
the runner refuses to connect to an impostor. Setup is described in
[`server-setup.md`](server-setup.md).

With a real AWS account none of this exists: the workflow uses the standard
`configure-aws-credentials` action and talks to AWS directly.

## 5. Kubernetes

### 5.1 Ideas you need

| Object | What it is for |
|--------|----------------|
| Pod | one running copy of the container |
| Deployment | "keep N copies of this pod running, and replace them like this when the image changes" |
| Service | a stable internal address that load-balances across the pods |
| Ingress | routes HTTP from outside the cluster to a Service |
| ConfigMap / Secret | configuration, and sensitive configuration |
| HPA | adds or removes pods based on CPU usage |

**Probes** are how Kubernetes knows a pod's state:

- **readiness**: may this pod receive traffic? If not, it is taken out of
  the Service, but left running.
- **liveness**: is this pod stuck? If so, it is restarted.
- **startup**: give a slow start time before the other two begin.

All three call `/health`.

**Requests and limits.** A *request* is what the pod is guaranteed and what
the scheduler uses to place it. A *limit* is the most it may use. The HPA's
"70% CPU" is 70% of the request, so without requests the HPA cannot work.

### 5.2 The files

[`k8s/base`](../k8s/base) holds the common definition, and each overlay in
[`k8s/overlays`](../k8s/overlays) changes only what differs (image, replica
count, hostname, log level). This tool is Kustomize; it is built into
`kubectl` (`kubectl apply -k`).

In [`deployment.yaml`](../k8s/base/deployment.yaml) look for:

- `strategy.rollingUpdate` with `maxSurge: 1`, `maxUnavailable: 0`: add one
  new pod, wait until it is ready, only then remove an old one.
- `securityContext`: non-root, read-only root filesystem, all capabilities
  dropped, no privilege escalation.
- `lifecycle.preStop.sleep`: a pod being removed waits five seconds before
  it gets SIGTERM, giving the ingress time to stop sending it requests.

**Secrets.** A Kubernetes Secret is only base64-encoded, which is not
encryption, so committing one is committing the secret. The local overlay
generates the Secret from a `secret.env` file that is git-ignored;
[`k8s-up.sh`](../scripts/k8s-up.sh) creates it with a random value.

### 5.3 Run it and prove zero downtime

```bash
make k8s-up                           # k3d cluster + app
./scripts/k8s-rollout-demo.sh 1.0.1   # update, then rollback, under load
make k8s-down
```

The demo script sends requests continuously while Kubernetes replaces the
pods, then counts the failures. The recorded run sent 655
requests and none failed.

## 6. Observability

### 6.1 Three questions, six tools

| Question | Answered by |
|----------|-------------|
| Is it working, and how fast? (metrics) | Prometheus, fed by the app, Node Exporter and cAdvisor |
| What exactly happened? (logs) | Loki, fed by Alloy |
| Show me. | Grafana |

- **Prometheus** *pulls*: every 15 seconds it requests `/metrics` from each
  target and stores the numbers with a timestamp.
- **Node Exporter** turns the host's `/proc` and `/sys` into metrics: CPU,
  memory, disk, network.
- **cAdvisor** does the same per container, by reading the kernel's cgroup
  accounting.
- **Alloy** is the log collector. It asks Docker for the list of containers
  and reads their output.
- **Loki** stores logs. Unlike a search engine it indexes only a few
  *labels* per log stream, not the text, which keeps it cheap.
- **Grafana** queries both and draws dashboards.

Everything is in
[`docker-compose.monitoring.yml`](../docker-compose.monitoring.yml) and
[`observability/`](../observability).

### 6.2 The network

```yaml
networks:
  monitoring:
    internal: true
```

`internal: true` creates a Docker network with no gateway. Containers on it
can talk to each other and to nothing else. Only Grafana has a `ports:`
entry. You can verify that Prometheus is unreachable from the host:
`curl localhost:9090` fails.

### 6.3 Labels and cardinality, again

In Loki each unique combination of label values is a *stream*. A label with
a million possible values (a request id) would create a million streams and
make Loki unusable. So [`config.alloy`](../observability/alloy/config.alloy)
does this to the app's JSON logs:

- `level` (four values) becomes a **label**;
- `route`, `status`, `method`, `request_id` become **structured metadata**:
  stored with each line and filterable, but not part of the index.

Both kinds can be used in a query:

```logql
{service="app", level="error"} | route="/debug/fail"
```

### 6.4 Dashboards as code

Grafana reads its data sources and dashboards from files at start-up
([`observability/grafana/provisioning`](../observability/grafana/provisioning)).
Nothing is created by hand, so a fresh `docker compose up` on any machine
gives the same three dashboards, and a change to a dashboard is a reviewed
change to a JSON file.

### 6.5 Alerts

An alert rule is a query plus a duration:

```yaml
- alert: AppDown
  expr: up{job="app"} == 0
  for: 1m
```

`for: 1m` means the condition must stay true for a minute before the alert
fires. Without it, one lost scrape would page someone. The README explains
the threshold and the `for` of every rule.

### 6.6 See it work

```bash
make up
./scripts/generate-load.sh -d 300 -s   # traffic with an error spike
```

Open Grafana, and watch the error rate rise, the error log lines appear
under it, and `HighErrorRate` go from *pending* to *firing*.

## 7. The health check script

[`scripts/system_health.sh`](../scripts/system_health.sh) is ordinary Bash
with habits that make it safe to run unattended:

- `set -euo pipefail`: stop on any error, on any unset variable, and when
  any command in a pipeline fails. Without it a script continues after a
  failure and reports nonsense.
- **Exit codes with meaning** (0 healthy, 1 warning, 2 critical, 3 could
  not run), so cron, systemd or a monitoring agent can act on the result
  without parsing text.
- **Log rotation built in**, so the log can never fill the disk the script
  is supposed to watch.
- **A lock**, so two runs at once cannot corrupt the log.
- **Inputs are validated**: a threshold of `abc` or `150` is refused with a
  message, not silently treated as zero.

How the numbers are obtained:

| Value | Source | Note |
|-------|--------|------|
| CPU | `/proc/stat`, read twice one second apart | the file holds totals since boot; usage *now* is the difference |
| Memory | `MemAvailable` in `/proc/meminfo` | Linux uses free memory as disk cache; `MemFree` would make every server look full |
| Disk | `df` | pseudo-filesystems are skipped |
| Load | `/proc/loadavg` | shown next to the number of CPU cores, because load 4 means different things on 2 and on 32 cores |
| Top processes | `ps`, sorted by resident memory | |

It is scheduled with a systemd timer
([`deploy/systemd`](../deploy/systemd)) or cron
([`deploy/cron`](../deploy/cron)). The systemd version runs the script as an
unprivileged throw-away user with a read-only filesystem: a monitoring
script does not need root.

```bash
make test-health                          # 39 checks
./scripts/system_health.sh --mem 1; echo $?   # forces a warning: prints [WARNING], exits 1
```

## 8. Git workflow

The history is part of what is assessed.

- **One branch per step** (`feat/go-service`, `feat/terraform-aws`,
  `feat/kubernetes`, `feat/observability`, `feat/health-script`,
  `ci/github-actions`, `docs/readme`), each merged through a pull request,
  so the pipeline checks every step.
- **Small commits that each do one thing**, with messages in the
  [Conventional Commits](https://www.conventionalcommits.org) form:
  `feat(scope): …`, `fix(scope): …`, `ci: …`, `docs: …`. The subject says
  what changed; the body says why.
- **Mistakes are fixed forward** in their own `fix` commits, not hidden.
- **Nothing secret is ever committed**: `.gitignore` covers `.env`, keys,
  Terraform state and `secret.env`.

## 9. Questions a reviewer may ask

**Why Go for the main service?**
It compiles to a single static binary, which gives a 20.7 MB image with no
language runtime to patch. The Node version (261 MB) shows the difference.

**Why distroless and not Alpine?**
No shell and no package manager: a smaller attack surface and fewer scanner
findings. The cost is harder debugging, which is acceptable for a service
that logs and exposes metrics.

**What happens if a deployment is bad?**
Three safety nets, in order. The pre-flight check on the instance rejects an
image that never becomes healthy before it replaces anything. If the swapped
container fails its health check, the script restarts the previous image.
If the pipeline's own smoke test fails, it sends a rollback command.

**Is a deployment to EC2 zero-downtime?**
No. With one instance there is about a second between stopping the old
container and starting the new one. Zero-downtime needs two instances
behind a load balancer. The Kubernetes rollout is zero-downtime, and that
is measured.

**Why are there no AWS keys in GitHub?**
OIDC. GitHub proves the job's identity with a signed token, and AWS returns
credentials that expire in 15 minutes. The role's trust policy accepts only
this repository's `main` branch and its two deploy environments.

**Where is the Terraform state, and what stops two people applying at once?**
In an S3 bucket that is versioned and encrypted. The S3 backend's native
lock file stops concurrent runs; I tested it by creating a lock by hand.

**How do you keep secrets out of the repository?**
`.env` and `secret.env` are git-ignored and only `.example` files are
committed. Grafana will not start without a password from the environment.
In production the Kubernetes Secret would come from AWS Secrets Manager
through the External Secrets Operator.

**Why is `request_id` not a Loki label?**
Every request has a different one. As a label it would create one stream
per request. It is structured metadata instead: still searchable, not
indexed.

**Why does cAdvisor not run privileged?**
I tested without it and the CPU, memory and network metrics still work on a
cgroup v2 host. The price is no OOM-kill event counter. Privileged mode
would give a monitoring tool full control of the host for one metric.

**What does `for: 5m` do on an alert?**
The condition must hold for five minutes before the alert fires. It filters
out short blips at the cost of detecting real problems five minutes later.

**What is not real here?**
AWS. It is the Floci emulator. The code is written for real AWS, but IAM
permissions and the OIDC trust policy are not enforced by the emulator, so
they are reviewed rather than proven. The cost estimate is from list
prices, not a bill.

**What would you do next?**
Alertmanager so that alerts reach a person, TLS and a load balancer in front
of the instance, image signing, and a run against a real AWS account.
