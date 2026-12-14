# Bonus items: step-by-step guide

The plan for the six optional items of the assessment, written **before**
any of them was built, at version 1.1.0:

1. [Image signing with Cosign](#1-image-signing-with-cosign)
2. [Alertmanager routing to Slack or Discord](#2-alertmanager-routing-to-slack-or-discord)
3. [Monitoring stack on Kubernetes (kube-prometheus-stack)](#3-monitoring-stack-on-kubernetes-kube-prometheus-stack)
4. [Tracing with OpenTelemetry and Tempo](#4-tracing-with-opentelemetry-and-tempo)
5. [Helm chart](#5-helm-chart)
6. [Ansible playbook](#6-ansible-playbook)

## Status

Five of the six have since been built and run on the test server. **For
those five, the files in the repository are the truth**, and the README's
[Bonus items](../README.md#bonus-items) section says what was verified.
This document is kept as the plan it was, because the differences between
a plan and what survived contact with a real system are worth seeing.

| Item | Status | The real thing |
|------|--------|----------------|
| 1. Cosign | done, pull request #15 | `scripts/ci/sign-image.sh`, `scripts/ci/verify-image.sh`, `release.yml`, `deploy.yml` |
| 2. Alertmanager | **not done**: section 2 is still a plan that has not been run | |
| 3. kube-prometheus-stack | done, pull requests #14 and #17 | `k8s/monitoring/`, `scripts/k8s-stack-up.sh` |
| 4. Tracing | done, pull requests #13 and #14 | `apps/go/internal/tracing/`, `k8s/monitoring/tempo.yaml` |
| 5. Helm chart | done, pull request #12 | `charts/devops-task/` |
| 6. Ansible | done, pull request #16 | `ansible/` |

### Where the plan was wrong or incomplete

Found by running it:

**Cosign**
- The plan signed the digest reported by the build step and skipped signing
  on a re-run. The implementation asks the registry for the digest and
  **verifies before signing**: with immutable tags the registry refuses a
  second signature on the same digest, and a re-run after a failed signing
  step must still sign.
- `--recursive` was dropped. One signature on the index digest covers the
  platform images, which the index lists by digest.
- Signing and verifying moved into two scripts so the same check runs in
  the build job and in every deployment.

**kube-prometheus-stack**
- It is a cluster of its own (`devops-stack`), not an add-on to the
  `make k8s-up` cluster, and the application is installed from the Helm
  chart, so its `ServiceMonitor` comes from the chart.
- The plan installed the chart's Alertmanager. It is disabled (item 2 is
  not done), and so are the chart's rules that complain when no
  Alertmanager is connected; one of them fired permanently at first.
- Prometheus is created by the operator *after* Helm finishes, so `--wait`
  does not cover it. The script waits for it separately.
- k3d publishes the Kubernetes API on every address unless told otherwise.
  The script now passes `--api-port 127.0.0.1:…`.
- Tempo runs in the cluster as a StatefulSet. The plan had it only in the
  Compose stack.

**Tracing**
- The plan let the exporter read `OTEL_EXPORTER_OTLP_ENDPOINT` itself,
  which adds the right path. The implementation validates the variable in
  `config.Load` and passes it on explicitly, and its first version forgot
  that the variable is a *base* URL: spans were posted to `/` and Tempo
  answered 404 until `/v1/traces` was appended.
- The span name comes from a span-name formatter, not from renaming the
  span in the handler: `otelhttp` names the span a second time after the
  router has matched.
- Compose, Loki's log-to-trace link and Alloy (steps 4.7 to 4.9) were not
  done. Tracing is shown in the Kubernetes stack only.

**Helm**
- Built as planned. Added later: the `tracing.endpoint` value.

**Ansible**
- A dry run on a machine without fail2ban and ufw failed, because
  `--check` installs nothing and the next tasks had nothing to inspect.
  Those tasks are now skipped in that one situation, and the dry run says
  so.
- `hardening_manage_ssh` was added, for a server whose login method must
  not change.
- In CI, `ansible-lint` needs the collections installed first; it does not
  fetch them.

> Tool versions in this document were looked up on 2026-12-14. Every
> section ends with a "Check on the first run" list. For section 2 that
> list is still ahead of you.

## How to work through it

- One item, one branch, one pull request. The pull request checks in
  `.github/workflows/ci.yml` run on each, and a merge to `main` that touches
  anything except Markdown and `docs/` triggers a release to staging and
  production.
- Each item is independent. A sensible order, cheapest first:

  | Order | Item | Rough effort | Touches the release pipeline? |
  |-------|------|--------------|-------------------------------|
  | 1 | Alertmanager (2) | 1 to 2 hours | no |
  | 2 | Helm chart (5) | 2 to 3 hours | no |
  | 3 | Ansible (6) | 2 to 3 hours | no |
  | 4 | Cosign (1) | 2 hours, plus debugging against the emulator | **yes** |
  | 5 | kube-prometheus-stack (3) | 2 hours | no |
  | 6 | Tracing (4) | 3 to 4 hours | changes the app image |

- When an item is done: add its evidence under `docs/evidence/`, describe it
  in the README, and remove it from "What I would improve with more time".

---

## 1. Image signing with Cosign

> **Built.** See [Status](#status) for what changed; the scripts in `scripts/ci/` are the reference.

**Goal.** Every image the pipeline pushes is signed, and a deployment refuses
an image that was not signed by this repository's release workflow.

**How it works.** Cosign "keyless" signing needs no key to store:

1. The build job asks GitHub for a short-lived OIDC token (the job already
   has `id-token: write` for AWS).
2. Sigstore's certificate authority (Fulcio) exchanges it for a certificate
   valid for ten minutes. The certificate names the workflow that asked:
   `https://github.com/JP-SUNNY1/devops/.github/workflows/release.yml@refs/heads/main`.
3. Cosign signs the image **digest**, stores the signature in the registry
   next to the image, and records it in Sigstore's public transparency log
   (Rekor).
4. Anyone can later verify: "this digest was signed by that workflow on that
   branch".

The repository is public, so nothing new becomes public through the
transparency log.

### Step 1.1: Give the build step an id

In `.github/workflows/release.yml`, the step "Build (and push) the
multi-arch image" needs an id, so the next step can read the digest it
pushed:

```yaml
      - name: Build (and push) the multi-arch image
        id: build
        if: steps.tags.outputs.already_published != 'true'
        uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
```

### Step 1.2: Install Cosign and sign

Add these two steps directly after the build step, in the same job:

```yaml
      - name: Install Cosign
        if: env.PUSH_ENABLED == 'true' && steps.tags.outputs.already_published != 'true'
        uses: sigstore/cosign-installer@881c63bd87e38389154debd8331404ce7ca8a3ab # v4.1.4
        with:
          cosign-release: v3.1.6

      # Keyless: the signature is tied to this workflow's OIDC identity, so
      # there is no signing key to store or leak. The digest is signed, not
      # a tag: a tag can be moved, a digest cannot. --recursive also signs
      # each platform image behind the multi-arch index.
      - name: Sign the image
        if: env.PUSH_ENABLED == 'true' && steps.tags.outputs.already_published != 'true'
        env:
          IMAGE: ${{ steps.tags.outputs.repository }}@${{ steps.build.outputs.digest }}
          # The emulator's registry speaks plain HTTP; real ECR never needs this.
          ALLOW_HTTP: ${{ vars.AWS_ENDPOINT_URL != '' }}
        run: cosign sign --yes --recursive --allow-http-registry="$ALLOW_HTTP" "$IMAGE"
```

Cosign reads the registry credentials that the earlier "Log in to the
registry" step saved, so no extra login is needed. The runner must reach
`fulcio.sigstore.dev` and `rekor.sigstore.dev`, which GitHub-hosted runners
can.

### Step 1.3: Verify before deploying

In `.github/workflows/deploy.yml`, add these steps between "Connect to AWS"
and "Release on the instance (SSM Run Command)":

```yaml
      - name: Install Cosign
        uses: sigstore/cosign-installer@881c63bd87e38389154debd8331404ce7ca8a3ab # v4.1.4
        with:
          cosign-release: v3.1.6

      # Refuse to release an image that this repository's release workflow
      # did not sign on main. Runs before anything changes on the instance.
      - name: Verify the image signature
        env:
          ECR_REPOSITORY: ${{ vars.ECR_REPOSITORY }}
          ALLOW_HTTP: ${{ vars.AWS_ENDPOINT_URL != '' }}
        run: |
          repository="$(aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" \
            --query 'repositories[0].repositoryUri' --output text)"
          aws ecr get-login-password | docker login --username AWS --password-stdin "${repository%%/*}"
          cosign verify \
            --certificate-oidc-issuer https://token.actions.githubusercontent.com \
            --certificate-identity "https://github.com/${GITHUB_REPOSITORY}/.github/workflows/release.yml@refs/heads/main" \
            --allow-http-registry="$ALLOW_HTTP" \
            "${repository}:${IMAGE_TAG}" > /dev/null
          echo "signature verified for ${IMAGE_TAG}"
```

Two consequences to state in the README:

- Tags pushed before signing existed (`1.0.0`, every `sha-…` up to this
  change, and the test image `test-nosmoke`) are unsigned and can no longer
  be released through the workflow. That is the intended behaviour.
- `app-deploy --rollback` on the instance does not go through this check: it
  restarts the image that was running before, which was verified when it was
  first released.

### Step 1.4: Prove it

1. Merge. The release run must show "Sign the image" green in the build job
   and "signature verified for sha-…" in both deploy jobs.
2. Start the *Deploy* workflow by hand on staging with image tag
   `test-nosmoke`. It must fail at "Verify the image signature" with "no
   matching signatures", and staging must keep serving.
3. Save the relevant log lines as `docs/evidence/pipeline-signing.txt`.

### Step 1.5: Document

Add to the README's "Security considerations": what is signed (the digest),
with what identity (the release workflow on `main`), where it is checked
(before every release), and what is not covered (see below).

On a real cluster the check belongs at admission as well, so that nothing
unsigned can run no matter how it was deployed: Kyverno's `verifyImages`
rule or the Sigstore policy-controller, with the same issuer and identity.

### Check on the first run

- **Immutable tags.** The ECR repository refuses to overwrite a tag. Cosign
  stores signatures either through the registry's OCI 1.1 "referrers" API or,
  when the registry lacks it, under a tag derived from the digest
  (`sha256-<digest>`). If the emulator's registry falls back to tags and a
  step fails with *"cannot be overwritten because the tag is immutable"*, the
  cause is a second write to that derived tag (for example `--recursive`
  signing several manifests). Options: drop `--recursive`, or sign into a
  separate repository by setting `COSIGN_REPOSITORY` to a second ECR
  repository created without immutability.
- **Plain HTTP.** If Cosign refuses the emulator's registry despite
  `--allow-http-registry`, add `--allow-insecure-registry` as well.
- **Identity string.** If verification fails with "none of the expected
  identities matched", print the certificate with
  `cosign verify --certificate-identity-regexp '.*' --certificate-oidc-issuer https://token.actions.githubusercontent.com <image>`
  and copy the exact identity from the output.
- **SBOM.** BuildKit already attaches an SBOM to the image
  (`sbom: true` in the build step). Signing that as a Cosign attestation
  (`cosign attest --type spdxjson`) is a further step, not needed for this
  item.

---

## 2. Alertmanager routing to Slack or Discord

> **Not built.** This section has not been run.

**Goal.** The eight alert rules in
`observability/prometheus/rules/alerts.yml` already fire inside Prometheus.
Alertmanager turns a firing alert into a chat message, grouped and
de-duplicated.

### Step 2.1: Create a webhook

- **Slack:** create an app at api.slack.com/apps, enable *Incoming
  Webhooks*, add one to a channel. The URL starts with
  `https://hooks.slack.com/services/`.
- **Discord:** channel settings, *Integrations*, *Webhooks*, *New Webhook*,
  *Copy Webhook URL*.

The URL is a secret: anyone who has it can post to the channel.

### Step 2.2: Add the variable

In `.env.example`, and with the real value in your git-ignored `.env`:

```bash
# --- Alertmanager (required by docker-compose.monitoring.yml) ---
# Slack or Discord incoming webhook. Treat it as a password.
ALERT_WEBHOOK_URL=
```

### Step 2.3: Write the Alertmanager configuration

Create `observability/alertmanager/alertmanager.yml`. Alertmanager does not
expand environment variables in its configuration, so the URL is read from a
file that Docker Compose mounts as a secret.

```yaml
# Routing: which alerts go where, and how often.
route:
  receiver: chat
  # One message per alert name and severity, not one per instance.
  group_by: [alertname, severity]
  # Wait this long for related alerts before the first message.
  group_wait: 30s
  # A group that is already firing sends updates at most this often.
  group_interval: 5m
  # Remind while an alert keeps firing.
  repeat_interval: 4h
  routes:
    # Critical alerts are repeated more often.
    - matchers:
        - severity="critical"
      repeat_interval: 1h

# When the app is down, its error-rate and latency alerts are noise.
inhibit_rules:
  - source_matchers:
      - alertname="AppDown"
    target_matchers:
      - alertname=~"HighErrorRate|HighLatencyP95"

receivers:
  - name: chat
    # --- Slack: keep this block, delete the Discord one ---
    slack_configs:
      - api_url_file: /run/secrets/alert_webhook_url
        channel: "#alerts"
        send_resolved: true
        title: '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.severity }})'
        text: >-
          {{ range .Alerts }}{{ .Annotations.summary }}
          {{ .Annotations.description }}
          {{ end }}
    # --- Discord: keep this block, delete the Slack one ---
    discord_configs:
      - webhook_url_file: /run/secrets/alert_webhook_url
        send_resolved: true
        title: '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.severity }})'
        message: >-
          {{ range .Alerts }}{{ .Annotations.summary }}
          {{ .Annotations.description }}
          {{ end }}
```

The labels and annotations used here (`severity`, `summary`, `description`)
are the ones the existing rules already set.

### Step 2.4: Add the service to `docker-compose.monitoring.yml`

```yaml
  alertmanager:
    <<: *hardening
    image: prom/alertmanager:v0.35.1
    command:
      - --config.file=/etc/alertmanager/alertmanager.yml
      - --storage.path=/alertmanager
    volumes:
      - ./observability/alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro
      - alertmanager-data:/alertmanager
    secrets:
      - alert_webhook_url
    # Two networks: `monitoring` so Prometheus can reach it, `default` so it
    # can reach Slack or Discord. The monitoring network is internal and has
    # no route to the internet. No port is published to the host.
    networks:
      - default
      - monitoring
    read_only: true
    deploy:
      resources:
        limits:
          cpus: "0.25"
          memory: 128M
```

At the bottom of the same file:

```yaml
secrets:
  alert_webhook_url:
    environment: ALERT_WEBHOOK_URL

volumes:
  prometheus-data:
  loki-data:
  grafana-data:
  alloy-data:
  alertmanager-data:
```

Add `- alertmanager` to the `depends_on` list of the `prometheus` service
(create the list if it does not exist).

### Step 2.5: Point Prometheus at it

In `observability/prometheus/prometheus.yml`, after `rule_files`:

```yaml
alerting:
  alertmanagers:
    - static_configs:
        - targets: ["alertmanager:9093"]
```

and one more scrape job, so the existing `MonitoringTargetDown` rule also
watches Alertmanager:

```yaml
  - job_name: alertmanager
    static_configs:
      - targets: ["alertmanager:9093"]
```

### Step 2.6: Check the configuration

```bash
docker run --rm --entrypoint amtool \
  -v "$PWD/observability/alertmanager:/cfg:ro" \
  prom/alertmanager:v0.35.1 check-config /cfg/alertmanager.yml
```

Add the same command to the "Prometheus configuration and alert rules" step
of the lint job in `.github/workflows/ci.yml`, so a broken routing file
fails the pull request.

### Step 2.7: Prove it

```bash
make up
# an error spike; HighErrorRate fires after its 5-minute `for`
./scripts/generate-load.sh -d 420 -r 20 -e 30
```

Faster, without waiting for a rule: send a hand-made alert.

```bash
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml exec alertmanager \
  amtool alert add TestAlert severity=warning \
  --annotation=summary="Test from amtool" --alertmanager.url=http://localhost:9093
```

Take a screenshot of the firing message and of the "resolved" message, save
them under `docs/screenshots/`, and add an "Alert routing" paragraph to the
README's Step 5 with the reasoning for `group_wait`, `group_interval`,
`repeat_interval` and the inhibit rule.

### Check on the first run

- **Secret file permissions.** Alertmanager runs as user `nobody`. If its
  log says *permission denied* for `/run/secrets/alert_webhook_url`, switch
  the secret from `environment:` to `file: ./secrets/alert_webhook_url`
  (a git-ignored file, mode 644) or add `mode: 0444` in the service's long
  secret syntax.
- **Empty variable.** Compose is expected to refuse to start when
  `ALERT_WEBHOOK_URL` is unset, which is the wanted behaviour, like the
  Grafana password. If it starts anyway with an empty secret, Alertmanager
  logs a failed notification instead; either way set the variable first.
- **Read-only root.** If Alertmanager fails to start with a write error
  outside `/alertmanager`, remove `read_only: true` for this one service and
  note why.
- **Slack `channel`.** Webhooks created through a Slack app post to the
  channel chosen when the webhook was made and ignore this field; it is kept
  because older webhooks need it.

---

## 3. Monitoring stack on Kubernetes (kube-prometheus-stack)

> **Built.** See [Status](#status) for what changed; `scripts/k8s-stack-up.sh` is the reference.

**Goal.** The k3d cluster from `make k8s-up` gets its own Prometheus,
Alertmanager and Grafana, installed with the community Helm chart, scraping
the app through a `ServiceMonitor`.

The chart installs the **Prometheus Operator**. Instead of editing a
`prometheus.yml`, you create small Kubernetes objects and the operator
writes the configuration: a `ServiceMonitor` says "scrape this Service", a
`PrometheusRule` holds alert rules.

It needs roughly 1.5 to 2 GB of free memory on the machine running k3d.

### Step 3.1: Install Helm

Helm 4.3.3, from https://helm.sh/docs/intro/install/. Check with
`helm version`.

### Step 3.2: Write the values file

Create `k8s/monitoring/kube-prometheus-stack-values.yaml`:

```yaml
# Values for the kube-prometheus-stack chart on the local k3d cluster.

# k3s runs the control plane as one process and does not expose these
# components separately. Left enabled, their targets and alerts would be
# permanently "down".
kubeControllerManager:
  enabled: false
kubeScheduler:
  enabled: false
kubeProxy:
  enabled: false
kubeEtcd:
  enabled: false

prometheus:
  prometheusSpec:
    retention: 7d
    retentionSize: 2GB
    # By default the operator only picks up ServiceMonitors and rules that
    # carry this Helm release's label. `false` makes it pick up all of them,
    # including the app's, which is deployed separately.
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    resources:
      requests:
        cpu: 100m
        memory: 400Mi
      limits:
        memory: 1Gi

grafana:
  # Credentials come from a Secret created in step 3.3, not from this file.
  admin:
    existingSecret: grafana-admin
    userKey: admin-user
    passwordKey: admin-password
  ingress:
    enabled: true
    ingressClassName: traefik
    hosts:
      - grafana.localhost
  # The sidecar loads every ConfigMap labelled grafana_dashboard=1 as a
  # dashboard: dashboards stay in git.
  sidecar:
    dashboards:
      enabled: true
      label: grafana_dashboard
      labelValue: "1"
      searchNamespace: ALL

alertmanager:
  alertmanagerSpec:
    resources:
      requests:
        cpu: 10m
        memory: 32Mi
```

### Step 3.3: Install

```bash
kubectl config use-context k3d-devops-task

kubectl create namespace monitoring
kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --version 96.2.1 \
  --namespace monitoring \
  --values k8s/monitoring/kube-prometheus-stack-values.yaml \
  --wait --timeout 10m
```

The chart version is pinned, like every image in this repository.

The `monitoring` namespace must **not** get the `restricted` Pod Security
label that `devops-task` has: node-exporter needs host access, for the same
reasons explained for the Compose stack.

### Step 3.4: Scrape the app

Create `k8s/monitoring/servicemonitor.yaml`:

```yaml
# Tells the Prometheus Operator to scrape the app's Service.
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: devops-task
  namespace: devops-task
spec:
  selector:
    matchLabels:
      # The label Kustomize puts on every object of the app (k8s/base).
      app.kubernetes.io/part-of: devops-task
  endpoints:
    - port: http
      path: /metrics
      interval: 15s
```

```bash
kubectl apply -f k8s/monitoring/servicemonitor.yaml
```

### Step 3.5: Alert rules for the app

The rules in `observability/prometheus/rules/alerts.yml` select
`job="app"`. On Kubernetes the operator sets `job` to the Service name,
`devops-task`. Host and container alerts are not copied: the chart ships its
own, better-tested set for nodes, pods and the kubelet.

Create `k8s/monitoring/prometheusrule.yaml`:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: devops-task
  namespace: devops-task
spec:
  groups:
    - name: devops-task.application
      rules:
        - alert: AppDown
          # No pod of the app can be scraped. With two or more replicas,
          # a single failed pod is handled by Kubernetes and is not a page.
          expr: absent(up{job="devops-task"} == 1)
          for: 1m
          labels:
            severity: critical
          annotations:
            summary: No devops-task pod is answering scrapes
        - alert: HighErrorRate
          expr: |
            (
              sum(rate(http_request_errors_total{job="devops-task"}[5m]))
              /
              sum(rate(http_requests_total{job="devops-task"}[5m]))
            ) > 0.05
            and
            sum(rate(http_requests_total{job="devops-task"}[5m])) > 0.1
          for: 5m
          labels:
            severity: critical
          annotations:
            summary: More than 5% of requests are failing
```

```bash
kubectl apply -f k8s/monitoring/prometheusrule.yaml
```

### Step 3.6: The Application dashboard

The dashboard JSON also selects `job="app"`. Make a Kubernetes copy with the
job name replaced, and load it through the sidecar:

```bash
sed 's/job=\\"app\\"/job=\\"devops-task\\"/g' \
  observability/grafana/dashboards/application.json > /tmp/application-k8s.json

kubectl -n monitoring create configmap dashboard-devops-task \
  --from-file=application.json=/tmp/application-k8s.json \
  --dry-run=client -o yaml > k8s/monitoring/dashboard-configmap.yaml
kubectl apply -f k8s/monitoring/dashboard-configmap.yaml
kubectl -n monitoring label configmap dashboard-devops-task grafana_dashboard=1
```

The Loki panels on that dashboard stay empty: this chart has no log
storage. Adding the `grafana/loki` and `grafana/alloy` charts is the next
step if logs are wanted in the cluster too.

### Step 3.7: Prove it

```bash
# Targets: the app's pods must be listed as UP under serviceMonitor/devops-task/devops-task
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090 &
curl -s 'http://localhost:9090/api/v1/query?query=up{job="devops-task"}' | jq '.data.result[].value[1]'

# Grafana through the cluster's ingress (port 8088 is the one k8s-up.sh publishes)
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
# then open http://grafana.localhost:8088
```

Save the output and a screenshot, and add two Makefile targets
(`k8s-monitoring-up`, `k8s-monitoring-down` with
`helm uninstall monitoring -n monitoring`) so a reviewer can repeat it.

### Check on the first run

- **Service names.** `monitoring-kube-prometheus-prometheus` follows from
  the release name `monitoring`. If the port-forward fails, list them with
  `kubectl -n monitoring get svc`.
- **ServiceMonitor not picked up.** Check that the Service really carries
  the label: `kubectl -n devops-task get svc devops-task --show-labels`.
- **node-exporter pods pending or crashing on k3d.** k3d nodes are
  containers; if the mount propagation error appears, add
  `prometheus-node-exporter: { hostRootFsMount: { enabled: false } }` to the
  values file.
- **Data source uid.** The dashboard JSON refers to the Prometheus data
  source by uid `prometheus`, which is also what this chart uses. If the
  panels say "data source not found", compare with Grafana's
  *Connections, Data sources* page.

---

## 4. Tracing with OpenTelemetry and Tempo

> **Built** for the Go service and the Kubernetes stack. See [Status](#status) for what changed.

**Goal.** Every request produces a trace. The trace id is written into the
request's log line, so in Grafana you can jump from a log line to the trace
and back.

**Design.** The Go service sends spans with OTLP over HTTP straight to
Tempo on the internal monitoring network. Tracing is **off unless
`OTEL_EXPORTER_OTLP_ENDPOINT` is set**, so the plain `docker compose up`,
the unit tests, the EC2 deployment and the Kubernetes manifests behave
exactly as before.

### Step 4.1: Add the libraries

```bash
cd apps/go
go get go.opentelemetry.io/otel@v1.48.0 \
       go.opentelemetry.io/otel/sdk@v1.48.0 \
       go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp@v1.48.0 \
       go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp@latest
go mod tidy
```

Commit `go.mod` and `go.sum`; they pin the exact versions.

### Step 4.2: Create `apps/go/internal/tracing/tracing.go`

```go
// Package tracing sets up OpenTelemetry tracing. It is a no-op unless an
// OTLP endpoint is configured, so the service runs unchanged without a
// trace backend.
package tracing

import (
	"context"
	"fmt"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
)

// Setup configures the global tracer provider and returns a function that
// flushes and stops it. The exporter reads its target from the standard
// OTEL_EXPORTER_OTLP_ENDPOINT variable; the sampler can be changed with
// OTEL_TRACES_SAMPLER and OTEL_TRACES_SAMPLER_ARG.
func Setup(ctx context.Context, getenv func(string) string, service, version, environment string) (func(context.Context) error, error) {
	if getenv("OTEL_EXPORTER_OTLP_ENDPOINT") == "" {
		return func(context.Context) error { return nil }, nil
	}

	exporter, err := otlptracehttp.New(ctx)
	if err != nil {
		return nil, fmt.Errorf("create OTLP exporter: %w", err)
	}
	res, err := resource.New(ctx, resource.WithAttributes(
		attribute.String("service.name", service),
		attribute.String("service.version", version),
		attribute.String("deployment.environment.name", environment),
	))
	if err != nil {
		return nil, fmt.Errorf("describe the service: %w", err)
	}

	provider := sdktrace.NewTracerProvider(
		// Batches spans and sends them in the background, so a slow or
		// absent trace backend never slows a request down.
		sdktrace.WithBatcher(exporter),
		sdktrace.WithResource(res),
	)
	otel.SetTracerProvider(provider)
	// W3C `traceparent` header: join a trace started by a caller.
	otel.SetTextMapPropagator(propagation.TraceContext{})
	return provider.Shutdown, nil
}
```

### Step 4.3: Start and stop it in `apps/go/cmd/server/main.go`

In `run`, directly after the `logger := …` statement:

```go
	shutdownTracing, err := tracing.Setup(ctx, getenv, "devops-task", version.Version, cfg.Environment)
	if err != nil {
		return fmt.Errorf("tracing: %w", err)
	}
	// Flush the spans of the last requests before the process exits.
	defer func() {
		flushCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := shutdownTracing(flushCtx); err != nil {
			logger.Warn("tracing shutdown", "error", err.Error())
		}
	}()
```

and add the import `"github.com/jp-sunny1/devops/apps/go/internal/tracing"`.

### Step 4.4: Create spans in `apps/go/internal/server/server.go`

In `New`, replace the line that builds the handler chain:

```go
	// otelhttp sits outside `observe` so that the log line written by
	// `observe` can include the trace id. Health checks and metric scrapes
	// are not traced: they are frequent and never interesting.
	traced := otelhttp.NewHandler(s.observe(s.recoverPanic(mux)), "http.server",
		otelhttp.WithFilter(func(r *http.Request) bool {
			return r.URL.Path != "/health" && r.URL.Path != "/metrics"
		}),
	)
	s.handler = s.withRequestID(traced)
```

In `observe`, after the request has been served and `route` is known:

```go
		// Name the span after the matched route ("GET /"), not the raw
		// path: span names, like metric labels, must stay low-cardinality.
		span := trace.SpanFromContext(r.Context())
		span.SetName(r.Method + " " + route)
```

and add one attribute to the access-log call, next to `request_id`:

```go
			slog.String("trace_id", traceID(r)),
```

with this helper at the bottom of the file:

```go
// traceID returns the request's trace id, or "" when it is not traced.
func traceID(r *http.Request) string {
	sc := trace.SpanContextFromContext(r.Context())
	if !sc.IsValid() {
		return ""
	}
	return sc.TraceID().String()
}
```

Imports to add:
`"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"` and
`"go.opentelemetry.io/otel/trace"`.

### Step 4.5: Test

- `make test-go` and `make lint-go` must still pass: without the endpoint
  variable nothing is exported.
- Add `apps/go/internal/tracing/tracing_test.go` with one test: `Setup` with
  an empty endpoint returns a shutdown function that returns `nil`.
- Add a server test: a request to `/` logs a `trace_id` field (it is the
  empty string when no provider is installed, which is the assertion).

### Step 4.6: Tempo configuration

Create `observability/tempo/tempo.yml` (based on the single-binary example
in the Tempo 3.1.2 repository):

```yaml
server:
  http_listen_port: 3200
  log_level: info

# Where the app sends spans: OTLP over HTTP.
distributor:
  receivers:
    otlp:
      protocols:
        http:
          endpoint: "0.0.0.0:4318"

storage:
  trace:
    backend: local
    wal:
      path: /var/tempo/wal
    local:
      path: /var/tempo/blocks

overrides:
  defaults:
    compaction:
      # Explicit retention, like Prometheus (15d) and Loki (7d). Traces are
      # the bulkiest signal and the least useful when old.
      block_retention: 72h

usage_report:
  reporting_enabled: false
```

### Step 4.7: Compose

In `docker-compose.monitoring.yml`, add the service:

```yaml
  tempo:
    <<: *hardening
    image: grafana/tempo:3.1.2
    command:
      - -target=all
      - -config.file=/etc/tempo/tempo.yml
    volumes:
      - ./observability/tempo/tempo.yml:/etc/tempo/tempo.yml:ro
      - tempo-data:/var/tempo
    networks:
      - monitoring
    read_only: true
    deploy:
      resources:
        limits:
          cpus: "0.50"
          memory: 512M
```

add `tempo-data:` under `volumes:`, add `- tempo` to Grafana's `depends_on`,
and turn tracing on for the app in the same file (the base
`docker-compose.yml` stays untouched):

```yaml
  app:
    environment:
      OTEL_EXPORTER_OTLP_ENDPOINT: http://tempo:4318
      # Keep every trace locally. In production sample, for example
      # OTEL_TRACES_SAMPLER=parentbased_traceidratio with ARG 0.1.
    networks:
      - default
      - monitoring
```

Add a scrape job for Tempo's own metrics to `prometheus.yml`:

```yaml
  - job_name: tempo
    static_configs:
      - targets: ["tempo:3200"]
```

### Step 4.8: Grafana data source and log-to-trace link

In `observability/grafana/provisioning/datasources/datasources.yml`, add
Tempo and extend Loki:

```yaml
  - name: Loki
    uid: loki
    type: loki
    access: proxy
    url: http://loki:3100
    editable: false
    jsonData:
      maxLines: 1000
      # Turns the trace_id of a log line into a link that opens the trace.
      derivedFields:
        - name: trace
          matcherType: label
          matcherRegex: trace_id
          url: "$${__value.raw}"
          datasourceUid: tempo

  - name: Tempo
    uid: tempo
    type: tempo
    access: proxy
    url: http://tempo:3200
    editable: false
    jsonData:
      # From a span to the log lines of the same trace.
      tracesToLogsV2:
        datasourceUid: loki
        filterByTraceID: false
        customQuery: true
        query: '{service="app"} | trace_id="$${__trace.traceId}"'
```

### Step 4.9: Alloy

In `observability/alloy/config.alloy`, add `trace_id` in two places of the
existing `stage.match` block: the `stage.json` expressions

```alloy
        trace_id   = "trace_id",
```

and the `stage.structured_metadata` values

```alloy
        trace_id   = "",
```

It is structured metadata, **not a label**: a trace id is different for
every request, and a label with unbounded values would create one log
stream per request. This is the same reasoning as for `request_id`.

### Step 4.10: Prove it

```bash
make up
./scripts/generate-load.sh -d 60 -r 10 -e 10
```

1. Grafana, *Explore*, Tempo, *Search*: traces named `GET /` appear.
2. *Explore*, Loki, `{service="app"} | status="500"`: open a line, click
   the `trace` link, the trace opens beside it.
3. Screenshot both, add a "Tracing" paragraph to the README's Step 5 and a
   third arrow (app to Tempo to Grafana) to the observability diagram.

### Check on the first run

- **Tempo volume ownership.** Tempo runs as a non-root user. If it exits
  with *permission denied* under `/var/tempo`, the named volume is owned by
  root. This is the same problem Alloy had in this project; fix it the same
  way (remove the volume so it is recreated from the image's directory) or
  add a one-shot init container that runs `chown`.
- **Retention key.** Tempo 3 replaced the old `compactor` block. The
  setting above is the documented per-tenant override; confirm in Tempo's
  start-up log or at `http://tempo:3200/status/config` that
  `block_retention` is 72h.
- **Read-only root.** If Tempo writes outside `/var/tempo`, add
  `tmpfs: [/tmp]` as the Loki service does.
- **Span name.** `SetName` after the handler has run relies on `route`
  being computed in `observe` the way it is today (`routeLabel(r)`).
  Unmatched paths must show as one span name, not one per path.
- **Derived field on structured metadata.** `matcherType: label` is the
  form that matches structured metadata. If no link appears, check in
  *Explore* that `trace_id` is listed among the line's fields.
- **Image size and scan.** The new libraries enlarge the binary. Update the
  image size stated in the README and expect Trivy to scan more modules.

---

## 5. Helm chart

> **Built** as planned: `charts/devops-task/`.

**Goal.** The same Kubernetes objects as `k8s/base`, packaged as a chart
with one values file per environment.

**Decide first which is the source of truth.** Two definitions of the same
deployment drift apart. Either keep Kustomize as the one that is used and
present the chart as the packaged alternative, or switch `make k8s-up` to
the chart and delete the overlays. State the choice in the README.

### Step 5.1: Layout

```text
charts/devops-task/
├── Chart.yaml
├── values.yaml              # defaults (local cluster)
├── values-staging.yaml
├── values-production.yaml
└── templates/
    ├── _helpers.tpl
    ├── configmap.yaml
    ├── deployment.yaml
    ├── hpa.yaml
    ├── ingress.yaml
    ├── pdb.yaml
    ├── service.yaml
    ├── serviceaccount.yaml
    └── NOTES.txt
```

### Step 5.2: `Chart.yaml`

```yaml
apiVersion: v2
name: devops-task
description: The DevOps Task web service
type: application
# Version of the chart itself. Bump on every chart change.
version: 0.1.0
# Version of the application it deploys by default; matches the VERSION file.
appVersion: "1.1.0"
```

### Step 5.3: `values.yaml`

Every number is the one `k8s/base` uses today.

```yaml
image:
  repository: devops-task-go
  # Defaults to the chart's appVersion.
  tag: ""
  pullPolicy: IfNotPresent

replicaCount: 2

# Non-secret configuration, rendered into a ConfigMap.
config:
  PORT: "8080"
  APP_ENV: local
  LOG_LEVEL: debug
  SHUTDOWN_TIMEOUT: 10s

# Name of a Secret that already exists in the namespace, with the key
# `debug-token`. The chart never creates it, so no secret value can end up
# in a values file. Optional: without it the debug endpoint stays disabled.
existingSecret: app-secrets

resources:
  requests:
    cpu: 50m
    memory: 32Mi
  limits:
    cpu: 250m
    memory: 128Mi

service:
  port: 80

ingress:
  enabled: true
  className: traefik
  host: devops-task.localhost

autoscaling:
  enabled: true
  minReplicas: 2
  maxReplicas: 6
  targetCPUUtilizationPercentage: 70

podDisruptionBudget:
  minAvailable: 1
```

### Step 5.4: Environment values

`values-staging.yaml`:

```yaml
image:
  repository: 000000000000.dkr.ecr.us-east-1.amazonaws.com/devops-task/go
config:
  APP_ENV: staging
  LOG_LEVEL: info
ingress:
  host: devops-task.staging.example.com
```

`values-production.yaml` (the numbers from `k8s/overlays/production`):

```yaml
image:
  repository: 000000000000.dkr.ecr.us-east-1.amazonaws.com/devops-task/go
replicaCount: 3
config:
  APP_ENV: production
  LOG_LEVEL: info
ingress:
  host: devops-task.example.com
autoscaling:
  minReplicas: 3
  maxReplicas: 12
podDisruptionBudget:
  minAvailable: 2
```

Copy the staging host and numbers from `k8s/overlays/staging` rather than
from this example.

### Step 5.5: `templates/_helpers.tpl`

```yaml
{{- define "devops-task.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/part-of: devops-task
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{/* The selector must never change after the first install. */}}
{{- define "devops-task.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
```

### Step 5.6: `templates/configmap.yaml`

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-config
  labels:
    {{- include "devops-task.labels" . | nindent 4 }}
data:
  {{- range $key, $value := .Values.config }}
  {{ $key }}: {{ $value | quote }}
  {{- end }}
```

### Step 5.7: `templates/deployment.yaml`

Take `k8s/base/deployment.yaml` and change only what is shown here; probes,
`preStop`, `securityContext` and `topologySpreadConstraints` are copied
unchanged, with their comments.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "devops-task.labels" . | nindent 4 }}
spec:
  {{- if not .Values.autoscaling.enabled }}
  # With the autoscaler on, it owns the replica count; setting it here too
  # would reset it on every upgrade.
  replicas: {{ .Values.replicaCount }}
  {{- end }}
  revisionHistoryLimit: 5
  minReadySeconds: 5
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 1
      maxUnavailable: 0
  selector:
    matchLabels:
      {{- include "devops-task.selectorLabels" . | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "devops-task.selectorLabels" . | nindent 8 }}
      annotations:
        # A changed ConfigMap changes this hash, which changes the pod
        # template and triggers a rolling update. It replaces the name hash
        # that Kustomize's configMapGenerator provides.
        checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
    spec:
      serviceAccountName: {{ .Release.Name }}
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 30
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              {{- include "devops-task.selectorLabels" . | nindent 14 }}
      containers:
        - name: app
          image: "{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}"
          imagePullPolicy: {{ .Values.image.pullPolicy }}
          ports:
            - name: http
              containerPort: {{ .Values.config.PORT | int }}
          envFrom:
            - configMapRef:
                name: {{ .Release.Name }}-config
          env:
            - name: DEBUG_TOKEN
              valueFrom:
                secretKeyRef:
                  name: {{ .Values.existingSecret }}
                  key: debug-token
                  optional: true
          resources:
            {{- toYaml .Values.resources | nindent 12 }}
          # startupProbe, readinessProbe, livenessProbe, lifecycle and the
          # container securityContext: copy from k8s/base/deployment.yaml.
```

### Step 5.8: The remaining templates

`service.yaml`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "devops-task.labels" . | nindent 4 }}
spec:
  type: ClusterIP
  selector:
    {{- include "devops-task.selectorLabels" . | nindent 4 }}
  ports:
    - name: http
      port: {{ .Values.service.port }}
      targetPort: http
```

`ingress.yaml`:

```yaml
{{- if .Values.ingress.enabled }}
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: {{ .Release.Name }}
  labels:
    {{- include "devops-task.labels" . | nindent 4 }}
spec:
  ingressClassName: {{ .Values.ingress.className }}
  rules:
    - host: {{ .Values.ingress.host }}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: {{ .Release.Name }}
                port:
                  name: http
{{- end }}
```

`hpa.yaml`: wrap `k8s/base/hpa.yaml` in
`{{- if .Values.autoscaling.enabled }} … {{- end }}`, set `name` and
`scaleTargetRef.name` to `{{ .Release.Name }}`, and take `minReplicas`,
`maxReplicas` and `averageUtilization` from `.Values.autoscaling`. Keep the
`behavior` block as it is.

`pdb.yaml`: `k8s/base/pdb.yaml` with `name: {{ .Release.Name }}`,
`minAvailable: {{ .Values.podDisruptionBudget.minAvailable }}` and the
selector from `devops-task.selectorLabels`.

`serviceaccount.yaml`: `k8s/base/serviceaccount.yaml` with
`name: {{ .Release.Name }}` and the labels helper.

`NOTES.txt`:

```text
{{ .Chart.Name }} {{ .Values.image.tag | default .Chart.AppVersion }} is installed as "{{ .Release.Name }}".

  kubectl -n {{ .Release.Namespace }} rollout status deployment/{{ .Release.Name }}
  helm -n {{ .Release.Namespace }} history {{ .Release.Name }}
  helm -n {{ .Release.Namespace }} rollback {{ .Release.Name }}    # back to the previous revision
```

### Step 5.9: Check without a cluster

```bash
helm lint charts/devops-task
helm lint charts/devops-task -f charts/devops-task/values-production.yaml

# Render and validate against the Kubernetes API schema, as CI does for Kustomize
for env in "" staging production; do
  helm template devops-task charts/devops-task ${env:+-f charts/devops-task/values-$env.yaml} \
    | kubeconform -strict -summary -
done

# Nothing important may differ from what Kustomize renders
diff <(kubectl kustomize k8s/overlays/production) \
     <(helm template devops-task charts/devops-task -f charts/devops-task/values-production.yaml)
```

The `diff` will show differences in names, labels and ordering. Read it
once for anything else: a missing probe or limit shows up there.

Add the `helm lint` and `helm template | kubeconform` commands to the
"Kubernetes manifests render and match the API schema" step in
`.github/workflows/ci.yml`. Install Helm there with a pinned action:
`azure/setup-helm@2f5e7bc67f1f9972ab16657bb795f36d8f04de0e # v5.1.0`.

### Step 5.10: Install on k3d

The app deployed by `make k8s-up` already owns the names in the
`devops-task` namespace, and Helm refuses to take over objects it did not
create. Use a separate namespace:

```bash
kubectl create namespace devops-task-helm
kubectl label namespace devops-task-helm pod-security.kubernetes.io/enforce=restricted

helm upgrade --install devops-task charts/devops-task \
  --namespace devops-task-helm \
  --set image.tag="$(cat VERSION)" \
  --set ingress.host=devops-task-helm.localhost \
  --rollback-on-failure --wait --timeout 3m

curl http://devops-task-helm.localhost:8088/
```

`--rollback-on-failure` (called `--atomic` before Helm 4) undoes a failed
upgrade automatically: the Helm counterpart of the rollback built into
`app-deploy`.

Then repeat the zero-downtime demonstration the Helm way and save the
output as `docs/evidence/helm-rollout.txt`:

```bash
helm -n devops-task-helm upgrade devops-task charts/devops-task --reuse-values --set config.LOG_LEVEL=info --wait
helm -n devops-task-helm history devops-task
helm -n devops-task-helm rollback devops-task
helm -n devops-task-helm history devops-task
```

### Check on the first run

- **Namespace labels.** Helm does not label the namespace it creates. The
  `restricted` Pod Security label from `k8s/base/namespace.yaml` has to be
  applied separately, as above.
- **`PORT` as a number.** `containerPort` must be an integer;
  `{{ .Values.config.PORT | int }}` does the conversion. `helm lint` reports
  it if the quoting is wrong.
- **Helm 3 on the machine.** With Helm 3, replace `--rollback-on-failure`
  with `--atomic`.
- **The image in k3d.** `image.tag` must name an image that was imported
  into the cluster (`k3d image import devops-task-go:<tag> --cluster devops-task`).

---

## 6. Ansible playbook

> **Built.** See [Status](#status) for what changed; `ansible/README.md` is the reference.

**Goal.** One command brings a fresh Ubuntu server to a known, hardened
state and installs the health check with its timer: what
`docs/server-setup.md` describes by hand for the health script, plus basic
hardening.

> **Lock-out warning.** The hardening role turns off SSH password login.
> If the account you connect with has no working SSH key, you lose access to
> the server. The playbook checks for a key first and stops if there is
> none, but test on a disposable machine before pointing it at one you need.
> The test server used for this project is reached as `root` with a
> password: do not run the hardening role there until key login works.

### Step 6.1: Install Ansible on your workstation

```bash
pipx install ansible-core==2.22.1
pipx inject ansible-core ansible-lint
ansible-galaxy collection install community.general ansible.posix
```

### Step 6.2: Layout

```text
ansible/
├── ansible.cfg
├── inventory.example.ini      # committed
├── inventory.ini              # git-ignored: real addresses
├── requirements.yml
├── site.yml
└── roles/
    ├── hardening/
    │   ├── defaults/main.yml
    │   ├── handlers/main.yml
    │   └── tasks/main.yml
    └── health_check/
        ├── defaults/main.yml
        └── tasks/main.yml
```

Add `ansible/inventory.ini` to `.gitignore`: the server address stays out of
the public repository, as everywhere else in this project.

### Step 6.3: The small files

`ansible/ansible.cfg`:

```ini
[defaults]
inventory = inventory.ini
roles_path = roles
host_key_checking = True
interpreter_python = auto_silent

[ssh_connection]
pipelining = True
```

`ansible/inventory.example.ini`:

```ini
# Copy to inventory.ini (git-ignored) and fill in.
[servers]
app-server ansible_host=<server address> ansible_user=<login user>
```

`ansible/requirements.yml`:

```yaml
collections:
  - name: community.general
  - name: ansible.posix
```

`ansible/site.yml`:

```yaml
- name: Harden the server and install the health check
  hosts: servers
  become: true
  roles:
    - role: hardening
      tags: [hardening]
    - role: health_check
      tags: [health]
```

### Step 6.4: Role `hardening`

`roles/hardening/defaults/main.yml`:

```yaml
# TCP ports reachable from outside. 22 is SSH; add the application's ports.
hardening_allowed_tcp_ports: [22]
hardening_ssh_password_authentication: false
```

`roles/hardening/handlers/main.yml`:

```yaml
- name: Restart ssh
  ansible.builtin.systemd_service:
    name: ssh
    state: restarted
```

`roles/hardening/tasks/main.yml`:

```yaml
# --- do not lock ourselves out ------------------------------------------------
- name: Look for an authorized SSH key of the login user
  ansible.builtin.stat:
    path: "~{{ ansible_user }}/.ssh/authorized_keys"
  register: hardening_authorized_keys

- name: Stop if password login would be the only way in
  ansible.builtin.assert:
    that:
      - hardening_ssh_password_authentication or
        (hardening_authorized_keys.stat.exists and hardening_authorized_keys.stat.size > 0)
    fail_msg: >-
      {{ ansible_user }} has no authorized SSH key. Add one and confirm key
      login works before password login is turned off.

# --- patches ------------------------------------------------------------------
- name: Install security tooling
  ansible.builtin.apt:
    name: [unattended-upgrades, fail2ban, ufw]
    state: present
    update_cache: true
    cache_valid_time: 3600

- name: Turn on automatic security updates
  ansible.builtin.copy:
    dest: /etc/apt/apt.conf.d/20auto-upgrades
    mode: "0644"
    content: |
      APT::Periodic::Update-Package-Lists "1";
      APT::Periodic::Unattended-Upgrade "1";

# --- SSH ----------------------------------------------------------------------
# A drop-in file instead of editing sshd_config. sshd uses the FIRST value
# it reads for each setting, so the file name must sort before the ones the
# distribution ships (50-cloud-init.conf turns passwords on).
- name: Harden the SSH daemon
  ansible.builtin.copy:
    dest: /etc/ssh/sshd_config.d/00-hardening.conf
    mode: "0600"
    validate: /usr/sbin/sshd -t -f %s
    content: |
      PasswordAuthentication {{ hardening_ssh_password_authentication | ternary('yes', 'no') }}
      KbdInteractiveAuthentication no
      PermitRootLogin prohibit-password
      PermitEmptyPasswords no
      MaxAuthTries 3
      X11Forwarding no
  notify: Restart ssh

- name: Ban addresses that keep failing SSH logins
  ansible.builtin.copy:
    dest: /etc/fail2ban/jail.d/sshd.local
    mode: "0644"
    content: |
      [sshd]
      enabled = true
      maxretry = 5
      bantime = 1h
  register: hardening_fail2ban

- name: Start fail2ban
  ansible.builtin.systemd_service:
    name: fail2ban
    enabled: true
    state: "{{ hardening_fail2ban.changed | ternary('restarted', 'started') }}"

# --- firewall -----------------------------------------------------------------
# SSH is allowed BEFORE the firewall is switched on.
- name: Allow the listed ports
  community.general.ufw:
    rule: allow
    port: "{{ item }}"
    proto: tcp
  loop: "{{ hardening_allowed_tcp_ports }}"

- name: Deny everything else coming in and enable the firewall
  community.general.ufw:
    state: enabled
    default: deny
    direction: incoming

# --- kernel network settings --------------------------------------------------
- name: Apply conservative network settings
  ansible.posix.sysctl:
    name: "{{ item.name }}"
    value: "{{ item.value }}"
    sysctl_file: /etc/sysctl.d/60-hardening.conf
    reload: true
  loop:
    - { name: net.ipv4.conf.all.rp_filter, value: "1" }
    - { name: net.ipv4.conf.all.accept_redirects, value: "0" }
    - { name: net.ipv4.conf.all.send_redirects, value: "0" }
    - { name: net.ipv4.tcp_syncookies, value: "1" }
    - { name: kernel.dmesg_restrict, value: "1" }
```

### Step 6.5: Role `health_check`

It installs the files that already exist in this repository; nothing is
duplicated.

`roles/health_check/defaults/main.yml`:

```yaml
# Slack or Discord webhook for alerts. Empty = no alerts. Pass it from
# Ansible Vault or the command line, never commit it.
health_check_webhook_url: ""
```

`roles/health_check/tasks/main.yml`:

```yaml
- name: Install the health check script
  ansible.builtin.copy:
    src: "{{ playbook_dir }}/../scripts/system_health.sh"
    dest: /usr/local/bin/system_health.sh
    owner: root
    group: root
    mode: "0755"

- name: Install the systemd service and timer
  ansible.builtin.copy:
    src: "{{ playbook_dir }}/../deploy/systemd/{{ item }}"
    dest: "/etc/systemd/system/{{ item }}"
    owner: root
    group: root
    mode: "0644"
  loop:
    - system-health.service
    - system-health.timer
  register: health_check_units

# The service reads this file (EnvironmentFile=-/etc/default/system-health).
- name: Configure the alert webhook
  ansible.builtin.copy:
    dest: /etc/default/system-health
    owner: root
    group: root
    mode: "0600"
    content: |
      HEALTH_WEBHOOK_URL={{ health_check_webhook_url }}
  when: health_check_webhook_url | length > 0
  no_log: true

- name: Enable the timer
  ansible.builtin.systemd_service:
    name: system-health.timer
    enabled: true
    state: started
    daemon_reload: "{{ health_check_units.changed }}"

- name: Run the check once
  ansible.builtin.systemd_service:
    name: system-health.service
    state: started
  changed_when: false
```

### Step 6.6: Check without a server

```bash
cd ansible
ansible-lint
ansible-playbook site.yml --syntax-check -i inventory.example.ini
```

Add `ansible-lint` to the lint job in `.github/workflows/ci.yml` (it runs
from the `ansible/` directory).

### Step 6.7: Run it

Always a dry run first; `--diff` shows every line that would change:

```bash
cd ansible
ansible-playbook site.yml --check --diff

# only the health check: safe on any server, changes no access settings
ansible-playbook site.yml --tags health

# everything, with the application's ports open
ansible-playbook site.yml -e '{"hardening_allowed_tcp_ports": [22, 30000, 30001]}'
```

Keep the SSH session you already have open while the hardening role runs,
and confirm from a **second** terminal that a new login works before you
close it.

Run it twice. The second run must report `changed=0`: that is the proof
that the playbook is idempotent. Save both recaps as
`docs/evidence/ansible-run.txt` with the server address removed.

### Check on the first run

- **Docker and ufw.** Docker publishes container ports ahead of ufw's
  rules, so ufw does **not** close a port that a container publishes. This
  project already handles that for the emulator's ports with the
  `DOCKER-USER` rule in `docs/server-setup.md`; ufw only protects ports of
  the host itself. Say so in the README rather than implying ufw covers
  everything.
- **Root login.** `PermitRootLogin prohibit-password` still allows root
  with a key. If you connect as root, that is what keeps you in; a named
  sudo user and `PermitRootLogin no` is the stricter next step.
- **SSH service name.** It is `ssh` on Ubuntu and `sshd` on RHEL-family
  systems. The handler is written for Ubuntu 24.04.
- **Check mode.** Tasks that depend on a package installed earlier in the
  same run (fail2ban, ufw) can fail in `--check` on a fresh server, because
  check mode does not install anything. That is expected.
- **`DynamicUser` in the service.** The unit already ran on Ubuntu 24.04.
  On a distribution with systemd older than 235 it would not.

---

## After each item

1. Run it and save the proof under `docs/evidence/` or `docs/screenshots/`.
2. README: describe it in the matching step, link the evidence, move it out
   of "What I would improve with more time".
3. `docs/GUIDE.md`: add a short section, so you can explain it when asked.
4. Open the pull request, wait for the checks, merge.
