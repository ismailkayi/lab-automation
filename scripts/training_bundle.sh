#!/bin/bash
# One-step MicroCloud Classroom Bundle orchestrator (menu 8) and
# per-participant access card generator. Sourced by orchestrate.sh, or run
# directly with --cards to regenerate access cards from the current host state.
# shellcheck disable=SC2034

TRAINING_ACCESS_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}"
TRAINING_CARDS_DIR="${TRAINING_ACCESS_DIR}/student-cards"
TRAINING_KITS_DIR=""
TRAINING_INSTRUCTOR_SUMMARY="${TRAINING_ACCESS_DIR}/instructor/instructor-summary.txt"

tb_kits_dir() {
    if [[ -n "${TRAINING_KITS_DIR:-}" ]]; then
        echo "$TRAINING_KITS_DIR"
    elif [[ "${TRAINING_ACCESS_DIR:-}" == "${LAB_OUTPUT_DIR:-}" ]]; then
        echo "${TRAINING_ACCESS_DIR}/student-kits"
    else
        echo "${TRAINING_ACCESS_DIR}/kits"
    fi
}

tb_lxc() { lxc --project default "$@" </dev/null; }

tb_ask_yes_no() {
    local prompt="$1" default="${2:-y}" reply=""
    if [[ "$default" == "y" ]]; then
        read -r -p "${prompt} [Y/n]: " reply || reply="y"
    else
        read -r -p "${prompt} [y/N]: " reply || reply="n"
    fi
    reply="${reply//[[:space:]]/}"
    [[ -z "$reply" ]] && reply="$default"
    [[ "${reply,,}" == "y" || "${reply,,}" == "yes" ]]
}

# Collects all inputs up front so the deployment itself runs unattended.
# Returns 2 on cancel.
tb_collect_inputs() {
    local reply="" default_maas=2 default_prefix="student" existing_cm_prefix=""

    if [[ -f "${CM_SETTINGS:-}" && "$(cm_saved_profile 2>/dev/null || true)" == "training" ]]; then
        existing_cm_prefix="$(
            # shellcheck source=/dev/null
            source "$CM_SETTINGS"
            echo "${PARTICIPANT_PREFIX:-}"
        )"
        [[ -n "$existing_cm_prefix" ]] && default_prefix="$existing_cm_prefix"
    fi

    print_section "MicroCloud Training + Shared Services"
    while true; do
        read -r -p "Participant base name [${default_prefix}]: " reply || reply=""
        reply="${reply:-$default_prefix}"
        TB_PREFIX="${reply,,}"
        TB_PREFIX="${TB_PREFIX//[[:space:]]/}"
        if [[ "$TB_PREFIX" =~ ^[a-z][a-z0-9]{0,20}$ ]]; then
            break
        fi
        if ! stdin_is_tty; then
            log_warn "Invalid base name '${reply}'. Start with a letter and use up to 21 letters/digits."
            return 1
        fi
        echo "Start with a letter and use only letters and digits (max 21 characters)."
    done

    while true; do
        read -r -p "Number of participant labs [6] (1-${BATCH_MAX_LABS}): " reply || reply=""
        reply="${reply//[[:space:]]/}"
        [[ -z "$reply" ]] && reply="6"
        if [[ "$reply" =~ ^[1-9][0-9]*$ ]] && (( reply <= BATCH_MAX_LABS )); then
            TB_LAB_COUNT="$reply"
            break
        fi
        if ! stdin_is_tty; then
            log_warn "Invalid lab count '${reply}'. Enter a whole number from 1 to ${BATCH_MAX_LABS}."
            return 1
        fi
        echo "Enter a whole number from 1 to ${BATCH_MAX_LABS}."
    done

    while true; do
        read -r -p "MicroCloud nodes per lab [3] (3-${MICROCLOUD_MAX_NODES}): " reply || reply=""
        reply="${reply//[[:space:]]/}"
        [[ -z "$reply" ]] && reply="3"
        if [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 3 && reply <= MICROCLOUD_MAX_NODES )); then
            MICROCLOUD_NODE_COUNT="$reply"
            break
        fi
        if ! stdin_is_tty; then
            log_warn "Invalid MicroCloud node count '${reply}'. Enter a value from 3 to ${MICROCLOUD_MAX_NODES}."
            return 1
        fi
        echo "Enter a value from 3 to ${MICROCLOUD_MAX_NODES}."
    done

    print_section "Shared Services Selection"
    echo "  1) All shared services (Cluster Manager, Landscape, COS Lite, MAAS)"
    echo "  2) Select services individually"
    echo "  0) Cancel"
    echo ""
    while true; do
        read -r -p "Select shared services [1]: " reply || reply=""
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            "" | 1)
                TB_USE_CM=1
                TB_USE_LANDSCAPE=1
                TB_USE_COS=1
                TB_USE_MAAS=1
                break
                ;;
            2)
                TB_USE_CM=0; TB_USE_LANDSCAPE=0; TB_USE_COS=0; TB_USE_MAAS=0
                tb_ask_yes_no "Include Cluster Manager (12 GiB RAM)?" y && TB_USE_CM=1
                tb_ask_yes_no "Include Landscape training (8 GiB RAM)?" y && TB_USE_LANDSCAPE=1
                tb_ask_yes_no "Include COS Lite training (12 GiB RAM)?" y && TB_USE_COS=1
                tb_ask_yes_no "Include MAAS training (10+ GiB RAM, nested KVM)?" y && TB_USE_MAAS=1
                break
                ;;
            0)
                echo "Cancelled."
                return 2
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid service selection '${reply}'. Enter 1, 2 or 0."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2 or 0."
                ;;
        esac
    done

    TB_MAAS_COUNT=""
    if (( TB_USE_MAAS )); then
        if [[ -f "$MAAS_SETTINGS" ]]; then
            TB_MAAS_COUNT="$(
                # shellcheck source=/dev/null
                source "$MAAS_SETTINGS"
                echo "${TARGET_COUNT:-$MAAS_TARGET_COUNT}"
            )"
        else
            default_maas=$(( (TB_LAB_COUNT + 1) / 2 ))
            (( default_maas < 1 )) && default_maas=1
            (( default_maas > 20 )) && default_maas=20
            while true; do
                read -r -p "Number of MAAS training machines [${default_maas}] (1-20): " reply || reply=""
                reply="${reply//[[:space:]]/}"
                [[ -z "$reply" ]] && reply="$default_maas"
                if [[ "$reply" =~ ^[1-9][0-9]*$ ]] && (( reply <= 20 )); then
                    TB_MAAS_COUNT="$reply"
                    break
                fi
                if ! stdin_is_tty; then
                    log_warn "Invalid MAAS machine count '${reply}'. Enter a whole number from 1 to 20."
                    return 1
                fi
                echo "Enter a whole number from 1 to 20."
            done
        fi
    fi

    if stdin_is_tty && [[ -z "${TB_CREATE_TUNNEL_USERS+set}" ]]; then
        TB_CREATE_TUNNEL_USERS=0
        if tb_ask_yes_no "Create isolated OS SSH tunnel accounts (${TB_PREFIX}01..$(printf '%s%02d' "$TB_PREFIX" "$TB_LAB_COUNT"), no sudo/lxd)?" y; then
            TB_CREATE_TUNNEL_USERS=1
        fi
    else
        TB_CREATE_TUNNEL_USERS="${TB_CREATE_TUNNEL_USERS:-0}"
    fi

    if stdin_is_tty && [[ -z "${TB_PRO_TOKENS_FILE+set}" ]]; then
        while true; do
            read -r -p "Ubuntu Pro tokens file (optional, 1 token per line, Enter to skip): " reply || reply=""
            reply="${reply#"${reply%%[![:space:]]*}"}"
            reply="${reply%"${reply##*[![:space:]]}"}"
            if [[ -z "$reply" ]]; then
                TB_PRO_TOKENS_FILE=""
                break
            fi
            reply="${reply/#\~/$HOME}"
            if tb_validate_pro_tokens_file "$reply" "$TB_LAB_COUNT"; then
                TB_PRO_TOKENS_FILE="$reply"
                break
            fi
        done
    fi
}

# Loads and validates an Ubuntu Pro token list (one alphanumeric token per line; # comments allowed).
tb_load_pro_tokens() {
    local file="$1"
    local -n out_tokens="$2"
    local line="" lineno=0 perm=""

    out_tokens=()
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        log_warn "Cannot read Ubuntu Pro tokens file: ${file}"
        return 1
    fi
    perm="$(stat -c %a "$file" 2>/dev/null || true)"
    if [[ -n "$perm" && "$perm" != "600" && "$perm" != "400" ]]; then
        log_warn "Ubuntu Pro tokens file ${file} has mode ${perm}; recommend 'chmod 600 ${file}'."
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line//$'\r'/}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^[A-Za-z0-9_-]{8,128}$ ]]; then
            log_warn "${file}:${lineno}: invalid Ubuntu Pro token format (expected 8-128 letters, digits, '_' or '-')."
            return 1
        fi
        out_tokens+=("$line")
    done < "$file"
}

