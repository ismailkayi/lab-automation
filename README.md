# Canonical Lab Automation

Canonical Lab Automation is a guided command-line tool for creating repeatable
Canonical infrastructure labs on a single LXD host. It provisions Ubuntu
virtual machines with OpenTofu and, for full deployments, configures the
selected product with Ansible.

The project supports:

- **MicroCloud**
- **Canonical Kubernetes (Snap)**
- **Canonical Kubernetes (Juju)**

Each product is available as either a complete, automated deployment or an
infrastructure-only training environment.

For instructor demonstrations and shared classroom environments, the project
also deploys:

- **MicroCloud Cluster Manager**, **Landscape**, **COS Lite**, and **MAAS**
  (each in `demo` or `training` mode)
- **MicroCloud 2-Site DR Demo** (`sitea` + `siteb` with live replication and
  optional Cluster Manager enrollment)
- **One-step classroom bundle (menu 8)** combining MicroCloud training labs,
  shared services, automatic download caching, and per-participant access cards

> [!IMPORTANT]
> This project is intended for labs, demonstrations, learning, and functional
> testing. It is not a production deployment or high-availability solution.
> All virtual machines run on the same LXD host.

## Contents

- [Choose a Lab Type](#choose-a-lab-type)
- [How the Automation Works](#how-the-automation-works)
- [Product Versions](#product-versions)
- [Requirements](#requirements)
- [Install and Prepare the Host](#install-and-prepare-the-host)
- [Quick Start](#quick-start)
- [Remote Host Execution (`--remote`)](#remote-host-execution---remote)
- [Full and Training Deployments](#full-and-training-deployments)
- [Lab Names and Isolation](#lab-names-and-isolation)
- [Deploy Multiple Identical Labs](#deploy-multiple-identical-labs)
- [Sizing Profiles](#sizing-profiles)
- [Deploy MicroCloud](#deploy-microcloud)
- [Deploy Canonical Kubernetes (Snap)](#deploy-canonical-kubernetes-snap)
- [Deploy Canonical Kubernetes (Juju)](#deploy-canonical-kubernetes-juju)
- [Cluster Manager (Demo and Training)](#cluster-manager-demo-and-training)
- [Landscape (Demo and Training)](#landscape-demo-and-training)
- [COS Lite (Demo and Training)](#cos-lite-demo-and-training)
- [MAAS (Demo and Training)](#maas-demo-and-training)
- [MicroCloud Classroom Bundle (Menu 8)](#microcloud-classroom-bundle-menu-8)
- [Environment Management (Menu 13)](#environment-management-menu-13)
- [Manage Existing Labs](#manage-existing-labs)
- [Access a Lab](#access-a-lab)
- [Safety and Operational Behavior](#safety-and-operational-behavior)
- [Troubleshooting](#troubleshooting)
- [Further Reading and Support](#further-reading-and-support)
- [Project Layout](#project-layout)

## Choose a Lab Type

Use this table if you are not sure which option to select.

| Lab | Use it when you want to | Default topology |
| --- | --- | --- |
| MicroCloud | Learn or test clustered LXD, MicroCeph, and MicroOVN | 3 nodes |
| Canonical Kubernetes (Snap) | Run Canonical Kubernetes directly from the `k8s` snap | 3 control-plane nodes and 1 worker |
| Canonical Kubernetes (Juju) | Deploy Canonical Kubernetes as Juju-managed applications | 1 Juju controller, 1 Kubernetes control-plane node, and 1 worker |
| Training variant | Receive prepared virtual machines, networking, disks, and SSH access without automated product installation | Matches the selected product |

For a first test, the recommended starting point is a **training lab**. It
validates the infrastructure and SSH access without installing or bootstrapping
the product.

## How the Automation Works

The deployment has three layers:

1. **LXD** runs the virtual machines and provides storage and networking.
2. **OpenTofu** creates and tracks the infrastructure.
3. **Ansible** installs and configures the selected product for full deployments.

The main entrypoints are:

- `install.sh`: one-line bootstrap installer and non-destructive updater that installs the unified `lab-automation` CLI command.
- `orchestrate.sh` (`lab-automation`): creates, updates, rebuilds, or destroys labs and exposes all operational flags (`--help`, `--prepare`, `--preflight`, `--overview`, `--progress`, `--cards`, `--start`/`--stop`, `--reset-demos`, `--cache`, `--remote`, `--update`, `--uninstall`, `--version`).
- `prep_host.sh` (`lab-automation --prepare`): prepares the host and validates prerequisites.

Some terms used in this guide:

- **Host**: the physical or virtual Linux machine running LXD.
- **Node**: an LXD virtual machine that belongs to a lab.
- **NIC**: a network interface attached to a virtual machine.
- **CIDR**: an IP subnet written in a form such as `172.28.40.0/24`.
- **Control plane**: Kubernetes nodes that manage the cluster.
- **Worker**: a Kubernetes node intended to run workloads.

## Product Versions

Every version the automation installs is set in [`versions.env`](versions.env):
snap and charm channels, the Ubuntu image of the VMs, the Keycloak image and
the COS Lite release. The file has one `KEY=value` line per item, grouped by
lab type and product. Open it to see what a lab installs. Full deployments and
the instructor services read it; training deployments install nothing, because
participants install the products themselves.

To use other versions, edit the file, or set a variable for a single run:

```bash
MAAS_CHANNEL=3.9/stable ./orchestrate.sh
```

- A variable set in your shell wins over the file, so a one-off change needs
  no edit and cannot conflict with a later `git pull`.
- The file is read when the script starts. A malformed line stops the script
  with its line number before anything is changed.
- Only new installs use the values. Nothing that is already installed is
  upgraded, so destroy a lab or service and build it again to get other
  versions. Two things are applied declaratively on every run and so reach an
  existing install: the Keycloak image of Cluster Manager (`CM_KEYCLOAK_IMAGE`)
  and the COS Lite release (`COS_LITE_REF`).
- A floating channel such as `latest/stable` can resolve to a different
  revision on a different day, so labs built on different days can differ.
- Some values must change together: the four MicroCloud snaps, the Kubernetes
  snap and charm tracks, and `K8S_CHARM_BASE` with `UBUNTU_IMAGE`. Comments in
  the file mark them.
- The tools that `prep_host.sh` installs on this host (LXD, OpenTofu, Ansible)
  are not covered.
- Documents that name a version, such as a lab guide, do not follow this file.
  Update them when you change a value.

The MicroCloud snaps are installed with `--cohort=+` in the order given in the
MicroCloud documentation. On reruns, snaps that are already installed are not
switched to another channel; the playbook warns instead, because moving a
running cluster to another track is an upgrade.

## Requirements

### Host requirements

You need:

- a Linux host capable of running LXD virtual machines;
- hardware virtualization support (`/dev/kvm`);
- a regular user account with `sudo` access;
- internet access for Ubuntu images, snaps, packages, Ansible content, and
  product artifacts;
- enough CPU, memory, and storage for the selected topology.

The automated preparation path uses `apt` and `snap`, so an Ubuntu host is
recommended.

There is no single hardware minimum for every scenario. Before provisioning,
the sizing advisor examines the host and proposes values for the selected
topology. MicroCloud requires at least three nodes and therefore needs more
resources than a small single-node Kubernetes lab.

> [!NOTE]
> Single-lab sizing evaluates the selected lab against the host's total
> resources. Review existing allocations before accepting a large single-lab
> profile. Batch sizing accounts for existing LXD commitments and divides the
> remaining CPU and RAM budget across all requested labs.

### Software

The project uses:

- LXD
- OpenTofu
- Ansible
- the `community.general` Ansible collection
- OpenSSH client tools

The preparation script installs or configures missing requirements.

## Install and Prepare the Host

### Quick one-line install (recommended on partner/customer Ubuntu servers)

Run as your regular non-root `sudo` user (for example `ubuntu`):

```bash
curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/main/install.sh | bash
```

`install.sh` clones (or downloads) the repository into `~/lab-automation`, runs
`./prep_host.sh` automatically, and installs the global `lab-automation` CLI
command into `/usr/local/bin/lab-automation` (including automatic `lxd` group
session activation, so no manual `newgrp lxd` or re-login is needed):

```bash
lab-automation                 # open the interactive menu from any directory
lab-automation --help          # list all CLI commands and options
lab-automation --prepare       # install/verify host tools, LXD defaults & SSH key
lab-automation --preflight     # run host & allowlist preflight checks
lab-automation --overview      # show environment details, service logins & OVN values
lab-automation --progress      # show live student lab status & readiness table
lab-automation --version       # show installed version
lab-automation --update        # non-destructive in-place update to latest release
```

To install a specific tag or the `staging` branch instead:

```bash
curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/staging/install.sh | bash -s -- --branch staging
```

### Manual step-by-step installation

#### 1. Download the repository

The recommended manual method is Git:

```bash
git clone https://github.com/ismailkayi/lab-automation.git
cd lab-automation
```

To test changes that have not yet reached the default branch:

```bash
git clone --branch staging \
  https://github.com/ismailkayi/lab-automation.git \
  lab-automation-staging
cd lab-automation-staging
```

The `staging` branch can change more frequently. Use the default branch unless
you specifically need a feature that is still under validation.

If Git is not available, download the default branch as a ZIP archive:

```bash
wget \
  https://codeload.github.com/ismailkayi/lab-automation/zip/refs/heads/main \
  -O lab-automation.zip
unzip lab-automation.zip
cd lab-automation-main
```

### 2. Prepare the host

Run the preparation script as the regular user who will operate the labs:

```bash
chmod +x prep_host.sh
./prep_host.sh
```

The script can:

- install LXD, OpenTofu, Ansible, and OpenSSH client tools;
- initialize LXD when no storage pool exists;
- create a usable LXD bridge when needed;
- add the current user to the `lxd` group;
- install the required Ansible collection;
- create the lab SSH key at `~/.ssh/id_rsa_lab`;
- initialize the OpenTofu providers;
- validate LXD storage, networking, and non-root access;
- repair ownership left by an earlier run with `sudo`.

If the script adds you to the `lxd` group, activate the new membership before
continuing:

```bash
newgrp lxd
```

Alternatively, sign out and sign in again.

> [!WARNING]
> Do not run `orchestrate.sh` with `sudo`. The orchestrator deliberately stops
> when run as root so that SSH keys, OpenTofu state, and inventory files remain
> owned by the regular lab user.

### 3. Verify host access and preflight readiness

Run the read-only preflight check to verify KVM/nested virtualization, LXD
defaults, host CPU/RAM/disk, Docker/UFW bridge-forwarding rules, and outbound
network allowlist reachability before deploying labs:

```bash
./orchestrate.sh --preflight
```

Use `./orchestrate.sh --preflight --skip-network` for offline/host-only checks.
You can also verify individual tools manually without `sudo`:

```bash
lxc info
tofu version
ansible --version
```

## Quick Start

From the repository directory:

```bash
chmod +x orchestrate.sh
./orchestrate.sh
```

The main menu is grouped by purpose:

```text
══ AUTOMATED DEPLOYMENTS (READY TO USE) ════════════════════════════════════
  1) MicroCloud (automated deployment)
  2) MicroCloud 2-Site DR Demo (sitea + siteb, optional Cluster Manager)
  3) Canonical K8s - Snap (automated deployment)
  4) Canonical K8s - Juju (automated deployment)

══ TRAINING LABS (INFRASTRUCTURE ONLY) ═════════════════════════════════════
  5) MicroCloud Training
  6) Canonical K8s - Snap Training
  7) Canonical K8s - Juju Training
  8) MicroCloud Classroom Bundle (labs + shared services in one step)

══ SHARED & DEMO SERVICES ══════════════════════════════════════════════════
  9) Cluster Manager (demo or training)
 10) Landscape 26.04 (demo or training)
 11) COS Lite (Grafana, Prometheus, Loki; demo or training)
 12) MAAS 3.8 (demo or training)

══ ENVIRONMENT MANAGEMENT ══════════════════════════════════════════════════
 13) Manage Environments (overview, progress, start/stop, reset demos, destroy)

  0) Exit
```

Options **1-4** deploy ready-to-use automated clusters and demos (including the
turnkey **2-Site MicroCloud DR Demo**). Options **5-7** create infrastructure-only
participant training labs, and option **8** deploys participant MicroCloud
training labs together with selected shared services in one unattended run.
Options **9-12** deploy shared services in separate VMs (`demo` mode for
instructor walkthroughs or `training` mode for classroom labs). Option **13)
Manage Environments** is the single management hub for environment details &
logins, live student progress, start/stop power control, demo reset, access-card
regeneration, host preflight checks, and environment teardown. The version
numbers in the menu come from `versions.env`.

Type a number and press Enter. When an action finishes, or is cancelled, its
output stays on screen until you press Enter; the menu then appears again, so
one session can run several actions in a row. Choose `0` or press Ctrl-D to
exit. An invalid entry asks again, and a failed action shows its exit status
before the prompt. Ctrl-C ends the script immediately. When the input is piped
instead of typed, there is no pause and the menu follows at once.

For a first deployment:

1. Choose a full or training scenario.
2. Choose **Deploy a new lab**.
3. Choose a single lab or a sequential batch.
4. Enter a short lab name, for example `demo`.
5. Select the topology and sizing profile.
6. Review the displayed configuration.
7. Wait for infrastructure provisioning and validation to finish.
8. Use the final summary to connect to the lab.

Screenshots may differ slightly as menu options evolve.

![Main menu](docs/images/main-menu.png)

## Remote Host Execution (`--remote`)

When a partner or customer provides an unconfigured Ubuntu Server over SSH, you
do not need to clone the repository or install LXD, OpenTofu, or Ansible on your
laptop. Run `--remote` directly from your local machine (requires only `ssh` and
`tar`):

```bash
# Open the interactive menu on a remote Ubuntu Server (auto-syncs & auto-preps if needed)
./orchestrate.sh --remote ubuntu@203.0.113.50

# With a custom SSH private key, port, or bastion ProxyJump
./orchestrate.sh --remote ubuntu@203.0.113.50:2222 -i ~/.ssh/partner_ed25519 -J jump@bastion.example.com

# Run non-interactive checks, progress probes, or card generation with a local Pro tokens file
./orchestrate.sh --remote ubuntu@203.0.113.50 --preflight
./orchestrate.sh --remote ubuntu@203.0.113.50 --progress
./orchestrate.sh --remote ubuntu@203.0.113.50 --cards --pro-tokens ~/pro-tokens.txt

# Pull the latest ./output/ deliverables without opening the menu
./orchestrate.sh --remote ubuntu@203.0.113.50 --pull-only
```

How `--remote` works:

1. **Multiplexed SSH & non-root safety:** connects over a temporary
   `ControlMaster` socket (prompting at most once) and refuses `root@` logins up
   front so state and SSH keys belong to a regular sudo user (`ubuntu@`).
2. **Clean code push:** streams only the orchestrator code (`orchestrate.sh`,
   `prep_host.sh`, `versions.env`, `main.tf`, `.terraform.lock.hcl`,
   `playbooks/`, `scripts/`) into `~/lab-automation` on the remote host without
   touching remote OpenTofu state, inventories, or existing outputs.
3. **Automatic first-run host preparation:** if LXD, OpenTofu, Ansible, or
   `~/.ssh/id_rsa_lab` is missing on the remote server (or `--prep` is passed),
   runs `./prep_host.sh` automatically and refreshes the SSH session so new
   `lxd` group membership takes effect immediately.
4. **Native scrollback by default + optional `--tmux` disconnect protection:**
   runs directly over SSH by default so your local terminal scrollbar, mouse
   wheel, and text copy-paste work natively. For long unattended deployments over
   unstable Wi-Fi/VPN, pass `--tmux` to run inside a persistent remote `tmux`
   session (`lab-automation`, with 50,000-line history and mouse-wheel scroll
   enabled) that you can reattach to anytime.
5. **Automatic deliverable download & tunnel prefill:** sets `TB_HOST_ADDRESS`
   and `TB_HOST_USER` to the remote SSH endpoint automatically, securely stages
   and deletes any local `--pro-tokens` file, and downloads the remote
   `./output/` tree (`student-kits/`, `student-cards/`, `instructor/`,
   `shared-services/`) into `./remote-outputs/<host>/` (`0700`, gitignored) on
   your laptop.

## Full and Training Deployments

| Behavior | Full deployment | Training deployment |
| --- | --- | --- |
| Creates LXD virtual machines | Yes | Yes |
| Creates networking and disks | Yes | Yes |
| Injects the lab SSH key | Yes | Yes |
| Waits for cloud-init | Yes | Yes |
| Validates node access | Yes, through the Ansible/LXD connection | Yes, through SSH to every node |
| Installs product packages | Yes | No |
| Bootstraps the product or cluster | Yes | No |

Training labs intentionally leave product installation to the participant:

- **MicroCloud Training** leaves MicroCloud, MicroCeph, MicroOVN, and LXD
  installation and cluster initialization to the participant. Each node also
  receives an extra local disk for storage exercises.
- **Canonical Kubernetes Snap Training** leaves `k8s` snap installation and
  cluster bootstrap to the participant.
- **Canonical Kubernetes Juju Training** leaves Juju installation, controller
  bootstrap, and application deployment to the participant.

Every training deployment (**menus 5, 6, 7, and 8**) automatically writes or
updates per-participant access cards and single-file distribution archives under
`./output/` (gitignored; override via `LAB_OUTPUT_DIR`):

- `./output/student-kits/<lab>-kit.zip`: self-contained zip with the student's
  card, `id_rsa_lab` (`0600`), `connect.sh` / `connect.ps1` SSH & tunnel
  helpers, and active training-service configs;
- `./output/student-cards/<lab>.txt`: plain-text access card (mode `0600`);
- `./output/instructor/instructor-summary.txt`: instructor-only admin logins &
  host-wide `sshuttle` command.

When a participant has both MicroCloud and Kubernetes training labs (for example
in a 7-day class where Kubernetes labs are added later with the same
`student01..NN` base name), all of that participant's labs are combined into one
structured card and kit. Refresh cards and kits at any time with:

```bash
./orchestrate.sh --cards [--pro-tokens ~/pro-tokens.txt] [--host-address <HOST_IP>]
```

Full and training labs use separate OpenTofu workspaces. The same short name
can therefore be used once for a full lab and once for a training lab.

## Lab Names and Isolation

When prompted, enter a short name containing letters and numbers:

```text
demo
```

The orchestrator converts it into a scenario-specific OpenTofu workspace:

| Selection | Workspace |
| --- | --- |
| MicroCloud | `demo_microcloud` |
| MicroCloud Training | `demo_training-microcloud` |
| Kubernetes Snap | `demo_k8s-snap` |
| Kubernetes Snap Training | `demo_training-k8s-snap` |
| Kubernetes Juju | `demo_k8s-juju` |
| Kubernetes Juju Training | `demo_training-k8s-juju` |

Workspaces keep the OpenTofu state for each lab separate. LXD resource names
use the same prefix with LXD-safe hyphens.

Do not manually delete the `terraform.tfstate.d/` directory. It contains the
state required to update and safely destroy existing labs.

## Deploy Multiple Identical Labs

Batch deployment creates 2 to 50 labs with one shared configuration. It is
useful for classrooms, workshops, and repeatable multi-user test environments.

After choosing **Deploy a new lab**, select:

```text
Deployment Scope
  1) Single lab (default)
  2) Multiple identical labs (sequential batch)
```

The orchestrator then asks for:

- the number of labs;
- a base lab name;
- the topology, network mode, and sizing profile used by every lab.

CPU sharing is managed automatically. There is no overcommit-ratio prompt.
The recommended soft budget is **4 vCPUs per host CPU thread (4:1)** and **85%
of physical RAM** for VM limits. When a lab or demo exceeds the soft budget
(for example on a compact test host), the orchestrator prints an overcommit
warning and asks `Continue anyway with overcommit? [y/N]` instead of aborting
outright; only hard physical impossibilities (no management IPs, missing KVM,
`< 10 GiB` free disk, or extreme overcommit `> 10:1` CPU / `> 150%` RAM) stop
deployment unconditionally.

For a base name of `student` and 12 labs, names are generated with zero-padded
numbers:

```text
student01
student02
...
student12
```

Each lab receives its own:

- OpenTofu workspace;
- Ansible inventory;
- LXD resource names;
- MicroCloud uplink network and uplink subnet (see [OVN uplink and external access](#ovn-uplink-and-external-access));
- OVN underlay and Ceph CIDRs in four-NIC mode.

### Batch capacity admission

Before the first lab is created, the orchestrator displays an aggregate plan:

```text
Batch Capacity Plan
  Labs                         12
  New virtual machines         36
  Physical CPU threads         96
  CPU commit ceiling           384 vCPU (4:1 internal limit)
  Requested CPU                288 vCPU
  CPU after deployment         288 vCPU (3.00:1)
  Requested RAM                432 GiB
```

Admission rules:

- existing LXD CPU and RAM limits are counted;
- VMs belonging to the batch being resumed are replaced by the requested
  batch values instead of being counted twice;
- automatic node recommendations enforce a workable minimum of **2 vCPU and
  4 GiB RAM per node** (even on tight hosts) and sensible automatic vCPU caps
  (`conservative <= 4`, `balanced <= 8`, `performance <= 12`; higher values
  remain available via `custom`);
- when committed CPU exceeds the soft 4:1 budget or VM RAM exceeds 85% of
  physical RAM, the orchestrator warns and asks `Continue anyway with
  overcommit? [y/N]` (blocking unconditionally only above `10:1` CPU or `150%`
  physical RAM);
- the selected management subnet must have enough estimated addresses;
- logical disk demand is reported, but may exceed current physical free space
  when the LXD storage driver provides thin or sparse volumes.

Sizing recommendations use the **remaining host-wide budget divided across
all requested labs**, rather than treating every lab as if the host were empty.
The Juju controller's 2 vCPUs and 4 GiB RAM per lab are reserved before sizing
Kubernetes nodes. `balanced` targets 75% of each lab's remaining CPU budget,
rounded to practical node sizes; `performance` can use more without exceeding
the ceiling. Four-to-one is a maximum, not a target every batch must reach.

Custom CPU and memory values are kept exactly as entered (subject to the
workable `>= 2 vCPU` and `>= 4 GB RAM` per-node floor). If the complete batch
exceeds its soft CPU or RAM budget, the orchestrator warns and asks for
explicit confirmation instead of silently reducing the values.

If the effective limits of an existing LXD instance cannot be read or
interpreted, batch sizing stops rather than assuming that instance uses no
resources. Configure explicit CPU and memory limits before retrying.

Type `yes` after reviewing the plan to begin.

### Execution and recovery

Labs are created **sequentially**, not in parallel. Sequential deployment
reduces load on the LXD storage pool, image server, Snap Store, and package
repositories.

If a lab fails during a batch run, the orchestrator records it as `FAILED` and
**continues** deploying the remaining labs so an unattended batch finishes every
healthy environment:

```text
student01   SUCCESS
student02   SUCCESS
student03   FAILED
student04   SUCCESS
```

To retry failed labs, run the same scenario and enter the same batch count, base
name, topology, network mode, and sizing. Existing compatible workspaces are
reconciled, and missing resources or product configuration are retried.
If other host allocations have changed, automatic profile suggestions can also
change; use `custom` with the original values when resuming existing labs.

For safety, resume is rejected when an existing lab has:

- more nodes than the requested topology;
- different per-node CPU or memory sizing;
- a different MicroCloud network mode.

Use the individual rebuild workflow when one of those creation-time choices
must change.

In four-NIC batch mode, collision-free OVN and Ceph CIDRs are assigned
automatically. Existing owned CIDRs are reused during resume.

## Sizing Profiles

Before a new or rebuilt lab is created, the orchestrator examines host CPU,
memory, and, where applicable, storage. It then presents practical sizing
profiles:

| Profile | Purpose |
| --- | --- |
| `balanced` | Recommended default for most labs |
| `conservative` | Lower resource use |
| `performance` | More resources and headroom |
| `custom` | Manually enter per-node values |

The selected values are shown before provisioning.

For MicroCloud, custom sizing includes:

- vCPU per node;
- memory per node in GiB;
- root disk per node in GiB;
- Ceph disk per node in GiB.

For Kubernetes, control-plane and worker nodes are sized separately.

![MicroCloud sizing advisor](docs/images/microcloud-sizing.png)

![Kubernetes sizing advisor](docs/images/k8s-sizing.png)

## Deploy MicroCloud

### MicroCloud lab contents

A MicroCloud lab includes:

- 3 to 10 Ubuntu virtual machines;
- one root disk and one dedicated Ceph data disk per node;
- MicroCloud, MicroCeph, MicroOVN, and LXD in full mode;
- an additional local disk per node in training mode;
- one of the network layouts described below.

The default topology is three nodes.

### Choose a network layout

After selecting the node count, choose a network mode.

#### Standard - 2 NICs

This is the default and backward-compatible layout.

| Interface | Purpose |
| --- | --- |
| Management NIC | SSH, MicroCloud discovery, LXD management, and cluster communication |
| OVN uplink NIC | Dedicated OVN uplink; brought up at boot with no IPv4 or IPv6 address |

The Linux interface names are assigned by the guest operating system and can
look like `enp5s0` and `enp6s0`.

Choose this layout for general learning and functional testing.

#### Fully Segregated - 4 NICs

This layout separates management, OVN, and Ceph traffic.

| Interface | Purpose |
| --- | --- |
| `mgmt0` | SSH, MicroCloud discovery, and LXD management |
| `ovn-uplink` | Dedicated IP-free OVN uplink |
| `ovn-underlay` | OVN Geneve encapsulation traffic |
| `ceph-general` | Ceph public/client and internal/replication traffic |

The orchestrator proposes separate `/24` CIDRs for `ovn-underlay` and
`ceph-general`. Press **Enter** to accept the proposed values or enter your own
IPv4 CIDRs.

Before provisioning, it checks the selected CIDRs against:

- host routes;
- LXD managed subnets;
- CIDRs recorded for other managed labs;
- the other selected network plane;
- the OVN uplink pool (`172.30.0.0/16`).

Provisioning stops if a collision is found. Static addresses are matched to
stable MAC addresses and persist across reboots.

Use this layout when you want to study or validate dedicated OVN and Ceph
network planes.

### OVN uplink and external access

In both layouts, the OVN uplink NIC inside each node stays IP-free, as
MicroCloud requires. On a physical deployment, the uplink network also has a
router that owns the gateway address. In the lab, the host-side LXD bridge for
the uplink plays that router role:

- every lab receives its own `/24` from `172.30.0.0/16`;
- the uplink bridge owns the first address (for example `172.30.44.1/24`) and
  NATs traffic to the host's network;
- OVN uses `.100`–`.200` of the same subnet for its routers;
- `.224/27` is reserved for network forwards and load balancers (UPLINK
  `ipv4.routes`).

As a result, instances on OVN networks can reach the internet (packages,
cloud-init, snaps), and network forward addresses can be reached from the
host.

The subnet is chosen automatically, checked against host routes, LXD networks,
and other labs, and recorded on the uplink bridge so that reruns reuse it.

- **Full deployments** configure MicroCloud with these values automatically,
  including the forward and load balancer range.
- **Training deployments** print them in the final summary, and the batch
  summary lists them per lab. Participants enter them during
  `microcloud init`:

```text
OVN uplink values to enter during 'microcloud init':
  IPv4 gateway (CIDR)          172.30.44.1/24
  First IPv4 address           172.30.44.100
  Last IPv4 address            172.30.44.200
  DNS server                   8.8.8.8

For network forwards and load balancers, after 'microcloud init' run:
  lxc network set UPLINK ipv4.routes=172.30.44.224/27
```

> [!NOTE]
> The host routes between lab uplink subnets, so OVN instances in one lab can
> reach another lab's uplink subnet. Labs created before this change keep their
> IP-free uplink bridge and have no external access from OVN networks; rebuild
> them to get a gateway.

If OVN instances still cannot reach the internet, check that the host firewall
allows forwarding for LXD bridges. Docker sets the `FORWARD` chain policy to
`DROP`; see the LXD documentation on configuring the firewall.

### MicroCloud validation

Before cluster bootstrap, the orchestrator validates:

- expected interfaces and addresses;
- an IP-free OVN uplink;
- the management default route;
- plane-specific routes in four-NIC mode;
- all-to-all OVN underlay and Ceph connectivity in four-NIC mode.

After bootstrap, it checks:

- MicroCloud cluster membership;
- Ceph health;
- OVN encapsulation addresses;
- Ceph public and cluster network settings.

A confirmed mismatch fails validation. If a product version does not support
an introspection command or returns an unknown output format, the deployment is
not incorrectly marked as failed. The summary reports:

```text
Deployment: SUCCESS
Validation: PASSED WITH WARNINGS
```

Review the accompanying warning and perform the suggested manual check.

### Complete a new MicroCloud deployment

1. Run `./orchestrate.sh`.
2. Select **MicroCloud** or **MicroCloud Training**.
3. Select **Deploy a new lab**.
4. Enter a lab name.
5. Choose 3 to 10 nodes.
6. Choose the two-NIC or four-NIC network layout.
7. Select a sizing profile.
8. Wait for provisioning and validation.

For a full deployment, the final summary includes cluster health, node
addresses, and web UI links on port `8443`.

![MicroCloud deployment summary](docs/images/microcloud-status.png)

### Scale out or rebuild an existing MicroCloud lab

You can **add nodes in place** to an existing MicroCloud lab without recreating
existing nodes:

1. select **MicroCloud** (full) or **MicroCloud Training**;
2. choose **Manage an existing lab** and pick the lab;
3. choose **1) Add nodes / reconcile in place** and enter the new total node
   count (`>=` current, default `current + 1`).

Existing per-node CPU, RAM, disk sizes, and network layout are preserved:

- In **full mode**, OpenTofu provisions the new VM(s) and disks, and Ansible
  installs the snaps and runs a non-interactive MicroCloud scale-out preseed so
  new member(s) and their Ceph disks join the cluster automatically.
- In **training mode**, OpenTofu prepares only the new VM(s), NICs, and Ceph /
  local disks and verifies SSH access; the participant installs the snaps and
  runs `microcloud add` / `microcloud join`.

Shrinking node count or switching between two-NIC and four-NIC layouts requires
**2) Rebuild**, which permanently deletes the existing lab before creating it
again.

## Deploy Canonical Kubernetes (Snap)

### Snap lab contents

The Snap scenario creates:

- 1 or 3 control-plane virtual machines;
- 0 or more worker-only virtual machines;
- the Canonical Kubernetes `k8s` snap on every full-deployment node;
- a bootstrapped Kubernetes cluster.

Defaults:

- 3 control-plane nodes;
- 1 worker node.

### Complete a new Snap deployment

1. Run `./orchestrate.sh`.
2. Select **Canonical K8s - Snap** or its training option.
3. Select **Deploy a new lab**.
4. Enter a lab name.
5. Choose 1 or 3 control-plane nodes.
6. Choose the number of workers; enter `0` if none are required.
7. Select a sizing profile.
8. Wait for provisioning and validation.

For a full deployment, the final summary includes:

- the Kubernetes API endpoint;
- control-plane and worker addresses;
- node status from `kubectl get nodes -o wide`.

### Expand an existing Snap cluster

The Snap scenario supports in-place expansion:

1. select **Manage an existing lab**;
2. choose the lab;
3. choose **1) Add nodes / reconcile in place**;
4. enter target node counts greater than or equal to the current counts.

Shrinking in place is not supported. Choose **Rebuild** to reduce the number of
nodes.

## Deploy Canonical Kubernetes (Juju)

### Juju lab contents

The Juju scenario separates Juju management from the Kubernetes nodes:

- 1 dedicated Juju controller VM;
- 1 or 3 Kubernetes control-plane VMs;
- 1 or more Kubernetes worker VMs;
- a Juju manual cloud and workload model;
- Canonical Kubernetes applications deployed by Juju.

Defaults:

- 1 Juju controller;
- 1 Kubernetes control-plane node;
- 1 worker node.

The current implementation uses a single Juju controller. Because all VMs are
on one LXD host, this scenario should not be treated as production HA.

### Complete a new Juju deployment

1. Run `./orchestrate.sh`.
2. Select **Canonical K8s - Juju** or its training option.
3. Select **Deploy a new lab**.
4. Enter a lab name.
5. Choose 1 or 3 Kubernetes control-plane nodes.
6. Choose one or more worker nodes.
7. Select a sizing profile.
8. Wait for provisioning and validation.

For a full deployment, the final summary includes:

- the Juju controller name and address;
- Kubernetes control-plane and worker addresses;
- a command for retrieving the kubeconfig.

### Expand an existing Juju deployment

The Juju scenario supports in-place expansion:

1. select **Manage an existing lab**;
2. choose the lab;
3. choose **Update in place**;
4. enter target control-plane and worker counts greater than or equal to the
   current counts.

Existing node sizing is preserved, and new machines are reconciled into the
Juju model. Shrinking in place is not supported; use **Rebuild** instead.

## Cluster Manager (Demo and Training)

Menu option **9) Cluster Manager** installs one shared MicroCloud Cluster
Manager per host. On first install, option 9 asks which profile to set up:

- **1) Demo**: creates an instructor-only login (`0` student accounts) for
  fleet/DR demonstrations, with one-click enrollment of any full MicroCloud lab
  on the host.
- **2) Training** (default): creates dedicated Keycloak OIDC accounts
  (`student01..NN`) so every participant can log in, see all clusters registered
  on that host, and generate their own join token in the UI.

> [!WARNING]
> Keycloak runs over **HTTP** and participant passwords are deliberately
> simple (`admingroup1`, `admingroup2`, ...). Use the service only on the
> private lab network or VPN.

The installer creates a separate bridge, `lab-cmbr0`, using the first free
`172.31.X.0/24`, and a separate VM, `lab-cluster-manager` (6 vCPU, 12 GiB RAM,
80 GiB disk). Existing labs are not changed. Inside the VM,
`scripts/cluster_manager_guest.sh` installs:

- Canonical Kubernetes and Juju (the `CM_K8S_CHANNEL` and `CM_JUJU_CHANNEL`
  values in `versions.env`);
- Keycloak (`CM_KEYCLOAK_IMAGE`);
- the Cluster Manager, PostgreSQL, Traefik and self-signed certificate charms.

| Service | Address |
| --- | --- |
| Cluster Manager UI | `https://172.31.X.220` (self-signed certificate) |
| Cluster Connector (from MicroCloud nodes) | `172.31.X.220:9100` |
| Keycloak | `http://172.31.X.210:8080` |

Choose **Install / resume / add participant accounts** to install, to continue
after an error, or to raise the participant count. Completed steps are skipped,
and network operations are retried. Output is shown live and appended to
`~/.local/state/lab-automation/cluster-manager/setup.log`.

The same directory contains:

- `settings.env`: subnet, participant count and secrets;
- `participant-access.csv`: participant usernames and passwords;
- `instructor-access.txt`: the instructor and Keycloak administrator passwords.

These files are owner-only; do not share them.

Participants must reach both the Cluster Manager and the Keycloak address from
their browser, because login redirects to Keycloak. Route the service subnet
through the same tunnel or VPN used for the labs. MicroCloud nodes on the same
host reach the Connector through the host.

Removing **Cluster Manager** via **13) Manage Environments > 7) Destroy
environments** deletes only the VM, the bridge and the stored credentials.

## Landscape (Demo and Training)

Select **10) Landscape** to deploy a self-hosted Landscape server in one
dedicated VM. On first install, option 10 asks which profile to set up:

- **1) Demo** (default): installs the server plus 3 auto-registered Ubuntu demo
  clients for an instructor-led walkthrough.
- **2) Training**: installs an **empty server** (0 demo clients, automatic
  acceptance with the registration key) and writes the server CA, a
  self-contained `register-node.sh` script, and participant instructions so
  participants can register their own MicroCloud nodes without waiting for
  instructor approval.

Only one profile can be installed on a host at a time. Rerunning option 10
reuses the saved profile and resumes an interrupted setup; to switch profiles,
remove the existing installation first with **13) Manage Environments > 7)
Destroy environments**. Other instances such as `landscape-2604` are not
touched.

| Component | Instance | Default resources |
| --- | --- | --- |
| Landscape Quickstart | `lab-landscape` (Ubuntu VM) | 2 vCPU, 8 GiB RAM, 40 GiB disk, 4 GiB guest swap |
| 3 registered demo clients (demo profile only; releases from `LANDSCAPE_CLIENT_RELEASES`) | `lab-landscape-client-2604`, `-2404`, `-2204` (system containers) | 1 vCPU, 512 MiB RAM, 8 GiB disk each |

- The server VM runs the Ubuntu image from `LANDSCAPE_VM_IMAGE`, which can
  differ from the Landscape release in `LANDSCAPE_RELEASE`. By default the VM
  is Ubuntu 24.04 and Landscape is 26.04, because Quickstart does not support
  26.04 as the server OS; the application comes from
  `ppa:landscape/self-hosted-<release>`.
- Task Handler, Outbox and **Debarchive** are added. Debarchive backs the
  **Repositories** pages (mirrors, local repositories, publications). For a
  quick mirror demo, add an Ubuntu archive mirror for `noble`, `main`, `amd64`
  with the filter `hello`: it downloads a single package in seconds. Do not
  mirror a whole archive on the 40 GiB disk. The progress shown after
  **Update** can stay at 0%; refresh the page to see the result.
- Optional environment variables read when option 10 starts:

  | Variable | Default | Purpose |
  | --- | --- | --- |
  | `LANDSCAPE_PROFILE` | interactive prompt (`demo` on EOF) | Preselect `demo` or `training` without prompting |
  | `LANDSCAPE_VM_CPU`, `LANDSCAPE_VM_MEMORY_GIB`, `LANDSCAPE_VM_DISK_GIB` | `2`, `8`, `40` | Size of `lab-landscape`, applied when the VM is created |
  | `LANDSCAPE_PRO_TOKEN` | interactive prompt (demo only) | Ubuntu Pro token for demo clients; set empty to skip |

### Demo profile

- The 3 demo clients start while the server is being installed and are accepted
  automatically at the end.
- Option 10 asks for an **Ubuntu Pro token** (shown as you paste it, so you
  can check it; press Enter to skip). With a token, the 3 clients are attached
  and **ESM Infra** and **ESM Apps** are enabled, so Landscape shows them as
  licensed with ESM security updates. A free personal token (up to 5 machines)
  is enough. The token is not saved to disk or written to the summary, and the
  server VM is not attached.
  - A wrong token only prints a warning; the clients are still registered
    without Pro.
  - Without a token, clients may appear unlicensed, without inventory or
    management actions. Rerun option 10 with a token to attach them later.
  - The summary prints the Pro state and the enabled services of each client.
- Destroy detaches Ubuntu Pro from each demo instance before deleting it, so
  the token's machine slots are freed. If a detach fails, a warning asks you to
  remove the machine at https://ubuntu.com/pro/dashboard.

### Training profile

- No Ubuntu Pro token is requested and **0 demo clients** are created;
  participants attach Ubuntu Pro to their own nodes in Lab 1 Task 5.
- Automatic client acceptance stays enabled (`auto_register_new_computers =
  true`), so any node registered with the key in `register-node.sh` is accepted
  automatically without waiting for the instructor.
- Setup exports three owner-only files under
  `./output/shared-services/landscape/`:
  - `landscape-ca.pem`: the server's self-signed CA certificate;
  - `register-node.sh`: a self-contained script (`sudo bash register-node.sh
    <lab_id>`) that installs `landscape-client`, adds `<server-IP>
    landscape.demo.internal` to `/etc/hosts`, installs the CA to
    `/etc/landscape/server.pem`, and registers the node with `--tags <lab_id>`
    and `ScriptExecution` enabled;
  - `participant-instructions.txt`: the web UI URL, shared classroom portal
    login, registration key, and instructions.
- Landscape self-hosted has no bulk local portal-user creation API without
  email invitations, so participants share the classroom portal login on the
  private lab network and filter by `tag:<lab_id>`. The participant tasks and
  answers are in the training document and the lab answer key ("Optional Lab:
  Landscape Fleet Management").

Open the **`https://<server-IP>/` URL** printed at the end of installation or in
**13) Manage Environments > 1) Environment details**, and accept the server's
self-signed certificate.
The server's DHCP address is reserved so that this URL survives restarts.
No browser-side hosts entry or sudo is needed; `landscape.demo.internal` is
only used internally by registered clients. Landscape's root URL is also set to
the IP URL, so portal links such as **Switch to classic dashboard** open
without a hosts entry. Old browser bookmarks for that hostname may still point
at an earlier deployment: use the displayed IP URL.
The script checks that exact URL, including redirects, before reporting success.
Browsers on other machines still need a route to the lab subnet via VPN/tunnel.
The host's `/etc/hosts` file is not modified.

State: `~/.local/state/lab-automation/landscape/` (`settings.env`, `setup.log`),
plus `./output/shared-services/landscape/` (`landscape-ca.pem`,
`register-node.sh` and `participant-instructions.txt`) in training mode.

## COS Lite (Demo and Training)

Select **11) COS Lite** to deploy the Canonical Observability Stack (COS Lite)
in one dedicated VM. On first install, option 11 asks which profile to set up:

- **1) Demo** (default): monitors **this host's LXD** automatically for an
  instructor-led walkthrough.
- **2) Training**: deploys an **empty stack** without touching host LXD
  settings, imports a participant **Nodes** dashboard, creates a shared Grafana
  Viewer account (`training`), and writes ready-to-share OpenTelemetry
  Collector instructions so participants can send metrics from their own lab
  nodes.

Only one profile can be installed on a host at a time. Rerunning option 11
reuses the saved profile and resumes an interrupted setup; to switch profiles,
remove the existing installation first with **13) Manage Environments > 7)
Destroy environments**.

| Component | Instance | Default resources |
| --- | --- | --- |
| Canonical Kubernetes, Juju and COS Lite (Grafana, Prometheus, Loki, Alertmanager, Traefik, Catalogue) | `lab-cos` (Ubuntu VM) on its own bridge `lab-cosbr0` | 4 vCPU, 12 GiB RAM, 60 GiB disk |

- COS Lite is deployed with the official Terraform module
  (`canonical/observability-stack`, the Git ref in `COS_LITE_REF`) through
  OpenTofu inside the VM. The installation takes about 20-30 minutes.
- Optional environment variables read when option 11 starts:

  | Variable | Default | Purpose |
  | --- | --- | --- |
  | `COS_PROFILE` | interactive prompt (`demo` on EOF) | Preselect `demo` or `training` without prompting |
  | `COS_VM_CPU`, `COS_VM_MEMORY_GIB`, `COS_VM_DISK_GIB` | `4`, `12`, `60` | Size of `lab-cos`, applied when the VM is created |

### Demo profile

- COS monitors **this host's LXD**, so the demo shows real instances (the
  training labs, Landscape, Cluster Manager) without extra agents:
  - Prometheus scrapes the host's `/1.0/metrics` endpoint;
  - LXD sends its lifecycle and log events to Loki;
  - Grafana gets the official LXD dashboard (19131) with both data sources.
- Demo mode changes these host LXD settings:
  - `core.metrics_address=<COS bridge gateway>:8444` (bound to the COS bridge
    address) and `core.metrics_authentication=false`;
  - `loki.api.url` and `loki.instance`.

  Both keys in each pair are checked before changing either one. If a key
  already has a different value (including explicit metrics authentication or
  a Loki instance label), option 11 stops and leaves that pair unchanged.
  An existing metrics endpoint using default authentication is also protected,
  even when LXD omits the default `true` value from its configuration.
  Matching pre-existing values can be reused but are never claimed by the demo.
  Each value written by the demo is recorded under `host-config/`. Destroy
  unsets only recorded keys that still hold the exact value the demo wrote;
  pre-existing or subsequently changed values are preserved. Keep the state
  directory until destroy completes; without the ownership records, host
  settings are left unchanged with a warning.

  Metrics are unauthenticated for this isolated instructor demo. Binding to a
  bridge address is not a firewall: any client with a route to that address may
  reach it. Do not expose this subnet to untrusted networks.

Demo flow: open the LXD dashboard, start or stop an instance on the host, then
show the change in the instance panels and in the Loki event panels.

### Training profile

- Host LXD settings (`core.metrics_*` and `loki.*`) are **not** modified and no
  host scrape target is added.
- Setup verifies the Prometheus remote-write receiver at
  `http://<subnet>.200/cos-prometheus-0/api/v1/write`, imports the local
  **Nodes** dashboard (`scripts/cos_node_dashboard.json`, filtered by `lab_id`
  and `node`), and creates a shared read-only Grafana account (`training`,
  Viewer role).
- Setup writes two files under `./output/shared-services/cos/`:
  - `otel-collector.yaml`: OpenTelemetry Collector configuration template with
    a `<LAB_ID>` placeholder;
  - `participant-instructions.txt`: the Grafana and Nodes dashboard addresses,
    the shared `training` login, and the setup block
    that participants run on each MicroCloud member: it installs the
    `opentelemetry-collector` snap (channel `COS_OTEL_COLLECTOR_CHANNEL` from
    `versions.env`), writes `/etc/otelcol/config.d/cos.yaml` and starts the
    service with `sudo snap start --enable opentelemetry-collector`.
- The participant tasks and their answers are in the training document and the
  lab answer key ("Optional Lab: COS Lite Observability").
- All participants share one Prometheus backend and one Grafana Viewer login:
  `lab_id` filters dashboards for convenience and is not tenant data isolation.
- The remote-write endpoint has no authentication: any client with a route to
  the COS bridge subnet can push metrics. Keep the subnet on the private lab
  network/VPN.

The summary at the end, and **13) Manage Environments > 1) Environment
details**, show the Catalogue, Grafana (`admin` login, plus the `training`
Viewer login and remote-write URL in training mode) and dashboard URLs under `http://<subnet>.200/`. Browsers on
this host can open them directly; browsers on other machines need a route to
the COS bridge subnet.

State: `~/.local/state/lab-automation/cos/` (`settings.env`, `access.env`,
`setup.log`, plus `host-config/` in demo mode) and `./output/shared-services/cos/`
(`otel-collector.yaml` and `participant-instructions.txt`) in training mode.

## MAAS (Demo and Training)

Select **12) MAAS** to deploy MAAS, PostgreSQL and an inner LXD VM host in one
dedicated VM (`lab-maas` on `lab-maasbr0`). On first install, option 12 asks
which profile to set up:

- **1) Demo** (default): prepares two Ready machines (`maas-demo-01` and
  `maas-demo-02`) for an instructor-led walkthrough.
- **2) Training**: asks how many Ready machines to prepare (`1-20`), scales
  `lab-maas` memory and disk automatically, isolates each machine (`maas-lab-01`
  .. `maas-lab-NN`) in its own resource pool (`lab-01` .. `lab-NN`), and creates
  a dedicated non-admin account (`lab01` .. `labNN`) per machine.

Only one profile can be installed on a host at a time. Rerunning option 12
reuses the saved profile and resumes an interrupted setup; to switch profiles,
remove the existing installation first with **13) Manage Environments > 7)
Destroy environments**.

