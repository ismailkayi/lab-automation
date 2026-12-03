#!/bin/bash
# Safe host-side APT, Snap, and LXD base-image cache (automatic in batch/bundle/DR runs, or ./orchestrate.sh --cache).
# shellcheck disable=SC2034,SC2120,SC2154
#
# Safety guarantees:
# 1. Guest VMs use APT's native Acquire::http::Proxy-Auto-Detect with a 0.3s TCP probe
#    that falls back to DIRECT whenever lab-pkg-cache is stopped, unreachable, or removed,
#    and Acquire::https::Proxy stays DIRECT so Ubuntu Pro ESM and HTTPS PPAs are untouched.
# 2. Local Snap caching stages verified .assert + .snap blobs into full-deployment VMs and
#    sets the expected tracking channel; if any snap is not cached or staging fails, Ansible
#    falls back to normal Snap Store installation.

PKG_CACHE_CONTAINER="lab-pkg-cache"
PKG_CACHE_PORT=3142
PKG_CACHE_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/pkg-cache"
PKG_CACHE_SETTINGS="${PKG_CACHE_STATE_DIR}/settings.env"
PKG_CACHE_SNAP_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/lab-automation/snaps"

pkg_cache_lxc() { lxc --project default "$@" </dev/null; }

pkg_cache_installed() {
    [[ -f "$PKG_CACHE_SETTINGS" ]]
}

pkg_cache_saved_ip() {
    [[ -f "$PKG_CACHE_SETTINGS" ]] || return 1
    (
        # shellcheck source=/dev/null
        source "$PKG_CACHE_SETTINGS"
        [[ -n "${CACHE_IP:-}" ]] && printf '%s\n' "$CACHE_IP"
    )
}

pkg_cache_owned() {
    local owner=""
    owner="$(pkg_cache_lxc config get "local:${PKG_CACHE_CONTAINER}" user.lab-automation.component 2>/dev/null || true)"
    if [[ "$owner" != "pkg-cache" ]]; then
        log_warn "${PKG_CACHE_CONTAINER} exists in LXD but is not owned by lab-automation pkg-cache; refusing to modify it."
        return 1
    fi
}

pkg_cache_container_ip() {
    pkg_cache_lxc list "local:^${PKG_CACHE_CONTAINER}$" --format json | python3 -c '
import json, sys
for inst in json.load(sys.stdin):
    if inst.get("name") != sys.argv[1]:
        continue
    for nic, data in ((inst.get("state") or {}).get("network") or {}).items():
        if nic == "lo":
            continue
        for addr in data.get("addresses", []):
            if addr.get("family") == "inet" and addr.get("scope") == "global":
                print(addr["address"])
                sys.exit(0)
sys.exit(1)
' "$PKG_CACHE_CONTAINER"
}

# Warms the LXD local image cache for UBUNTU_IMAGE (VM) and PKG_CACHE_IMAGE (container) if not cached yet.
pkg_cache_warm_images() {
    local vm_img="${UBUNTU_IMAGE:?}" ct_img="${PKG_CACHE_IMAGE:?}"
    print_section "LXD Base Image Cache"
    if pkg_cache_lxc image list "local:" --format csv -c t,d 2>/dev/null | grep -qi "VIRTUAL-MACHINE.*${vm_img#ubuntu:}"; then
        log_info "LXD VM base image (${vm_img}) is already cached locally."
    else
        log_info "Warming LXD VM base image (${vm_img})..."
        pkg_cache_lxc image copy "$vm_img" local: --vm --auto-update || log_warn "Could not pre-cache VM image ${vm_img}; LXD will pull on demand."
    fi
    if pkg_cache_lxc image list "local:" --format csv -c t,d 2>/dev/null | grep -qi "CONTAINER.*${ct_img#ubuntu:}"; then
        log_info "LXD container base image (${ct_img}) is already cached locally."
    else
        log_info "Warming LXD container base image (${ct_img})..."
        pkg_cache_lxc image copy "$ct_img" local: --auto-update || log_warn "Could not pre-cache container image ${ct_img}; LXD will pull on demand."
    fi
}

