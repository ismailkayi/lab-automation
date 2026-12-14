# Changelog

All notable changes to Canonical Lab Automation are documented in this file.

## [1.2.1] - 2026-12-14

### Added

- **Isolated Student OS SSH Tunnel Accounts (`--tunnel-users`, Menu 8 & Menu 13)**
  - Added `scripts/tunnel_users.sh` (`lab-automation --tunnel-users [status|sync|create|remove]` and **Menu 13 → 8) Student SSH tunnel accounts**) to create, inspect, and clean up strictly unprivileged per-participant OS accounts (`student01..NN`, locked password, `id_rsa_lab.pub` SSH key, never in `sudo` or `lxd`) with GECOS ownership tagging so pre-existing human/service accounts are never modified or deleted.
  - Integrated into **Menu 8 (`MicroCloud Classroom Bundle`)** upfront prompts and **`tb_write_access_cards`**: when a managed tunnel account exists for `<lab>`, its access card and `<lab>-kit.zip` helpers (`connect.sh` / `connect.ps1`) automatically target `<lab>@<HOST_IP>` instead of sharing the instructor's administrative SSH account (including under `--remote`).
  - Automatic teardown cleanup: removing a student's last training lab deletes that student's managed tunnel account, and `Destroy → a` (or dedicated destroy item) terminates open tunnel processes for managed UIDs and removes all managed student tunnel accounts.

## [1.2.0] - 2026-12-04

### Added & Changed

- **Automatic Remote Tunnel Detection, `--tunnel`, `--jump-key`, and Persistent `tunnel-access.txt`**
  - Automatically detects `--remote` and direct SSH sessions (`$SSH_CONNECTION`, including 1:1 Cloud NAT awareness), prints a **Remote Browser & SSH Access** card (`sshuttle` + SOCKS5 `:1080`) across all Full/Demo/Batch deployment summaries and `--overview`, and saves a persistent `0600` reference to `./output/instructor/tunnel-access.txt` (automatically pulled to `remote-outputs/<host>/instructor/tunnel-access.txt`).
  - Added `lab-automation --remote user@host [-i key.pem] [-J jump@bastion] [--jump-key bastion.pem] --tunnel [--socks]` to auto-discover remote LXD/service subnets and active Web UIs (MicroCloud `:8443`, Cluster Manager, Keycloak, COS Grafana, MAAS, Landscape) and launch `sshuttle` or an OpenSSH SOCKS5 proxy in one command (including dual-key bastion `ProxyCommand` support).
  - Generates an executable `connect-host.sh` helper (`tunnel`, `host`, and `vm <VM_IP>` ProxyJump SSH) inside `remote-outputs/<host>/`.
- **Grouped Menu 13 (`Manage Environments`) Layout**
  - Organized the 7 management options under clear `▸` subheadings (**Status & Visibility**, **Power & Demo Lifecycle**, **Classroom & Host Readiness**, **Teardown**) while preserving existing option numbers.
- **Streamlined `README.md` & Modular `docs/` Reference Guides**
  - Distilled `README.md` into a concise quick-start and unified `lab-automation` CLI overview while organizing deep scenario/networking, shared-service/classroom, and operations/troubleshooting references under `docs/`.

## [1.1.1] - 2026-12-03

### Fixed & Changed

- **Native Terminal Scrollback by Default in `--remote` + Smooth `--tmux` Option**
  - `--remote` now runs interactive sessions directly over SSH (`ServerAliveInterval=30`) by default so native terminal scrollbars, mouse-wheel scrolling, drag-selection copy/paste, and post-exit scrollback work identically to local runs.
  - Added explicit `--tmux` opt-in for unstable networks, running on an isolated `tmux -L lab-automation` socket with `history-limit 50000` and `mouse on` enabled automatically.
- **Caller Working Directory Preservation (`LAB_CALLER_PWD`) & Accurate Output Paths**
  - When `lab-automation` is invoked from outside `~/lab-automation`, relative CLI path arguments (`-i`/`--ssh-key`, `--pro-tokens`, `--local-output`, `--source-dir`, `--bin-dir`) resolve against the caller's shell directory, and displayed output paths use copy-pasteable `~/...` paths (with trailing `/` and directory contents summaries) instead of misleading `./...` paths.