| Component | Instance | Default resources |
| --- | --- | --- |
| MAAS (region and rack controller), PostgreSQL and an LXD host that provides the machines | `lab-maas` (Ubuntu VM) on its own bridge `lab-maasbr0` | Demo: 6 vCPU, 10 GiB RAM, 100 GiB disk; Training: scaled automatically (`max(10, 8 + 2*N)` GiB RAM, `max(100, 60 + 20*N)` GiB disk, 8 vCPU when `N > 4`) |

- No bare-metal hardware is needed. Inside `lab-maas`, LXD supplies virtual
  machines on a private bridge (`maas-pxe`); MAAS provides DHCP and DNS and
  PXE-boots them like physical servers. This machine network exists only inside
  the VM, and its subnet is reserved so that other services never choose it.
- The host must offer nested KVM (`/dev/kvm` with nested virtualization
  enabled); option 12 checks KVM before creating the VM, and warns with a
  `Continue anyway? [y/N]` prompt if currently available host memory or disk is
  tight.
- MAAS, PostgreSQL and LXD are installed from the snap channels in
  `versions.env` (`MAAS_CHANNEL`, `MAAS_POSTGRESQL_CHANNEL` and
  `MAAS_LXD_CHANNEL`). The snaps are held, so they stay on their installed
  revisions. A rerun never upgrades an installed MAAS: for a different
  version, destroy it and install it again.
