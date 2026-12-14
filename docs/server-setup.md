# Server and GitHub setup for the pipeline (emulator)

This is the one-time setup that lets the release workflow push images and
deploy when AWS is the Floci emulator running on a server. With a real AWS
account none of the SSH parts apply: create the infrastructure with
Terraform, set the four variables in the README, and you are done.

The emulator has **no authentication** and is given the Docker socket, so
whoever can reach its port controls the server. Every step below follows
from that: the port stays on loopback, and the pipeline reaches it through
an SSH account that can forward that one port and do nothing else.

```
GitHub runner ──SSH (restricted key, pinned host key)──► server
   localhost:4566 ═════════ tunnel ═════════► 127.0.0.1:4566 (Floci)
```

## 1. Start the emulator on the server

Requires Docker with the Compose plugin.

```bash
# on the server
mkdir -p /opt/floci && cd /opt/floci
# copy floci/docker-compose.yml from this repository here, then:
docker pull alpine/socat:1.8.1.3      # see the note in the Compose file
docker compose up -d
curl -s http://127.0.0.1:4566/_floci/health
ss -ltn | grep 4566                   # must show 127.0.0.1:4566, never 0.0.0.0
```

## 2. Close the ports the emulator opens for its instances

For every emulated EC2 instance Floci 2.6.0 publishes two ports on **all**
interfaces: the instance's SSH port (2200 and up) and one port per security
group rule (30000 and up). The second is the application and is meant to be
public. The first is not needed at all, since deployments use SSM.

Docker publishes ports ahead of `ufw`, so the rule goes in Docker's own
`DOCKER-USER` chain:

```bash
# on the server: drop connections arriving from outside for the instances' SSH ports
WAN="$(ip route show default | awk '{print $5; exit}')"
iptables -I DOCKER-USER -i "$WAN" -p tcp -m conntrack --ctorigdstport 2200:2299 -j DROP
# make it survive a reboot (Debian/Ubuntu)
apt-get install -y iptables-persistent && netfilter-persistent save
```

This rule does not touch the server's own SSH on port 22.

## 3. Create the restricted tunnel account

```bash
# on your workstation: a key pair used only for this tunnel
ssh-keygen -t ed25519 -N '' -C github-actions-tunnel -f ./tunnel_key
#   tunnel_key      -> GitHub secret (step 6). Never commit it; delete it afterwards.
#   tunnel_key.pub  -> the server, below
```

```bash
# on the server
useradd --system --create-home --shell /usr/sbin/nologin floci-tunnel
install -d -m 700 -o floci-tunnel -g floci-tunnel /home/floci-tunnel/.ssh
cat > /home/floci-tunnel/.ssh/authorized_keys <<'EOF'
restrict,port-forwarding,permitopen="127.0.0.1:4566" ssh-ed25519 AAAA…paste tunnel_key.pub here… github-actions-tunnel
EOF
chown floci-tunnel:floci-tunnel /home/floci-tunnel/.ssh/authorized_keys
chmod 600 /home/floci-tunnel/.ssh/authorized_keys
```

What the options do:

| Option | Effect |
|--------|--------|
| `restrict` | turns off everything: terminal, agent and X11 forwarding, port forwarding, `~/.ssh/rc` |
| `port-forwarding` | turns port forwarding back on |
| `permitopen="127.0.0.1:4566"` | …but only to this one destination |
| shell `nologin` | even without the options there is no shell to get |

Check it from the workstation:

```bash
ssh -i ./tunnel_key floci-tunnel@<server> id          # refused: "This account is currently not available."
ssh -i ./tunnel_key -f -N -L 4566:127.0.0.1:4566 floci-tunnel@<server>
curl -s http://localhost:4566/_floci/health           # answers through the tunnel
ssh -i ./tunnel_key -f -N -L 8022:127.0.0.1:22 floci-tunnel@<server>
nc -w 3 localhost 8022 < /dev/null                    # no SSH banner: the server
                                                      # refuses to open that port
```

This account setup and [`scripts/ci/open-tunnel.sh`](../scripts/ci/open-tunnel.sh)
were tested against an OpenSSH 9.6 server (Ubuntu 24.04) configured exactly
as above: a command is refused, the permitted forward reaches the emulator,
a forward to any other port is refused, and a wrong host key stops the
connection before authentication.

If the smoke test cannot reach the application's port from the internet
(a provider firewall, for example), add the port to `permitopen` and set
the `TUNNEL_FORWARDS` variable in the GitHub environment, for example
`4566:127.0.0.1:4566 18080:127.0.0.1:30000`, with
`APP_URL=http://localhost:18080`.

## 4. Record the server's host key

The pipeline refuses to connect unless the server presents this exact key,
which is what protects the tunnel from a machine in the middle.

```bash
# on the server: the real fingerprint, read from the key file itself
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub

# on the workstation: fetch the key over the network…
# (piped through tee: on recent Ubuntu, ssh-keyscan is confined by AppArmor
# and a plain "> file" redirect silently produces an empty file)
ssh-keyscan -t ed25519 <server> | tee known_hosts_line
# …and confirm it is the same key before trusting it
ssh-keygen -lf known_hosts_line
```

The two fingerprints must match. Only then use `known_hosts_line` in step 6.

## 5. Create the infrastructure

From the workstation, with a tunnel open to the server's emulator (your own
SSH login works for this; the restricted key does too):

```bash
ssh -N -L 4566:127.0.0.1:4566 <you>@<server> &

make tf-bootstrap
make tf-shared
make ecr-push                  # the first image, tagged with VERSION
make tf-apply ENV=staging
make tf-apply ENV=production
```

On the server, `docker ps` now shows the two "instances" and the host port
each one serves the application on (30000, 30001).

## 6. Configure GitHub

```bash
gh variable set DEPLOY_ENABLED       --body true
gh variable set AWS_REGION           --body us-east-1
gh variable set AWS_ENDPOINT_URL     --body http://localhost:4566
gh variable set AWS_DEPLOY_ROLE_ARN  --body arn:aws:iam::000000000000:role/devops-task-github-deploy
gh variable set ECR_REPOSITORY       --body devops-task/go
gh variable set TUNNEL_HOST          --body <server>
gh variable set TUNNEL_USER          --body floci-tunnel
gh variable set TUNNEL_KNOWN_HOSTS   < known_hosts_line
gh secret   set TUNNEL_SSH_PRIVATE_KEY < ./tunnel_key

# The two deploy environments and the address each smoke test calls.
gh api -X PUT repos/{owner}/{repo}/environments/staging
gh api -X PUT repos/{owner}/{repo}/environments/production
gh variable set APP_URL --env staging    --body http://<server>:30000
gh variable set APP_URL --env production --body http://<server>:30001

rm ./tunnel_key ./tunnel_key.pub known_hosts_line
```

The private key now exists in one place, GitHub's encrypted secret store.

## 7. Remove it again

```bash
# GitHub
gh variable set DEPLOY_ENABLED --body false
gh secret delete TUNNEL_SSH_PRIVATE_KEY

# server
userdel -r floci-tunnel
cd /opt/floci && docker ps -aq --filter name=floci-aws- | xargs -r docker rm -f
docker compose down -v
```