# Installs/starts lab-pkg-cache (apt-cacher-ng) on the management bridge and wires running lab VMs.
pkg_cache_enable_apt() {
    local ip="" status="" _ http_code=""

    [[ -n "${LXD_NETWORK_NAME:-}" && -n "${LXD_STORAGE_POOL:-}" ]] || detect_lxd_defaults

    mkdir -p "$PKG_CACHE_STATE_DIR" || return 1
    chmod 700 "$PKG_CACHE_STATE_DIR" || return 1

    if pkg_cache_lxc info "local:${PKG_CACHE_CONTAINER}" >/dev/null 2>&1; then
        pkg_cache_owned || return 1
        status="$(pkg_cache_lxc list "local:^${PKG_CACHE_CONTAINER}$" -c s -f csv 2>/dev/null || true)"
        if [[ "$status" != "RUNNING" ]]; then
            log_info "Starting existing ${PKG_CACHE_CONTAINER} container..."
            pkg_cache_lxc start "local:${PKG_CACHE_CONTAINER}" || return 1
        fi
    else
        log_info "Creating APT cache container ${PKG_CACHE_CONTAINER} (${PKG_CACHE_IMAGE:?})..."
        pkg_cache_lxc launch "$PKG_CACHE_IMAGE" "local:${PKG_CACHE_CONTAINER}" \
            --network "$LXD_NETWORK_NAME" --storage "$LXD_STORAGE_POOL" \
            -c limits.cpu=2 -c limits.memory=1GiB -d root,size=25GiB \
            -c user.lab-automation.component=pkg-cache || return 1
    fi

    for _ in {1..45}; do
        pkg_cache_lxc exec "local:${PKG_CACHE_CONTAINER}" -- true >/dev/null 2>&1 && break
        sleep 2
    done

    ip=""
    for _ in {1..45}; do
        if ip="$(pkg_cache_container_ip 2>/dev/null)" && [[ -n "$ip" ]]; then
            break
        fi
        sleep 2
    done
    if [[ -z "$ip" ]]; then
        log_warn "Could not obtain an IPv4 address for ${PKG_CACHE_CONTAINER}."
        return 1
    fi

    # Pin the management bridge IP so guest Proxy-Auto-Detect scripts remain valid across container restarts.
    pkg_cache_lxc config device set "local:${PKG_CACHE_CONTAINER}" eth0 ipv4.address="$ip" >/dev/null 2>&1 || true

    log_info "Installing and verifying apt-cacher-ng inside ${PKG_CACHE_CONTAINER} (${ip}:${PKG_CACHE_PORT})..."
    pkg_cache_lxc exec "local:${PKG_CACHE_CONTAINER}" -- bash -c '
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if ! dpkg -s apt-cacher-ng >/dev/null 2>&1; then
    apt-get -q -o DPkg::Lock::Timeout=300 update
    apt-get -y -q -o DPkg::Lock::Timeout=300 install apt-cacher-ng ca-certificates
fi
install -d -m 0755 /etc/apt-cacher-ng
cat > /etc/apt-cacher-ng/zz_lab_automation.conf <<EOF
BindAddress: 0.0.0.0
Port: 3142
PassThroughPattern: .*
Remap-ubuntu: file:ubuntu_mirrors /ubuntu
EOF
systemctl enable --now apt-cacher-ng
systemctl restart apt-cacher-ng
' 2>&1 | cat
    if (( PIPESTATUS[0] != 0 )); then
        log_warn "Failed to configure apt-cacher-ng in ${PKG_CACHE_CONTAINER}."
        return 1
    fi

    http_code=""
    for _ in {1..30}; do
        http_code="$(curl -sS --noproxy "$ip" --connect-timeout 3 --max-time 5 \
            -o /dev/null -w '%{http_code}' "http://${ip}:${PKG_CACHE_PORT}/acng-report.html" 2>/dev/null || true)"
        [[ "$http_code" == "200" ]] && break
        sleep 2
    done
    if [[ "$http_code" != "200" ]]; then
        log_warn "apt-cacher-ng at http://${ip}:${PKG_CACHE_PORT}/ did not become ready (HTTP ${http_code:-000})."
        return 1
    fi

    (
        umask 077
        printf 'CACHE_IP=%q\nCACHE_PORT=%q\n' "$ip" "$PKG_CACHE_PORT" > "$PKG_CACHE_SETTINGS"
    )

    pkg_cache_apply_to_existing_lab_vms "$ip"
    log_success "APT cache ready at http://${ip}:${PKG_CACHE_PORT} (automatic DIRECT fallback enabled)."
}