- The installation downloads snaps and Ubuntu boot images, so its duration
  depends mostly on the connection: about 10 to 15 minutes on a fast one (plus
  ~1-2 minutes per additional training machine). Rerunning option 12 resumes a
  failed installation and reuses the VM. A rerun never touches a machine that
  has been allocated, deployed or released; it only creates missing machines
  and waits for machines that are still being commissioned.

Besides the versions in `versions.env`, option 12 reads these environment
variables when it starts:

| Variable | Default | Purpose |
| --- | --- | --- |
| `MAAS_PROFILE` | interactive prompt (`demo` on EOF) | Preselect `demo` or `training` without prompting |
| `MAAS_VM_CPU`, `MAAS_VM_MEMORY_GIB`, `MAAS_VM_DISK_GIB` | `6`, `10`, `100` (auto-scaled in training) | Size of `lab-maas`, applied when the VM is created |
| `MAAS_TARGET_COUNT` | `2` (or prompted `1-20` in training) | Number of Ready machines to prepare |

### Demo profile

- Setup creates two machines, `maas-demo-01` and `maas-demo-02` (2 vCPU, 2 GiB
  RAM and 20 GB disk each), commissions them and tags them `demo`. Both stay
  **Ready**, so nothing is deployed until you do it live. Setup also uploads an
  SSH key to MAAS, so every machine you deploy can be reached from the
  instructor shell.

