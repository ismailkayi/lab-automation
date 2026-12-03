#!/bin/bash
# Read-only host and network readiness check for lab-automation.
# Sourced by orchestrate.sh (`./orchestrate.sh --preflight`) or run directly (`./scripts/preflight.sh`).

PREFLIGHT_KVM_DEV="${PREFLIGHT_KVM_DEV:-/dev/kvm}"
PREFLIGHT_NESTED_INTEL="${PREFLIGHT_NESTED_INTEL:-/sys/module/kvm_intel/parameters/nested}"
PREFLIGHT_NESTED_AMD="${PREFLIGHT_NESTED_AMD:-/sys/module/kvm_amd/parameters/nested}"
PREFLIGHT_IP_FORWARD_FILE="${PREFLIGHT_IP_FORWARD_FILE:-/proc/sys/net/ipv4/ip_forward}"
PREFLIGHT_DOCKER_IFACE_DIR="${PREFLIGHT_DOCKER_IFACE_DIR:-/sys/class/net/docker0}"
PREFLIGHT_UFW_CONF="${PREFLIGHT_UFW_CONF:-/etc/ufw/ufw.conf}"
PREFLIGHT_UFW_DEFAULT="${PREFLIGHT_UFW_DEFAULT:-/etc/default/ufw}"

PREFLIGHT_CORE_ENDPOINTS=(
    "cloud-images.ubuntu.com|/releases/streams/v1/index.json|Ubuntu cloud VM images"
    "images.lxd.canonical.com|/streams/v1/index.json|LXD container images"
    "api.snapcraft.io|/|Snap Store API"
    "archive.ubuntu.com|/|Ubuntu APT archive"
    "security.ubuntu.com|/|Ubuntu security APT"
)

PREFLIGHT_OPTIONAL_ENDPOINTS=(
    "contracts.canonical.com|/|Ubuntu Pro attach"
    "esm.ubuntu.com|/|Ubuntu Pro ESM packages"
    "livepatch.canonical.com|/|Canonical Livepatch"
    "api.charmhub.io|/|Charmhub (Juju, Cluster Manager, COS)"
    "ppa.launchpadcontent.net|/|Landscape self-hosted PPA"
    "quay.io|/|Keycloak container image (Cluster Manager)"
    "ghcr.io|/|COS Lite container images"
    "registry.opentofu.org|/|OpenTofu provider registry"
)

preflight_pass() {
    PREFLIGHT_PASS_COUNT=$((PREFLIGHT_PASS_COUNT + 1))
    if ui_tty; then
        printf '  %b│%b    %b[PASS]%b %-30s %s\n' "$CYAN" "$NC" "$BOLD_GREEN" "$NC" "$1" "$2"
    else
        printf '  │    [PASS] %-30s %s\n' "$1" "$2"
    fi
}

preflight_warn() {
    PREFLIGHT_WARN_COUNT=$((PREFLIGHT_WARN_COUNT + 1))
    if ui_tty; then
        printf '  %b│%b    %b[WARN]%b %-30s %s\n' "$CYAN" "$NC" "$YELLOW" "$NC" "$1" "$2"
    else
        printf '  │    [WARN] %-30s %s\n' "$1" "$2"
    fi
}

preflight_fail() {
    PREFLIGHT_FAIL_COUNT=$((PREFLIGHT_FAIL_COUNT + 1))
    if ui_tty; then
        printf '  %b│%b    %b[FAIL]%b %-30s %s\n' "$CYAN" "$NC" "$RED" "$NC" "$1" "$2"
    else
        printf '  │    [FAIL] %-30s %s\n' "$1" "$2"
    fi
}

# Prints HTTP status code (e.g. 200, 301, 404) or 000 when TLS/TCP fails.
# Note: archive.ubuntu.com and security.ubuntu.com serve APT over HTTP (80) and HTTPS (443);
# allowlist check tests HTTPS (443) for HTTPS endpoints and HTTP (80) fallback for APT mirrors.
preflight_probe_endpoint() {
    local host="$1" path="${2:-/}" code="" scheme="https"
    code="$(curl -ksSI --connect-timeout 5 --max-time 8 -o /dev/null -w '%{http_code}' "https://${host}${path}" 2>/dev/null)" || code="000"
    if [[ ! "$code" =~ ^[1-4][0-9][0-9]$ ]] && [[ "$host" == "archive.ubuntu.com" || "$host" == "security.ubuntu.com" ]]; then
        scheme="http"
        code="$(curl -sSI --connect-timeout 5 --max-time 8 -o /dev/null -w '%{http_code}' "http://${host}${path}" 2>/dev/null)" || code="000"
    fi
    printf '%s %s\n' "$code" "$scheme"
}

