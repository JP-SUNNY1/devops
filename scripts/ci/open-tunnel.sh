#!/usr/bin/env bash
#
# open-tunnel.sh - open an SSH tunnel from the CI runner to the AWS emulator.
#
# EMULATOR ONLY. With a real AWS account the runner talks to the public AWS
# endpoints and this script is not used.
#
# The Floci emulator has no authentication and controls the Docker daemon of
# the machine it runs on, so its API listens on that machine's loopback
# address only. The pipeline reaches it by forwarding a local port over SSH
# with a key that is allowed to do nothing else (see docs/server-setup.md).
#
# Environment:
#   TUNNEL_HOST             server to connect to (kept as a secret so the
#                           address is masked in public logs)
#   TUNNEL_USER             restricted account on that server
#   TUNNEL_SSH_PRIVATE_KEY  private key of that account (a secret)
#   TUNNEL_KNOWN_HOSTS      the server's host key line(s), as printed by
#                           `ssh-keyscan` (a secret: it contains the address).
#                           The connection is refused if the server presents
#                           a different key.
#   TUNNEL_PORT             SSH port                       (default 22)
#   TUNNEL_FORWARDS         space-separated forwards       (default below)
set -euo pipefail

: "${TUNNEL_HOST:?TUNNEL_HOST is not set}"
: "${TUNNEL_USER:?TUNNEL_USER is not set}"
: "${TUNNEL_SSH_PRIVATE_KEY:?TUNNEL_SSH_PRIVATE_KEY is not set}"
: "${TUNNEL_KNOWN_HOSTS:?TUNNEL_KNOWN_HOSTS is not set}"
port="${TUNNEL_PORT:-22}"
read -r -a forwards <<< "${TUNNEL_FORWARDS:-4566:127.0.0.1:4566}"

dir="${RUNNER_TEMP:-$(mktemp -d)}/tunnel"
mkdir -p "$dir"
chmod 700 "$dir"

# umask keeps the key unreadable for other users from the moment it exists.
(umask 077 && printf '%s\n' "$TUNNEL_SSH_PRIVATE_KEY" > "$dir/key")
printf '%s\n' "$TUNNEL_KNOWN_HOSTS" > "$dir/known_hosts"

args=()
for forward in "${forwards[@]}"; do
  [[ "$forward" =~ ^[0-9]+:127\.0\.0\.1:[0-9]+$ ]] || {
    echo "error: forward '${forward}' must look like <local-port>:127.0.0.1:<remote-port>" >&2
    exit 2
  }
  # Bind the local end to loopback too, so nothing else on the runner's
  # network can use the tunnel.
  args+=(-L "127.0.0.1:${forward}")
done

# -f -N: go to the background without running a remote command.
ssh -f -N \
  -i "$dir/key" -p "$port" \
  -o IdentitiesOnly=yes \
  -o BatchMode=yes \
  -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile="$dir/known_hosts" \
  -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  "${args[@]}" \
  "${TUNNEL_USER}@${TUNNEL_HOST}"

for forward in "${forwards[@]}"; do
  local_port="${forward%%:*}"
  for _ in $(seq 1 20); do
    if (exec 3<> "/dev/tcp/127.0.0.1/${local_port}") 2> /dev/null; then
      # The server address is deliberately not printed: workflow logs of a
      # public repository are public.
      echo "tunnel ready: localhost:${local_port} -> ${forward#*:} on the server"
      continue 2
    fi
    sleep 0.5
  done
  echo "error: local port ${local_port} did not open" >&2
  exit 1
done
