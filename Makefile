# Common tasks, so nobody has to remember long commands.
# Run `make help` for the list.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

VERSION    := $(shell cat VERSION)
GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || echo local)
BUILD_DATE := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

# Environment for the Terraform targets: staging or production.
ENV ?= staging

# Pinned tool images, so linting works without installing anything but Docker.
GO_IMAGE         := golang:1.27.5-alpine3.25
HADOLINT_IMAGE   := hadolint/hadolint:v2.16.1
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.12.0
TRIVY_IMAGE      := aquasec/trivy:0.77.0
GOLANGCI_IMAGE   := golangci/golangci-lint:v2.16.0
AWSCLI_IMAGE     := public.ecr.aws/aws-cli/aws-cli:2.43.7

# Go commands run in a container as the current user, with a cache volume.
GO_RUN := docker run --rm -u $$(id -u):$$(id -g) \
	-v "$(CURDIR)/apps/go":/src -v devops-task-gocache:/cache -w /src \
	-e GOCACHE=/cache/build -e GOMODCACHE=/cache/mod -e HOME=/tmp -e CGO_ENABLED=0 \
	$(GO_IMAGE)

# Terraform and the AWS CLI are pointed at the Floci emulator.
FLOCI_ENV := source terraform/floci.env &&
TF_BACKEND := -backend-config=../backend-config/floci.s3.tfbackend
ECR_REPO  := localhost:4566/000000000000/us-east-1/devops-task/go
AWS := docker run --rm --network host \
	-e AWS_ENDPOINT_URL=http://localhost:4566 -e AWS_ACCESS_KEY_ID=test \
	-e AWS_SECRET_ACCESS_KEY=test -e AWS_DEFAULT_REGION=us-east-1 -e AWS_PAGER= \
	$(AWSCLI_IMAGE)

COMPOSE_ALL := docker compose -f docker-compose.yml -f docker-compose.monitoring.yml

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

# --- application ----------------------------------------------------------------

.PHONY: test
test: test-go test-node ## Run the unit tests of both services

.PHONY: test-go
test-go: ## Go: vet and unit tests with coverage
	docker volume create devops-task-gocache >/dev/null
	docker run --rm -v devops-task-gocache:/cache alpine:3.25 chown -R $$(id -u):$$(id -g) /cache
	$(GO_RUN) sh -c 'test -z "$$(gofmt -l .)" && go vet ./... && go test -count=1 -cover ./...'

.PHONY: test-node
test-node: ## Node: lint and unit tests with coverage
	cd apps/node && npm ci --no-audit --no-fund && npm run lint && npm run test:coverage

.PHONY: build
build: ## Build both images, tagged with the contents of VERSION
	docker build --build-arg VERSION=$(VERSION) --build-arg COMMIT=$(GIT_COMMIT) --build-arg BUILD_DATE=$(BUILD_DATE) -t devops-task-go:$(VERSION) apps/go
	docker build --build-arg VERSION=$(VERSION) --build-arg COMMIT=$(GIT_COMMIT) --build-arg BUILD_DATE=$(BUILD_DATE) -t devops-task-node:$(VERSION) apps/node
	@docker images --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | grep -E '^devops-task-(go|node):$(VERSION) '

.PHONY: test-health
test-health: ## Run the tests of scripts/system_health.sh
	./scripts/tests/system_health_test.sh

.PHONY: lint-go
lint-go: ## Go: golangci-lint with the same version and config as CI
	docker run --rm -u $$(id -u):$$(id -g) -v "$(CURDIR)/apps/go":/src -w /src \
		-e HOME=/tmp -e GOCACHE=/tmp/build -e GOMODCACHE=/tmp/mod -e GOLANGCI_LINT_CACHE=/tmp/lint \
		-e GOFLAGS=-buildvcs=false $(GOLANGCI_IMAGE) golangci-lint run ./...

.PHONY: lint
lint: ## Lint Dockerfiles and shell scripts
	docker run --rm -i $(HADOLINT_IMAGE) < apps/go/Dockerfile
	docker run --rm -i $(HADOLINT_IMAGE) < apps/node/Dockerfile
	docker run --rm -v "$(CURDIR)":/mnt $(SHELLCHECK_IMAGE) -x $$(git ls-files '*.sh')

.PHONY: scan
scan: build ## Scan both images; fails on CRITICAL vulnerabilities
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v devops-task-trivy:/root/.cache $(TRIVY_IMAGE) image --severity CRITICAL --exit-code 1 --ignore-unfixed devops-task-go:$(VERSION)
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v devops-task-trivy:/root/.cache $(TRIVY_IMAGE) image --severity CRITICAL --exit-code 1 --ignore-unfixed devops-task-node:$(VERSION)

# --- local stack ------------------------------------------------------------------

.PHONY: up
up: ## Start the app and the observability stack (needs .env, see .env.example)
	APP_VERSION=$(VERSION) GIT_COMMIT=$(GIT_COMMIT) $(COMPOSE_ALL) up -d --build
	@echo "app:     http://localhost:8080"
	@echo "grafana: http://localhost:3000"

.PHONY: down
down: ## Stop the local stack (data volumes are kept)
	$(COMPOSE_ALL) down

.PHONY: app-up
app-up: ## Start only the app on http://localhost:8080
	APP_VERSION=$(VERSION) GIT_COMMIT=$(GIT_COMMIT) docker compose up -d --build

