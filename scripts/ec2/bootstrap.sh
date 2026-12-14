#!/usr/bin/env bash
#
# bootstrap.sh - one-time host preparation, run by EC2 user data on first boot.
#
# Installs Docker and the AWS CLI and starts the Docker daemon. It does not
# start the application; user data calls deploy.sh for that, which is the
# same script the CI/CD pipeline uses for every later release.
#
# Installed on the instance as /usr/local/bin/app-bootstrap.
set -euo pipefail

log() { printf '[bootstrap] %s\n' "$*"; }

# Settings written by Terraform (see terraform/app/templates/user_data.sh.tftpl).
# shellcheck source=/dev/null
source /etc/devops-task/app.env

log "installing docker and the aws cli"
dnf install -y -q docker awscli-2

# Docker daemon settings:
# - live-restore keeps containers running while the daemon restarts (upgrades)
# - log limits apply to any container that does not use the awslogs driver
insecure_registries=""
if [[ -n "${AWS_ENDPOINT_URL:-}" ]]; then
  # EMULATOR ONLY. AWS_ENDPOINT_URL is set by Floci inside its emulated
  # instances and never on real EC2. Floci's ECR is served over plain HTTP,
  # so Docker has to be told to accept it. Real ECR is always HTTPS.
  insecure_registries="\"${AWS_ENDPOINT_URL#*://}\""
  log "emulator detected: allowing plain-HTTP registry ${AWS_ENDPOINT_URL#*://}"
fi

install -d -m 0755 /etc/docker
cat > /etc/docker/daemon.json <<JSON
{
  "live-restore": true,
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "insecure-registries": [${insecure_registries}]
}
JSON

if [[ -d /run/systemd/system ]]; then
  # Real EC2: systemd starts Docker now and again after every reboot.
  systemctl enable --now docker
else
  # EMULATOR ONLY. A Floci instance is a container without systemd, so two
  # things systemd would do are done by hand.
  #
  # 1. cgroup v2 only lets a group hand resource controllers to its children
  #    when it holds no processes itself. Move everything into a child group
  #    and enable the controllers, otherwise `docker run --memory/--cpus`
  #    fails. (The official docker:dind image does the same.)
  if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then
    mkdir -p /sys/fs/cgroup/init
    # Retried because the emulator starts helper processes in the top group
    # at any time, and a group that holds a process refuses the change.
    for _ in $(seq 1 10); do
      for pid in $(< /sys/fs/cgroup/cgroup.procs); do
        echo "$pid" > /sys/fs/cgroup/init/cgroup.procs 2> /dev/null || true
      done
      for controller in $(< /sys/fs/cgroup/cgroup.controllers); do
        echo "+${controller}" > /sys/fs/cgroup/cgroup.subtree_control 2> /dev/null || true
      done
      [[ "$(< /sys/fs/cgroup/cgroup.subtree_control)" == *memory* ]] && break
      sleep 1
    done
    log "cgroup controllers delegated: $(< /sys/fs/cgroup/cgroup.subtree_control)"
  fi
  # 2. Start the daemon directly.
  log "no systemd found: starting dockerd in the background"
  nohup dockerd > /var/log/dockerd.log 2>&1 &
fi

log "waiting for the docker daemon"
for _ in $(seq 1 60); do
  if docker info > /dev/null 2>&1; then
    log "docker is ready: $(docker version --format '{{.Server.Version}}')"
    exit 0
  fi
  sleep 1
done

log "ERROR: docker did not become ready within 60 seconds"
exit 1