Demo flow:

1. Open the web UI and show the **Machines** list: both demo machines are
   **Ready** and tagged `demo`. Show the VM host, the machine network with DHCP
   enabled and the synced Ubuntu images.
2. Select `maas-demo-01` and use **Take action > Deploy** with Ubuntu 24.04 LTS
   (the series in `MAAS_DEPLOY_SERIES`, the one setup imported).
   A deployment takes several minutes, so start it first and continue with the
   next points while it runs. Deploy `maas-demo-02` too if you want to show two
   machines at once.
3. When the machine is **Deployed**, log in from the instructor shell with
   `lxc exec lab-maas -- ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null ubuntu@<machine IP>`.
   The SSH key is already uploaded to MAAS; the options skip the host key check
   because every deployment creates new host keys.
4. **Release** the machines to return them to Ready.

### Training profile

- Option 12 asks how many Ready machines to prepare (`1-20`) and composes/commissions
  `maas-lab-01` .. `maas-lab-NN` (tagged `training`) in small batches of up to 3.
- MAAS 3.8 pool/group permissions restrict the default `Users` group so each
  non-admin account (`lab01` .. `labNN`, passwords `admingroup1` .. `admingroupN`)
  sees and deploys/releases **only** the machine in its own resource pool
  (`lab-01` .. `lab-NN`).