- **Consistent `lab-automation` Subcommand `--help` & Error Hints**
  - Added `--help` support across all 14 CLI subcommands (`--prepare`, `--preflight`, `--overview`, `--progress`, `--cards`, `--start`, `--stop`, `--reset-demos`, `--cache`, `--remote`, `--update`, `--uninstall`, `--version`) and eliminated hardcoded `./orchestrate.sh`, `prep_host.sh`, and `./scripts/` path leaks when invoked via `lab-automation`.
  - Scoped `--uninstall --bin-dir <dir>` exclusively to the specified directory.

## [1.1.0] - 2026-12-03

### Added

- **One-Line Installer (`install.sh`), Unified `lab-automation` CLI, and Non-Destructive In-Place `--update`**
  - Single-command bootstrap installer (`curl -fsSL .../install.sh | bash`) installing into `~/lab-automation`, running `./prep_host.sh` (`/dev/tty`-safe), and creating `/usr/local/bin/lab-automation` with automatic `sg lxd` group activation so every operation (`--help`, `--prepare`, `--preflight`, `--overview`, `--progress`, `--cards`, `--start`/`--stop`, `--reset-demos`, `--cache`, `--remote`, `--update`, `--uninstall`, `--version`) runs through one unified command without calling individual helper scripts.
  - Safe in-place self-updater (`lab-automation --update [ref]` / `./orchestrate.sh --update [ref]`) with active OpenTofu/Ansible lock detection, automatic `0600` timestamped state backups (`~/.local/state/lab-automation/backups/`), zero state/inventory/`./output/` clobbering, silent `tofu init` reconciliation, and `lifecycle { ignore_changes = [image] }` protection across all `lxd_instance` resources in `main.tf`.
- **Remote Host Execution Mode (`./orchestrate.sh --remote [user@]host[:port]`)**
  - Push-and-run remote orchestration (`scripts/remote.sh`) requiring only `ssh` and `tar` on the instructor's laptop: streams a clean code bundle to `~/lab-automation` on a remote Ubuntu Server, auto-runs `./prep_host.sh` and refreshes `lxd` group membership on first use, wraps interactive menus in a disconnect-safe remote `tmux` session, stages/cleans local `--pro-tokens` files, pre-fills `TB_HOST_ADDRESS` / `TB_HOST_USER` in generated kits, and automatically downloads `./output/` into `./remote-outputs/<host>/` (`0700`, gitignored).
- **Quick SSH & Tunnel Helpers Inside Participant Kits (`connect.sh` & `connect.ps1`)**
  - Each `<lab>-kit.zip` now includes pre-populated `connect.sh` (Linux / macOS / WSL, `0755`) and `connect.ps1` (Windows PowerShell, `0644`) helpers with `list`, `check`, `ssh <node>` (and node-alias shorthands), `tunnel` (`sshuttle` or `127.0.0.1:1080` SOCKS5), and `reset-keys` commands, automatic SSH key permission repair (`chmod 600` / `icacls`), `IdentitiesOnly=yes`, and an isolated kit-local `known_hosts` file.

### Changed

- **Visible Partner-Host `./output/` Handoff Directory**
  - Human-facing generated deliverables now live in a visible, gitignored `./output/` directory next to `orchestrate.sh` (overridable via `LAB_OUTPUT_DIR`), cleanly separated into `output/student-kits/`, `output/student-cards/`, `output/instructor/` (`instructor-summary.txt`, `all-labs.csv`, `student-progress.csv`, `dr-demo-walkthrough.txt`), and `output/shared-services/{cluster-manager,landscape,cos,maas}/`, while internal VM/daemon state remains isolated under `~/.local/state/lab-automation/`.

## [1.0.0] - 2026-12-03

### Added