# Configures zero-risk APT Proxy-Auto-Detect inside a single running guest VM/container.
pkg_cache_configure_guest() {
    local inst="$1" cache_ip="${2:-}"
    if [[ -z "$cache_ip" ]]; then
        cache_ip="$(pkg_cache_saved_ip 2>/dev/null || true)"
    fi
    [[ "$cache_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0

    lxc exec "local:${inst}" -- bash -s "$cache_ip" "$PKG_CACHE_PORT" <<'GUEST_EOF' >/dev/null 2>&1 | cat || true
set -euo pipefail
cache_ip="$1"
cache_port="$2"
cat > /usr/local/bin/lab-apt-proxy-detect <<EOF
#!/bin/bash
if timeout 0.3 bash -c "</dev/tcp/${cache_ip}/${cache_port}" 2>/dev/null; then
    echo "http://${cache_ip}:${cache_port}"
else
    echo "DIRECT"
fi
EOF
chmod 0755 /usr/local/bin/lab-apt-proxy-detect
cat > /etc/apt/apt.conf.d/01lab-cache <<'EOF'
Acquire::http::Proxy-Auto-Detect "/usr/local/bin/lab-apt-proxy-detect";
Acquire::https::Proxy "DIRECT";
EOF
chmod 0644 /etc/apt/apt.conf.d/01lab-cache
GUEST_EOF
}

pkg_cache_remove_from_guest() {
    local inst="$1"
    lxc exec "local:${inst}" -- rm -f /etc/apt/apt.conf.d/01lab-cache /usr/local/bin/lab-apt-proxy-detect </dev/null >/dev/null 2>&1 | cat || true
}

pkg_cache_configure_workspace_vms() {
    local ws_name="$1"
    local cache_ip="" lxd_prefix="${ws_name//_/-}-" line="" inst="" state=""
    local -a vm_lines=()
    cache_ip="$(pkg_cache_saved_ip 2>/dev/null || true)"
    [[ -n "$cache_ip" ]] || return 0
    mapfile -t vm_lines < <(lxc list "local:^${lxd_prefix}" -c ns -f csv 2>/dev/null || true)
    for line in "${vm_lines[@]}"; do
        IFS=, read -r inst state <<< "$line"
        [[ -n "$inst" && "$state" == "RUNNING" ]] || continue
        pkg_cache_configure_guest "$inst" "$cache_ip"
    done
}

pkg_cache_apply_to_existing_lab_vms() {
    local cache_ip="${1:-}" entry="" ws=""
    local -a lab_entries=()
    [[ -n "$cache_ip" ]] || cache_ip="$(pkg_cache_saved_ip 2>/dev/null || true)"
    [[ -n "$cache_ip" ]] || return 0
    mapfile -t lab_entries < <(lab_overview_list_labs 2>/dev/null || true)
    for entry in "${lab_entries[@]}"; do
        [[ -n "$entry" ]] || continue
        read -r _ ws _ _ <<< "$entry"
        [[ -n "$ws" ]] && pkg_cache_configure_workspace_vms "$ws"
    done
}

# Downloads a single snap + assertion into PKG_CACHE_SNAP_DIR/<slug>/ so full deployments reuse it offline.
pkg_cache_download_one_snap() {
    local name="$1" channel="$2" slug="" dir=""
    slug="${name}_${channel//[^A-Za-z0-9._-]/_}"
    dir="${PKG_CACHE_SNAP_DIR}/${slug}"
    mkdir -p "$dir" || return 1
    if compgen -G "${dir}/${name}_*.snap" >/dev/null && compgen -G "${dir}/${name}_*.assert" >/dev/null; then
        log_info "Snap cache hit: ${name} (${channel}) already downloaded."
        return 0
    fi
    log_info "Downloading snap ${name} (${channel}) into host cache..."
    (
        cd "$dir" &&
        rm -f -- "${name}_"*.snap "${name}_"*.assert &&
        snap download "$name" --channel="$channel" --basename="${name}_cached"
    ) || {
        log_warn "Could not download ${name} (${channel}); full deployments will pull from Snap Store."
        return 1
    }
    printf '%s\n' "$channel" > "${dir}/channel.txt"
}

# Warms only the host snap blobs required by a given scenario ("microcloud", "k8s-snap", "k8s-juju").
pkg_cache_warm_scenario_snaps() {
    local scenario_name="${1:-microcloud}"
    command -v snap >/dev/null 2>&1 || return 0
    mkdir -p "$PKG_CACHE_SNAP_DIR" || return 0

    pkg_cache_download_one_snap "snapd" "${PKG_CACHE_SNAPD_CHANNEL:?}" || true
    pkg_cache_download_one_snap "core24" "${PKG_CACHE_CORE24_CHANNEL:?}" || true
    pkg_cache_download_one_snap "core26" "${PKG_CACHE_CORE26_CHANNEL:?}" || true
    case "$scenario_name" in
        microcloud)
            pkg_cache_download_one_snap "lxd" "${LXD_CHANNEL:?}" || true
            pkg_cache_download_one_snap "microceph" "${MICROCEPH_CHANNEL:?}" || true
            pkg_cache_download_one_snap "microovn" "${MICROOVN_CHANNEL:?}" || true
            pkg_cache_download_one_snap "microcloud" "${MICROCLOUD_CHANNEL:?}" || true
            ;;
        k8s-snap)
            pkg_cache_download_one_snap "k8s" "${K8S_CHANNEL:?}" || true
            ;;
        k8s-juju)
            pkg_cache_download_one_snap "juju" "${JUJU_CHANNEL:?}" || true
            ;;
    esac
}

