# Ansible: server hardening and the health check

One playbook, two roles, safe to run again and again.

| Role | What it leaves on the server |
|------|------------------------------|
| `hardening` | automatic security updates on; SSH with password login off and root by key only; fail2ban banning addresses that keep failing SSH logins; `ufw` dropping everything inbound except the listed ports; conservative kernel network settings |
| `health_check` | `scripts/system_health.sh` installed with its systemd service and five-minute timer (the same files the rest of this repository uses) |

## Use

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml
cp inventory.example.ini inventory.ini      # git-ignored; fill in the server

ansible-playbook site.yml --check --diff    # dry run first, always
ansible-playbook site.yml --diff            # apply
ansible-playbook site.yml                   # again: must report changed=0
```

Parts can be run alone with `--tags`: `hardening`, `health`, and inside the hardening role `ssh`, `firewall`, `sysctl`.

## Settings

| Variable | Default | Meaning |
|----------|---------|---------|
| `hardening_allowed_tcp_ports` | `[22]` | host ports that stay reachable |
| `hardening_manage_ssh` | `true` | `false` leaves the SSH daemon exactly as it is |
| `hardening_ssh_password_authentication` | `false` | password login |
| `hardening_ssh_permit_root_login` | `prohibit-password` | root login only with a key |
| `health_check_webhook_url` | empty | Slack or Discord webhook for warnings; a secret, pass it from Ansible Vault or `-e` |

## Three things it is careful about

1. **It cannot lock you out.** Before password login is turned off, the role checks that the login user has an authorized key and stops if not. The firewall allows the listed ports *before* it is switched on.
2. **The SSH settings go into a drop-in file that sorts first** (`00-hardening.conf`). sshd keeps the first value it reads, and cloud images ship a `50-cloud-init.conf` that turns passwords on. The file is validated with `sshd -t` before it is put in place.
3. **A dry run works on a fresh machine.** `--check` installs nothing, so the tasks that configure fail2ban and ufw are skipped while those packages are missing, and the dry run says so.

## What it does not do

- **Ports published by Docker are not covered by `ufw`.** Docker writes its own firewall rules ahead of ufw's, so a container port published on `0.0.0.0` stays reachable. Publish on `127.0.0.1`, or filter in Docker's `DOCKER-USER` chain (see `docs/server-setup.md`).
- IP forwarding and `rp_filter` are left alone: containers need the first, and strict reverse-path filtering breaks some container networks.

## How it was tested

- `ansible-lint` (profile `production`) in CI.
- The full role, SSH included, against a throwaway Ubuntu 24.04 container: before, the server offers `publickey,password`; after, only `publickey`, and key login still works. Output: [`docs/evidence/ansible-container-test.txt`](../docs/evidence/ansible-container-test.txt).
- On the test server with `hardening_manage_ssh=false` (its owner keeps password login): dry run, real run, and a second run with `changed=0`. Output: [`docs/evidence/ansible-server-run.txt`](../docs/evidence/ansible-server-run.txt).
