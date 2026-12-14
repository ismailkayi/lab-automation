# Operations, Remote Mode, Updates, and Troubleshooting

[← Back to README](../README.md)

This guide covers day-to-day environment management, remote SSH orchestration
(`--remote`), non-destructive updates (`--update`), `versions.env`, download
caching (`--cache`), and common troubleshooting checks.

---

## Environment Management (Menu 13 & CLI)

All inspection, power, reset, preflight, and teardown operations are grouped
under **13) Manage Environments** (**Status & Visibility**, **Power & Demo
Lifecycle**, **Classroom & Host Readiness**, and **Teardown**) and exposed
directly via `lab-automation` flags:

### 1. Environment Details & Logins (`--overview`)

Displays structured cards for every installed shared/demo service (URLs and
generated instructor logins), every lab workspace (node states, management IPs,
OVN uplink & `ipv4.routes` values, DR partner pairings), and exports
`./output/instructor/all-labs.csv`.

![Environment details and access](images/lab-overview.png)

### 2. Live Student Progress (`--progress`)

Probes all participant labs in parallel and reports VM state, MicroCloud /
Kubernetes cluster health, OVN uplink/forwards, **DR link/replicator** and
**Cluster Manager enrollment** badges, and **Ubuntu Pro** attached VM counts
(also exported to `./output/instructor/student-progress.csv`).

![Student lab status and progress](images/student-progress.png)

### 3. Start / Stop Power Controls (`--start` / `--stop`)

Pause labs or shared services to free host RAM without deleting disks or state
(stopped VMs are excluded from active CPU/RAM sizing commitments):

```bash
lab-automation --stop student        # stop all labs matching prefix 'student'
lab-automation --stop maas           # stop lab-maas until Demo Day
lab-automation --start all           # start services first, then labs
```

### 4. Non-Destructive Demo Reset (`--reset-demos`)

Restores installed `demo`-profile environments to a clean initial state without
rebuilding VMs or touching `training` labs: releases deployed `maas-demo-*`
machines back to `Ready`, removes disposable `cos-demo-workload` containers,
ensures Landscape demo containers are running, and fails back `siteb` → `sitea`
in the 2-Site DR Demo.

### 5. Host & Network Preflight (`--preflight`)

Read-only check validating non-root execution, required CLI tools, `/dev/kvm`
and nested virtualization, LXD storage/bridge defaults, Docker/UFW bridge
forwarding rules (`FORWARD` policy), and outbound allowlist reachability
(`--skip-network` skips outbound HTTP probes).

### 6. Student SSH Tunnel Accounts (`--tunnel-users` / `13 → 8`)

Creates, inspects, or removes strictly unprivileged OS accounts (`student01..NN`)
on the lab host (locked password, `id_rsa_lab.pub` SSH key, never in `sudo` or
`lxd`) and injects each student's username into their access card and
`<lab>-kit.zip` helpers (`connect.sh` / `connect.ps1`):

```bash
lab-automation --tunnel-users sync      # create/verify accounts for active training labs & refresh kits
lab-automation --tunnel-users status    # list managed tunnel accounts
lab-automation --tunnel-users remove    # remove all managed tunnel accounts
```

### 7. Teardown (`13 → 7) Destroy environments`)

Supports destroying a single workspace/service, all labs matching a prefix
(`p`), or the entire classroom (`a`, including shared services, `lab-pkg-cache`,
managed student tunnel accounts, and `./output/`). Running lab VMs automatically
execute a best-effort `pro detach --assume-yes` before deletion so Ubuntu Pro
token seats are freed.

![Destroy confirmation](images/confirm-destroy.png)

---

## Remote Host Execution (`--remote`)

Run `lab-automation` from your laptop against any SSH-reachable Ubuntu Server
(requires only `ssh` and `tar` locally):

```bash
# Interactive menu (native local terminal scrollback & copy/paste)
lab-automation --remote ubuntu@203.0.113.50 -i ~/.ssh/partner.pem

# One-command browser & subnet tunnel (auto-discovers remote LXD/service CIDRs & Web UIs)
lab-automation --remote ubuntu@203.0.113.50 -i ~/.ssh/partner.pem --tunnel

# Through a bastion / jumphost (with optional separate --jump-key if bastion uses a different key)
lab-automation --remote ubuntu@10.50.0.20 -J jump@bastion.example.com --jump-key ~/.ssh/bastion.pem -i ~/.ssh/lab.pem --tunnel

# Optional disconnect-safe remote tmux session (50k history + mouse wheel scroll)
lab-automation --remote ubuntu@203.0.113.50 -i ~/.ssh/partner.pem --tmux

# Non-interactive remote commands & output sync
lab-automation --remote ubuntu@203.0.113.50 --preflight
lab-automation --remote ubuntu@203.0.113.50 --cards --pro-tokens ./pro-tokens.txt
lab-automation --remote ubuntu@203.0.113.50 --pull-only
```

