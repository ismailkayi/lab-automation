# Canonical Lab Automation

Deploy repeatable **MicroCloud 3 LTS**, **2-Site DR**, **Canonical Kubernetes**,
and **Canonical portfolio** demo or classroom environments on a single Ubuntu
LXD host — from one unified `lab-automation` command.

> [!IMPORTANT]
> Built for customer demonstrations, partner trainings, and functional testing
> on a single LXD host (not a production multi-host HA installer).

---

## Quick Start

### Option A — One-Line Install on an Ubuntu Host

Run as your regular non-root `sudo` user (for example `ubuntu`):

```bash
curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/main/install.sh | bash
lab-automation
```

That single command installs `~/lab-automation`, prepares LXD, OpenTofu,
Ansible, and `~/.ssh/id_rsa_lab`, and adds the global **`lab-automation`** CLI
command (with automatic `lxd` group activation — no logout or `newgrp` needed).

### Option B — Run from Your Laptop onto a Remote Ubuntu Server (`--remote`)

Have `lab-automation` installed locally (or run from a Git checkout) and point
it at any blank SSH-reachable Ubuntu Server — only `ssh` and `tar` are needed on
your laptop:

```bash
lab-automation --remote ubuntu@<SERVER_IP> -i ~/.ssh/key.pem [-J jump@bastion [--jump-key ~/.ssh/bastion.pem]]
lab-automation --remote ubuntu@<SERVER_IP> -i ~/.ssh/key.pem --tunnel
```

It pushes the code to the server, prepares the host automatically on first run,
opens the interactive menu, downloads generated kits/summaries (plus a
`connect-host.sh` helper) back to `~/lab-automation/remote-outputs/<SERVER_IP>/`,
and with `--tunnel` auto-detects remote LXD/service subnets (`sshuttle` or
SOCKS5 `:1080`) so you can open MicroCloud, Cluster Manager, Grafana, MAAS, and
Landscape UIs directly in your laptop browser.

---

## What You Can Deploy

![Main menu](docs/images/main-menu.png)

| Menu Group | Options | Purpose |
| --- | --- | --- |
| **Automated Deployments (1–4)** | **1)** MicroCloud 3 LTS · **2)** MicroCloud 2-Site DR Demo (`sitea` ↔ `siteb` + optional Cluster Manager) · **3)** Canonical K8s (Snap) · **4)** Canonical K8s (Juju) | Turnkey clusters & live demos ready in minutes |
| **Training Labs & Bundle (5–8)** | **5)** MicroCloud Training · **6)** K8s Snap Training · **7)** K8s Juju Training · **8)** **MicroCloud Classroom Bundle** | Clean VMs, disks & OVN uplinks where students install products themselves; Menu **8** builds the full class + shared services unattended |
| **Shared & Demo Services (9–12)** | **9)** Cluster Manager · **10)** Landscape 26.04 · **11)** COS Lite (Grafana, Prometheus, Loki) · **12)** MAAS 3.8 | Each supports **`1) Demo`** (instructor walkthrough) or **`2) Training`** (multi-student classroom accounts) |
| **Environment Management (13)** | Overview & logins · Live student progress · Start/Stop · Demo reset · Card/kit refresh · Preflight · Student tunnel accounts · Destroy | Single operational hub for everything running on the host |

---

## Unified `lab-automation` CLI

Every operation runs through `lab-automation` — you never need to invoke
individual helper scripts:

```bash
lab-automation                          # Open the interactive deployment menu
lab-automation --preflight              # Check KVM, LXD, firewall forwarding & allowlist
lab-automation --overview               # Show environment details, logins & OVN values
lab-automation --progress               # Live student cluster, DR, CM & Ubuntu Pro status
lab-automation --cards [--pro-tokens FILE] [--host-address IP]
                                        # Refresh student cards & <lab>-kit.zip archives
lab-automation --tunnel-users [status|sync|create|remove]
                                        # Manage isolated student OS SSH tunnel accounts
lab-automation --start <target|all>     # Start a lab, prefix (e.g. student), service, or all
lab-automation --stop <target|all>      # Pause environments to free host RAM
lab-automation --reset-demos            # Reset MAAS, COS, Landscape & 2-Site DR demos in place
lab-automation --remote user@host       # Push & run against a remote Ubuntu Server over SSH
lab-automation --remote user@host --tunnel
                                        # Auto-detect remote LXD subnets & open browser tunnel
lab-automation --prepare                # Re-verify host tools, LXD defaults & SSH key
lab-automation --update [tag|branch]    # Update in place without touching running VMs or state
lab-automation --version                # Show installed version and path
lab-automation --help                   # List all commands (works on every subcommand too)
```