# Automatically prepares background image, APT, and (for full mode) Snap caches before
# multi-lab / classroom / DR deployments. Best-effort: never blocks a deployment if skipped.
pkg_cache_auto_prepare_batch() {
    local mode="${1:-${DEPLOYMENT_MODE:-training}}"
    local scen="${2:-${scenario:-microcloud}}"

    [[ "${PKG_CACHE_AUTO_DISABLE:-0}" != "1" && -n "${LXD_NETWORK_NAME:-}" && -n "${LXD_STORAGE_POOL:-}" ]] || return 0
    pkg_cache_lxc info local: >/dev/null 2>&1 || return 0

    log_info "Preparing automatic host download cache for multi-environment deployment..."
    pkg_cache_warm_images || true
    pkg_cache_enable_apt || log_warn "Automatic APT cache setup skipped; VMs will use direct internet."
    if [[ "$mode" == "full" ]]; then
        pkg_cache_warm_scenario_snaps "$scen" || true
    fi
}

# Warms host-side .snap + .assert cache for full MicroCloud, K8s Snap, and K8s Juju deployments.
pkg_cache_warm_snaps() {
    local failures=0
    if ! command -v snap >/dev/null 2>&1; then
        log_warn "Host 'snap' CLI not available; skipping local snap cache download."
        return 1
    fi
    mkdir -p "$PKG_CACHE_SNAP_DIR" || return 1
    print_section "Warming Host Snap Cache (${PKG_CACHE_SNAP_DIR})"

    pkg_cache_download_one_snap "snapd" "${PKG_CACHE_SNAPD_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "core24" "${PKG_CACHE_CORE24_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "core26" "${PKG_CACHE_CORE26_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "lxd" "${LXD_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "microceph" "${MICROCEPH_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "microovn" "${MICROOVN_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "microcloud" "${MICROCLOUD_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "k8s" "${K8S_CHANNEL:?}" || failures=$((failures + 1))
    pkg_cache_download_one_snap "juju" "${JUJU_CHANNEL:?}" || failures=$((failures + 1))

    if (( failures > 0 )); then
        log_warn "${failures} snap download(s) failed; cached snaps are ready and uncached ones will fall back to Snap Store."
        return 1
    fi
    log_success "All lab snaps cached in ${PKG_CACHE_SNAP_DIR}."
}

# Pushes and installs cached .snap + .assert into a single running VM if the snap is not already installed.
pkg_cache_install_snap_on_vm() {
    local vm="$1" name="$2" channel="$3" classic_flag="${4:-}"
    local slug="${name}_${channel//[^A-Za-z0-9._-]/_}"
    local dir="${PKG_CACHE_SNAP_DIR}/${slug}"
    local snap_file="" assert_file="" _try=0

    snap_file="$(compgen -G "${dir}/${name}_*.snap" | head -n 1 || true)"
    assert_file="$(compgen -G "${dir}/${name}_*.assert" | head -n 1 || true)"
    [[ -f "$snap_file" && -f "$assert_file" ]] || return 0

    for _try in {1..12}; do
        lxc exec "local:${vm}" -- true </dev/null >/dev/null 2>&1 && break
        sleep 2
    done

    # Skip if already installed inside the VM.
    if lxc exec "local:${vm}" -- snap list "$name" </dev/null >/dev/null 2>&1; then
        return 0
    fi

    log_info "Installing ${name} (${channel}) on ${vm} from host snap cache..."
    lxc exec "local:${vm}" -- install -d -m 0700 /var/cache/lab-snaps </dev/null >/dev/null 2>&1 || return 0
    if lxc file push "$assert_file" "local:${vm}/var/cache/lab-snaps/${name}.assert" </dev/null >/dev/null 2>&1 &&
       lxc file push "$snap_file" "local:${vm}/var/cache/lab-snaps/${name}.snap" </dev/null >/dev/null 2>&1; then
        lxc exec "local:${vm}" -- bash -c "
set -euo pipefail
snap wait system seed.loaded
snap ack /var/cache/lab-snaps/${name}.assert
snap install /var/cache/lab-snaps/${name}.snap ${classic_flag}
snap switch --channel='${channel}' '${name}' >/dev/null 2>&1 || true
rm -f /var/cache/lab-snaps/${name}.assert /var/cache/lab-snaps/${name}.snap
" </dev/null >/dev/null 2>&1 | cat || log_warn "Local cache install of ${name} on ${vm} failed; Ansible will install from Snap Store."
    fi
    lxc exec "local:${vm}" -- rm -rf /var/cache/lab-snaps </dev/null >/dev/null 2>&1 || true
}

# Stages cached snaps into Full-mode lab VMs before Ansible runs; no-op in Training mode or when cache is empty.
pkg_cache_stage_snaps_to_lab() {
    local ws_name="$1" scenario_name="$2"
    local lxd_prefix="${ws_name//_/-}-" line="" vm="" state=""
    local -a vm_lines=()

    [[ -d "$PKG_CACHE_SNAP_DIR" ]] || return 0
    compgen -G "${PKG_CACHE_SNAP_DIR}/*/*.snap" >/dev/null || return 0

    mapfile -t vm_lines < <(lxc list "local:^${lxd_prefix}" -c ns -f csv 2>/dev/null || true)
    for line in "${vm_lines[@]}"; do
        IFS=, read -r vm state <<< "$line"
        [[ -n "$vm" && "$state" == "RUNNING" ]] || continue
        case "$scenario_name" in
            microcloud)
                pkg_cache_install_snap_on_vm "$vm" "snapd" "$PKG_CACHE_SNAPD_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "core24" "$PKG_CACHE_CORE24_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "core26" "$PKG_CACHE_CORE26_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "lxd" "$LXD_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "microceph" "$MICROCEPH_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "microovn" "$MICROOVN_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "microcloud" "$MICROCLOUD_CHANNEL"
                ;;
            k8s-snap)
                pkg_cache_install_snap_on_vm "$vm" "snapd" "$PKG_CACHE_SNAPD_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "core24" "$PKG_CACHE_CORE24_CHANNEL"
                pkg_cache_install_snap_on_vm "$vm" "k8s" "$K8S_CHANNEL" "--classic"
                ;;
            k8s-juju)
                if [[ "$vm" == *-ctrl ]]; then
                    pkg_cache_install_snap_on_vm "$vm" "snapd" "$PKG_CACHE_SNAPD_CHANNEL"
                    pkg_cache_install_snap_on_vm "$vm" "core24" "$PKG_CACHE_CORE24_CHANNEL"
                    pkg_cache_install_snap_on_vm "$vm" "juju" "$JUJU_CHANNEL"
                fi
                ;;
        esac
    done
}