- Setup writes two owner-only files under `./output/shared-services/maas/`:
  - `participant-access.csv`: `username,password,maas_url,pool,machine` for each slot;
  - `participant-instructions.txt`: MAAS web UI URL and the ready-to-paste
    `cloud-init` snippet for Task 1.
- The participant tasks are UI-only (no SSH to the inner PXE network) and are
  documented in the training document and lab answer key ("Optional Lab: MAAS
  Bare-Metal Provisioning").

The summary at the end, and **13) Manage Environments > 1) Environment
details**, show the web UI address and the `admin` login with its generated
password. The web UI uses plain HTTP;
browsers on this host can open it directly, and browsers on other machines need
a route to the `lab-maasbr0` subnet. For the CLI, run
`lxc exec lab-maas -- bash`; the profile `admin` is already logged in.

The same lifecycle from the instructor shell (`lxc exec lab-maas -- bash`):

```bash
maas admin machines read | jq -r '.[] | "\(.hostname) \(.system_id) \(.status_name)"'
maas admin machine deploy <system_id> distro_series=noble
maas admin machine release <system_id>
```

State: `~/.local/state/lab-automation/maas/` (`settings.env`, `access.env`,
`setup.log`), plus `./output/shared-services/maas/` (`participant-access.csv`
and `participant-instructions.txt`) in training mode.