<details>
<summary><b>Sample CLI Views (Environment Overview & Live Student Progress)</b></summary>

![Environment details and access](docs/images/lab-overview.png)

![Student lab status and progress](docs/images/student-progress.png)

</details>

---

## Generated Deliverables (`./output/`)

Human-facing files are written to `./output/` inside the installation directory
(`~/lab-automation/output/`, or `~/lab-automation/remote-outputs/<host>/` when
using `--remote`) with owner-only `0700`/`0600` permissions:

```text
output/
├── student-kits/      # <lab>-kit.zip (access card + id_rsa_lab + connect.sh & connect.ps1 + service configs)
├── student-cards/     # <lab>.txt plain-text participant cards
├── instructor/        # instructor-summary.txt, all-labs.csv, student-progress.csv, dr-demo-walkthrough.txt, tunnel-access.txt
└── shared-services/   # cluster-manager/, landscape/, cos/, maas/ participant files
```

Each `<lab>-kit.zip` contains zero admin passwords and includes pre-populated
**`connect.sh`** (Linux / macOS / WSL) and **`connect.ps1`** (Windows
PowerShell) helpers so participants can open their browser tunnel (`tunnel`) or
SSH into any node (`ssh 1`) in one command.

---

## Zero-Downtime Updates & Product Versions

- **Safe in-place updates (`lab-automation --update`):** checks for active
  OpenTofu/Ansible locks, backs up `terraform.tfstate*` to
  `~/.local/state/lab-automation/backups/`, updates code only, and preserves all
  running VMs, workspaces, inventories, and `./output/` files (including across
  future `UBUNTU_IMAGE` updates).
- **Centralized versions ([`versions.env`](versions.env)):** every snap channel,
  charm track, container tag, and Ubuntu image is defined in one file. Override
  any key per run without editing files (for example,
  `MAAS_CHANNEL=3.9/stable lab-automation`).

---

## Host Requirements

- **OS:** Ubuntu Server / Desktop LTS (`22.04` or `24.04` recommended)
- **Virtualization:** `/dev/kvm` available (nested KVM enabled if running inside
  a VM or deploying MAAS / nested DR VMs)
- **User:** regular user with `sudo` access (never run `lab-automation` as
  `root`)
- **Resources:** sized automatically to your host before deployment (minimum
  `2 vCPU` and `4 GiB RAM` per lab node)

<details>
<summary><b>Manual Git Clone / Contributor Setup & Project Layout</b></summary>

```bash
git clone https://github.com/ismailkayi/lab-automation.git
cd lab-automation
./orchestrate.sh --prepare
./orchestrate.sh
```

To test upcoming changes on `staging`, either run
`lab-automation --update staging` on an existing install or install directly from
`staging`:

```bash
curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/staging/install.sh | bash -s -- --branch staging
```

| Path | Purpose |
| --- | --- |
| `install.sh` | One-line bootstrap installer & non-destructive updater (`/usr/local/bin/lab-automation`) |
| `orchestrate.sh` | Unified CLI & interactive menu orchestrator |
| `prep_host.sh` | Host tool, LXD bridge/storage, SSH key & OpenTofu setup (`--prepare`) |
| `versions.env` | Single source of truth for all product channels and VM images |
| `main.tf` | OpenTofu LXD infrastructure definitions |
| `playbooks/` | Ansible playbooks for MicroCloud, K8s Snap, and K8s Juju |
| `scripts/` | Modular handlers (`remote.sh`, `self_update.sh`, `training_bundle.sh`, `tunnel_users.sh`, `dr_demo.sh`, `cluster_manager.sh`, `landscape.sh`, `cos.sh`, `maas.sh`, `lab_overview.sh`, `power_management.sh`, `preflight.sh`, `pkg_cache.sh`) |
| `tests/` | 16 automated unit & integration test suites |

</details>

---

## Documentation

- [**Lab Scenarios, Networking & Capacity Sizing**](docs/scenarios-and-networking.md) — Full vs. Training modes, MicroCloud 2-NIC/4-NIC & OVN uplinks, 2-Site DR Demo, Kubernetes Snap/Juju, and batch capacity rules
- [**Shared Services, Classroom Bundle & Student Kits**](docs/shared-services-and-classroom.md) — Menu 8 Classroom Bundle, `connect.sh` / `connect.ps1`, Cluster Manager, Landscape, COS Lite, and MAAS (`Demo` & `Training` profiles)
- [**Operations, Remote Mode, Updates & Troubleshooting**](docs/operations-and-troubleshooting.md) — Menu 13 tools, `--remote`, `--update`, `versions.env`, automatic download cache (`--cache`), and troubleshooting
- [**Changelog**](CHANGELOG.md) — Release history (`v1.0.0` → `v1.2.1`)