- **Automated Deployments & Turnkey DR Demo (Menus 1–4)**
  - Automated deployments for **MicroCloud 3 LTS**, **Canonical Kubernetes (Snap)**, and **Canonical Kubernetes (Juju)** with host-aware sizing advisors and OpenTofu + Ansible orchestration.
  - Turnkey **2-Site MicroCloud DR Demo (Menu 2)** deploying `sitea_microcloud` (`leader`) and `siteb_microcloud` (`standby`), bidirectional `dr-link`, replicated `dr-demo` project with both a **nested VM (`dr-vm`)** and a **container + custom Ceph volume (`dr-app` + `appdata`)**, 5-minute scheduled replication (`*/5 * * * *`), optional **Cluster Manager** auto-enrollment, and a generated live switchover/failover walkthrough.
  - In-place node scale-out (`1) Add nodes / reconcile in place`) for MicroCloud (both automated preseed member-add and infrastructure-only training mode), Kubernetes Snap, and Kubernetes Juju.

- **Training Labs, Classroom Bundle & Participant Distribution Kits (Menus 5–8)**
  - Infrastructure-only training labs for MicroCloud, Canonical Kubernetes (Snap), and Canonical Kubernetes (Juju) with sequential batch provisioning and automatic capacity admission.
  - **MicroCloud Classroom Bundle (Menu 8)** deploying selected shared classroom services plus participant MicroCloud labs in one unattended run after ~60 seconds of upfront prompts.
  - Universal per-participant access cards (`cards/<lab>.txt`) and single-file **distribution kits (`kits/<lab>-kit.zip`)** across all training menus (5–8), bundling the participant's access card, `id_rsa_lab` SSH private key (`0600`), ready-to-run `sshuttle` & `ssh -D` tunnel commands, optional personal Ubuntu Pro tokens (`--pro-tokens`), and active training-service helper files (`register-node.sh`, `landscape-server-ca.pem`, pre-filled `otelcol-cos.yaml`) with zero admin credentials exposed.

- **Shared & Demo Services (Menus 9–12)**
  - Self-contained `demo` and `training` profiles for **MicroCloud Cluster Manager** (Keycloak OIDC + Juju `enroll-cluster`), **Landscape 26.04**, **COS Lite** (Grafana, Prometheus, Loki + LXD/Node dashboards), and **MAAS 3.8** (isolated pools & virtual machines).
  - Centralized product and host channel management in `versions.env` with non-upgrading rerun semantics.

- **Unified Environment Management, Caching & Operations (Menu 13 & CLI)**
  - Structured terminal card UI (`══` section headers, `┌─ ... │ ... └─` cards, TTY color accents, and plain-text redirected output within 80 columns).
  - **Environment details & access (`13 > 1`)** with node tables, OVN uplink/forward values, DR pairing, and private `all-labs.csv` export.
  - **Student lab status & progress (`13 > 2` / `--progress`)** probing all labs in parallel for VM state, cluster readiness, OVN uplink/forwards, **DR link/replicator status**, **Cluster Manager enrollment**, and **Ubuntu Pro** attachment counts, with automatic export to `student-progress.csv`.
  - **Start / Stop power controls (`13 > 3` / `--start` / `--stop`)** per lab, prefix, service, or `all`, excluding stopped VMs from active CPU/RAM commitments.
  - **Non-destructive Demo Reset (`13 > 4` / `--reset-demos`)** restoring MAAS, COS Lite, Landscape, and 2-Site DR demos (including post-failover failback to Site A) without touching training environments.
  - **Host & network preflight check (`13 > 6` / `--preflight`)** validating non-root user, CLI tools, KVM/nested virtualization, LXD defaults, Docker/UFW bridge forwarding, and outbound allowlist reachability.
  - **Single, prefix (`p`), and full classroom (`a`) teardown (`13 > 7`)** with automatic best-effort `pro detach` before destroying lab VMs.
  - Automatic background download acceleration (`lab-pkg-cache` with `apt-cacher-ng` `0.3s` `DIRECT` fallback, LXD base image warmup, and host `.snap` + `.assert` staging for multi-cluster full deployments).
  - GitHub Actions CI workflow (`.github/workflows/ci.yml`) and 13 automated unit & integration test suites.
