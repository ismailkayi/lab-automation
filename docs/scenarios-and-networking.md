# Lab Scenarios, Networking, and Capacity Sizing

[← Back to README](../README.md)

This guide covers full vs. training deployments, MicroCloud and Canonical
Kubernetes topologies, OVN/Ceph networking layouts, 2-Site DR demos, and batch
capacity sizing.

---

## Full vs. Training Deployments

Every core scenario (**MicroCloud**, **Canonical Kubernetes Snap**, and
**Canonical Kubernetes Juju**) is available as either a ready-to-use automated
deployment (Menus **1, 3, 4**) or an infrastructure-only training lab (Menus
**5, 6, 7**):

| Behavior | Automated deployment (Menus 1–4) | Training lab (Menus 5–8) |
| --- | --- | --- |
| Creates LXD virtual machines | Yes | Yes |
| Creates networking and disks | Yes | Yes |
| Injects `~/.ssh/id_rsa_lab` | Yes | Yes |
| Waits for `cloud-init` & verifies SSH | Yes | Yes |
| Installs product snaps/charms | Yes (from [`versions.env`](../versions.env)) | No (left to participant) |
| Bootstraps cluster | Yes | No (left to participant) |
| Generates `<lab>-kit.zip` & access card | N/A | Yes (`./output/student-kits/`) |

- **MicroCloud Training** prepares each VM with a root disk, a Ceph OSD disk, an
  additional local ZFS disk, and management + IP-free OVN uplink NICs.
- **Canonical Kubernetes Snap Training** leaves `k8s` snap installation and
  cluster bootstrap to the participant.
- **Canonical Kubernetes Juju Training** creates a dedicated Juju controller VM
  plus control-plane and worker VMs, leaving Juju bootstrap and charm deployment
  to the participant.

---

## Lab Names and OpenTofu Workspace Isolation

When prompted for a short lab name (for example `demo`), `lab-automation`
creates an isolated OpenTofu workspace and inventory file per scenario:

| Selection | OpenTofu Workspace |
| --- | --- |
| MicroCloud (automated) | `demo_microcloud` |
| MicroCloud Training | `demo_training-microcloud` |
| Canonical K8s - Snap | `demo_k8s-snap` |
| Canonical K8s - Snap Training | `demo_training-k8s-snap` |
| Canonical K8s - Juju | `demo_k8s-juju` |
| Canonical K8s - Juju Training | `demo_training-k8s-juju` |

Full and training variants never collide even when given the same short name. Do
not manually delete `terraform.tfstate.d/` while labs exist; use **13) Manage
Environments → 7) Destroy environments** instead.

---

## MicroCloud 3 LTS (Menus 1, 2 & 5)

A MicroCloud lab deploys **3 to 10 Ubuntu VMs** (default: 3), each with a root
disk, a dedicated Ceph disk, and (in training mode) a dedicated local disk.

![MicroCloud deployment summary](images/microcloud-status.png)

### Network Layouts

1. **Standard — 2 NICs (default):**
   - `enp5s0` (Management): SSH, MicroCloud discovery, LXD API (`:8443`), and
     intra-cluster traffic.
   - `enp6s0` (OVN uplink): dedicated IP-free interface brought up at boot.
2. **Fully Segregated — 4 NICs:**
   - Adds dedicated `/24` networks for **OVN Geneve underlay** and **Ceph
     public/replication** traffic, automatically validated against host routes,
     LXD subnets, and other managed labs to prevent CIDR collisions.

### OVN Uplink & External Access

Every MicroCloud lab receives its own `/24` out of `172.30.0.0/16`:

- The host-side LXD uplink bridge owns `.1/24` and NATs outbound traffic to the
  internet while keeping guest uplink NICs IP-free.
- `.100`–`.200` is assigned to OVN virtual routers (`microcloud init`).
- `.224/27` is reserved for OVN network forwards and load balancers
  (`lxc network set UPLINK ipv4.routes=172.30.X.224/27`).
- Full deployments configure all of these automatically; training deployments
  print them on screen and write them into each student's access card.

### In-Place Scale-Out vs. Rebuild

- **Scale out (`Manage an existing lab → 1) Add nodes / reconcile in place`):**
  adds new node VMs (`>=` current count) without touching existing nodes. In
  automated mode, Ansible installs the snaps and runs a non-interactive
  MicroCloud member-add preseed; in training mode, only the new VMs, NICs, and
  disks are provisioned so the student can run `microcloud add` / `join`.
- **Rebuild (`2) Rebuild`):** required only when shrinking node count or
  changing between 2-NIC and 4-NIC modes (destroys and recreates the lab).

### Turnkey 2-Site MicroCloud DR Demo (Menu 2)

Deploys two 3-node MicroCloud clusters (`sitea_microcloud` as `leader`,
`siteb_microcloud` as `standby`), establishes a bidirectional `dr-link`, creates
the replicated project `dr-demo` with both a **nested VM (`dr-vm`)** (when
nested KVM is available) and a **container + custom Ceph volume (`dr-app` +
`appdata`)**, configures 5-minute scheduled replication (`*/5 * * * *`),
optionally installs/enrolls both sites into **Cluster Manager**, and writes a
live switchover/failover walkthrough to
`./output/instructor/dr-demo-walkthrough.txt`. Run `lab-automation --reset-demos`
anytime after a failover demo to fail back to `sitea` cleanly.

---

## Canonical Kubernetes — Snap & Juju (Menus 3, 4, 6 & 7)

| Scenario | Topology | In-Place Scale-Out |
| --- | --- | --- |
| **Canonical K8s — Snap** (Menus 3 & 6) | `1` or `3` control-plane VMs + `0..N` workers (default: `3cp + 1w`) | Yes (`Manage an existing lab → 1) Add nodes / reconcile in place`) |
| **Canonical K8s — Juju** (Menus 4 & 7) | `1` Juju controller VM + `1` or `3` control-plane VMs + `1..N` workers (default: `1 ctrl + 1cp + 1w`) | Yes (`Manage an existing lab → Update in place`) |

Shrinking Kubernetes node counts in place is intentionally blocked; choose
**Rebuild** when a smaller topology is needed.

---

## Sizing Profiles & Batch Capacity Admission

Before creating VMs, the sizing advisor inspects host CPU, RAM, and disk and
offers four profiles (`balanced`, `conservative`, `performance`, `custom`):

![MicroCloud sizing advisor](images/microcloud-sizing.png)

![Kubernetes sizing advisor](images/k8s-sizing.png)

### Sequential Batch Provisioning (`2–50` Labs)

Choose **2) Multiple identical labs (sequential batch)** to create zero-padded
labs (`student01` .. `student12`) sequentially:

- **Host-aware capacity plan:** counts active LXD CPU/RAM commitments (stopped
  VMs do not lock active RAM), enforces a workable `>= 2 vCPU / 4 GiB RAM`
  per-node floor, and checks against a soft budget of **4:1 vCPU overcommit**
  and **85% physical RAM** (asking `Continue anyway with overcommit? [y/N]` if
  exceeded, and blocking unconditionally only on hard physical limits).
- **Resilient unattended execution:** if one lab fails mid-batch (for example a
  transient network hiccup), it is marked `FAILED` while remaining labs continue
  deploying. Re-running the same batch parameters reconciles only unfinished
  workspaces.