pkg_cache_status() {
    local ip="" ct_state="not created" snap_count=0 snap_size="0" badge="not enabled"
    print_section "Package & Snap Cache Status"
    if pkg_cache_installed; then
        ip="$(pkg_cache_saved_ip 2>/dev/null || true)"
        ct_state="$(pkg_cache_lxc list "local:^${PKG_CACHE_CONTAINER}$" -c s -f csv 2>/dev/null || true)"
        badge="${ct_state:-missing}"
    fi
    ui_card_open "Host Download Cache" "$badge"
    if pkg_cache_installed; then
        ui_card_kv "APT cache container" "${PKG_CACHE_CONTAINER} (${ct_state:-missing})"
        ui_card_kv "APT proxy endpoint" "http://${ip:-unknown}:${PKG_CACHE_PORT} (guest fallback: DIRECT)"
    else
        ui_card_kv "APT cache container" "not enabled"
    fi

    if [[ -d "$PKG_CACHE_SNAP_DIR" ]]; then
        snap_count="$(find "$PKG_CACHE_SNAP_DIR" -name '*.snap' 2>/dev/null | wc -l | tr -d ' ')"
        snap_size="$(du -sh "$PKG_CACHE_SNAP_DIR" 2>/dev/null | awk '{print $1}')"
        ui_card_kv "Cached .snap blobs" "${snap_count} snap(s) (${snap_size:-0} in ${PKG_CACHE_SNAP_DIR})"
    else
        ui_card_kv "Cached .snap blobs" "0 (not warmed yet)"
    fi
    ui_card_close
}