- Refuses `root@` SSH logins so state and keys stay owned by the regular sudo
  user.
- Streams only code files to `~/lab-automation` on the server, auto-runs host
  preparation on first connection, resets the multiplexed `ControlMaster` socket
  so new `lxd` group membership activates immediately, and pulls remote
  `./output/` (along with an executable `connect-host.sh` helper for `tunnel`,
  `host`, and `vm <VM_IP>` ProxyJump SSH) into
  `~/lab-automation/remote-outputs/<host>/` (`0700`).
- Whenever you deploy a full lab or demo service over `--remote` (or inside any
  direct SSH session via `$SSH_CONNECTION`), the completion summary and
  `--overview` automatically display a **Remote Browser & SSH Access** card with
  pre-filled `sshuttle` and SOCKS5 commands for the active host subnets and save
  a persistent copy to `./output/instructor/tunnel-access.txt` (`0600`).

---

## In-Place Updates (`--update`) & Product Versions (`versions.env`)

### Non-Destructive In-Place Update

```bash
lab-automation --update              # update current branch (default: main)
lab-automation --update v1.2.0       # switch/pin to a specific release tag
```

1. **Active-lock protection:** aborts safely if a `tofu` or `ansible-playbook`
   process or `.terraform.tfstate.lock.info` is active.
2. **State backup:** archives `terraform.tfstate*` and `.terraform.lock.hcl` to
   `~/.local/state/lab-automation/backups/` (`0600`, retains latest 10).
3. **Zero state/VM clobbering:** updates code files only; `lxd_instance`
   resources declare `lifecycle { ignore_changes = [image] }` so future
   `UBUNTU_IMAGE` updates never recreate existing VMs during scale-out.

### Customizing Product Channels (`versions.env`)

All product snap/charm channels and VM images live in
[`versions.env`](../versions.env). Environment variables override file values
for one-off runs:

```bash
MAAS_CHANNEL=3.9/stable lab-automation
```

Values apply to **new** installations only; reruns intentionally avoid upgrading
already-installed snaps or charms (`CM_KEYCLOAK_IMAGE` and `COS_LITE_REF` are
reconciled declaratively).

---

## Automatic Download Cache (`--cache`)

Batch runs (`2+` labs), Menu **8**, and Menu **2** automatically warm LXD base
images, start a lightweight `apt-cacher-ng` container (`lab-pkg-cache`) with a
`0.3s` `DIRECT` fallback inside guest VMs, and cache `.snap`/`.assert` blobs on
the host for multi-cluster full deployments. Manual controls:

```bash
lab-automation --cache [status|enable|warm|warm-snaps|disable|purge]
```

---

## Troubleshooting

- **Do not run with `sudo` or as `root`:** always invoke `lab-automation` as
  your regular sudo user; `lab-automation --prepare` requests `sudo` internally
  only where required and activates `lxd` group access automatically.
- **OVN instances inside a lab have no internet access:** Docker or UFW on the
  outer host may be dropping routed bridge traffic (`FORWARD` policy `DROP`).
  Run `lab-automation --preflight` to detect and see the exact rule to allow LXD
  bridge forwarding.
- **MicroCloud 4-NIC subnet collision:** pick an unused `/24` outside host
  routes, LXD bridges, and `172.30.0.0/16` (`OVN` uplink pool).
- **Bastion / jumphost rejects `ProxyJump` (`administratively prohibited`):**
  no routing, `ip_forward`, `iptables`, or `sudo` is needed on the bastion,
  only OpenSSH TCP forwarding (`AllowTcpForwarding yes`, the OpenSSH default, or
  `AllowTcpForwarding local` + `PermitOpen <LAB_HOST_IP>:22` on hardened
  corporate bastions).
- **Interrupted deployment:** for single labs, either re-run **Manage an
  existing lab → Reconcile / Rebuild** or remove via **13 → 7) Destroy
  environments**; for batches, re-run the same batch parameters to resume only
  failed workspaces.