.PHONY: load
load: ## Send demo traffic (and some errors) to the local app
	./scripts/generate-load.sh

# --- AWS emulator and Terraform ---------------------------------------------------

.PHONY: floci-up
floci-up: ## Start the Floci AWS emulator on localhost:4566
	docker compose -f floci/docker-compose.yml up -d
	@until curl -sf -m 2 http://localhost:4566/_floci/health >/dev/null; do sleep 1; done; echo "floci is up"

.PHONY: floci-down
floci-down: ## Stop Floci and delete everything it emulated
	-docker ps -aq --filter name=floci-aws- | xargs -r docker rm -f
	docker compose -f floci/docker-compose.yml down -v
	-docker network ls -q --filter name=floci-aws- | xargs -r docker network rm
	-docker volume ls -q --filter name=floci-aws- | xargs -r docker volume rm
	rm -f terraform/bootstrap/terraform.tfstate terraform/bootstrap/terraform.tfstate.backup

.PHONY: tf-fmt
tf-fmt: ## Check Terraform formatting and validate every stack
	terraform -chdir=terraform fmt -check -recursive
	@# A separate data directory, so validating never touches the working
	@# directory that is initialised against the real state backend.
	@for s in bootstrap shared app; do \
		TF_DATA_DIR=.terraform-validate terraform -chdir=terraform/$$s init -backend=false -input=false >/dev/null; \
		TF_DATA_DIR=.terraform-validate terraform -chdir=terraform/$$s validate; \
	done

.PHONY: tf-bootstrap
tf-bootstrap: ## Create the Terraform state bucket (run once)
	$(FLOCI_ENV) terraform -chdir=terraform/bootstrap init -input=false
	$(FLOCI_ENV) terraform -chdir=terraform/bootstrap apply -input=false -auto-approve -var-file=floci.tfvars

.PHONY: tf-shared
tf-shared: ## Create the ECR repository and the GitHub deploy role
	$(FLOCI_ENV) terraform -chdir=terraform/shared init -input=false -reconfigure $(TF_BACKEND) -backend-config="key=shared/terraform.tfstate"
	$(FLOCI_ENV) terraform -chdir=terraform/shared apply -input=false -auto-approve

.PHONY: ecr-push
ecr-push: ## Build the Go image and push it to the emulated ECR as VERSION
	docker build --build-arg VERSION=$(VERSION) --build-arg COMMIT=$(GIT_COMMIT) --build-arg BUILD_DATE=$(BUILD_DATE) -t $(ECR_REPO):$(VERSION) apps/go
	docker push $(ECR_REPO):$(VERSION)

.PHONY: tf-init
tf-init:
	$(FLOCI_ENV) terraform -chdir=terraform/app init -input=false -reconfigure $(TF_BACKEND) -backend-config="key=app/$(ENV)/terraform.tfstate"

.PHONY: tf-plan
tf-plan: tf-init ## Show what Terraform would change (ENV=staging|production)
	$(FLOCI_ENV) terraform -chdir=terraform/app plan -input=false -var-file=envs/$(ENV).tfvars

.PHONY: tf-apply
tf-apply: tf-init ## Create or update the environment (ENV=staging|production)
	$(FLOCI_ENV) terraform -chdir=terraform/app apply -input=false -auto-approve -var-file=envs/$(ENV).tfvars

.PHONY: tf-destroy
tf-destroy: tf-init ## Destroy the environment (ENV=staging|production)
	$(FLOCI_ENV) terraform -chdir=terraform/app destroy -input=false -auto-approve -var-file=envs/$(ENV).tfvars

.PHONY: deploy
deploy: ## Release TAG to the ENV instance through SSM (same script CI uses)
	$(FLOCI_ENV) AWS_CLI='$(AWS)' ./scripts/deploy-via-ssm.sh $(ENV) $(TAG)

.PHONY: rollback
rollback: ## Release the previously running tag again on the ENV instance
	$(FLOCI_ENV) AWS_CLI='$(AWS)' ./scripts/deploy-via-ssm.sh $(ENV) --rollback

# --- Kubernetes -------------------------------------------------------------------

.PHONY: k8s-up
k8s-up: ## Create the local k3d cluster and deploy the app
	./scripts/k8s-up.sh

.PHONY: k8s-down
k8s-down: ## Delete the local k3d cluster
	k3d cluster delete devops-task

.PHONY: ansible-check
ansible-check: ## Ansible: dry run against the hosts in ansible/inventory.ini
	cd ansible && ansible-playbook site.yml --check --diff

.PHONY: ansible-apply
ansible-apply: ## Ansible: apply the playbook to the hosts in ansible/inventory.ini
	cd ansible && ansible-playbook site.yml --diff

.PHONY: k8s-stack-up
k8s-stack-up: ## k3d cluster with the Helm chart, kube-prometheus-stack and Tempo
	./scripts/k8s-stack-up.sh

.PHONY: k8s-stack-down
k8s-stack-down: ## Delete that cluster
	k3d cluster delete devops-stack

.PHONY: helm-lint
helm-lint: ## Lint the Helm chart and render it for each environment
	@for values in values.yaml values-staging.yaml values-production.yaml; do \
		echo "== charts/devops-task ($$values)"; \
		helm lint --quiet charts/devops-task -f charts/devops-task/$$values || exit 1; \
		helm template devops-task charts/devops-task -n devops-task -f charts/devops-task/$$values > /dev/null || exit 1; \
	done