## MicroCloud Classroom Bundle (Menu 8)

Select **8) MicroCloud Classroom Bundle** to deploy a complete classroom
environment on one host in a single unattended run:

1. Collects all choices up front (~60 seconds): participant base name, number
   of participant labs, MicroCloud nodes per lab, shared services (all four or
   an individual subset of Cluster Manager, Landscape training, COS Lite
   training, and MAAS training), MAAS machine count (when selected), network
   mode and MicroCloud node sizing.
2. Verifies prerequisites before creating any VM: rejects any selected service
   already installed in `demo` mode, checks nested KVM when MAAS is selected,
   and subtracts pending shared-service CPU/RAM from the host budget before
   displaying the unified capacity plan for a single confirmation.
3. Runs sequentially without further prompts: MAAS training → Cluster Manager
   → Landscape training → COS Lite training → MicroCloud training batch labs
   (`DEPLOYMENT_MODE=training`; participants still install MicroCloud).
4. Generates owner-only (`0700`/`0600`) access artifacts under `./output/`
   (gitignored; override with `LAB_OUTPUT_DIR`):
   - `instructor/instructor-summary.txt`: all admin URLs, passwords, host-wide
     `sshuttle` command, and (when supplied) Ubuntu Pro token assignments;
   - `student-cards/<lab>.txt`: one self-contained card per participant with
     their own node IPs, SSH command, ready-to-run `sshuttle` (Linux/macOS) and
     `ssh -D` SOCKS5 (Windows/any OS) tunnel commands, OVN uplink values, DR
     partner, personal Ubuntu Pro token (when supplied), and logins/commands for
     every installed shared service (never includes service admin passwords);
   - `student-kits/<lab>-kit.zip`: a single ready-to-send archive per
     participant bundling `<lab>-access-card.txt`, `id_rsa_lab` (`0600`),
     pre-populated `connect.sh` (Linux/macOS) and `connect.ps1` (Windows
     PowerShell) quick helpers (`check`, `ssh <node>`, `tunnel`, `reset-keys`
     with automatic key permission fixing and isolated `known_hosts`), and any
     active training-service helper files (`register-node.sh`,
     `landscape-server-ca.pem`, and pre-filled `otelcol-cos.yaml`).

