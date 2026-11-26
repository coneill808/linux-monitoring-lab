# Linux Fleet Management & Monitoring Lab

A three-node Debian lab built to practise the day-to-day work of systems engineering: configuring Linux hosts with Ansible, monitoring them with Prometheus and Grafana, alerting on failures, and troubleshooting what breaks.

Everything runs locally in VirtualBox. Nothing here is production, and the lab is intended to keep growing (see the roadmap at the end).

## What it covers

- Building and networking a small Linux estate (static addressing, key-based SSH)
- Configuration management with Ansible: an idempotent baseline applied to every node
- Monitoring with Prometheus and Grafana (node_exporter metrics, dashboards, alert rules)
- Deliberately breaking things, spotting them in monitoring, and writing up the root cause
- A Bash health-check script deployed and scheduled with a systemd timer, also via Ansible

## Architecture

| Host | Role | Address |
|---|---|---|
| `control` | Ansible control node, Prometheus, Grafana | 10.0.2.10 |
| `web1` | Managed node (nginx, node_exporter) | 10.0.2.11 |
| `web2` | Managed node (nginx, node_exporter) | 10.0.2.12 |

- Hypervisor: VirtualBox, with all three VMs on a **NAT Network** (`labnet`, 10.0.2.0/24)
- OS: Debian 13 (Trixie), no desktop on the managed nodes
- Addresses are static (set with `nmcli`) because DHCP leases on the NAT Network are short and addresses were changing between reboots
- Ansible connects from `control` to the web nodes over SSH keys
- VirtualBox port forwards (bound to `127.0.0.1` only) let the host reach SSH on each VM (2201 to 2203), Prometheus (9090) and Grafana (3000)

```
        Host PC (Windows)
        127.0.0.1:2201-2203 (SSH)   :9090 (Prometheus)   :3000 (Grafana)
                     |
        +------------+--------------- labnet 10.0.2.0/24 ---------------+
        |                              |                                 |
   control 10.0.2.10             web1 10.0.2.11                    web2 10.0.2.12
   Ansible                       nginx                             nginx
   Prometheus  --- scrapes --->  node_exporter :9100                node_exporter :9100
   Grafana                       healthcheck.timer                 healthcheck.timer
```

## Repository contents

| File | Purpose |
|---|---|
| `inventory.ini` | Ansible inventory (`web` group: web1, web2) |
| `baseline.yml` | Baseline playbook: packages, SSH hardening, firewall, auto-updates, services |
| `healthcheck.sh` | Bash health check (disk, failed units, required services) |
| `healthcheck.yml` | Playbook that deploys the script and a systemd timer, and masks `openipmi` |
| `prometheus/lab-rules.yml` | Alert rules (`InstanceDown`, `DiskAlmostFull`) |
| `prometheus/scrape-config.yml` | The `web` scrape job added to `prometheus.yml` |
| `docs/` | Screenshots referenced below |

## 1. Ansible baseline (`baseline.yml`)

Applied to both web nodes. It:

- installs `nginx`, `prometheus-node-exporter`, `ufw` and `unattended-upgrades`
- hardens SSH through a drop-in file: no root login, no password authentication, `MaxAuthTries 3`
- enables automatic security updates
- allows only TCP 22, 80 and 9100 through UFW with a default-deny incoming policy (the allow rules are applied before the firewall is enabled, so the SSH session is not cut off)
- ensures nginx and node_exporter are running and enabled

Run it with:

```bash
ansible-playbook -i inventory.ini baseline.yml -K
```

A second run reports `changed=0` on both nodes, which confirms the playbook is idempotent.

![Second run of baseline.yml: changed=0](docs/ansible-baseline-idempotent.png)

**Verification:** `curl` returns the nginx page and node_exporter metrics, and `ssh web1 -o PubkeyAuthentication=no` is refused with `Permission denied (publickey)`.

## 2. Monitoring (Prometheus and Grafana)