tb_validate_pro_tokens_file() {
    local file="$1" required_count="${2:-1}"
    local -a parsed_tokens=()
    tb_load_pro_tokens "$file" parsed_tokens || return 1
    if (( ${#parsed_tokens[@]} < required_count )); then
        log_warn "Ubuntu Pro tokens file ${file} has ${#parsed_tokens[@]} token(s), but ${required_count} lab(s) were requested."
        return 1
    fi
}

tb_detect_host_address() {
    local addr="${TB_HOST_ADDRESS:-}"
    if [[ -n "$addr" ]]; then
        echo "$addr"
        return 0
    fi
    addr="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')" || addr=""
    if [[ -z "$addr" ]]; then
        addr="$(hostname -I 2>/dev/null | awk '{print $1}')" || addr=""
    fi
    echo "${addr:-<LAB_HOST_IP>}"
}

tb_detect_mgmt_cidr() {
    local first_node_ip="${1:-}" raw_addr=""
    if [[ -n "${LXD_NETWORK_NAME:-}" ]]; then
        raw_addr="$(tb_lxc network get "local:${LXD_NETWORK_NAME}" ipv4.address 2>/dev/null || true)"
        if [[ "$raw_addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            python3 -c 'import ipaddress, sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$raw_addr" 2>/dev/null && return 0
        fi
    fi
    if [[ "$first_node_ip" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}.0/24"
    fi
}

tb_append_unique_cidr() {
    local -n cidr_list="$1"
    local candidate="${2:-}" existing=""
    [[ "$candidate" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || return 0
    for existing in "${cidr_list[@]}"; do
        [[ "$existing" == "$candidate" ]] && return 0
    done
    cidr_list+=("$candidate")
}

# Refuses to start if any selected service is already installed in demo mode,
# if Cluster Manager already uses a different prefix, or if MAAS lacks KVM.
tb_check_prerequisites() {
    local saved="" cm_prefix=""
    if (( TB_USE_CM )) && [[ -f "${CM_SETTINGS:-}" ]]; then
        saved="$(cm_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "Cluster Manager is currently installed with the 'demo' profile; destroy it from menu 13 first."
            return 1
        fi
        cm_prefix="$(
            # shellcheck source=/dev/null
            source "$CM_SETTINGS"
            echo "${PARTICIPANT_PREFIX:-}"
        )"
        if [[ -n "$cm_prefix" && -n "${TB_PREFIX:-}" && "$cm_prefix" != "$TB_PREFIX" ]]; then
            log_warn "Cluster Manager is already configured with prefix '${cm_prefix}' (requested '${TB_PREFIX}'). Use '${cm_prefix}' or destroy Cluster Manager from menu 13 first."
            return 1
        fi
    fi
    if (( TB_USE_LANDSCAPE )); then
        saved="$(landscape_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "Landscape is currently installed with the 'demo' profile; destroy it from menu 13 first."
            return 1
        fi
    fi
    if (( TB_USE_COS )); then
        saved="$(cos_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "COS Lite is currently installed with the 'demo' profile; destroy it from menu 13 first."
            return 1
        fi
    fi
    if (( TB_USE_MAAS )); then
        saved="$(maas_saved_profile 2>/dev/null || true)"
        if [[ "$saved" == "demo" ]]; then
            log_warn "MAAS is currently installed with the 'demo' profile; destroy it from menu 13 first."
            return 1
        fi
        if ! tb_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
            maas_check_kvm || return 1
        fi
    fi
    if [[ -n "${TB_PRO_TOKENS_FILE:-}" ]]; then
        tb_validate_pro_tokens_file "$TB_PRO_TOKENS_FILE" "${TB_LAB_COUNT:-1}" || return 1
    fi
}

# Prints "<cpu> <memory_mib> <disk_gib>" for selected shared services whose VM does not yet exist.
tb_compute_pending_service_resources() {
    local cpu=0 mem_gib=0 disk_gib=0 maas_cpu=6 maas_mem=10 maas_disk=100 count=2
    if (( TB_USE_CM )) && ! tb_lxc info "local:${CM_VM}" >/dev/null 2>&1; then
        cpu=$((cpu + 6))
        mem_gib=$((mem_gib + 12))
        disk_gib=$((disk_gib + 80))
    fi
    if (( TB_USE_LANDSCAPE )) && ! tb_lxc info "local:${LANDSCAPE_VM}" >/dev/null 2>&1; then
        cpu=$((cpu + LANDSCAPE_VM_CPU))
        mem_gib=$((mem_gib + LANDSCAPE_VM_MEMORY_GIB))
        disk_gib=$((disk_gib + LANDSCAPE_VM_DISK_GIB))
    fi
    if (( TB_USE_COS )) && ! tb_lxc info "local:${COS_VM}" >/dev/null 2>&1; then
        cpu=$((cpu + COS_VM_CPU))
        mem_gib=$((mem_gib + COS_VM_MEMORY_GIB))
        disk_gib=$((disk_gib + COS_VM_DISK_GIB))
    fi
    if (( TB_USE_MAAS )) && ! tb_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
        count="${TB_MAAS_COUNT:-2}"
        maas_mem=$((8 + 2 * count))
        (( maas_mem < 10 )) && maas_mem=10
        maas_disk=$((60 + 20 * count))
        (( maas_disk < 100 )) && maas_disk=100
        maas_cpu=6
        (( count > 4 )) && maas_cpu=8
        [[ -n "${MAAS_CPU_OVERRIDDEN:-}" ]] && maas_cpu="$MAAS_VM_CPU"
        [[ -n "${MAAS_MEMORY_OVERRIDDEN:-}" ]] && maas_mem="$MAAS_VM_MEMORY_GIB"
        [[ -n "${MAAS_DISK_OVERRIDDEN:-}" ]] && maas_disk="$MAAS_VM_DISK_GIB"
        cpu=$((cpu + maas_cpu))
        mem_gib=$((mem_gib + maas_mem))
        disk_gib=$((disk_gib + maas_disk))
    fi
    echo "${cpu} $((mem_gib * 1024)) ${disk_gib}"
}

tb_selected_services_label() {
    local -a names=()
    (( TB_USE_CM )) && names+=("Cluster Manager")
    (( TB_USE_LANDSCAPE )) && names+=("Landscape training")
    (( TB_USE_COS )) && names+=("COS Lite training")
    (( TB_USE_MAAS )) && names+=("MAAS training (${TB_MAAS_COUNT} machines)")
    if (( ${#names[@]} == 0 )); then
        echo "none (participant labs only)"
    else
        local IFS=", "
        echo "${names[*]}"
    fi
}

tb_k8s_node_role() {
    case "$1" in
        ctrl)     echo "Juju controller" ;;
        cp-*)     echo "Control plane" ;;
        worker-*) echo "Worker" ;;
        *)        echo "Training node" ;;
    esac
}

# Generates instructor-summary.txt and one self-contained access card per training participant
# under cards/, covering MicroCloud Training, Canonical K8s Snap Training, Canonical K8s Juju
# Training, or any combination of those labs for the same participant prefix.
# Builds a single self-contained, owner-only <lab>-kit.zip containing the participant's
# access card, lab SSH private key (mode 0600 inside zip), ready-to-run connect.sh /
# connect.ps1 helper scripts, and any active training-service helper files (Landscape
# register-node.sh + CA cert, pre-filled COS otelcol config).
tb_build_participant_kit() {
    local lab="$1" card_path="$2" zip_path="$3" has_mc="$4" ls_active="$5" cos_ip="$6" cos_rw="$7"
    local host_user="${8:-ubuntu}" host_addr="${9:-<LAB_HOST_IP>}" cidrs_str="${10:-}" nodes_spec="${11:-}"
    local ssh_key="${SSH_KEY_PATH:-$HOME/.ssh/id_rsa_lab}"
    local ls_script="" ls_ca=""

    if [[ -n "$has_mc" && -n "$ls_active" ]]; then
        [[ -f "${LANDSCAPE_REGISTER_SCRIPT:-}" ]] && ls_script="$LANDSCAPE_REGISTER_SCRIPT"
        [[ -f "${LANDSCAPE_CA_FILE:-}" ]] && ls_ca="$LANDSCAPE_CA_FILE"
    fi

    python3 - "$lab" "$card_path" "$zip_path" "$ssh_key" "$has_mc" "$ls_script" "$ls_ca" "$cos_ip" "$cos_rw" \
        "$host_user" "$host_addr" "$cidrs_str" "$nodes_spec" <<'PY'
import os, shlex, sys, time, zipfile

(
    lab, card_path, zip_path, ssh_key, has_mc, ls_script, ls_ca, cos_ip, cos_rw,
    host_user, host_addr, cidrs_str, nodes_spec,
) = sys.argv[1:14]
root = f"{lab}-kit"
now = time.localtime()[:6]

parsed_nodes = []
for raw in nodes_spec.splitlines():
    raw = raw.strip()
    if not raw:
        continue
    parts = raw.split("|")
    if len(parts) == 4:
        parsed_nodes.append(tuple(parts))  # (alias, extra_csv, group_lbl, ip)

def ps_quote(val: str) -> str:
    return "'" + val.replace("'", "''") + "'"

def build_connect_sh() -> bytes:
    node_entries = "\n".join(
        f"  {shlex.quote(f'{a}|{e}|{g}|{ip}')}" for a, e, g, ip in parsed_nodes
    )
    script = f"""#!/usr/bin/env bash
# Quick SSH & Browser Tunnel Helper for Participant: {lab}
# Generated by Canonical Lab Automation — run './connect.sh' for usage.
set -euo pipefail

LAB_NAME={shlex.quote(lab)}
HOST_USER={shlex.quote(host_user)}
HOST_ADDR={shlex.quote(host_addr)}
TUNNEL_CIDRS={shlex.quote(cidrs_str)}

SCRIPT_DIR="$(cd "$(dirname "${{BASH_SOURCE[0]}}")" && pwd)"
if [[ -f "${{SCRIPT_DIR}}/id_rsa_lab" ]]; then
    KEY_FILE="${{SCRIPT_DIR}}/id_rsa_lab"
else
    KEY_FILE="${{HOME}}/.ssh/id_rsa_lab"
fi
KNOWN_HOSTS="${{SCRIPT_DIR}}/known_hosts"

NODES=(
{node_entries}
)

ensure_key() {{
    if [[ ! -f "$KEY_FILE" ]]; then
        echo "[ERROR] SSH key not found at $KEY_FILE" >&2
        exit 1
    fi
    chmod 600 "$KEY_FILE" 2>/dev/null || true
}}

ssh_base_args() {{
    SSH_ARGS=(
        -i "$KEY_FILE"
        -o IdentitiesOnly=yes
        -o StrictHostKeyChecking=accept-new
        -o "UserKnownHostsFile=${{KNOWN_HOSTS}}"
    )
}}

print_nodes() {{
    echo "Participant Kit: ${{LAB_NAME}}"
    echo "SSH key:         ${{KEY_FILE}}"
    if [[ -n "$TUNNEL_CIDRS" ]]; then
        echo "Lab host:        ${{HOST_USER}}@${{HOST_ADDR}}"
        echo "Routed subnets:  ${{TUNNEL_CIDRS}}"
    fi
    echo ""
    printf '  %-16s %-26s %-16s %s\\n' "NODE ALIAS" "LAB ENVIRONMENT" "MANAGEMENT IP" "SHORTCUTS"
    printf '  %-16s %-26s %-16s %s\\n' "----------------" "--------------------------" "----------------" "----------------"
    local entry alias extras grp ip
    for entry in "${{NODES[@]}}"; do
        IFS='|' read -r alias extras grp ip <<< "$entry"
        printf '  %-16s %-26s %-16s %s\\n' "$alias" "$grp" "$ip" "${{extras:--}}"
    done
}}

print_usage() {{
    print_nodes
    cat <<'EOF'

Usage:
  ./connect.sh list                      List your lab nodes and tunnel subnets
  ./connect.sh check                     Fix key permissions and test SSH to every node
  ./connect.sh ssh <node> [cmd...]       Open SSH (or run a command) on <node> (e.g., node-1)
  ./connect.sh <node> [cmd...]           Shorthand for './connect.sh ssh <node>'
  ./connect.sh tunnel [auto|socks]       Start browser tunnel (sshuttle if installed, else SOCKS5 :1080)
  ./connect.sh reset-keys                Clear cached VM host keys in ./known_hosts
EOF
}}

resolve_node_ip() {{
    local target="$1" entry alias extras grp ip extra
    for entry in "${{NODES[@]}}"; do
        IFS='|' read -r alias extras grp ip <<< "$entry"
        if [[ "$target" == "$alias" ]]; then
            RESOLVED_ALIAS="$alias"; RESOLVED_IP="$ip"; return 0
        fi
        IFS=',' read -r -a extra_arr <<< "$extras"
        for extra in "${{extra_arr[@]}}"; do
            if [[ -n "$extra" && "$target" == "$extra" ]]; then
                RESOLVED_ALIAS="$alias"; RESOLVED_IP="$ip"; return 0
            fi
        done
    done
    return 1
}}

cmd_check() {{
    ensure_key
    ssh_base_args
    local failures=0 entry alias extras grp ip out=""
    echo "Checking SSH access for ${{LAB_NAME}} (key: ${{KEY_FILE}})..."
    for entry in "${{NODES[@]}}"; do
        IFS='|' read -r alias extras grp ip <<< "$entry"
        if [[ -z "$ip" || "$ip" == "-" ]]; then
            printf '  [WARN] %-16s %-16s (no IP — VM may be stopped)\\n' "$alias" "-"
            failures=$((failures + 1))
            continue
        fi
        if out="$(ssh "${{SSH_ARGS[@]}}" -o BatchMode=yes -o ConnectTimeout=5 "ubuntu@${{ip}}" "hostname" </dev/null 2>/dev/null)"; then
            printf '  [OK]   %-16s %-16s -> %s\\n' "$alias" "$ip" "$out"
        else
            printf '  [FAIL] %-16s %-16s (unreachable; start VPN/jumphost or "./connect.sh tunnel")\\n' "$alias" "$ip"
            failures=$((failures + 1))
        fi
    done
    if (( failures > 0 )); then
        return 1
    fi
    echo "All nodes reachable."
}}

cmd_ssh() {{
    local target="${{1:-}}"
    [[ -n "$target" ]] || {{ echo "Usage: ./connect.sh ssh <node> [command...]" >&2; exit 1; }}
    shift
    [[ "${{1:-}}" == "--" ]] && shift
    RESOLVED_ALIAS="" RESOLVED_IP=""
    if ! resolve_node_ip "$target"; then
        echo "[ERROR] Unknown node '${{target}}'. Available nodes:" >&2
        print_nodes >&2
        exit 1
    fi
    if [[ -z "$RESOLVED_IP" || "$RESOLVED_IP" == "-" ]]; then
        echo "[ERROR] Node '${{RESOLVED_ALIAS}}' does not currently have a management IP." >&2
        exit 1
    fi
    ensure_key
    ssh_base_args
    exec ssh "${{SSH_ARGS[@]}}" "ubuntu@${{RESOLVED_IP}}" "$@"
}}

cmd_tunnel() {{
    local mode="${{1:-auto}}" port="${{2:-1080}}"
    ensure_key
    ssh_base_args
    if [[ "$HOST_ADDR" == "<LAB_HOST_IP>" || -z "$HOST_ADDR" ]]; then
        echo "[ERROR] Lab host address was not set; ask the instructor for the lab host IP." >&2
        exit 1
    fi
    if [[ "$mode" != "socks" ]] && command -v sshuttle >/dev/null 2>&1 && [[ -n "$TUNNEL_CIDRS" ]]; then
        echo "Starting sshuttle transparent route to ${{HOST_ADDR}} for: ${{TUNNEL_CIDRS}}"
        echo "Press Ctrl-C to stop the tunnel."
        # shellcheck disable=SC2086
        exec sshuttle -r "${{HOST_USER}}@${{HOST_ADDR}}" \\
            --ssh-cmd "ssh -i \\"${{KEY_FILE}}\\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=\\"${{KNOWN_HOSTS}}\\"" \\
            $TUNNEL_CIDRS
    else
        echo "Starting SOCKS5 proxy on 127.0.0.1:${{port}} via ${{HOST_ADDR}}..."
        echo "Configure your browser (e.g., Firefox Settings -> Network Settings -> Manual proxy):"
        echo "  SOCKS Host: 127.0.0.1   Port: ${{port}}   (SOCKS v5 + 'Proxy DNS when using SOCKS v5')"
        echo "Press Ctrl-C to stop the proxy."
        exec ssh "${{SSH_ARGS[@]}}" -D "$port" -N -l "$HOST_USER" "$HOST_ADDR"
    fi
}}

sub="${{1:-}}"
case "$sub" in
    "" | -h | --help | help)
        print_usage
        ;;
    list | -l | --list)
        print_nodes
        ;;
    check)
        cmd_check
        ;;
    ssh)
        shift
        cmd_ssh "$@"
        ;;
    tunnel)
        shift
        cmd_tunnel "$@"
        ;;
    reset-keys)
        rm -f -- "$KNOWN_HOSTS"
        echo "Cleared ${{KNOWN_HOSTS}}."
        ;;
    *)
        if resolve_node_ip "$sub"; then
            cmd_ssh "$@"
        else
            echo "[ERROR] Unknown command or node '${{sub}}'." >&2
            print_usage >&2
            exit 1
        fi
        ;;
esac
"""
    return script.encode("utf-8")

def build_connect_ps1() -> bytes:
    ps_nodes = ",\n".join(
        f"    @{{ Alias = {ps_quote(a)}; Extras = {ps_quote(e)}; Group = {ps_quote(g)}; Ip = {ps_quote(ip)} }}"
        for a, e, g, ip in parsed_nodes
    )
    lines = [
        f"# Quick SSH & Browser Tunnel Helper for Participant: {lab} (Windows PowerShell)",
        "Set-StrictMode -Version Latest",
        "$ErrorActionPreference = 'Stop'",
        "",
        f"$LabName = {ps_quote(lab)}",
        f"$HostUser = {ps_quote(host_user)}",
        f"$HostAddr = {ps_quote(host_addr)}",
        f"$TunnelCidrs = {ps_quote(cidrs_str)}",
        "",
        "$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path",
        "$KeyFile = Join-Path $ScriptDir 'id_rsa_lab'",
        "if (-not (Test-Path -LiteralPath $KeyFile)) {",
        "    $KeyFile = Join-Path $HOME '.ssh\\id_rsa_lab'",
        "}",
        "$KnownHosts = Join-Path $ScriptDir 'known_hosts'",
        "",
        "$Nodes = @(",
        ps_nodes,
        ")",
        "",
        "function Protect-LabKey {",
        "    if (-not (Test-Path -LiteralPath $KeyFile)) {",
        "        Write-Error \"SSH key not found at $KeyFile\"",
        "        exit 1",
        "    }",
        "    if ($env:OS -eq 'Windows_NT') {",
        "        try {",
        "            $null = & icacls $KeyFile /inheritance:r /grant:r \"$($env:USERNAME):(R)\" 2>$null",
        "        } catch {}",
        "    }",
        "}",
        "",
        "function Get-SshBaseArgs {",
        "    return @('-i', $KeyFile, '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=accept-new', '-o', \"UserKnownHostsFile=$KnownHosts\")",
        "}",
        "",
        "function Show-Nodes {",
        "    Write-Host \"Participant Kit: $LabName\"",
        "    Write-Host \"SSH key:         $KeyFile\"",
        "    if ($TunnelCidrs) {",
        "        Write-Host \"Lab host:        $HostUser@$HostAddr\"",
        "        Write-Host \"Routed subnets:  $TunnelCidrs\"",
        "    }",
        "    Write-Host ''",
        "    '{0,-16} {1,-26} {2,-16} {3}' -f 'NODE ALIAS', 'LAB ENVIRONMENT', 'MANAGEMENT IP', 'SHORTCUTS' | Write-Host",
        "    '{0,-16} {1,-26} {2,-16} {3}' -f '----------------', '--------------------------', '----------------', '----------------' | Write-Host",
        "    foreach ($n in $Nodes) {",
        "        $sc = if ($n.Extras) { $n.Extras } else { '-' }",
        "        ('{0,-16} {1,-26} {2,-16} {3}' -f $n.Alias, $n.Group, $n.Ip, $sc) | Write-Host",
        "    }",
        "}",
        "",
        "function Show-Usage {",
        "    Show-Nodes",
        "    Write-Host ''",
        "    Write-Host 'Usage:'",
        "    Write-Host '  .\\connect.ps1 list                 List your lab nodes and tunnel subnets'",
        "    Write-Host '  .\\connect.ps1 check                Fix key ACLs and test SSH to every node'",
        "    Write-Host '  .\\connect.ps1 ssh <node> [cmd...]  Open SSH (or run a command) on <node> (e.g., node-1)'",
        "    Write-Host '  .\\connect.ps1 <node> [cmd...]      Shorthand for .\\connect.ps1 ssh <node>'",
        "    Write-Host '  .\\connect.ps1 tunnel [Port]        Start SOCKS5 browser proxy on 127.0.0.1:1080'",
        "    Write-Host '  .\\connect.ps1 reset-keys           Clear cached VM host keys in .\\known_hosts'",
        "}",
        "",
        "function Resolve-LabNode([string]$Target) {",
        "    foreach ($n in $Nodes) {",
        "        if ($n.Alias -eq $Target) { return $n }",
        "        if ($n.Extras) {",
        "            foreach ($ex in ($n.Extras -split ',')) {",
        "                if ($ex -and ($ex -eq $Target)) { return $n }",
        "            }",
        "        }",
        "    }",
        "    return $null",
        "}",
        "",
        "$Cmd = if ($args.Count -gt 0) { [string]$args[0] } else { '' }",
        "switch ($Cmd) {",
        "    { $_ -in @('', '-h', '--help', 'help') } { Show-Usage; exit 0 }",
        "    'list' { Show-Nodes; exit 0 }",
        "    'reset-keys' {",
        "        if (Test-Path -LiteralPath $KnownHosts) { Remove-Item -LiteralPath $KnownHosts -Force }",
        "        Write-Host \"Cleared $KnownHosts.\"",
        "        exit 0",
        "    }",
        "    'check' {",
        "        Protect-LabKey",
        "        $base = Get-SshBaseArgs",
        "        $failures = 0",
        "        Write-Host \"Checking SSH access for $LabName (key: $KeyFile)...\"",
        "        foreach ($n in $Nodes) {",
        "            if (-not $n.Ip -or $n.Ip -eq '-') {",
        "                Write-Host ('  [WARN] {0,-16} {1,-16} (no IP - VM may be stopped)' -f $n.Alias, '-')",
        "                $failures++",
        "                continue",
        "            }",
        "            $out = & ssh @base -o BatchMode=yes -o ConnectTimeout=5 \"ubuntu@$($n.Ip)\" hostname 2>$null",
        "            if ($LASTEXITCODE -eq 0) {",
        "                Write-Host ('  [OK]   {0,-16} {1,-16} -> {2}' -f $n.Alias, $n.Ip, ($out -join ' '))",
        "            } else {",
        "                Write-Host ('  [FAIL] {0,-16} {1,-16} (unreachable; connect VPN or run .\\connect.ps1 tunnel)' -f $n.Alias, $n.Ip)",
        "                $failures++",
        "            }",
        "        }",
        "        if ($failures -gt 0) { exit 1 }",
        "        Write-Host 'All nodes reachable.'",
        "        exit 0",
        "    }",
        "    'tunnel' {",
        "        Protect-LabKey",
        "        $port = if ($args.Count -gt 1) { [string]$args[1] } else { '1080' }",
        "        $base = Get-SshBaseArgs",
        "        Write-Host \"Starting SOCKS5 proxy on 127.0.0.1:$port via $HostAddr...\"",
        "        Write-Host 'Configure your browser (e.g., Firefox Settings -> Network Settings -> Manual proxy):'",
        "        Write-Host \"  SOCKS Host: 127.0.0.1   Port: $port   (SOCKS v5 + Proxy DNS when using SOCKS v5)\"",
        "        Write-Host 'Press Ctrl-C to stop the proxy.'",
        "        & ssh @base -D $port -N -l $HostUser $HostAddr",
        "        exit $LASTEXITCODE",
        "    }",
        "    default {",
        "        $rest = @()",
        "        if ($Cmd -eq 'ssh') {",
        "            if ($args.Count -lt 2) { Write-Error 'Usage: .\\connect.ps1 ssh <node> [command...]'; exit 1 }",
        "            $target = [string]$args[1]",
        "            if ($args.Count -gt 2) { $rest = $args[2..($args.Count - 1)] }",
        "        } else {",
        "            $target = $Cmd",
        "            if ($args.Count -gt 1) { $rest = $args[1..($args.Count - 1)] }",
        "        }",
        "        if ($rest.Count -gt 0 -and $rest[0] -eq '--') {",
        "            $rest = if ($rest.Count -gt 1) { $rest[1..($rest.Count - 1)] } else { @() }",
        "        }",
        "        $node = Resolve-LabNode $target",
        "        if (-not $node) { Show-Nodes; Write-Error \"Unknown node '$target'.\"; exit 1 }",
        "        if (-not $node.Ip -or $node.Ip -eq '-') { Write-Error \"Node '$($node.Alias)' has no management IP.\"; exit 1 }",
        "        Protect-LabKey",
        "        $base = Get-SshBaseArgs",
        "        & ssh @base \"ubuntu@$($node.Ip)\" @rest",
        "        exit $LASTEXITCODE",
        "    }",
        "}",
        "",
    ]
    return ("\r\n".join(lines)).encode("utf-8")

def add_bytes(zf, arcname, data, mode):
    zi = zipfile.ZipInfo(f"{root}/{arcname}", date_time=now)
    zi.compress_type = zipfile.ZIP_DEFLATED
    zi.create_system = 3  # Unix permissions preserved on unzip
    zi.external_attr = ((0o100000 | mode) & 0xFFFF) << 16
    zf.writestr(zi, data)

def add_file(zf, arcname, src_path, mode):
    with open(src_path, "rb") as fh:
        add_bytes(zf, arcname, fh.read(), mode)

with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    add_file(zf, f"{lab}-access-card.txt", card_path, 0o600)
    if ssh_key and os.path.isfile(ssh_key) and os.access(ssh_key, os.R_OK):
        add_file(zf, "id_rsa_lab", ssh_key, 0o600)
    add_bytes(zf, "connect.sh", build_connect_sh(), 0o755)
    add_bytes(zf, "connect.ps1", build_connect_ps1(), 0o644)
    if has_mc and ls_script and os.path.isfile(ls_script):
        add_file(zf, "register-node.sh", ls_script, 0o755)
    if has_mc and ls_ca and os.path.isfile(ls_ca):
        add_file(zf, "landscape-server-ca.pem", ls_ca, 0o644)
    if has_mc and cos_ip and cos_rw:
        otel_cfg = f"""receivers:
  hostmetrics:
    collection_interval: 15s
    scrapers:
      cpu: {{metrics: {{system.cpu.utilization: {{enabled: true}}}}}}
      load: {{}}
      memory: {{metrics: {{system.memory.utilization: {{enabled: true}}}}}}
      filesystem: {{metrics: {{system.filesystem.utilization: {{enabled: true}}}}}}
      network: {{}}
processors:
  batch: {{}}
exporters:
  prometheusremotewrite:
    endpoint: "{cos_rw}"
    external_labels:
      lab_id: "{lab}"
      node: "__NODE_NAME__"
service:
  pipelines:
    metrics:
      receivers: [hostmetrics]
      processors: [batch]
      exporters: [prometheusremotewrite]
"""
        add_bytes(zf, "otelcol-cos.yaml", otel_cfg.encode("utf-8"), 0o644)
os.chmod(zip_path, 0o600)
PY
}

tb_write_access_cards() {
    local labs=() entry="" lab="" workspace="" scenario="" mode=""
    local participants=() mc_labs=() mc_workspaces=() snap_count=0 juju_count=0
    local p_idx=0 mc_idx=0 partner="" partner_ws="" partner_uplink="" partner_ips="" card=""
    local nodes=() partner_nodes=() node_line="" node="" status="" ip="" role="" first_ip="" ctrl_ip="" cp1_ip=""
    local uplink="" gateway="" range="" routes="" mgmt_cidr=""
    local host_user="${TB_HOST_USER:-${USER:-$(id -un)}}" host_addr=""
    local cm_subnet="" cm_url="" kc_url="" cm_inst_pw="" cm_kc_pw=""
    local ls_profile="" ls_ip="" ls_email="" ls_pw=""
    local cos_profile="" cos_subnet="" cos_ip="" cos_admin_pw="" cos_viewer="" cos_viewer_pw="" cos_dash="" cos_rw=""
    local maas_profile="" maas_subnet="" maas_ip="" maas_admin_pw="" maas_count=0 maas_url=""
    local cm_user="" cm_pw="" csv_line="" slot_idx=0 slot="" maas_user="" maas_pw="" maas_pool="" maas_machine=""
    local pro_token="" sec_num=0 manual_targets=""
    local -a pro_tokens=() card_cidrs=() all_cidrs=() env_labels=() all_training_ws=()
    declare -A seen_participant=() mc_ws_map=() snap_ws_map=() juju_ws_map=() mc_idx_map=() partners=()

    if [[ -n "${TB_PRO_TOKENS_FILE:-}" ]]; then
        tb_load_pro_tokens "$TB_PRO_TOKENS_FILE" pro_tokens || return 1
    fi

    local kits_dir="" summary_dir=""
    kits_dir="$(tb_kits_dir)"
    summary_dir="$(dirname "$TRAINING_INSTRUCTOR_SUMMARY")"

    umask 077
    mkdir -p "$TRAINING_ACCESS_DIR" "$TRAINING_CARDS_DIR" "$kits_dir" "$summary_dir" || return 1
    chmod 700 "$TRAINING_ACCESS_DIR" "$TRAINING_CARDS_DIR" "$kits_dir" "$summary_dir" || return 1
    rm -f -- "${TRAINING_CARDS_DIR}"/*.txt "${kits_dir}"/*-kit.zip || return 1

    mapfile -t labs < <(lab_overview_list_labs)
    for entry in "${labs[@]}"; do
        read -r lab workspace scenario mode <<< "$entry"
        [[ "$mode" == "training" ]] || continue
        if [[ -z "${seen_participant[$lab]:-}" ]]; then
            seen_participant["$lab"]=1
            participants+=("$lab")
        fi
        all_training_ws+=("$workspace")
        case "$scenario" in
            microcloud)
                mc_idx_map["$lab"]=${#mc_labs[@]}
                mc_labs+=("$lab")
                mc_workspaces+=("$workspace")
                mc_ws_map["$lab"]="$workspace"
                ;;
            k8s-snap)
                snap_ws_map["$lab"]="$workspace"
                snap_count=$((snap_count + 1))
                ;;
            k8s-juju)
                juju_ws_map["$lab"]="$workspace"
                juju_count=$((juju_count + 1))
                ;;
        esac
    done

    if [[ -n "${TB_PRO_TOKENS_FILE:-}" ]] && (( ${#pro_tokens[@]} < ${#participants[@]} )); then
        log_warn "Ubuntu Pro tokens file ${TB_PRO_TOKENS_FILE} has ${#pro_tokens[@]} token(s), but ${#participants[@]} training participant(s) exist."
        return 1
    fi

    for mc_idx in "${!mc_labs[@]}"; do
        if (( mc_idx % 2 == 0 )); then
            partners["${mc_labs[$mc_idx]}"]="${mc_labs[$((mc_idx + 1))]:-instructor}"
        else
            partners["${mc_labs[$mc_idx]}"]="${mc_labs[$((mc_idx - 1))]}"
        fi
    done

    host_addr="$(tb_detect_host_address)"

    if [[ -f "${CM_STATE_DIR}/settings.env" && "$(cm_saved_profile "${CM_STATE_DIR}/settings.env" 2>/dev/null || true)" == "training" ]]; then
        read -r cm_subnet cm_url kc_url cm_inst_pw cm_kc_pw < <(
            # shellcheck source=/dev/null
            source "${CM_STATE_DIR}/settings.env"
            printf '%s %s %s %s %s\n' "$SUBNET_PREFIX" "https://${SUBNET_PREFIX}.220" "http://${SUBNET_PREFIX}.210:8080/admin/" \
                "$INSTRUCTOR_PASSWORD" "$KEYCLOAK_ADMIN_PASSWORD"
        )
    fi

    ls_profile="$(landscape_saved_profile 2>/dev/null || true)"
    if [[ "$ls_profile" == "training" && -f "$LANDSCAPE_SETTINGS" ]]; then
        ls_ip="$(landscape_ip "$LANDSCAPE_VM" 2>/dev/null || true)"
        read -r ls_email ls_pw < <(
            # shellcheck source=/dev/null
            source "$LANDSCAPE_SETTINGS"
            printf '%s %s\n' "$ADMIN_EMAIL" "$ADMIN_PASSWORD"
        )
    fi

    cos_profile="$(cos_saved_profile 2>/dev/null || true)"
    if [[ "$cos_profile" == "training" && -f "$COS_ACCESS" ]]; then
        read -r cos_ip cos_admin_pw cos_viewer cos_viewer_pw cos_dash cos_rw < <(
            # shellcheck source=/dev/null
            source "$COS_ACCESS"
            printf '%s %s %s %s %s %s\n' "$COS_IP" "$GRAFANA_PASSWORD" \
                "${TRAINING_USER:-training}" "${TRAINING_PASSWORD:-}" "$DASHBOARD_PATH" \
                "${PROM_REMOTE_WRITE_URL:-http://${COS_IP}/cos-prometheus-0/api/v1/write}"
        )
        [[ "$cos_ip" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]] && cos_subnet="${BASH_REMATCH[1]}"
    fi

    maas_profile="$(maas_saved_profile 2>/dev/null || true)"
    if [[ "$maas_profile" == "training" && -f "$MAAS_SETTINGS" && -f "$MAAS_ACCESS" ]]; then
        read -r maas_ip maas_admin_pw maas_count < <(
            # shellcheck source=/dev/null
            source "$MAAS_SETTINGS"
            # shellcheck source=/dev/null
            source "$MAAS_ACCESS"
            printf '%s %s %s\n' "$MAAS_IP" "$ADMIN_PASSWORD" "${TARGET_COUNT:-$MAAS_TARGET_COUNT}"
        )
        maas_url="http://${maas_ip}:${MAAS_WEB_PORT}/MAAS"
        [[ "$maas_ip" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]] && maas_subnet="${BASH_REMATCH[1]}"
    fi

    # Collect host-wide CIDRs across any training lab and shared services.
    for workspace in "${all_training_ws[@]}"; do
        mapfile -t nodes < <(lab_overview_nodes "${workspace//_/-}-")
        for node_line in "${nodes[@]}"; do
            IFS='|' read -r _ _ ip <<< "$node_line"
            if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                first_ip="$ip"
                break 2
            fi
        done
    done
    mgmt_cidr="$(tb_detect_mgmt_cidr "$first_ip")"
    tb_append_unique_cidr all_cidrs "$mgmt_cidr"
    for workspace in "${mc_workspaces[@]}"; do
        tb_append_unique_cidr all_cidrs "$(get_microcloud_uplink_cidr "$workspace" 2>/dev/null || true)"
    done
    if (( ${#mc_labs[@]} > 0 )); then
        [[ -n "$cm_subnet" ]] && tb_append_unique_cidr all_cidrs "${cm_subnet}.0/24"
        [[ -n "$cos_subnet" ]] && tb_append_unique_cidr all_cidrs "${cos_subnet}.0/24"
        [[ -n "$maas_subnet" ]] && tb_append_unique_cidr all_cidrs "${maas_subnet}.0/24"
    fi

    # Write instructor-only summary (all admin credentials & class inventory).
    {
        echo "Technical Training — Instructor Access Summary"
        echo "=========================================================="
        echo ""
        echo "Participants:     ${#participants[@]} (MicroCloud: ${#mc_labs[@]}, K8s Snap: ${snap_count}, K8s Juju: ${juju_count})"
        echo "Participant labs: ${#all_training_ws[@]}"
        echo "Access cards dir: ${TRAINING_CARDS_DIR}"
        echo "Participant kits: ${kits_dir}"
        if (( ${#all_cidrs[@]} > 0 )); then
            echo "SSH tunnel (all): sshuttle -r ${host_user}@${host_addr} ${all_cidrs[*]}"
        fi
        echo ""
        if [[ -n "$cm_url" ]]; then
            echo "[Cluster Manager]"
            echo "  Web UI:     ${cm_url}"
            echo "  Instructor: instructor / ${cm_inst_pw}"
            echo "  Keycloak:   ${kc_url}  (lab-admin / ${cm_kc_pw})"
            echo ""
        fi
        if [[ -n "$ls_email" ]]; then
            echo "[Landscape training]"
            echo "  Web UI:     https://${ls_ip:-<server-ip>}/"
            echo "  Login:      ${ls_email} / ${ls_pw}"
            echo "  Script:     ${LANDSCAPE_REGISTER_SCRIPT}"
            echo ""
        fi
        if [[ -n "$cos_ip" ]]; then
            echo "[COS Lite training]"
            echo "  Grafana:    http://${cos_ip}/cos-grafana"
            echo "  Admin:      admin / ${cos_admin_pw}"
            echo "  Viewer:     ${cos_viewer} / ${cos_viewer_pw}"
            echo "  Dashboard:  http://${cos_ip}${cos_dash}"
            echo ""
        fi
        if [[ -n "$maas_url" ]]; then
            echo "[MAAS training]"
            echo "  Web UI:     ${maas_url}"
            echo "  Admin:      admin / ${maas_admin_pw}"
            echo "  Machines:   ${maas_count} (isolated pools)"
            echo "  CSV:        ${MAAS_PARTICIPANT_CSV}"
            echo ""
        fi
        if (( ${#pro_tokens[@]} > 0 && ${#participants[@]} > 0 )); then
            echo "[Ubuntu Pro Token Assignments (from ${TB_PRO_TOKENS_FILE})]"
            for p_idx in "${!participants[@]}"; do
                echo "  ${participants[$p_idx]}: ${pro_tokens[$p_idx]}"
            done
            echo ""
        fi
    } > "$TRAINING_INSTRUCTOR_SUMMARY"
    chmod 600 "$TRAINING_INSTRUCTOR_SUMMARY"

    # Write one self-contained, structured card per training participant.
    for p_idx in "${!participants[@]}"; do
        lab="${participants[$p_idx]}"
        card="${TRAINING_CARDS_DIR}/${lab}.txt"
        local card_host_user="$host_user"
        if declare -F tunnel_users_is_managed >/dev/null 2>&1 && tunnel_users_is_managed "$lab"; then
            card_host_user="$lab"
        fi
        env_labels=()
        [[ -n "${mc_ws_map[$lab]:-}" ]] && env_labels+=("MicroCloud 3 LTS")
        [[ -n "${snap_ws_map[$lab]:-}" ]] && env_labels+=("Canonical K8s (Snap)")
        [[ -n "${juju_ws_map[$lab]:-}" ]] && env_labels+=("Canonical K8s (Juju)")

        # Gather nodes for each assigned lab once (used both for card tables and connect.sh / connect.ps1).
        local -a mc_nodes_arr=() snap_nodes_arr=() juju_nodes_arr=()
        local kit_nodes_spec="" k_alias="" k_extras=""
        [[ -n "${mc_ws_map[$lab]:-}" ]] && mapfile -t mc_nodes_arr < <(lab_overview_nodes "${mc_ws_map[$lab]//_/-}-")
        [[ -n "${snap_ws_map[$lab]:-}" ]] && mapfile -t snap_nodes_arr < <(lab_overview_nodes "${snap_ws_map[$lab]//_/-}-")
        [[ -n "${juju_ws_map[$lab]:-}" ]] && mapfile -t juju_nodes_arr < <(lab_overview_nodes "${juju_ws_map[$lab]//_/-}-")

        first_ip=""
        for node_line in "${mc_nodes_arr[@]}" "${snap_nodes_arr[@]}" "${juju_nodes_arr[@]}"; do
            [[ -n "$node_line" ]] || continue
            IFS='|' read -r _ _ ip <<< "$node_line"
            if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                first_ip="$ip"
                break
            fi
        done

        for node_line in "${mc_nodes_arr[@]}"; do
            [[ -n "$node_line" ]] || continue
            IFS='|' read -r node _ ip <<< "$node_line"
            k_extras="mc-${node}"
            [[ "$node" =~ ^node-([0-9]+)$ ]] && k_extras+=",${BASH_REMATCH[1]}"
            kit_nodes_spec+="${node}|${k_extras}|MicroCloud|${ip}"$'\n'
        done
        for node_line in "${snap_nodes_arr[@]}"; do
            [[ -n "$node_line" ]] || continue
            IFS='|' read -r node _ ip <<< "$node_line"
            if [[ -n "${juju_ws_map[$lab]:-}" ]]; then
                k_alias="snap-${node}"; k_extras=""
            else
                k_alias="$node"; k_extras="snap-${node}"
            fi
            kit_nodes_spec+="${k_alias}|${k_extras}|K8s Snap|${ip}"$'\n'
        done
        for node_line in "${juju_nodes_arr[@]}"; do
            [[ -n "$node_line" ]] || continue
            IFS='|' read -r node _ ip <<< "$node_line"
            if [[ "$node" == "ctrl" ]]; then
                k_alias="ctrl"; k_extras="juju-ctrl"
            elif [[ -n "${snap_ws_map[$lab]:-}" ]]; then
                k_alias="juju-${node}"; k_extras=""
            else
                k_alias="$node"; k_extras="juju-${node}"
            fi
            kit_nodes_spec+="${k_alias}|${k_extras}|K8s Juju|${ip}"$'\n'
        done

        card_cidrs=()
        tb_append_unique_cidr card_cidrs "$(tb_detect_mgmt_cidr "$first_ip")"
        if [[ -n "${mc_ws_map[$lab]:-}" ]]; then
            uplink="$(get_microcloud_uplink_cidr "${mc_ws_map[$lab]}" 2>/dev/null || true)"
            tb_append_unique_cidr card_cidrs "$uplink"
            partner="${partners[$lab]:-instructor}"
            partner_ws="${mc_ws_map[$partner]:-}"
            if [[ -n "$partner_ws" ]]; then
                partner_uplink="$(get_microcloud_uplink_cidr "$partner_ws" 2>/dev/null || true)"
                tb_append_unique_cidr card_cidrs "$partner_uplink"
            fi
            [[ -n "$cm_subnet" ]] && tb_append_unique_cidr card_cidrs "${cm_subnet}.0/24"
            [[ -n "$cos_subnet" ]] && tb_append_unique_cidr card_cidrs "${cos_subnet}.0/24"
            [[ -n "$maas_subnet" ]] && tb_append_unique_cidr card_cidrs "${maas_subnet}.0/24"
        fi

        pro_token=""
        if (( ${#pro_tokens[@]} > p_idx )); then
            pro_token="${pro_tokens[$p_idx]}"
        fi
        sec_num=0

        local assigned_labs=""
        printf -v assigned_labs '%s, ' "${env_labels[@]}"
        assigned_labs="${assigned_labs%, }"

        {
            echo "=========================================================="
            echo "Participant Access Card: ${lab}"
            echo "Assigned Labs:           ${assigned_labs}"
            if [[ -n "${mc_ws_map[$lab]:-}" ]]; then
                echo "DR Partner: ${partners[$lab]:-instructor}"
            fi
            echo "=========================================================="

            sec_num=$((sec_num + 1))
            echo ""
            echo "----------------------------------------------------------"
            echo "${sec_num}. SSH & Browser Access from Your Laptop"
            echo "----------------------------------------------------------"
            echo "  SSH private key:  ~/.ssh/id_rsa_lab   (run: chmod 600 ~/.ssh/id_rsa_lab)"
            echo "  Default VM user:  ubuntu"
            echo "  Connect command:  ssh -i ~/.ssh/id_rsa_lab ubuntu@<NODE_IP>"
            echo ""
            echo "  [Quick Connect Helper (inside ${lab}-kit.zip)]"
            echo "  Linux / macOS:    ./connect.sh check    |  ./connect.sh ssh <node>  |  ./connect.sh tunnel"
            echo "  Windows (PS):     .\\connect.ps1 check   |  .\\connect.ps1 ssh <node> |  .\\connect.ps1 tunnel"
            if (( ${#card_cidrs[@]} > 0 )); then
                echo ""
                echo "  [Browser Access from Your Laptop (SSH Tunnel)]"
                echo "  Linux / macOS (sshuttle):"
                echo "    sshuttle -r ${card_host_user}@${host_addr} --ssh-cmd \"ssh -i ~/.ssh/id_rsa_lab\" ${card_cidrs[*]}"
                echo "  Windows / SOCKS5 proxy (localhost:1080):"
                echo "    ssh -i ~/.ssh/id_rsa_lab -D 1080 -N ${card_host_user}@${host_addr}"
            fi

            if [[ -n "${mc_ws_map[$lab]:-}" ]]; then
                workspace="${mc_ws_map[$lab]}"
                partner="${partners[$lab]:-instructor}"
                nodes=("${mc_nodes_arr[@]}")
                uplink="$(get_microcloud_uplink_cidr "$workspace" 2>/dev/null || true)"
                gateway="" range="" routes=""
                if [[ "$uplink" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
                    gateway="$(microcloud_uplink_gateway "$uplink")"
                    range="$(microcloud_uplink_ovn_range "$uplink")"
                    routes="$(microcloud_uplink_forward_routes "$uplink")"
                fi
                partner_ips=""
                if [[ -n "${mc_ws_map[$partner]:-}" ]]; then
                    mapfile -t partner_nodes < <(lab_overview_nodes "${mc_ws_map[$partner]//_/-}-")
                    for node_line in "${partner_nodes[@]}"; do
                        IFS='|' read -r _ _ ip <<< "$node_line"
                        [[ "$ip" != "-" && -n "$ip" ]] && partner_ips+="${ip}, "
                    done
                    partner_ips="${partner_ips%, }"
                fi

                sec_num=$((sec_num + 1))
                echo ""
                echo "----------------------------------------------------------"
                echo "${sec_num}. MicroCloud Training Lab"
                echo "----------------------------------------------------------"
                echo "  [MicroCloud Lab Nodes]"
                printf '  %-14s %-10s %-16s %s\n' "NODE" "STATE" "MANAGEMENT IP" "SSH COMMAND"
                printf '  %-14s %-10s %-16s %s\n' "--------------" "----------" "----------------" "------------------------------------------"
                first_ip=""
                for node_line in "${nodes[@]}"; do
                    IFS='|' read -r node status ip <<< "$node_line"
                    [[ -z "$first_ip" && "$ip" != "-" ]] && first_ip="$ip"
                    if [[ "$ip" != "-" && -n "$ip" ]]; then
                        printf '  %-14s %-10s %-16s ssh -i ~/.ssh/id_rsa_lab ubuntu@%s\n' "$node" "$status" "$ip" "$ip"
                    else
                        printf '  %-14s %-10s %-16s -\n' "$node" "$status" "$ip"
                    fi
                done
                echo ""
                echo "  Node disks:         root (OS) + dedicated Ceph disk + extra local storage disk"
                if [[ -n "$first_ip" ]]; then
                    echo "  MicroCloud Web UI:  https://${first_ip}:8443   (after 'microcloud init'; accept self-signed cert)"
                fi
                echo "  LTS snap channels:  lxd=${LXD_CHANNEL}  microceph=${MICROCEPH_CHANNEL}  microovn=${MICROOVN_CHANNEL}  microcloud=${MICROCLOUD_CHANNEL}  (use --cohort=\"+\")"
                if [[ -n "$gateway" ]]; then
                    echo ""
                    echo "  [OVN Uplink (microcloud init)]"
                    echo "  Gateway:            ${gateway}"
                    echo "  Address range:      ${range}"
                    echo "  DNS:                ${MICROCLOUD_UPLINK_DNS}"
                    echo "  UPLINK ipv4.routes: ${routes}"
                fi
                echo ""
                echo "  [Disaster Recovery Pairing]"
                if [[ -n "$partner_ips" ]]; then
                    echo "  DR Partner:         ${partner}   (partner node IPs: ${partner_ips})"
                else
                    echo "  DR Partner:         ${partner}"
                fi
            fi

            if [[ -n "${snap_ws_map[$lab]:-}" ]]; then
                workspace="${snap_ws_map[$lab]}"
                nodes=("${snap_nodes_arr[@]}")
                sec_num=$((sec_num + 1))
                echo ""
                echo "----------------------------------------------------------"
                echo "${sec_num}. Canonical Kubernetes — Snap Training Lab"
                echo "----------------------------------------------------------"
                printf '  %-14s %-16s %-10s %-16s %s\n' "NODE" "ROLE" "STATE" "MANAGEMENT IP" "SSH COMMAND"
                printf '  %-14s %-16s %-10s %-16s %s\n' "--------------" "----------------" "----------" "----------------" "------------------------------------------"
                cp1_ip=""
                for node_line in "${nodes[@]}"; do
                    IFS='|' read -r node status ip <<< "$node_line"
                    role="$(tb_k8s_node_role "$node")"
                    [[ -z "$cp1_ip" && "$node" == cp-* && "$ip" != "-" ]] && cp1_ip="$ip"
                    if [[ "$ip" != "-" && -n "$ip" ]]; then
                        printf '  %-14s %-16s %-10s %-16s ssh -i ~/.ssh/id_rsa_lab ubuntu@%s\n' "$node" "$role" "$status" "$ip" "$ip"
                    else
                        printf '  %-14s %-16s %-10s %-16s -\n' "$node" "$role" "$status" "$ip"
                    fi
                done
                echo ""
                echo "  Snap install:       sudo snap install k8s --channel=${K8S_CHANNEL} --classic"
                if [[ -n "$cp1_ip" ]]; then
                    echo "  Bootstrap node:     cp-1 (${cp1_ip}) -> run 'sudo k8s bootstrap', then join remaining nodes"
                fi
            fi

            if [[ -n "${juju_ws_map[$lab]:-}" ]]; then
                workspace="${juju_ws_map[$lab]}"
                nodes=("${juju_nodes_arr[@]}")
                sec_num=$((sec_num + 1))
                echo ""
                echo "----------------------------------------------------------"
                echo "${sec_num}. Canonical Kubernetes — Juju Training Lab"
                echo "----------------------------------------------------------"
                printf '  %-14s %-16s %-10s %-16s %s\n' "NODE" "ROLE" "STATE" "MANAGEMENT IP" "SSH COMMAND"
                printf '  %-14s %-16s %-10s %-16s %s\n' "--------------" "----------------" "----------" "----------------" "------------------------------------------"
                ctrl_ip=""
                manual_targets=""
                for node_line in "${nodes[@]}"; do
                    IFS='|' read -r node status ip <<< "$node_line"
                    role="$(tb_k8s_node_role "$node")"
                    [[ "$node" == "ctrl" && "$ip" != "-" ]] && ctrl_ip="$ip"
                    [[ "$node" != "ctrl" && "$ip" != "-" && -n "$ip" ]] && manual_targets+="ssh:ubuntu@${ip} (${node}), "
                    if [[ "$ip" != "-" && -n "$ip" ]]; then
                        printf '  %-14s %-16s %-10s %-16s ssh -i ~/.ssh/id_rsa_lab ubuntu@%s\n' "$node" "$role" "$status" "$ip" "$ip"
                    else
                        printf '  %-14s %-16s %-10s %-16s -\n' "$node" "$role" "$status" "$ip"
                    fi
                done
                manual_targets="${manual_targets%, }"
                echo ""
                if [[ -n "$ctrl_ip" ]]; then
                    echo "  Controller login:   ssh -i ~/.ssh/id_rsa_lab ubuntu@${ctrl_ip}"
                fi
                echo "  Juju channel:       sudo snap install juju --channel=${JUJU_CHANNEL}"
                echo "  K8s charms:         k8s & k8s-worker --channel=${K8S_CHARM_CHANNEL} --base=${K8S_CHARM_BASE}"
                if [[ -n "$manual_targets" ]]; then
                    echo "  Manual cloud hosts: ${manual_targets}"
                fi
            fi

            if [[ -n "$pro_token" ]]; then
                sec_num=$((sec_num + 1))
                echo ""
                echo "----------------------------------------------------------"
                echo "${sec_num}. Ubuntu Pro (Security Maintenance & Livepatch)"
                echo "----------------------------------------------------------"
                echo "  Personal token:   ${pro_token}"
                echo "  Attach each node: sudo pro attach ${pro_token}"
                echo "  Wrap-Up cleanup:  sudo pro detach   (run on every attached node before end of training)"
            fi

            if [[ -n "${mc_ws_map[$lab]:-}" ]] && [[ -n "$cm_url" || -n "$ls_email" || -n "$cos_ip" || -n "$maas_url" ]]; then
                mc_idx="${mc_idx_map[$lab]:-0}"
                sec_num=$((sec_num + 1))
                echo ""
                echo "----------------------------------------------------------"
                echo "${sec_num}. Shared Classroom Services"
                echo "----------------------------------------------------------"

                if [[ -n "$cm_url" ]]; then
                    cm_user="$lab"
                    cm_pw="admingroup$((mc_idx + 1))"
                    if [[ -f "${CM_STATE_DIR}/participant-access.csv" ]]; then
                        csv_line="$(awk -F, -v u="$lab" 'NR > 1 && $1 == u {print $1 "," $2; exit}' "${CM_STATE_DIR}/participant-access.csv")"
                        if [[ -n "$csv_line" ]]; then
                            cm_user="${csv_line%%,*}"
                            cm_pw="${csv_line#*,}"
                        fi
                    fi
                    echo "  [Cluster Manager]"
                    echo "    Web UI:   ${cm_url}   (accept the self-signed certificate)"
                    echo "    Login:    ${cm_user} / ${cm_pw}"
                    echo ""
                fi

                if [[ -n "$ls_email" ]]; then
                    echo "  [Landscape (Optional Lab)]"
                    echo "    Web UI:   https://${ls_ip:-<server-ip>}/   (accept the self-signed certificate)"
                    echo "    Login:    ${ls_email} / ${ls_pw}   (shared; filter with tag:${lab})"
                    echo "    Register: sudo bash register-node.sh ${lab}"
                    echo ""
                fi

                if [[ -n "$cos_ip" ]]; then
                    echo "  [COS Lite (Optional Lab)]"
                    echo "    Grafana:        http://${cos_ip}/cos-grafana"
                    echo "    Nodes view:     http://${cos_ip}${cos_dash}"
                    echo "    Login (Viewer): ${cos_viewer} / ${cos_viewer_pw}"
                    echo "    Lab ID filter:  ${lab}"
                    echo ""
                    echo "    Run on each MicroCloud member to push node metrics:"
                    echo "    sudo snap install opentelemetry-collector --channel=${COS_OTEL_COLLECTOR_CHANNEL}"
                    echo "    sudo install -d -m 0755 /etc/otelcol/config.d"
                    echo "    sudo tee /etc/otelcol/config.d/cos.yaml >/dev/null <<'OTEL_EOF'"
                    echo "    receivers:"
                    echo "      hostmetrics:"
                    echo "        collection_interval: 15s"
                    echo "        scrapers:"
                    echo "          cpu: {metrics: {system.cpu.utilization: {enabled: true}}}"
                    echo "          load: {}"
                    echo "          memory: {metrics: {system.memory.utilization: {enabled: true}}}"
                    echo "          filesystem: {metrics: {system.filesystem.utilization: {enabled: true}}}"
                    echo "          network: {}"
                    echo "    processors:"
                    echo "      batch: {}"
                    echo "    exporters:"
                    echo "      prometheusremotewrite:"
                    echo "        endpoint: \"${cos_rw}\""
                    echo "        external_labels:"
                    echo "          lab_id: \"${lab}\""
                    echo "          node: \"__NODE_NAME__\""
                    echo "    service:"
                    echo "      pipelines:"
                    echo "        metrics:"
                    echo "          receivers: [hostmetrics]"
                    echo "          processors: [batch]"
                    echo "          exporters: [prometheusremotewrite]"
                    echo "    OTEL_EOF"
                    echo "    sudo sed -i 's/^    //' /etc/otelcol/config.d/cos.yaml"
                    echo "    sudo sed -i \"s/__NODE_NAME__/\$(hostname)/g\" /etc/otelcol/config.d/cos.yaml"
                    echo "    sudo snap start --enable opentelemetry-collector"
                    echo ""
                fi

                if [[ -n "$maas_url" && "$maas_count" =~ ^[1-9][0-9]*$ ]]; then
                    if (( maas_count >= ${#mc_labs[@]} )); then
                        slot_idx=$((mc_idx + 1))
                    elif (( (mc_idx / 2) + 1 <= maas_count )); then
                        slot_idx=$(( (mc_idx / 2) + 1 ))
                    else
                        slot_idx=$(( (mc_idx % maas_count) + 1 ))
                    fi
                    slot="$(printf '%02d' "$slot_idx")"
                    maas_user="lab${slot}"
                    maas_pw="admingroup${slot_idx}"
                    maas_pool="lab-${slot}"
                    maas_machine="maas-lab-${slot}"
                    echo "  [MAAS (Optional Lab — Web UI only)]"
                    echo "    Web UI:   ${maas_url}"
                    echo "    Login:    ${maas_user} / ${maas_pw}"
                    echo "    Pool:     ${maas_pool}   (Machine: ${maas_machine})"
                fi
            fi
        } > "$card"
        chmod 600 "$card"
        tb_build_participant_kit "$lab" "$card" "${kits_dir}/${lab}-kit.zip" \
            "${mc_ws_map[$lab]:-}" "$ls_email" "$cos_ip" "$cos_rw" \
            "$card_host_user" "$host_addr" "${card_cidrs[*]}" "$kit_nodes_spec" || return 1
    done
}

training_bundle_install() {
    local rc=0 pending_cpu=0 pending_mem_mib=0 pending_disk_gib=0 pending_mgmt_ips=0
    local batch_prefix="" batch_workspace="" batch_inventory=""

    tb_collect_inputs || rc=$?
    if (( rc == 2 )); then
        return 0
    fi
    (( rc == 0 )) || return 1

    tb_check_prerequisites || return 1

    # Always use the batch sizing/admission path (even for TB_LAB_COUNT=1) so existing LXD
    # commitments and pending shared-service reservations are accounted for consistently.
    scenario="microcloud"
    DEPLOYMENT_MODE="training"
    DEPLOYMENT_SCOPE="batch"
    workspace_suffix="$(get_workspace_suffix "$scenario" "$DEPLOYMENT_MODE")"
    BATCH_LAB_COUNT="$TB_LAB_COUNT"
    BATCH_USER_PREFIXES=()
    BATCH_WORKSPACE_NAMES=()
    BATCH_INVENTORY_FILES=()
    BATCH_OVN_UNDERLAY_CIDRS=()
    BATCH_CEPH_GENERAL_CIDRS=()

    while read -r batch_prefix batch_workspace batch_inventory; do
        BATCH_USER_PREFIXES+=("$batch_prefix")
        BATCH_WORKSPACE_NAMES+=("$batch_workspace")
        BATCH_INVENTORY_FILES+=("$batch_inventory")
    done < <(generate_batch_lab_names "$TB_PREFIX" "$TB_LAB_COUNT" "$workspace_suffix")
    user_prefix="${BATCH_USER_PREFIXES[0]}"
    workspace_name="${BATCH_WORKSPACE_NAMES[0]}"
    inventory_file="${BATCH_INVENTORY_FILES[0]}"

    read -r pending_cpu pending_mem_mib pending_disk_gib < <(tb_compute_pending_service_resources)
    if (( TB_USE_LANDSCAPE )) && ! tb_lxc info "local:${LANDSCAPE_VM}" >/dev/null 2>&1; then
        pending_mgmt_ips=1
    fi
    BATCH_RESERVED_CPU="$pending_cpu"
    BATCH_RESERVED_MEMORY_MIB="$pending_mem_mib"
    BATCH_RESERVED_MGMT_IPS="$pending_mgmt_ips"

    configure_microcloud_batch_network_mode
    configure_microcloud_sizing "$MICROCLOUD_NODE_COUNT"

    validate_batch_resource_names
    validate_batch_existing_workspaces

    print_section "Complete Training Environment Plan"
    print_kv "Participant labs" "${TB_LAB_COUNT} x ${MICROCLOUD_NODE_COUNT}-node MicroCloud training (${BATCH_USER_PREFIXES[0]}..${BATCH_USER_PREFIXES[$((TB_LAB_COUNT - 1))]})"
    print_kv "Shared services" "$(tb_selected_services_label)"
    print_kv "Student tunnel accounts" "$( (( ${TB_CREATE_TUNNEL_USERS:-0} )) && echo "yes (${BATCH_USER_PREFIXES[0]}..${BATCH_USER_PREFIXES[$((TB_LAB_COUNT - 1))]}, unprivileged)" || echo "no (use instructor/existing SSH user)" )"
    print_kv "New service budget" "${pending_cpu} vCPU / $((pending_mem_mib / 1024)) GiB RAM / ${pending_disk_gib} GiB disk"
    print_batch_capacity_plan || return 1
    echo ""
    if ! tb_ask_yes_no "Start unattended installation?" n; then
        echo "Cancelled."
        return 0
    fi

    # Clear reservations before creating the real VMs (each VM will now appear in LXD directly),
    # and suppress per-service resource prompts because capacity was already confirmed above.
    BATCH_RESERVED_CPU=0
    BATCH_RESERVED_MEMORY_MIB=0
    BATCH_RESERVED_MGMT_IPS=0

    pkg_cache_auto_prepare_batch "training" "microcloud"

    if (( TB_USE_MAAS )); then
        log_info "Step: Installing or checking MAAS (training profile, ${TB_MAAS_COUNT} machines)..."
        SKIP_RESOURCE_PROMPT=1 MAAS_PROFILE=training MAAS_TARGET_COUNT="$TB_MAAS_COUNT" MAAS_COUNT_OVERRIDDEN=1 \
            maas_install || return 1
    fi
    if (( TB_USE_CM )); then
        log_info "Step: Installing or updating Cluster Manager (${TB_PREFIX}01..$(printf '%s%02d' "$TB_PREFIX" "$TB_LAB_COUNT"))..."
        SKIP_RESOURCE_PROMPT=1 CM_PARTICIPANT_PREFIX="$TB_PREFIX" CM_PARTICIPANT_COUNT="$TB_LAB_COUNT" CM_SKIP_RAM_PROMPT=1 \
            cm_install || return 1
    fi
    if (( TB_USE_LANDSCAPE )); then
        log_info "Step: Installing or checking Landscape (training profile)..."
        SKIP_RESOURCE_PROMPT=1 LANDSCAPE_PROFILE=training landscape_install || return 1
    fi
    if (( TB_USE_COS )); then
        log_info "Step: Installing or checking COS Lite (training profile)..."
        SKIP_RESOURCE_PROMPT=1 COS_PROFILE=training cos_install || return 1
    fi

    log_info "Step: Deploying ${TB_LAB_COUNT} MicroCloud training lab(s)..."
    run_batch_deployments || return 1

    if (( ${TB_CREATE_TUNNEL_USERS:-0} == 1 )); then
        log_info "Step: Provisioning isolated OS SSH tunnel accounts (${BATCH_USER_PREFIXES[0]}..${BATCH_USER_PREFIXES[$((TB_LAB_COUNT - 1))]})..."
        tunnel_users_ensure_list "${BATCH_USER_PREFIXES[@]}" || log_warn "Could not create student tunnel accounts; run '${LAB_CLI_NAME:-./orchestrate.sh} --tunnel-users sync' manually."
    fi

    tb_write_access_cards || log_warn "Could not generate participant access cards."
    lab_overview || log_warn "Could not show the lab overview. Run menu 13 > Environment details to retry."

    print_section "Training Environment Ready"
    ui_card_open "Classroom Access Files" "${TB_LAB_COUNT} labs ready"
    ui_card_kv "Instructor summary" "$(lab_display_path "$TRAINING_INSTRUCTOR_SUMMARY")"
    ui_card_kv "Participant cards" "$(lab_display_path "$TRAINING_CARDS_DIR")"
    ui_card_kv "Participant kits" "$(lab_display_path "$(tb_kits_dir)")"
    ui_card_close
    log_success "Complete training environment is ready."
}

tb_cli_main() {
    local cards_only=0
    while (( $# > 0 )); do
        case "$1" in
            --cards)
                cards_only=1
                shift
                ;;
            --pro-tokens)
                [[ -n "${2:-}" ]] || { log_warn "--pro-tokens requires a file path."; return 1; }
                TB_PRO_TOKENS_FILE="$(lab_resolve_caller_path "$2")"
                shift 2
                ;;
            --host-address)
                [[ -n "${2:-}" ]] || { log_warn "--host-address requires an IP or hostname."; return 1; }
                TB_HOST_ADDRESS="$2"
                shift 2
                ;;
            -h | --help)
                local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
                cat <<EOF
Usage:
  ${cmd} --cards [--pro-tokens FILE] [--host-address HOST]

Regenerates per-participant access cards (./output/student-cards/),
distribution kits (./output/student-kits/<lab>-kit.zip), and
./output/instructor/instructor-summary.txt from the current lab state.

Options:
  --pro-tokens FILE     Private file (mode 600, one token per line) to embed per student
  --host-address HOST   Lab host IP/FQDN to pre-fill in connect.sh, connect.ps1 & cards
  -h, --help            Show this help message
EOF
                return 0
                ;;
            *)
                log_warn "Unknown argument: $1"
                return 1
                ;;
        esac
    done

    if (( cards_only == 1 )); then
        tb_write_access_cards || return 1
        log_success "Participant access cards & kits written to $(lab_display_path "$TRAINING_CARDS_DIR") and $(lab_display_path "$(tb_kits_dir)")"
    else
        training_bundle_install
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" && -z "${LAB_ORCHESTRATOR_SOURCED:-}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    cd "$SCRIPT_DIR" || exit 1
    # shellcheck source=../orchestrate.sh
    source "${SCRIPT_DIR}/orchestrate.sh"
    tb_cli_main "$@"
fi