pkg_cache_destroy() {
    local entry="" ws="" lxd_prefix="" line="" inst="" state="" purge_snaps="${1:-0}"
    local -a lab_entries=() vm_lines=()
    if pkg_cache_lxc info "local:${PKG_CACHE_CONTAINER}" >/dev/null 2>&1; then
        pkg_cache_owned || return 1
        pkg_cache_lxc delete --force "local:${PKG_CACHE_CONTAINER}" || return 1
    fi
    rm -f -- "$PKG_CACHE_SETTINGS"

    mapfile -t lab_entries < <(lab_overview_list_labs 2>/dev/null || true)
    for entry in "${lab_entries[@]}"; do
        [[ -n "$entry" ]] || continue
        read -r _ ws _ _ <<< "$entry"
        [[ -n "$ws" ]] || continue
        lxd_prefix="${ws//_/-}-"
        mapfile -t vm_lines < <(lxc list "local:^${lxd_prefix}" -c ns -f csv 2>/dev/null || true)
        for line in "${vm_lines[@]}"; do
            IFS=, read -r inst state <<< "$line"
            [[ -n "$inst" && "$state" == "RUNNING" ]] && pkg_cache_remove_from_guest "$inst"
        done
    done

    if [[ "$purge_snaps" == "1" && -n "$PKG_CACHE_SNAP_DIR" && "$PKG_CACHE_SNAP_DIR" == *"/lab-automation/"* ]]; then
        rm -rf -- "$PKG_CACHE_SNAP_DIR"
        log_success "APT cache container and host snap cache removed."
    else
        log_success "APT cache container (${PKG_CACHE_CONTAINER}) removed."
    fi
}

pkg_cache_menu() {
    local reply=""
    print_section "Package, Snap & Image Cache"
    pkg_cache_status
    echo ""
    echo "  1) Enable / update APT cache container + warm LXD base images"
    echo "  2) Enable APT cache + warm ALL Snap blobs (MicroCloud, K8s, Juju)"
    echo "  3) Show cache status"
    echo "  4) Remove APT cache container (keep downloaded .snap blobs)"
    echo "  5) Purge ALL caches (APT container + downloaded .snap blobs)"
    echo "  0) Back to the main menu"
    echo ""
    read -r -p "Select: " reply || return 0
    reply="${reply//[[:space:]]/}"
    case "$reply" in
        1)
            pkg_cache_warm_images
            pkg_cache_enable_apt
            ;;
        2)
            pkg_cache_warm_images
            pkg_cache_enable_apt || return 1
            pkg_cache_warm_snaps
            ;;
        3)
            pkg_cache_status
            ;;
        4)
            pkg_cache_destroy 0
            ;;
        5)
            pkg_cache_destroy 1
            ;;
        0 | "")
            echo "Cancelled."
            return 0
            ;;
        *)
            echo "Invalid selection."
            return 1
            ;;
    esac
}

pkg_cache_cli() {
    local subcmd="${1:-status}"
    case "$subcmd" in
        -h | --help)
            local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
            cat <<EOF
Usage:
  ${cmd} --cache [status|enable|warm|warm-snaps|disable|purge]

Actions:
  status       Show APT cache container, LXD base image & snap blob cache status (default)
  enable       Start/update the host APT cache container and warm LXD base images
  warm         Enable APT cache, warm LXD base images, and pre-download all product snaps
  warm-snaps   Pre-download MicroCloud, Kubernetes & Juju .snap/.assert blobs only
  disable      Remove the APT cache container (keeps cached .snap blobs)
  purge        Remove both the APT cache container and all cached .snap blobs
EOF
            return 0
            ;;
        enable)
            detect_lxd_defaults
            pkg_cache_warm_images
            pkg_cache_enable_apt
            ;;
        warm | warm-all)
            detect_lxd_defaults
            pkg_cache_warm_images
            pkg_cache_enable_apt || return 1
            pkg_cache_warm_snaps
            ;;
        warm-snaps)
            pkg_cache_warm_snaps
            ;;
        status)
            pkg_cache_status
            ;;
        disable | destroy)
            pkg_cache_destroy 0
            ;;
        purge)
            pkg_cache_destroy 1
            ;;
        *)
            log_warn "Unknown --cache action '${subcmd}'. Expected: enable, warm, warm-snaps, status, disable, or purge."
            return 1
            ;;
    esac
}