- Prometheus (Debian package) on `control` scrapes `localhost:9090`, `localhost:9100` and `web1:9100` / `web2:9100`
- Grafana (from Grafana's apt repository) uses Prometheus as its data source
- The community **Node Exporter Full** dashboard (ID 1860) gives per-host CPU, memory, disk and network views

The extra scrape job added to `prometheus.yml`:

```yaml
  - job_name: web
    static_configs:
      - targets: ['web1:9100', 'web2:9100']
```

![Prometheus targets: all up](docs/prometheus-targets.png)
![Node Exporter Full dashboard for web1](docs/grafana-dashboard-web1.png)

## 3. Alert rules

Defined in `prometheus/lab-rules.yml` and loaded through `rule_files`:

| Alert | Expression | For | Severity |
|---|---|---|---|
| `InstanceDown` | `up == 0` | 1m | critical |
| `DiskAlmostFull` | root filesystem more than 85% used | 1m | warning |

Rules are validated with `promtool check rules` and `promtool check config` before Prometheus is restarted.

Alerts are visible in the Prometheus UI. There is no Alertmanager yet, so nothing is sent out (see roadmap).

## 4. Incident simulations

Both failures were induced on `web1` and then investigated from the monitoring side.

### Incident 1: monitoring target down

| | |
|---|---|
| **Action** | Stopped `prometheus-node-exporter` on `web1` |
| **Symptom** | `web1:9100` showed DOWN on the targets page; `InstanceDown` went pending, then firing after the 1 minute `for:` period |
| **Dashboard** | A gap in the CPU and memory graphs for the outage period |
| **Cause** | Exporter service stopped (in this case on purpose) |
| **Fix** | `systemctl start prometheus-node-exporter`; the alert cleared once scrapes resumed |
| **Prevention ideas** | Systemd `Restart=` policy on the exporter; alert on repeated restarts |

![InstanceDown firing](docs/alert-instancedown-firing.png)

### Incident 2: root filesystem filling up

| | |
|---|---|
| **Action** | Used `fallocate` to create 8 GB and then 2 GB files in `/var/tmp` on `web1` |
| **Symptom** | Root filesystem use rose from about 31% to 88%; `DiskAlmostFull` fired (value 88.1) |
| **Dashboard** | Root FS Used gauge in orange, and the Disk Space Used panel showing the climb |
| **Cause** | Large files consuming space on `/` (simulated) |
| **Fix** | Removed the files; usage returned to about 31% and the alert cleared |
| **Prevention ideas** | Separate filesystems for `/var` and logs, journald size limits, rate-of-change alerts (`predict_linear`), inode alerts |

![DiskAlmostFull firing](docs/alert-diskalmostfull-firing.png)

## 5. Health-check script and systemd timer

`healthcheck.sh` checks:

1. root filesystem usage against an 85% threshold
2. any failed systemd units
3. that `ssh`, `nginx` and `prometheus-node-exporter` are active

It prints one line per check and exits with **0** (OK), **1** (warning) or **2** (critical).

Testing it by hand on `web1`:

- Normal run: all checks OK
- After `systemctl stop nginx`: `CRIT nginx not active`, exit code 2

![Health check detecting nginx down](docs/healthcheck-crit.png)

**A real finding:** the first run reported `WARN failed units: openipmi.service`. This is a hardware management service that has no hardware to talk to on a VM, so it fails at boot. The fix is automated in `healthcheck.yml`, which masks the unit and clears its failed state.

`healthcheck.yml` also installs the script to `/usr/local/bin`, plus a `oneshot` service and a timer that runs it every 5 minutes. `SuccessExitStatus=1 2` stops the health check's own unit being marked as failed when it reports a warning or critical result. Output goes to the journal:

```bash
sudo journalctl -t healthcheck -n 10 --no-pager
```

![healthcheck.yml idempotent run and timer](docs/healthcheck-timer.png)

## Troubleshooting notes

Things that went wrong while building this, and what they taught me:

- **Cloned VMs had identical SSH host keys.** SSH warned that the host key for one port was "known by other names". I regenerated host keys and machine IDs on the clones (`dpkg-reconfigure openssh-server`, new `machine-id`), then cleared the stale entries with `ssh-keygen -R`.
- **DHCP addresses changed after reboots**, which would have broken port forwards and `/etc/hosts` entries. I moved to static addresses with `nmcli`.
- **`/tmp` is a tmpfs on Debian 13**, so filling it would only have used RAM. I used `/var/tmp` for the disk test.
- **`fallocate -l` on an existing file does not grow it past its size.** A second smaller call did nothing; a new filename was needed.
- **`sudo` over a non-interactive SSH command needs `-t`** to prompt for a password.
- **`scp file host` (no colon) copies locally.** The destination needs to be `host:`.
- **Large heredoc pastes into an SSH terminal were corrupted**, so I wrote longer files with `nano` and checked them with `--syntax-check`.

## Security notes and limitations

- The VMs, exporters and dashboards are for lab use only. Port forwards bind to `127.0.0.1`, so they are reachable from the host PC only.
- Grafana's default credentials were changed on first login.
- UFW allows `9100` from any source; in a real environment it would be restricted to the Prometheus host.
- Password authentication is disabled on the web nodes, so shell access goes through `control` with SSH keys.
- No TLS on Prometheus or Grafana.

## Roadmap

Planned extensions (not done yet):

- Alertmanager to send notifications
- `predict_linear` disk alert and an inode alert
- `journald` size limits and separate filesystems for `/var/log`
- Restrict node_exporter access to the Prometheus host
- Convert more of the manual setup (Prometheus, Grafana) into Ansible roles
- Add a Windows endpoint management lab (Intune)
- Networking exercises alongside CCNA study (multi-VLAN routing, DHCP, OSPF, ACLs)
- Infrastructure as code with Terraform

## Tools

Debian 13, VirtualBox, Ansible, Prometheus, Grafana, node_exporter, UFW, nginx, systemd timers, Bash.