To regenerate access cards later (for example after adding another service,
setting a public host IP, or embedding Ubuntu Pro tokens from a private
1-token-per-line file), run:

```bash
./orchestrate.sh --cards [--pro-tokens ~/pro-tokens.txt] [--host-address <HOST_IP>]
```

## Environment Management (Menu 13)

Menu option **13) Manage Environments** brings all day-to-day inspection,
power, reset, card, preflight, and teardown actions into one submenu:

```text
1) Environment details & access (nodes, OVN uplinks, service logins, CSV)
2) Student lab status & progress (cluster health, joined nodes, OVN, Ubuntu Pro)
3) Start / Stop environments (per-lab, prefix, service or all)
4) Reset demo environments (restore MAAS, COS, Landscape & DR demos)
5) Regenerate participant access cards (SSH tunnels & optional Pro tokens)
6) Host & network preflight check (KVM, LXD, firewall & allowlist)
7) Destroy environments (single, prefix 'p', or destroy ALL 'a')
0) Back to the main menu
```

### Environment Details & Student Progress

1. **Environment details & access** (also shown automatically after MicroCloud
   deployments): displays a top-level summary followed by structured cards for
   each **installed** shared/demo service (collapsing uninstalled services into
   a single summary line), each participant lab, and the CSV/access-card export
   paths. Every lab card shows its node table (**NODE**, **STATE**, **MANAGEMENT
   IP**), plus OVN uplink values (`microcloud init`), `UPLINK ipv4.routes`, and
   DR partner pairings (`01`↔`02`, `03`↔`04`, odd lab with `instructor`) for
   MicroCloud labs.

![Environment details and access](docs/images/lab-overview.png)

2. **Student lab status & progress** (also available directly via
   `./orchestrate.sh --progress`): probes all participant labs in parallel and
   prints a live readiness card with VM counts, MicroCloud/Kubernetes cluster
   health and joined member counts, OVN uplink/workload summary, **DR
   cluster-link/replicator** and **Cluster Manager enrollment** badges (`DR`,
   `CM`), and how many VMs are currently attached to Ubuntu Pro (useful both
   after self-paced labs and at Wrap-Up to verify `sudo pro detach`). Every run
   also writes an owner-only completion report to
   `./output/instructor/student-progress.csv`.

![Student lab status and progress](docs/images/student-progress.png)

Interactive terminal sessions highlight running/stopped states and URLs, while
redirected output automatically switches to plain text and preserves complete
URLs and addresses within 80 columns.

The Cluster Manager section shows the address, the state of its VM, the
instructor and Keycloak administrator logins and the number of participant
accounts; the participant logins are in menu 9, **Show access**. Because the
service blocks include instructor passwords, do not share the output with
participants.

The lab rows (excluding instructor services) are also written to a CSV:

```text
./output/instructor/all-labs.csv
```

When per-participant access cards and kits have been generated (by training
menus **5-8** or `./orchestrate.sh --cards`), the **Export** section also prints
their directories (`./output/student-cards` and `./output/student-kits`).

The overview is also shown at the end of every MicroCloud deployment.

## Manage Existing Labs

When labs already exist for the selected scenario, the orchestrator offers:

```text
1) Deploy a new lab
2) Manage an existing lab
0) Cancel
```

All three lab products use the same numbered management actions:

| Product | Available actions |
| --- | --- |
| MicroCloud | Add / reconcile in place, rebuild, delete, cancel |
| Kubernetes Snap | Add / reconcile in place, rebuild, delete, cancel |
| Kubernetes Juju | Update in place, rebuild, delete, cancel |

### Rebuild

Rebuild destroys the selected lab and creates it again. Use it to:

- reduce a topology;
- change the MicroCloud network mode;
- recover a disposable lab that cannot be reconciled safely.

All data stored in the lab is permanently deleted.

### MicroCloud 2-Site DR Demo (Menu 2) & Demo Reset

Select **2) MicroCloud 2-Site DR Demo** under Automated Deployments for turnkey
pre-sales and instructor DR demonstrations:

- **2-Site MicroCloud DR Demo (`sitea` + `siteb`):** deploys two 3-node
  MicroCloud clusters (`sitea_microcloud` and `siteb_microcloud`), configures a
  bidirectional cluster link (`dr-link`), creates the replicated project
  `dr-demo` (`leader` on `sitea`, `standby` on `siteb`), launches both a live
  **virtual machine (`dr-vm`)** (when nested KVM is available) and a timestamp
  **container + custom Ceph volume (`dr-app` + `appdata`)**, configures the
  `to-site-b` replicator on a **5-minute cron schedule (`schedule=*/5 * * * *`)**
  for all instances (VMs and containers) and custom volumes in `dr-demo`, runs
  an immediate initial sync, and writes a step-by-step live switchover/failover
  walkthrough to `./output/instructor/dr-demo-walkthrough.txt`.
- **2-Site MicroCloud DR + Cluster Manager Demo:** deploys or reuses Cluster
  Manager in `demo` profile (`0` student accounts) and automatically enrolls
  both `sitea` and `siteb` via Juju's `enroll-cluster` action so both DR sites
  appear side-by-side in Cluster Manager immediately.
- **Reset Demo Environments (`13) Manage Environments > 4) Reset demo
  environments` or `./orchestrate.sh --reset-demos`):** restores installed
  `demo`-profile environments to their clean initial state without deleting VMs
  or touching any `training` labs — releases deployed `maas-demo-*` machines
  back to `Ready`, removes leftover `cos-demo-workload` containers, ensures
  Landscape demo containers are running, and fails back `siteb` → `sitea` so
  `sitea` is `leader` and `siteb` is `standby` again.

### Automatic Download Acceleration (APT, Snap & Base Images)

Multi-environment deployments (batch runs of 2+ labs, **8) MicroCloud Classroom
Bundle**, and **2) MicroCloud 2-Site DR Demo**) automatically warm LXD base
images and start a lightweight background APT cache container (`lab-pkg-cache`
with `apt-cacher-ng`) on the management bridge:

- Guest VMs use APT `Acquire::http::Proxy-Auto-Detect` with a `0.3s` probe that
  automatically falls back to `DIRECT` internet whenever `lab-pkg-cache` is
  stopped or removed, while `Acquire::https::Proxy` stays `DIRECT` so Ubuntu Pro
  ESM and HTTPS PPAs are never intercepted.
- Multi-cluster **full** deployments also download the scenario's `.snap` and
  `.assert` blobs once into `~/.cache/lab-automation/snaps/` and stage them
  into guest VMs before Ansible runs. Training labs continue to run standard
  `sudo snap install` commands.
- Destroying all environments (`a` in Destroy) removes `lab-pkg-cache`
  automatically. Advanced manual controls remain available on the CLI via
  `./orchestrate.sh --cache [status|enable|warm|disable|purge]`.

### Start / Stop (Pause & Resume)

To free host RAM without deleting labs or services (for example keeping MAAS or
COS stopped until the final day, or pausing MicroCloud labs while running
Kubernetes labs):

1. run `./orchestrate.sh` and select **13) Manage Environments > 3) Start / Stop
   environments** (or use `./orchestrate.sh --stop <target>` /
   `./orchestrate.sh --start <target>`);
2. select an individual lab workspace or service, `p` to start/stop all labs
   matching a prefix (such as `student`), or `a` to start/stop all installed
   environments in dependency order (services start before labs; labs stop
   before services).

Stopped (`STOPPED` / `FROZEN`) instances are excluded from active CPU and RAM
commitment calculations during new lab sizing while still preserving their disk
allocations.

### Destroy

To permanently remove one lab, a batch prefix, or the entire classroom:

1. run `./orchestrate.sh`;
2. select **13) Manage Environments > 7) Destroy environments**;
3. choose one of:
   - a numbered item to remove a single lab workspace or service (Cluster
     Manager, or any installed Landscape, COS Lite or MAAS `demo` or `training`
     environment);
   - `p` to destroy all lab workspaces matching a prefix (for example
     `student`);
   - `a` to destroy **all** active lab workspaces, installed shared/demo
     services, and saved training access cards in one step;
   - `0` to go back to the main menu;
4. type `yes` exactly when prompted.

![Destroy confirmation](docs/images/confirm-destroy.png)

Before destroying or rebuilding a lab workspace, the orchestrator performs a
best-effort Ubuntu Pro detach (`pro detach --assume-yes`) across running lab VMs
so forgotten attachments do not keep consuming Ubuntu Pro token seats.

After a destroy, the list is shown again with the remaining environments, so
several of them can be removed in one visit. Any answer other than `yes`
cancels that removal.

The orchestrator destroys tracked resources, removes safe owned MicroCloud
network remnants, deletes the OpenTofu workspace, and removes its generated
inventory file.

Lab-created MicroCloud networks include ownership tags. Cleanup removes only
networks attributed to the selected workspace; unowned or ambiguous networks
are left untouched.

## Access a Lab

### SSH

The preparation script creates one SSH key for lab access:

```text
~/.ssh/id_rsa_lab
```

Connect to any node shown in the deployment summary:

```bash
ssh -i ~/.ssh/id_rsa_lab ubuntu@<VM_IP>
```

### MicroCloud web UI

For a full MicroCloud deployment, use a URL printed in the final summary:

```text
https://<NODE_IP>:8443
```