preflight_detect_lxd_summary() {
    local net_name="" pool_name="" nat_val=""
    net_name="$(lxc profile device get default eth0 network 2>/dev/null || true)"
    if [[ -z "$net_name" ]]; then
        net_name="$(lxc network list --format csv 2>/dev/null | awk -F, '$2 == "bridge" && $3 == "YES" {print $1; exit}')"
    fi
    pool_name="$(lxc profile device get default root pool 2>/dev/null || true)"
    if [[ -z "$pool_name" ]]; then
        pool_name="$(lxc storage list --format csv 2>/dev/null | awk -F, 'NR == 1 {print $1}')"
    fi
    nat_val=""
    if [[ -n "$net_name" ]]; then
        nat_val="$(lxc network get "$net_name" ipv4.nat 2>/dev/null || true)"
    fi
    printf '%s|%s|%s\n' "$net_name" "$pool_name" "$nat_val"
}

run_preflight() {
    local skip_network=0 effective_euid="${PREFLIGHT_EUID:-$EUID}"
    local tool="" missing_core=() nested_ok=0 nested_state="unknown" nested_file="" nested_val=""
    local net_name="" pool_name="" nat_val=""
    local host_cpu=0 host_mem_mib=0 host_mem_gib=0 free_disk_gib=0 commit_cpu=0 commit_mem_mib=0
    local ip_fwd="" fw_conflicts=() ufw_enabled="" ufw_fwd=""
    local tmpdir="" idx=0 entry="" tier="" host="" path="" label="" code="" scheme=""

    while (( $# > 0 )); do
        case "$1" in
            --skip-network)
                skip_network=1
                shift
                ;;
            -h | --help)
                echo "Usage: ${LAB_CLI_NAME:-./orchestrate.sh} --preflight [--skip-network]"
                return 0
                ;;
            *)
                log_warn "Unknown preflight option: $1"
                echo "Usage: ${LAB_CLI_NAME:-./orchestrate.sh} --preflight [--skip-network]"
                return 1
                ;;
        esac
    done

    PREFLIGHT_PASS_COUNT=0
    PREFLIGHT_WARN_COUNT=0
    PREFLIGHT_FAIL_COUNT=0

    print_section "Lab Host Preflight Check"
    ui_card_open "Host, KVM & LXD Readiness" "local checks"
    ui_card_sub "Execution & CLI Tools"

    # 1. Execution user & required tools
    if (( effective_euid == 0 )); then
        preflight_fail "Execution user" "Running as root; run as your regular non-root user"
    else
        preflight_pass "Execution user" "$(id -un) (non-root)"
    fi

    for tool in lxc tofu ansible-playbook python3 curl jq; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            missing_core+=("$tool")
        fi
    done
    if (( ${#missing_core[@]} == 0 )); then
        preflight_pass "Required CLI tools" "lxc, tofu, ansible-playbook, python3, curl, jq"
    else
        preflight_fail "Required CLI tools" "Missing: ${missing_core[*]} (run '${LAB_CLI_NAME:-./orchestrate.sh} --prepare')"
    fi

    if [[ -s "${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}" && -s "${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}.pub" ]]; then
        preflight_pass "Lab SSH keypair" "${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}"
    else
        preflight_warn "Lab SSH keypair" "Not created yet (${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}; generated automatically on first run)"
    fi

    ui_card_blank
    ui_card_sub "Hardware & Nested Virtualization"

    # 2. KVM & nested virtualization
    if [[ -e "$PREFLIGHT_KVM_DEV" ]]; then
        preflight_pass "KVM device" "${PREFLIGHT_KVM_DEV} present"
    else
        preflight_fail "KVM device" "${PREFLIGHT_KVM_DEV} missing; LXD VMs require hardware virtualization"
    fi

    for nested_file in "$PREFLIGHT_NESTED_INTEL" "$PREFLIGHT_NESTED_AMD"; do
        [[ -r "$nested_file" ]] || continue
        nested_val="$(<"$nested_file")"
        if [[ "$nested_val" == "Y" || "$nested_val" == "1" ]]; then
            nested_ok=1
            nested_state="enabled (${nested_file}=${nested_val})"
            break
        fi
        nested_state="disabled (${nested_file}=${nested_val})"
    done
    if (( nested_ok == 1 )); then
        preflight_pass "Nested virtualization" "$nested_state"
    elif [[ "$nested_state" == disabled* ]]; then
        preflight_warn "Nested virtualization" "${nested_state}; required for MicroCloud VMs and MAAS"
    else
        preflight_warn "Nested virtualization" "Could not read nested KVM parameter under /sys/module"
    fi

    ui_card_blank
    ui_card_sub "LXD Daemon & Host Capacity"
    if command -v lxc >/dev/null 2>&1 && lxc info >/dev/null 2>&1; then
        IFS='|' read -r net_name pool_name nat_val < <(preflight_detect_lxd_summary)
        if [[ -n "$net_name" && -n "$pool_name" ]]; then
            preflight_pass "LXD daemon & defaults" "network=${net_name} (nat=${nat_val:-unknown}), pool=${pool_name}"
            if [[ -n "$nat_val" && "$nat_val" != "true" ]]; then
                preflight_warn "LXD bridge NAT" "${net_name} has ipv4.nat=${nat_val}; outbound guest internet may fail"
            fi
        else
            preflight_warn "LXD daemon & defaults" "LXD is reachable, but default bridge or storage pool was not auto-detected"
        fi

        host_cpu="$(get_host_cpu_count 2>/dev/null || echo 0)"
        host_mem_mib="$(get_host_memory_mib 2>/dev/null || echo 0)"
        host_mem_gib=$(( host_mem_mib / 1024 ))
        read -r commit_cpu commit_mem_mib < <(get_existing_lxd_commitments 2>/dev/null || echo "0 0")
        if (( host_cpu >= 8 && host_mem_gib >= 16 )); then
            preflight_pass "Host CPU & RAM" "${host_cpu} cores, ${host_mem_gib} GiB RAM (existing LXD limits: ${commit_cpu} vCPU, $((commit_mem_mib / 1024)) GiB)"
        else
            preflight_warn "Host CPU & RAM" "${host_cpu} cores, ${host_mem_gib} GiB RAM (tight for multi-node MicroCloud/K8s labs)"
        fi

        if [[ -n "$pool_name" ]]; then
            free_disk_gib="$(get_storage_available_gib "$pool_name" 2>/dev/null || echo 0)"
            if (( free_disk_gib >= 60 )); then
                preflight_pass "LXD storage space" "${free_disk_gib} GiB free in pool '${pool_name}'"
            else
                preflight_warn "LXD storage space" "${free_disk_gib} GiB free in pool '${pool_name}' (recommend >= 60 GiB)"
            fi
        fi
    else
        preflight_fail "LXD daemon & defaults" "Cannot talk to LXD (run '${LAB_CLI_NAME:-./orchestrate.sh} --prepare' or 'newgrp lxd')"
    fi

    ui_card_blank
    ui_card_sub "Bridge Forwarding & Firewall"

    # 4. Forwarding & host firewall / Docker bridge checks
    if [[ -r "$PREFLIGHT_IP_FORWARD_FILE" ]]; then
        ip_fwd="$(tr -d '[:space:]' < "$PREFLIGHT_IP_FORWARD_FILE")"
        if [[ "$ip_fwd" == "1" ]]; then
            preflight_pass "IPv4 forwarding" "net.ipv4.ip_forward=1"
        else
            preflight_warn "IPv4 forwarding" "net.ipv4.ip_forward=${ip_fwd}; LXD and OVN NAT require 1"
        fi
    fi

    if [[ -d "$PREFLIGHT_DOCKER_IFACE_DIR" ]]; then
        fw_conflicts+=("docker0 present (ensure DOCKER-USER allows forwarding for LXD/OVN subnets 172.30.0.0/16 & 172.31.0.0/16)")
    fi
    if [[ -r "$PREFLIGHT_UFW_CONF" && -r "$PREFLIGHT_UFW_DEFAULT" ]]; then
        ufw_enabled="$(awk -F= '/^ENABLED=/ {gsub(/[[:space:]"]/, "", $2); print tolower($2)}' "$PREFLIGHT_UFW_CONF")"
        ufw_fwd="$(awk -F= '/^DEFAULT_FORWARD_POLICY=/ {gsub(/[[:space:]"]/, "", $2); print toupper($2)}' "$PREFLIGHT_UFW_DEFAULT")"
        if [[ "$ufw_enabled" == "yes" && "$ufw_fwd" == "DROP" ]]; then
            fw_conflicts+=("UFW active with DEFAULT_FORWARD_POLICY=DROP (allow routed traffic on LXD bridges)")
        fi
    fi
    if (( ${#fw_conflicts[@]} == 0 )); then
        preflight_pass "Bridge forwarding policy" "No Docker/UFW forward-drop conflict detected"
    else
        for entry in "${fw_conflicts[@]}"; do
            preflight_warn "Bridge forwarding policy" "$entry"
        done
    fi
    ui_card_close

    # 5. Outbound network allowlist checks
    if (( skip_network == 1 )); then
        print_section "Outbound Allowlist Check (skipped)"
        echo "  Network reachability probes skipped (--skip-network)."
    elif command -v curl >/dev/null 2>&1; then
        print_section "Outbound Allowlist Check"
        ui_card_open "Endpoint Reachability" "core & optional"
        tmpdir="$(mktemp -d)"
        local -a all_specs=()
        local printed_optional_hdr=0
        for entry in "${PREFLIGHT_CORE_ENDPOINTS[@]}"; do
            all_specs+=("core|${entry}")
        done
        for entry in "${PREFLIGHT_OPTIONAL_ENDPOINTS[@]}"; do
            all_specs+=("optional|${entry}")
        done

        for idx in "${!all_specs[@]}"; do
            IFS='|' read -r _ host path _ <<< "${all_specs[$idx]}"
            (
                preflight_probe_endpoint "$host" "$path" > "${tmpdir}/${idx}"
            ) &
        done
        wait

        ui_card_sub "Core Endpoints (Ubuntu, LXD, Snap Store)"
        for idx in "${!all_specs[@]}"; do
            IFS='|' read -r tier host _ label <<< "${all_specs[$idx]}"
            if [[ "$tier" == "optional" ]] && (( printed_optional_hdr == 0 )); then
                ui_card_blank
                ui_card_sub "Optional Endpoints (Ubuntu Pro, Charmhub, Shared Services)"
                printed_optional_hdr=1
            fi
            read -r code scheme < "${tmpdir}/${idx}" 2>/dev/null || { code="000"; scheme="https"; }
            if [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]; then
                preflight_pass "$host" "${label} (${scheme^^} ${code})"
            elif [[ "$tier" == "core" ]]; then
                preflight_fail "$host" "${label} — unreachable/blocked over ${scheme^^}"
            else
                preflight_warn "$host" "${label} — unreachable (needed for Pro or shared services)"
            fi
        done
        rm -rf -- "$tmpdir"
        ui_card_close
    fi

    print_section "Preflight Summary"
    print_kv "Passed" "$PREFLIGHT_PASS_COUNT"
    print_kv "Warnings" "$PREFLIGHT_WARN_COUNT"
    print_kv "Failed" "$PREFLIGHT_FAIL_COUNT"

    if (( PREFLIGHT_FAIL_COUNT > 0 )); then
        log_warn "Preflight found ${PREFLIGHT_FAIL_COUNT} blocking issue(s). Resolve FAIL items above before deploying labs."
        return 1
    fi
    if (( PREFLIGHT_WARN_COUNT > 0 )); then
        log_info "Host passed core checks with ${PREFLIGHT_WARN_COUNT} warning(s); review WARN items above if relevant to your training."
    else
        log_success "Host is ready for all lab-automation deployments and shared services."
    fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" && -z "${LAB_ORCHESTRATOR_SOURCED:-}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    cd "$SCRIPT_DIR" || exit 1
    # shellcheck source=/dev/null
    source "${SCRIPT_DIR}/orchestrate.sh"
    run_preflight "$@"
fi
