# Shared Services, Classroom Bundle, and Participant Kits

[← Back to README](../README.md)

`lab-automation` deploys four shared Canonical portfolio services (**Cluster
Manager**, **Landscape 26.04**, **COS Lite**, and **MAAS 3.8**), each supporting
an instructor-only **`Demo`** profile and a multi-student **`Training`**
profile, plus a one-step **Classroom Bundle (Menu 8)**.

---

## MicroCloud Classroom Bundle (Menu 8) & Student Kits

Select **8) MicroCloud Classroom Bundle** to stand up an entire partner training
classroom in one unattended run:

1. **Upfront prompts (~60 seconds):** collects base name (`student`), student
   count, nodes per lab, which shared services to enable in `training` mode
   (Cluster Manager, Landscape, COS Lite, MAAS), whether to create isolated
   per-student OS SSH tunnel accounts (`student01..NN`, zero `sudo`, never in
   `lxd`), network layout, and sizing.
2. **Unified capacity check:** subtracts pending shared-service VMs from the
   host budget before sizing student MicroCloud labs, and enables the automatic
   host APT/image cache (`lab-pkg-cache`).
3. **Sequential provisioning:** deploys selected shared services first, then
   provisions `student01..NN` training labs.
4. **Ready-to-send deliverables under `./output/`:**
   - `./output/student-kits/<lab>-kit.zip`: single archive per participant
     containing `<lab>-access-card.txt`, `id_rsa_lab` (`0600`), pre-populated
     **`connect.sh`** (Linux / macOS / WSL) and **`connect.ps1`** (Windows
     PowerShell) SSH & browser-tunnel helpers, and any active training-service
     files (`register-node.sh`, `landscape-server-ca.pem`, `otelcol-cos.yaml`),
     with **zero admin credentials** included.
   - `./output/student-cards/<lab>.txt`: plain-text participant card (`0600`).
   - `./output/instructor/instructor-summary.txt`: instructor-only admin URLs,
     passwords, and host-wide `sshuttle` command.

### Refreshing Cards, Tunnel Accounts & Ubuntu Pro Tokens

Provision or sync isolated OS SSH tunnel accounts (`student01..NN`, locked
password, authorized with `id_rsa_lab.pub`, no `sudo` / `lxd` group) and
regenerate cards and `.zip` kits anytime (each student's `connect.sh` and
`connect.ps1` automatically use their own `studentXX@<HOST_IP>` tunnel login):

```bash
lab-automation --tunnel-users sync --host-address 203.0.113.50
lab-automation --cards --host-address 203.0.113.50 --pro-tokens ~/pro-tokens.txt
```

Inside any extracted `<lab>-kit.zip`, participants can connect immediately:

```bash
# Linux / macOS / WSL
./connect.sh check
./connect.sh tunnel          # starts sshuttle (or SOCKS5 fallback)
./connect.sh ssh 1           # SSH directly into node 1

# Windows PowerShell
.\connect.ps1 tunnel         # starts OpenSSH SOCKS5 proxy on 127.0.0.1:1080
.\connect.ps1 ssh 1
```

---

## 9) MicroCloud Cluster Manager (`Demo` & `Training`)

Creates bridge `lab-cmbr0` (`172.31.X.0/24`) and VM `lab-cluster-manager`
(`6 vCPU, 12 GiB RAM, 80 GiB disk`) running Canonical Kubernetes, Juju,
Keycloak OIDC (`http://172.31.X.210:8080`), PostgreSQL, Traefik, and Cluster
Manager (`https://172.31.X.220`, Connector `:9100`):

- **1) Demo:** instructor-only account (`0` student accounts) with one-click
  auto-enrollment of any automated MicroCloud cluster on the host.
- **2) Training:** creates `student01..NN` (`admingroup1..N`) in Keycloak so
  each participant can sign in and enroll their own cluster. Re-running raises
  the participant count non-destructively.
- **Outputs:** participant logins in
  `./output/shared-services/cluster-manager/participant-access.csv`; admin
  credentials in `~/.local/state/lab-automation/cluster-manager/instructor-access.txt`
  (also shown in `lab-automation --overview`).

> [!WARNING]
> Keycloak runs over HTTP and classroom passwords are kept simple for isolated
> labs. Expose `172.31.0.0/16` only over the private lab VPN or SSH tunnel.

---

## 10) Landscape 26.04 (`Demo` & `Training`)

Deploys Landscape Quickstart (with Task Handler, Outbox, and **Debarchive** for
repository mirrors) inside `lab-landscape` (`2 vCPU, 8 GiB RAM, 40 GiB disk`)
with a DHCP-reserved IP-based HTTPS URL (`https://<ip>/`):

- **1) Demo:** also launches 3 auto-registered LXD system containers (Ubuntu
  `26.04`, `24.04`, `22.04`); optionally attaches an Ubuntu Pro token to enable
  ESM Infra & ESM Apps (automatically detached on destroy).
- **2) Training:** deploys a clean server with `0` demo clients, enables
  key-authenticated auto-acceptance, and writes `landscape-ca.pem`,
  `register-node.sh` (`sudo bash register-node.sh <lab_id>`), and
  `participant-instructions.txt` to `./output/shared-services/landscape/` (and
  into `<lab>-kit.zip`).

---

## 11) COS Lite (`Demo` & `Training`)

Deploys Canonical Kubernetes, Juju, and COS Lite (Grafana, Prometheus, Loki,
Alertmanager, Traefik, Catalogue) inside `lab-cos` (`4 vCPU, 12 GiB RAM, 60 GiB
disk`) on `lab-cosbr0`:

- **1) Demo:** configures this host's LXD metrics and Loki event stream
  (recording ownership under `~/.local/state/lab-automation/cos/host-config/` so
  destroy restores only unchanged demo settings) and imports the official LXD
  Grafana dashboard (`19131`).
- **2) Training:** leaves host LXD settings untouched, imports the multi-lab
  **Nodes** dashboard (`lab_id` / `node` filters), creates a read-only Grafana
  `training` Viewer login, and exports `otel-collector.yaml` and
  `participant-instructions.txt` under `./output/shared-services/cos/` (and
  pre-filled `otelcol-cos.yaml` inside each `<lab>-kit.zip`).

---

## 12) MAAS 3.8 (`Demo` & `Training`)

Deploys MAAS (region + rack), PostgreSQL, and an inner LXD PXE VM host inside
`lab-maas` on `lab-maasbr0` (requires nested KVM on the outer host):

- **1) Demo** (`6 vCPU, 10 GiB RAM, 100 GiB disk`): commissions two Ready
  machines (`maas-demo-01`, `maas-demo-02`) tagged `demo`.
- **2) Training:** prompts for `1–20` machines, scales `lab-maas` RAM and disk
  automatically (`max(10, 8 + 2*N)` GiB RAM, `max(100, 60 + 20*N)` GiB disk),
  isolates `maas-lab-01..NN` into dedicated resource pools (`lab-01..NN`), and
  creates non-admin accounts (`lab01..NN` / `admingroup1..N`) written to
  `./output/shared-services/maas/` and embedded in participant cards.