### Kubernetes commands

For Snap deployments, commands can be run on a control-plane node:

```bash
lxc exec <control-plane-node> -- k8s kubectl get nodes
```

For Juju deployments, the final summary prints the command used to retrieve
the kubeconfig from the leader unit.

## Safety and Operational Behavior

- Run the orchestrator as the regular lab user, never with `sudo`.
- Each lab has a separate OpenTofu workspace and generated Ansible inventory.
- MicroCloud applies run serially to avoid provider races during volume
  creation.
- The LXD provider waits for asynchronous storage operations before reading
  resource state.
- Training deployments never run product installation playbooks.
- Kubernetes update paths are designed to reconcile or expand existing labs.
- In-place topology shrink is intentionally blocked.
- MicroCloud network cleanup is ownership-aware.
- Each MicroCloud lab's uplink bridge is the gateway of its own `/24` and NATs
  OVN traffic; node-side uplink NICs remain IP-free.
- Workspace deletion is verified before a destroy operation is reported as
  successful.

## Troubleshooting

### LXD works only with `sudo`

Run:

```bash
./prep_host.sh
```

If it adds your user to the `lxd` group, run:

```bash
newgrp lxd
```

or open a new login session. Confirm that `lxc info` works without `sudo`
before starting the orchestrator.

### The orchestrator says not to run as root

Exit the root shell and run:

```bash
./orchestrate.sh
```

as the regular user who prepared the host.

### A lab name already exists

Select **Manage an existing lab** instead of **Deploy a new lab**. Then choose
the update, rebuild, delete, or cancel action offered for that product.

### I need fewer Kubernetes nodes

In-place shrinking is intentionally blocked. Rebuild the lab and select the
smaller topology.

### A MicroCloud subnet collision is reported

The selected four-NIC subnet overlaps a host route, LXD network, another
managed lab, the other network plane, or the OVN uplink pool
(`172.30.0.0/16`). Run the deployment again and enter an
unused IPv4 CIDR when prompted.

Do not bypass the check unless the networks are intentionally isolated and you
fully understand the routing design.

### A MicroCloud deployment reports validation warnings

`PASSED WITH WARNINGS` means the core deployment succeeded but a
version-specific OVN or Ceph introspection check could not be completed.
Review the warning text and run the suggested manual verification.

A confirmed address or CIDR mismatch remains a validation failure.

### A deployment stopped partway through

Do not manually create duplicate resources immediately. First inspect the
selected workspace:

```bash
tofu workspace list
tofu workspace select <workspace>
tofu state list
```

For a disposable lab, use **Destroy Environments** and deploy it again. The
destroy workflow also attempts safe cleanup of known MicroCloud remnants.

### A destroyed lab is still listed

Update to the latest repository version and run the destroy action again. An
empty workspace can be selected safely; the current workflow verifies that it
is removed before reporting success.

To inspect workspaces:

```bash
tofu workspace list
```

### SSH uses `/root/.ssh/id_rsa_lab`

The lab was previously created from a root-run orchestrator. Destroy and
recreate the affected lab as the regular user so the correct SSH key is
injected.

### Update the repository in place (`--update`)

To update to the latest version (or a specific release tag/branch) **without
destroying or restarting any running VMs, OpenTofu workspaces, inventories,
shared-service credentials, or `./output/` files**:

```bash
lab-automation --update            # or: ./orchestrate.sh --update
lab-automation --update v1.1.0     # pin/upgrade to a specific tag or branch
```

What `--update` guarantees:

1. **Active-operation lock guard:** refuses to update while a `tofu` or
   `ansible-playbook` run is active in the installation directory.
2. **Automatic OpenTofu state backup:** saves a private (`0600`) timestamped
   archive of `terraform.tfstate*` and `.terraform.lock.hcl` under
   `~/.local/state/lab-automation/backups/` (keeping the 10 most recent).
3. **Zero state/output clobbering:** updates code files only, leaving
   `terraform.tfstate.d/`, `inventory_*.yaml`, `./output/`, and
   `~/.local/state/lab-automation/` untouched.
4. **VM image & package preservation:** `lxd_instance` resources ignore future
   `UBUNTU_IMAGE` default changes (`lifecycle { ignore_changes = [image] }`), so
   scaling out an existing lab after an upgrade never replaces existing VMs.
5. **Silent provider reconciliation:** runs `tofu init -input=false` quietly if
   providers are already initialized.

## Further Reading and Support

This repository automates several independent products. Refer to their official
documentation for product concepts and advanced administration:

- [MicroCloud documentation](https://documentation.ubuntu.com/microcloud/latest/)
- [Canonical Kubernetes documentation](https://documentation.ubuntu.com/canonical-kubernetes/latest/)
- [Juju documentation](https://documentation.ubuntu.com/juju/3.6/)
- [LXD documentation](https://documentation.ubuntu.com/lxd/latest/)
- [OpenTofu documentation](https://opentofu.org/docs/)

To report a problem with this automation, open an issue in the
[GitHub repository](https://github.com/ismailkayi/lab-automation/issues).
Include:

- the selected scenario and topology;
- the current Git commit (`git rev-parse --short HEAD`);
- the host and LXD versions;
- the complete error message;
- the output of `tofu workspace show` and `tofu state list`, when relevant.

Remove credentials, private keys, tokens, and other sensitive values before
sharing logs.

## Project Layout

| Path | Purpose |
| --- | --- |
| `install.sh` | One-line bootstrap installer and non-destructive in-place updater (`lab-automation` global CLI) |
| `prep_host.sh` | Host preparation and prerequisite validation |
| `orchestrate.sh` | Interactive deployment and lifecycle management |
| `versions.env` | Snap and charm channels, images and Git refs that the scripts install |
| `main.tf` | LXD infrastructure definitions |
| `.terraform.lock.hcl` | Locked OpenTofu provider versions and checksums |
| `playbooks/microcloud.yml` | Full MicroCloud installation and validation |
| `playbooks/k8s_snap.yml` | Full Canonical Kubernetes Snap deployment |
| `playbooks/k8s_juju.yml` | Full Juju-managed Kubernetes deployment |
| `scripts/cluster_manager.sh` | Instructor Cluster Manager menu (host side) |
| `scripts/cluster_manager_guest.sh` | Cluster Manager installation inside the service VM |
| `scripts/landscape.sh` | Landscape lifecycle (demo and training profiles) |
| `scripts/landscape_guest.sh` | Landscape server installation inside `lab-landscape` |
| `scripts/landscape_client.sh` | Single demo client registration |
| `scripts/cos.sh` | COS Lite lifecycle (demo and training profiles) and host LXD monitoring settings |
| `scripts/cos_guest.sh` | Canonical Kubernetes, Juju and COS Lite installation inside `lab-cos` |
| `scripts/cos_node_dashboard.json` | Grafana Node dashboard imported by the COS Lite training profile |
| `scripts/maas.sh` | MAAS lifecycle (demo and training profiles) |
| `scripts/maas_guest.sh` | MAAS, the LXD machine host, commissioning and training pools/accounts inside `lab-maas` |
| `scripts/lab_overview.sh` | Instructor lab overview |
| `scripts/training_bundle.sh` | One-step MicroCloud Classroom Bundle orchestrator (menu 8) and universal participant access cards |
| `scripts/preflight.sh` | Read-only host, KVM, firewall and allowlist preflight check (`menu 13 > 6` / `--preflight`) |
| `scripts/power_management.sh` | Per-lab, prefix and service Start/Stop power control (`menu 13 > 3` / `--start` / `--stop`) |
| `scripts/pkg_cache.sh` | Automatic background APT cacher (`Proxy-Auto-Detect` `DIRECT` fallback), LXD image warmup and snap blob cache (`--cache`) |
| `scripts/dr_demo.sh` | Turnkey 2-Site MicroCloud DR demo (menu 2) and non-destructive Demo Reset (`menu 13 > 4` / `--reset-demos`) |
| `scripts/remote.sh` | SSH Push & Remote Agent mode (`--remote [user@]host[:port]`) with auto-prep, `tmux` protection, and local `./remote-outputs/` sync |
| `scripts/self_update.sh` | Version reporting (`--version`) and safe temporary-copy self-updater (`--update [ref]`) |
| `CHANGELOG.md` | Release history and versioned feature summary |
| `.github/workflows/ci.yml` | Automated syntax, ShellCheck, OpenTofu and unit-test CI workflow |
| `tests/` | Targeted regression tests |
| `docs/images/` | Documentation screenshots |
| `output/` | Generated student kits, access cards, instructor CSVs & service guides at runtime (gitignored; override via `LAB_OUTPUT_DIR`) |
| `remote-outputs/` | Pulled `./output/` mirrors per remote Ubuntu server when using `--remote` (gitignored) |
| `terraform.tfstate.d/` | Per-workspace OpenTofu state generated at runtime |
| `inventory_<workspace>.yaml` | Per-lab Ansible inventory generated at runtime |

## Next Steps

For a safe first run on an Ubuntu Server:

```bash
curl -fsSL https://raw.githubusercontent.com/ismailkayi/lab-automation/main/install.sh | bash
lab-automation --preflight
lab-automation
```

Choose a training scenario, accept a conservative or balanced sizing profile,
and confirm SSH access to each node before creating a full deployment.
