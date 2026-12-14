#!/bin/bash

# ==============================================================================
# CANONICAL LAB ORCHESTRATOR RUNNER (OpenTofu + Ansible)
# Phase 2: Multi-Environment, SSH Injection, Interactive Deletion
# ==============================================================================

set -euo pipefail

CYAN='\033[0;36m'
LAB_ORCHESTRATOR_SOURCED=1
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
RED='\033[0;31m'
BOLD='\033[1m'
BOLD_CYAN='\033[1;36m'
BOLD_GREEN='\033[1;32m'
DIM='\033[2m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export LAB_CLI_NAME="${LAB_CLI_NAME:-./orchestrate.sh}"
export LAB_CALLER_PWD="${LAB_CALLER_PWD:-$PWD}"
LAB_OUTPUT_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR}/output}"
SSH_KEY_PATH="$HOME/.ssh/id_rsa_lab"
LXD_NETWORK_NAME=""
LXD_STORAGE_POOL=""
MICROCLOUD_NODE_CPU="2"
MICROCLOUD_NODE_MEMORY_MB="4096"
MICROCLOUD_ROOT_DISK_GIB="40"
MICROCLOUD_CEPH_DISK_GIB="50"
MICROCLOUD_LOCAL_DISK_GIB="20"
MICROCLOUD_NODE_COUNT="3"
MICROCLOUD_MAX_NODES="10"
MICROCLOUD_VERIFY_START_NODE="1"
MICROCLOUD_NETWORK_MODE="standard-2nic"
MICROCLOUD_OVN_UNDERLAY_CIDR=""
MICROCLOUD_CEPH_GENERAL_CIDR=""
# Each lab gets its own /24 from this pool for the OVN uplink. The host-side
# bridge owns the .1 gateway and NATs traffic, acting as the upstream router.
MICROCLOUD_UPLINK_POOL_PREFIX="172.30"
MICROCLOUD_UPLINK_POOL_CIDR="172.30.0.0/16"
MICROCLOUD_UPLINK_DNS="8.8.8.8"
MICROCLOUD_UPLINK_CIDR=""
MICROCLOUD_OVN_UNDERLAY_NETWORK_NAME=""
MICROCLOUD_CEPH_NETWORK_NAME=""
DEPLOYMENT_MODE="full"
K8S_CONTROL_PLANE_CPU="2"
K8S_CONTROL_PLANE_MEMORY_GIB="4"
K8S_WORKER_CPU="2"
K8S_WORKER_MEMORY_GIB="4"
DEPLOYMENT_SCOPE="single"
BATCH_LAB_COUNT="1"
BATCH_CPU_OVERCOMMIT_LIMIT="4"
BATCH_CPU_HARD_LIMIT="10"
BATCH_RAM_OVERHEAD_PERCENT="15"
BATCH_RAM_HARD_PERCENT="150"
HOST_MIN_FREE_DISK_GIB="10"
BATCH_MAX_LABS="50"
BATCH_USER_PREFIXES=()
BATCH_WORKSPACE_NAMES=()
BATCH_INVENTORY_FILES=()
BATCH_OVN_UNDERLAY_CIDRS=()
BATCH_CEPH_GENERAL_CIDRS=()

log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

# Prompts to continue when soft lab/demo resource budgets are exceeded.
# Defaults to 'n' on Enter or EOF so non-interactive runs stay safe unless 'y' is fed.
confirm_resource_overcommit() {
    local prompt="${1:-Continue anyway with resource overcommit?}" reply=""
    [[ "${SKIP_RESOURCE_PROMPT:-0}" == "1" ]] && return 0
    read -r -p "${prompt} [y/N]: " reply || reply=""
    reply="${reply//[[:space:]]/}"
    [[ "${reply,,}" == "y" || "${reply,,}" == "yes" ]]
}

# Shared pre-launch check for instructor/training service VMs (menus 9-12).
# Enforces hard physical floors (single VM > physical RAM, or free disk < 10 GiB)
# and warns + prompts when MemAvailable or free storage is tight.
check_service_resources() {
    local label="$1" vm_ram_gib="$2" vm_disk_gib="$3"
    local host_ram_mib="0" host_ram_gib="0" avail_kib="0" avail_gib="0" free_disk_gib=""
    local overcommit=0

    host_ram_mib="$(get_host_memory_mib 2>/dev/null || echo 0)"
    if [[ "$host_ram_mib" =~ ^[1-9][0-9]*$ ]]; then
        host_ram_gib=$(( (host_ram_mib + 1023) / 1024 ))
        if (( vm_ram_gib * 1024 > host_ram_mib )); then
            log_warn "${label} VM limit (${vm_ram_gib} GiB) exceeds total physical host memory (${host_ram_gib} GiB)."
            return 1
        fi
    fi

    avail_kib="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [[ "$avail_kib" =~ ^[0-9]+$ ]] && (( avail_kib > 0 )); then
        avail_gib=$(( avail_kib / 1024 / 1024 ))
        if (( avail_kib < (vm_ram_gib + 1) * 1024 * 1024 )); then
            log_warn "Only ${avail_gib} GiB of host memory is currently available; ${label} sets a ${vm_ram_gib} GiB VM limit."
            overcommit=1
        fi
    fi

    if [[ -n "${LXD_STORAGE_POOL:-}" ]]; then
        free_disk_gib="$(get_storage_available_gib 2>/dev/null || true)"
        if [[ "$free_disk_gib" =~ ^[0-9]+$ ]] && (( free_disk_gib > 0 )); then
            if (( free_disk_gib < HOST_MIN_FREE_DISK_GIB )); then
                log_warn "Storage pool '${LXD_STORAGE_POOL}' has only ${free_disk_gib} GiB free (minimum ${HOST_MIN_FREE_DISK_GIB} GiB required)."
                return 1
            fi
            if (( free_disk_gib < vm_disk_gib )); then
                log_warn "Storage pool '${LXD_STORAGE_POOL}' has ${free_disk_gib} GiB free (${label} logical disk is ${vm_disk_gib} GiB; relies on thin/sparse allocation)."
                overcommit=1
            fi
        fi
    fi

    if (( overcommit )); then
        confirm_resource_overcommit "Continue anyway?" || return 1
    fi
}

# Product versions come from versions.env; a variable already exported in the shell wins over the
# file. Every value is exported for the host scripts. VERSION_EXTRA_VARS hands them to Ansible as
# lowercase variables and version_env_args hands a product's keys to its setup script in the VM.
VERSION_KEYS=()
VERSION_EXTRA_VARS=()

load_versions() {
    local file="$1" line key value override lineno=0
    local line_pattern='^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._/:@,+~-]+)$'
    local value_pattern='^[A-Za-z0-9._/:@,+~-]+$'
    local seen=" "

    VERSION_KEYS=()
    VERSION_EXTRA_VARS=()
    if [[ ! -r "$file" ]]; then
        log_warn "Cannot read ${file}." >&2
        return 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        if [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]]; then
            continue
        fi
        if [[ ! "$line" =~ $line_pattern ]]; then
            log_warn "${file}:${lineno}: expected KEY=value (uppercase key; the value has no spaces or quotes)." >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        if [[ "$seen" == *" ${key} "* ]]; then
            log_warn "${file}:${lineno}: ${key} is defined twice." >&2
            return 1
        fi
        seen+="${key} "
        override="$(printenv "$key" || true)"
        if [[ -n "$override" ]]; then
            if [[ ! "$override" =~ $value_pattern ]]; then
                log_warn "The exported ${key} has an unsupported value: letters, digits and . _ / : @ , + ~ - only." >&2
                return 1
            fi
            value="$override"
        fi
        export "${key}=${value}"
        VERSION_KEYS+=("$key")
        VERSION_EXTRA_VARS+=(-e "${key,,}=${value}")
    done < "$file"
}

# version_env_args ARRAY PREFIX fills ARRAY with an "--env KEY=value" pair for every versions.env
# key that starts with PREFIX, so a setup script only receives the keys of its own product.
version_env_args() {
    local -n out="$1"
    local prefix="$2" key
    out=()
    for key in "${VERSION_KEYS[@]}"; do
        if [[ "$key" == "$prefix"* ]]; then
            out+=(--env "${key}=$(printenv "$key")")
        fi
    done
}

load_versions "${SCRIPT_DIR}/versions.env" || exit 1
export TF_VAR_ubuntu_image="${UBUNTU_IMAGE:?UBUNTU_IMAGE is missing from versions.env}"

ui_tty() {
    [[ -z "${NO_COLOR:-}" ]] && [[ -t 1 || "${LAB_FORCE_COLOR:-0}" == "1" ]]
}

ui_repeat_char() {
    local ch="$1" count="$2" spaces=""
    (( count > 0 )) || return 0
    printf -v spaces '%*s' "$count" ''
    printf '%s' "${spaces// /$ch}"
}

# Prints STATE padded to WIDTH (or unpadded when WIDTH=0), colored on TTY and literal when redirected.
ui_format_state() {
    local text="$1" width="${2:-0}" color="" padded=""
    if (( width > 0 )); then
        printf -v padded "%-${width}s" "$text"
    else
        padded="$text"
    fi
    if ! ui_tty; then
        printf '%s' "$padded"
        return 0
    fi
    case "$text" in
        SUCCESS* | ONLINE* | HEALTHY* | RUNNING* | Running* | Ready* | active* | *"/1 up" | *"/2 up" | *"/3 up" | *"/4 up" | *"/5 up" | *"/6 up" | *"/7 up" | *"/8 up" | *"/9 up" | *"/10 up" | *" up" | *" attach" | attached | *" Running")
            if [[ "$text" == "0/"* ]]; then
                color="$YELLOW"
            else
                color="$BOLD_GREEN"
            fi
            ;;
        "NOT STARTED"* | STOPPED* | Stopped* | PARTIAL* | DEGRADED* | *" part" | *" off" | stopped | *"Stopped"* | *"incomplete"* | *"not finished"* | *"awaiting"*)
            color="$YELLOW"
            ;;
        FAILED* | FAIL* | ERROR* | OFFLINE* | NotReady* | missing)
            color="$RED"
            ;;
        "-" | *"none" | "no VMs" | *" detach" | detached)
            color="$DIM"
            ;;
    esac
    if [[ -n "$color" ]]; then
        printf '%b%s%b' "$color" "$padded" "$NC"
    else
        printf '%s' "$padded"
    fi
}

ui_card_open() {
    local title="$1" badge="${2:-}" badge_color="$CYAN"
    if ! ui_tty; then
        if [[ -n "$badge" ]]; then
            printf '\n  ┌─ %s  [%s]\n' "$title" "$badge"
        else
            printf '\n  ┌─ %s\n' "$title"
        fi
        return 0
    fi
    case "$badge" in
        *"0/"* | *"Stopped"* | *"STOPPED"* | *"PARTIAL"* | *"incomplete"* | *"no VMs"* | *"missing"*)
            badge_color="$YELLOW"
            ;;
        *"RUNNING"* | *"Running"* | *"ready"* | *"ONLINE"* | *"HEALTHY"*)
            badge_color="$BOLD_GREEN"
            ;;
    esac
    if [[ -n "$badge" ]]; then
        printf '\n  %b┌─%b %b%s%b  %b[%b%b%s%b%b]%b\n' \
            "$CYAN" "$NC" "$BOLD" "$title" "$NC" \
            "$DIM" "$NC" "$badge_color" "$badge" "$NC" "$DIM" "$NC"
    else
        printf '\n  %b┌─%b %b%s%b\n' "$CYAN" "$NC" "$BOLD" "$title" "$NC"
    fi
}

ui_card_sub() {
    local heading="$1"
    if ui_tty; then
        printf '  %b│%b  %b▸ %s%b\n' "$CYAN" "$NC" "$BOLD_CYAN" "$heading" "$NC"
    else
        printf '  │  ▸ %s\n' "$heading"
    fi
}

ui_card_blank() {
    if ui_tty; then
        printf '  %b│%b\n' "$CYAN" "$NC"
    else
        printf '  │\n'
    fi
}

ui_card_line() {
    local text="$1"
    if ui_tty; then
        printf '  %b│%b  %s\n' "$CYAN" "$NC" "$text"
    else
        printf '  │  %s\n' "$text"
    fi
}

# Card-level key-value row (values literal via %s; never interprets escape sequences in passwords).
ui_card_kv() {
    local key="$1" value="$2"
    if ! ui_tty; then
        printf '  │  %-18s %s\n' "$key" "$value"
        return 0
    fi
    printf '  %b│%b  %-18s ' "$CYAN" "$NC" "$key"
    if [[ "$key" == "VM state" || "$key" == "State" || "$key" == "Setup" || "$key" == "Cluster health" ]]; then
        ui_format_state "$value" 0
        printf '\n'
    elif [[ "$value" == http://* || "$value" == https://* ]]; then
        printf '%b%s%b\n' "$CYAN" "$value" "$NC"
    else
        printf '%s\n' "$value"
    fi
}

# Indented key-value row under a `▸` card subheading; aligns value column with ui_card_kv (col 25).
ui_card_sub_kv() {
    local key="$1" value="$2"
    if ! ui_tty; then
        printf '  │    %-16s %s\n' "$key" "$value"
        return 0
    fi
    printf '  %b│%b    %-16s %s\n' "$CYAN" "$NC" "$key" "$value"
}

ui_card_close() {
    local bar
    bar="$(ui_repeat_char '─' 73)"
    if ui_tty; then
        printf '  %b└%s%b\n' "$CYAN" "$bar" "$NC"
    else
        printf '  └%s\n' "$bar"
    fi
}

print_divider() {
    local bar
    bar="$(ui_repeat_char '─' 76)"
    if ui_tty; then
        printf '%b%s%b\n' "$DIM" "$bar" "$NC"
    else
        printf '%s\n' "$bar"
    fi
}

print_section() {
    local title="$1" pad_len=0 bar=""
    pad_len=$(( 76 - 4 - ${#title} ))
    (( pad_len < 2 )) && pad_len=2
    bar="$(ui_repeat_char '═' "$pad_len")"
    if ui_tty; then
        printf '\n%b══ %s %s%b\n' "$BOLD_CYAN" "$title" "$bar" "$NC"
    else
        printf '\n══ %s %s\n' "$title" "$bar"
    fi
}

print_kv() {
    local key="$1"
    local value="$2"
    printf '  %-30s %b\n' "$key" "$value"
}

lab_resolve_caller_path() {
    local p="$1"
    if [[ -z "$p" || "$p" == /* ]]; then
        printf '%s' "$p"
    elif [[ "$p" == "~" ]]; then
        printf '%s' "$HOME"
    elif [[ "$p" == "~/"* ]]; then
        printf '%s/%s' "$HOME" "${p#\~/}"
    else
        printf '%s/%s' "${LAB_CALLER_PWD:-$PWD}" "$p"
    fi
}

lab_display_path() {
    local p="$1" caller_pwd="${LAB_CALLER_PWD:-$SCRIPT_DIR}"
    if [[ "$caller_pwd" == "${SCRIPT_DIR:-}" && -n "${SCRIPT_DIR:-}" && "$p" == "${SCRIPT_DIR}/"* ]]; then
        printf './%s' "${p#"${SCRIPT_DIR}/"}"
    else
        printf '%s' "${p/#"$HOME"/\~}"
    fi
}

lab_ip_is_rfc1918() {
    local ip="${1:-}"
    if [[ "$ip" =~ ^10\. ]] || [[ "$ip" =~ ^192\.168\. ]] || [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]]; then
        return 0
    fi
    return 1
}

lab_is_remote_session() {
    [[ "${LAB_REMOTE_ACTIVE:-0}" == "1" || -n "${SSH_CONNECTION:-}" || -n "${TB_HOST_ADDRESS:-}" ]]
}

# Collects unique private LXD/service CIDRs active on this host (management bridge, 172.30.0.0/16, 172.31.0.0/16).
lab_collect_host_tunnel_cidrs() {
    local -a cidrs=() nets=()
    local extra="" br="" addr="" cidr="" item=""

    append_cidr() {
        local c="${1:-}" existing=""
        [[ -n "$c" && "$c" != "none" ]] || return 0
        if [[ "$c" == 172.30.* && "$c" != "172.30.0.0/16" ]]; then
            c="172.30.0.0/16"
        elif [[ "$c" == 172.31.* && "$c" != "172.31.0.0/16" ]]; then
            c="172.31.0.0/16"
        fi
        for existing in "${cidrs[@]}"; do
            [[ "$existing" == "$c" ]] && return 0
        done
        cidrs+=("$c")
    }

    if command -v lxc >/dev/null 2>&1; then
        for br in "${LXD_NETWORK_NAME:-}" "lxdbr0" "labbr0"; do
            [[ -n "$br" ]] || continue
            addr="$(lxc network get "$br" ipv4.address 2>/dev/null || true)"
            if [[ "$addr" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+/24$ ]]; then
                append_cidr "${BASH_REMATCH[1]}.0/24"
                break
            elif [[ "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] && command -v python3 >/dev/null 2>&1; then
                cidr="$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$addr" 2>/dev/null || true)"
                [[ -n "$cidr" ]] && { append_cidr "$cidr"; break; }
            fi
        done

        mapfile -t nets < <(lxc network list --format csv 2>/dev/null | awk -F',' 'NF>0 {print $1}' || true)
        for item in "${nets[@]}"; do
            case "$item" in
                *-uplink) append_cidr "172.30.0.0/16" ;;
                lab-cmbr0 | lab-cosbr0 | lab-maasbr0) append_cidr "172.31.0.0/16" ;;
            esac
        done
    fi

    for extra in "$@"; do
        append_cidr "$extra"
    done

    printf '%s' "${cidrs[*]}"
}

# Prints a ready-to-run laptop tunnel card and saves ./output/instructor/tunnel-access.txt
# whenever running over --remote or an SSH session.
print_remote_tunnel_hint() {
    lab_is_remote_session || return 0

    local cidrs="" target="" port="" key_hint="" jump="" jump_key_hint="" cli_cmd=""
    local ssh_flags="" sshuttle_ssh_cmd="" quick_flags="" quick_line="" sshuttle_line="" socks_line=""
    cidrs="$(lab_collect_host_tunnel_cidrs "$@")"
    [[ -n "$cidrs" ]] || cidrs="<mgmt-subnet> 172.30.0.0/16 172.31.0.0/16"

    if [[ "${LAB_REMOTE_ACTIVE:-0}" == "1" && -n "${LAB_REMOTE_SSH_TARGET:-}" ]]; then
        target="$LAB_REMOTE_SSH_TARGET"
        port="${LAB_REMOTE_SSH_PORT:-}"
        key_hint="${LAB_REMOTE_SSH_KEY_HINT:-}"
        jump="${LAB_REMOTE_JUMP:-}"
        jump_key_hint="${LAB_REMOTE_JUMP_KEY_HINT:-}"
        cli_cmd="${LAB_REMOTE_CLI_CMD:-lab-automation}"
    else
        local ruser="${TB_HOST_USER:-${USER:-$(id -un)}}"
        local rhost="${TB_HOST_ADDRESS:-}"
        if [[ -z "$rhost" && -n "${SSH_CONNECTION:-}" ]]; then
            local c_ip="" s_ip="" s_port=""
            read -r c_ip _ s_ip s_port _ <<< "$SSH_CONNECTION"
            if [[ -n "$s_ip" ]] && lab_ip_is_rfc1918 "$s_ip" && [[ -n "$c_ip" ]] && ! lab_ip_is_rfc1918 "$c_ip"; then
                rhost="<SERVER_PUBLIC_IP>"
            else
                rhost="${s_ip:-<SERVER_IP>}"
            fi
            [[ -n "$s_port" && "$s_port" != "22" ]] && port="$s_port"
        fi
        [[ -n "$rhost" ]] || rhost="<SERVER_IP>"
        target="${ruser}@${rhost}"
        cli_cmd="lab-automation"
    fi

    if [[ -n "$port" ]]; then
        ssh_flags+=" -p ${port}"
        quick_flags+=" -p ${port}"
    fi
    if [[ -n "$key_hint" ]]; then
        ssh_flags+=" -i ${key_hint}"
        quick_flags+=" -i ${key_hint}"
    fi
    if [[ -n "$jump" ]]; then
        quick_flags+=" -J ${jump}"
        if [[ -n "$jump_key_hint" ]]; then
            quick_flags+=" --jump-key ${jump_key_hint}"
            local j_host="$jump" j_port_flag=""
            if [[ "$jump" =~ ^(.+):([0-9]+)$ && "$jump" != *"]"* ]]; then
                j_host="${BASH_REMATCH[1]}"
                j_port_flag=" -p ${BASH_REMATCH[2]}"
            fi
            ssh_flags+=" -o ProxyCommand='ssh${j_port_flag} -i ${jump_key_hint} -o IdentitiesOnly=yes -W %h:%p ${j_host}'"
        else
            ssh_flags+=" -J ${jump}"
        fi
    fi
    ssh_flags="${ssh_flags# }"

    if [[ -n "$ssh_flags" ]]; then
        sshuttle_ssh_cmd="--ssh-cmd \"ssh ${ssh_flags}\" "
    fi

    quick_line="${cli_cmd} --remote ${target}${quick_flags} --tunnel"
    sshuttle_line="sshuttle ${sshuttle_ssh_cmd}-r ${target} ${cidrs}"
    socks_line="ssh -N -D 127.0.0.1:1080${ssh_flags:+ ${ssh_flags}} ${target}"

    local tunnel_ref_dir="${LAB_OVERVIEW_DIR:-${LAB_OUTPUT_DIR}/instructor}"
    local tunnel_ref_file="${tunnel_ref_dir}/tunnel-access.txt"
    (
        umask 077
        mkdir -p "$tunnel_ref_dir"
        chmod 700 "$tunnel_ref_dir" 2>/dev/null || true
        {
            echo "Remote Browser & SSH Tunnel Reference"
            echo "====================================="
            echo "Target host:     ${target}"
            [[ -n "$jump" ]] && echo "Bastion (jump):  ${jump}${jump_key_hint:+ (key: ${jump_key_hint})}"
            echo "Routed subnets:  ${cidrs}"
            echo ""
            echo "1) One-command automatic tunnel (discovers live subnets & Web UIs):"
            echo "   ${quick_line}"
            echo ""
            echo "2) Linux / macOS transparent subnet route (sshuttle):"
            echo "   ${sshuttle_line}"
            echo ""
            echo "3) Windows / Any OS SOCKS5 browser proxy (127.0.0.1:1080):"
            echo "   ${socks_line}"
        } > "$tunnel_ref_file"
        chmod 600 "$tunnel_ref_file"
    ) 2>/dev/null || true

    echo ""
    ui_card_open "Remote Browser & SSH Access" "run on your laptop"
    if [[ "${LAB_REMOTE_ACTIVE:-0}" == "1" ]]; then
        ui_card_kv "One-line tunnel" "$quick_line"
    fi
    ui_card_kv "Linux / macOS" "$sshuttle_line"
    ui_card_kv "SOCKS5 (:1080)" "$socks_line"
    [[ -f "$tunnel_ref_file" ]] && ui_card_kv "Saved reference" "$(lab_display_path "$tunnel_ref_file")"
    ui_card_close
}

round_down_even() {
    local value="$1"
    local minimum="${2:-2}"

    if (( value < minimum )); then
        echo "$minimum"
        return
    fi

    if (( value % 2 != 0 )); then
        value=$(( value - 1 ))
    fi

    echo "$value"
}

pick_floor_tier() {
    local limit="$1"
    shift
    local first_tier="$1"
    local selected="$first_tier"
    local tier=""

    for tier in "$@"; do
        if (( tier <= limit )); then
            selected="$tier"
        else
            break
        fi
    done

    echo "$selected"
}

pick_next_tier() {
    local current="$1"
    local limit="$2"
    shift 2
    local tier=""

    for tier in "$@"; do
        if (( tier > current && tier <= limit )); then
            echo "$tier"
            return
        fi
    done

    echo "$current"
}

pick_previous_tier() {
    local current="$1"
    shift
    local previous="$1"
    local tier=""

    for tier in "$@"; do
        if (( tier >= current )); then
            break
        fi
        previous="$tier"
    done

    echo "$previous"
}

print_sizing_table_header() {
    printf '  %-18s %-6s %-8s %-8s %-8s %s\n' "Profile" "vCPU" "RAM" "Root" "Ceph" "Notes"
    printf '  %-18s %-6s %-8s %-8s %-8s %s\n' "------------------" "------" "--------" "--------" "--------" "----------------"
}

print_sizing_table_row() {
    local profile="$1"
    local cpu="$2"
    local memory="$3"
    local root="$4"
    local ceph="$5"
    local notes="$6"
    local color="${7:-}"

    if [[ -n "$color" ]]; then
        printf '%b  %-18s %-6s %-8s %-8s %-8s %s%b\n' "$color" "$profile" "$cpu" "$memory" "$root" "$ceph" "$notes" "$NC"
        return
    fi

    printf '  %-18s %-6s %-8s %-8s %-8s %s\n' "$profile" "$cpu" "$memory" "$root" "$ceph" "$notes"
}

get_balanced_cpu_budget() {
    local available_cpu="$1"
    local minimum_cpu="$2"
    # Balanced leaves room below the internal ceiling for the performance profile.
    local budget=$((available_cpu * 3 / 4))

    if (( budget < minimum_cpu )); then
        budget="$minimum_cpu"
    fi
    echo "$budget"
}

fit_k8s_profile_to_host() {
    local cp_cpu="$1"
    local cp_ram_gb="$2"
    local worker_cpu="$3"
    local worker_ram_gb="$4"
    local cp_count="$5"
    local worker_count="$6"
    local usable_cpu="$7"
    local usable_ram_gb="$8"
    local minimum_cpu="${9:-2}"
    local minimum_ram_gb="${10:-4}"
    local total_cpu="0"
    local total_ram_gb="0"
    local -a cpu_tiers=(2 4 6 8 10 12 16)
    local -a memory_tiers=(4 8 12 16 24 32 48 64 96 128)

    if (( minimum_cpu == 1 )); then
        cpu_tiers=(1 "${cpu_tiers[@]}")
    fi
    if (( minimum_ram_gb == 1 )); then
        memory_tiers=(1 2 3 4 6 8 12 16 24 32 48 64 96 128)
    fi

    while true; do
        total_cpu=$(( (cp_count * cp_cpu) + (worker_count * worker_cpu) ))
        total_ram_gb=$(( (cp_count * cp_ram_gb) + (worker_count * worker_ram_gb) ))

        if (( total_cpu <= usable_cpu && total_ram_gb <= usable_ram_gb )); then
            break
        fi

        if (( worker_count > 0 && worker_cpu > minimum_cpu )); then
            worker_cpu=$(pick_previous_tier "$worker_cpu" "${cpu_tiers[@]}")
            continue
        fi

        if (( cp_cpu > minimum_cpu )); then
            cp_cpu=$(pick_previous_tier "$cp_cpu" "${cpu_tiers[@]}")
            continue
        fi

        if (( worker_count > 0 && worker_ram_gb > minimum_ram_gb )); then
            worker_ram_gb=$(pick_previous_tier "$worker_ram_gb" "${memory_tiers[@]}")
            continue
        fi

        if (( cp_ram_gb > minimum_ram_gb )); then
            cp_ram_gb=$(pick_previous_tier "$cp_ram_gb" "${memory_tiers[@]}")
            continue
        fi

        break
    done

    echo "${cp_cpu} ${cp_ram_gb} ${worker_cpu} ${worker_ram_gb}"
}

print_k8s_sizing_table_header() {
    printf '  %-14s %-22s %-22s %-20s %s\n' "Profile" "Control Plane" "Worker" "Cluster Total" "Notes"
    printf '  %-14s %-22s %-22s %-20s %s\n' "--------------" "----------------------" "----------------------" "--------------------" "----------------"
}

print_k8s_sizing_table_row() {
    local profile="$1"
    local cp_spec="$2"
    local worker_spec="$3"
    local cluster_total="$4"
    local notes="$5"
    local color="${6:-}"

    if [[ -n "$color" ]]; then
        printf '%b  %-14s %-22s %-22s %-20s %s%b\n' "$color" "$profile" "$cp_spec" "$worker_spec" "$cluster_total" "$notes" "$NC"
        return
    fi

    printf '  %-14s %-22s %-22s %-20s %s\n' "$profile" "$cp_spec" "$worker_spec" "$cluster_total" "$notes"
}

configure_k8s_sizing() {
    local cp_count="$1"
    local worker_count="$2"
    local node_count="$(( cp_count + worker_count ))"
    local cpu_total="0"
    local ram_total_mb="0"
    local host_ram_gb="0"
    local reserve_cpu="0"
    local reserve_ram_mb="0"
    local usable_cpu="0"
    local usable_ram_mb="0"
    local usable_ram_gb="0"
    local raw_cpu_per_node="0"
    local raw_ram_per_node_gb="0"
    local host_cpu_per_node="0"
    local host_ram_per_node_gb="0"
    local balancing_mode=""
    local worker_display=""
    local balanced_cp_cpu="2"
    local balanced_cp_ram_gb="4"
    local balanced_worker_cpu="2"
    local balanced_worker_ram_gb="4"
    local conservative_cp_cpu="2"
    local conservative_cp_ram_gb="4"
    local conservative_worker_cpu="2"
    local conservative_worker_ram_gb="4"
    local performance_cp_cpu="2"
    local performance_cp_ram_gb="4"
    local performance_worker_cpu="2"
    local performance_worker_ram_gb="4"
    local profile_cp_cpu="2"
    local profile_cp_ram_gb="4"
    local profile_worker_cpu="2"
    local profile_worker_ram_gb="4"
    local total_cpu_selected="0"
    local total_ram_selected_gb="0"
    local sizing_budget=""
    local balanced_cpu_budget="0"
    local minimum_cpu="2"
    local minimum_ram_gb="4"
    local -a cpu_tiers=(2 4 6 8 10 12 16)
    local -a memory_tiers=(4 8 12 16 24 32 48 64 96 128)

    if (( node_count < 1 )); then
        echo "Invalid topology. At least one Kubernetes node is required."
        exit 1
    fi

    cpu_total=$(get_host_cpu_count)
    ram_total_mb=$(get_host_memory_mib)
    host_ram_gb=$(( (ram_total_mb + 1023) / 1024 ))

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        if sizing_budget=$(get_batch_sizing_budget); then
            read -r usable_cpu usable_ram_mb <<< "$sizing_budget"
        else
            log_warn "Soft CPU/RAM budget is already full; offering minimum workable Kubernetes sizing (2 vCPU / 4 GiB per node; overcommit requires confirmation)."
            usable_cpu=0
            usable_ram_mb=0
        fi
        minimum_cpu=2
        minimum_ram_gb=4
        cpu_tiers=(2 4 6 8 10 12)
        memory_tiers=(4 6 8 12 16 24 32 48 64 96 128)
        balanced_cpu_budget=$(get_balanced_cpu_budget "$usable_cpu" "$node_count")
        (( balanced_cpu_budget < node_count * 2 )) && balanced_cpu_budget=$((node_count * 2))
    else
        reserve_cpu=$(( cpu_total / 5 ))
        if (( reserve_cpu < 2 )); then reserve_cpu=2; fi
        usable_cpu=$(( cpu_total - reserve_cpu ))
        if (( usable_cpu < node_count * 2 )); then usable_cpu=$(( node_count * 2 )); fi

        reserve_ram_mb=$(( ram_total_mb / 5 ))
        if (( reserve_ram_mb < 4096 )); then reserve_ram_mb=4096; fi
        usable_ram_mb=$(( ram_total_mb - reserve_ram_mb ))
        if (( usable_ram_mb < node_count * 4096 )); then usable_ram_mb=$(( node_count * 4096 )); fi
        balanced_cpu_budget="$usable_cpu"
    fi
    usable_ram_gb=$(( usable_ram_mb / 1024 ))
    local sizing_ram_gb="$usable_ram_gb"
    (( sizing_ram_gb < node_count * 4 )) && sizing_ram_gb=$((node_count * 4))

    raw_cpu_per_node=$(( balanced_cpu_budget / node_count ))
    raw_ram_per_node_gb=$(( sizing_ram_gb / node_count ))
    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        host_cpu_per_node=$(( usable_cpu / node_count ))
        (( host_cpu_per_node < 2 )) && host_cpu_per_node=2
        host_ram_per_node_gb=$(( sizing_ram_gb / node_count ))
    else
        host_cpu_per_node=$(( cpu_total / node_count ))
        host_ram_per_node_gb=$(( host_ram_gb / node_count ))
    fi

    balanced_cp_cpu=$(pick_floor_tier "$(round_down_even $(( (raw_cpu_per_node * 125) / 100 )) 2)" "${cpu_tiers[@]}")
    (( balanced_cp_cpu > 8 )) && balanced_cp_cpu=8
    balanced_worker_cpu=$(pick_floor_tier "$(round_down_even $(( (raw_cpu_per_node * 90) / 100 )) 2)" "${cpu_tiers[@]}")
    (( balanced_worker_cpu > 8 )) && balanced_worker_cpu=8

    balanced_cp_ram_gb=$(pick_floor_tier $(( (raw_ram_per_node_gb * 135) / 100 )) "${memory_tiers[@]}")
    balanced_worker_ram_gb=$(pick_floor_tier $(( (raw_ram_per_node_gb * 85) / 100 )) "${memory_tiers[@]}")

    read -r balanced_cp_cpu balanced_cp_ram_gb balanced_worker_cpu balanced_worker_ram_gb < <(
        fit_k8s_profile_to_host \
            "$balanced_cp_cpu" "$balanced_cp_ram_gb" "$balanced_worker_cpu" "$balanced_worker_ram_gb" \
            "$cp_count" "$worker_count" "$balanced_cpu_budget" "$sizing_ram_gb" "$minimum_cpu" "$minimum_ram_gb"
    )

    conservative_cp_cpu=$(pick_previous_tier "$balanced_cp_cpu" "${cpu_tiers[@]}")
    (( conservative_cp_cpu > 4 )) && conservative_cp_cpu=4
    conservative_worker_cpu=$(pick_previous_tier "$balanced_worker_cpu" "${cpu_tiers[@]}")
    (( conservative_worker_cpu > 4 )) && conservative_worker_cpu=4
    conservative_cp_ram_gb=$(pick_previous_tier "$balanced_cp_ram_gb" "${memory_tiers[@]}")
    conservative_worker_ram_gb=$(pick_previous_tier "$balanced_worker_ram_gb" "${memory_tiers[@]}")

    performance_cp_cpu=$(pick_next_tier "$balanced_cp_cpu" "$(round_down_even "$host_cpu_per_node" "$balanced_cp_cpu")" "${cpu_tiers[@]}")
    (( performance_cp_cpu > 12 )) && performance_cp_cpu=12
    performance_worker_cpu=$(pick_next_tier "$balanced_worker_cpu" "$(round_down_even "$host_cpu_per_node" "$balanced_worker_cpu")" "${cpu_tiers[@]}")
    (( performance_worker_cpu > 12 )) && performance_worker_cpu=12
    performance_cp_ram_gb=$(pick_next_tier "$balanced_cp_ram_gb" "$(pick_floor_tier "$host_ram_per_node_gb" "${memory_tiers[@]}")" "${memory_tiers[@]}")
    performance_worker_ram_gb=$(pick_next_tier "$balanced_worker_ram_gb" "$(pick_floor_tier "$host_ram_per_node_gb" "${memory_tiers[@]}")" "${memory_tiers[@]}")

    # Performance must never be weaker than balanced.
    if ((
        (cp_count * performance_cp_cpu) + (worker_count * performance_worker_cpu) > usable_cpu ||
        (cp_count * performance_cp_ram_gb) + (worker_count * performance_worker_ram_gb) > usable_ram_gb
    )); then
        performance_cp_cpu="$balanced_cp_cpu"
        performance_cp_ram_gb="$balanced_cp_ram_gb"
        performance_worker_cpu="$balanced_worker_cpu"
        performance_worker_ram_gb="$balanced_worker_ram_gb"
    fi

    print_section "K8s Sizing Advisor"
    print_kv "Topology" "${cp_count} control-plane, ${worker_count} worker"
    print_kv "Host CPU cores" "${cpu_total}"
    print_kv "Host RAM" "${host_ram_gb} GB"
    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        print_kv "Identical labs" "$BATCH_LAB_COUNT"
        print_kv "K8s CPU budget per lab" "${usable_cpu} vCPU"
        print_kv "K8s RAM budget per lab" "${usable_ram_gb} GiB"
        if [[ "$scenario" == "k8s-juju" ]]; then
            print_kv "Juju controller per lab" "2 vCPU / 4 GiB already reserved"
        fi
    fi
    echo ""
    print_k8s_sizing_table_header

    if (( worker_count > 0 )); then
        worker_display="${balanced_worker_cpu} vCPU / ${balanced_worker_ram_gb} GB"
    else
        worker_display="n/a (0 workers)"
    fi
    print_k8s_sizing_table_row "balanced" "${balanced_cp_cpu} vCPU / ${balanced_cp_ram_gb} GB" "$worker_display" "cpu=$((cp_count * balanced_cp_cpu + worker_count * balanced_worker_cpu)), ram=$((cp_count * balanced_cp_ram_gb + worker_count * balanced_worker_ram_gb))GB" "default" "$GREEN"

    if (( worker_count > 0 )); then
        worker_display="${conservative_worker_cpu} vCPU / ${conservative_worker_ram_gb} GB"
    else
        worker_display="n/a (0 workers)"
    fi
    print_k8s_sizing_table_row "conservative" "${conservative_cp_cpu} vCPU / ${conservative_cp_ram_gb} GB" "$worker_display" "cpu=$((cp_count * conservative_cp_cpu + worker_count * conservative_worker_cpu)), ram=$((cp_count * conservative_cp_ram_gb + worker_count * conservative_worker_ram_gb))GB" "lower footprint" "$YELLOW"

    if (( worker_count > 0 )); then
        worker_display="${performance_worker_cpu} vCPU / ${performance_worker_ram_gb} GB"
    else
        worker_display="n/a (0 workers)"
    fi
    print_k8s_sizing_table_row "performance" "${performance_cp_cpu} vCPU / ${performance_cp_ram_gb} GB" "$worker_display" "cpu=$((cp_count * performance_cp_cpu + worker_count * performance_worker_cpu)), ram=$((cp_count * performance_cp_ram_gb + worker_count * performance_worker_ram_gb))GB" "more headroom" "$BLUE"
    print_k8s_sizing_table_row "custom" "-" "-" "-" "manual sizing" "$CYAN"

    echo ""
    read -p "K8s sizing profile [conservative/balanced/performance/custom, default: balanced]: " balancing_mode
    balancing_mode="${balancing_mode:-balanced}"

    case "$balancing_mode" in
        balanced)
            profile_cp_cpu="$balanced_cp_cpu"
            profile_cp_ram_gb="$balanced_cp_ram_gb"
            profile_worker_cpu="$balanced_worker_cpu"
            profile_worker_ram_gb="$balanced_worker_ram_gb"
            ;;
        conservative)
            profile_cp_cpu="$conservative_cp_cpu"
            profile_cp_ram_gb="$conservative_cp_ram_gb"
            profile_worker_cpu="$conservative_worker_cpu"
            profile_worker_ram_gb="$conservative_worker_ram_gb"
            ;;
        performance)
            profile_cp_cpu="$performance_cp_cpu"
            profile_cp_ram_gb="$performance_cp_ram_gb"
            profile_worker_cpu="$performance_worker_cpu"
            profile_worker_ram_gb="$performance_worker_ram_gb"
            ;;
        custom)
            print_section "Custom K8s Sizing"
            print_kv "Input units" "memory is entered in GB"

            echo ""
            read -p "Control-plane vCPU per node [default: ${balanced_cp_cpu}]: " profile_cp_cpu_input
            profile_cp_cpu="${profile_cp_cpu_input:-$balanced_cp_cpu}"

            echo ""
            read -p "Control-plane memory in GB per node [default: ${balanced_cp_ram_gb}]: " profile_cp_ram_input
            profile_cp_ram_gb="${profile_cp_ram_input:-$balanced_cp_ram_gb}"

            if (( worker_count > 0 )); then
                echo ""
                read -p "Worker vCPU per node [default: ${balanced_worker_cpu}]: " profile_worker_cpu_input
                profile_worker_cpu="${profile_worker_cpu_input:-$balanced_worker_cpu}"

                echo ""
                read -p "Worker memory in GB per node [default: ${balanced_worker_ram_gb}]: " profile_worker_ram_input
                profile_worker_ram_gb="${profile_worker_ram_input:-$balanced_worker_ram_gb}"
            else
                profile_worker_cpu="2"
                profile_worker_ram_gb="4"
            fi
            ;;
        *)
            echo "Invalid sizing profile. Allowed values: conservative, balanced, performance, custom."
            exit 1
            ;;
    esac

    for val in "$profile_cp_cpu" "$profile_cp_ram_gb" "$profile_worker_cpu" "$profile_worker_ram_gb"; do
        if ! [[ "$val" =~ ^[0-9]+$ ]]; then
            echo "Invalid K8s sizing input. All values must be positive integers."
            exit 1
        fi
    done

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        profile_cp_cpu=$(normalize_decimal "$profile_cp_cpu")
        profile_cp_ram_gb=$(normalize_decimal "$profile_cp_ram_gb")
        profile_worker_cpu=$(normalize_decimal "$profile_worker_cpu")
        profile_worker_ram_gb=$(normalize_decimal "$profile_worker_ram_gb")
    fi

    if (( profile_cp_cpu < 2 || profile_cp_ram_gb < 4 )); then
        echo "Invalid control-plane sizing bounds. Minimums: cpu>=2, memory>=4GB."
        exit 1
    fi

    if (( worker_count > 0 && (profile_worker_cpu < 2 || profile_worker_ram_gb < 4) )); then
        echo "Invalid worker sizing bounds. Minimums: cpu>=2, memory>=4GB."
        exit 1
    fi

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        total_cpu_selected=$((cp_count * profile_cp_cpu + worker_count * profile_worker_cpu))
        total_ram_selected_gb=$((cp_count * profile_cp_ram_gb + worker_count * profile_worker_ram_gb))
        if (( profile_cp_ram_gb * 1024 > ram_total_mb || profile_worker_ram_gb * 1024 > ram_total_mb )); then
            log_warn "A single Kubernetes node cannot exceed physical host memory (${host_ram_gb} GiB)."
            exit 1
        fi
        if (( total_cpu_selected > usable_cpu || total_ram_selected_gb * 1024 > usable_ram_mb )); then
            log_warn "Selected K8s profile requires ${total_cpu_selected} vCPU/${total_ram_selected_gb} GiB per lab; the remaining node budget is ${usable_cpu} vCPU/${usable_ram_gb} GiB per lab."
            log_warn "Values were not resized. Choose a smaller profile or fewer labs, or confirm overcommit."
            if ! confirm_resource_overcommit "Continue anyway with overcommit?"; then
                exit 1
            fi
        fi
    else
        read -r profile_cp_cpu profile_cp_ram_gb profile_worker_cpu profile_worker_ram_gb < <(
            fit_k8s_profile_to_host \
                "$profile_cp_cpu" "$profile_cp_ram_gb" "$profile_worker_cpu" "$profile_worker_ram_gb" \
                "$cp_count" "$worker_count" "$usable_cpu" "$usable_ram_gb"
        )
    fi

    K8S_CONTROL_PLANE_CPU="$profile_cp_cpu"
    K8S_CONTROL_PLANE_MEMORY_GIB="$profile_cp_ram_gb"
    K8S_WORKER_CPU="$profile_worker_cpu"
    K8S_WORKER_MEMORY_GIB="$profile_worker_ram_gb"

    total_cpu_selected=$(( (cp_count * K8S_CONTROL_PLANE_CPU) + (worker_count * K8S_WORKER_CPU) ))
    total_ram_selected_gb=$(( (cp_count * K8S_CONTROL_PLANE_MEMORY_GIB) + (worker_count * K8S_WORKER_MEMORY_GIB) ))

    print_section "Selected K8s Sizing"
    print_k8s_sizing_table_header
    if (( worker_count > 0 )); then
        worker_display="${K8S_WORKER_CPU} vCPU / ${K8S_WORKER_MEMORY_GIB} GB"
    else
        worker_display="n/a (0 workers)"
    fi
    print_k8s_sizing_table_row "$balancing_mode" "${K8S_CONTROL_PLANE_CPU} vCPU / ${K8S_CONTROL_PLANE_MEMORY_GIB} GB" "$worker_display" "cpu=${total_cpu_selected}, ram=${total_ram_selected_gb}GB" "chosen" "$GREEN"
}

to_gib_int() {
    local raw="$1"
    local number=""
    local unit=""

    number=$(echo "$raw" | grep -Eo '[0-9]+([.][0-9]+)?' | head -n 1)
    unit=$(echo "$raw" | grep -Eo '[A-Za-z]+' | tail -n 1)

    if [[ -z "$number" || -z "$unit" ]]; then
        echo ""
        return
    fi

    awk -v n="$number" -v u="$unit" 'BEGIN {
        if (u == "TiB") print int(n * 1024)
        else if (u == "GiB") print int(n)
        else if (u == "MiB") print int(n / 1024)
        else print ""
    }'
}

get_storage_available_gib() {
    local storage_info=""
    local available_line=""
    local available_gib=""
    local df_gib=""

    storage_info=$(lxc storage info "$LXD_STORAGE_POOL" 2>/dev/null || true)
    available_line=$(echo "$storage_info" | awk -F': ' '/Space available:/ {print $2; exit}')
    available_gib=$(to_gib_int "$available_line")

    if [[ -n "$available_gib" ]]; then
        echo "$available_gib"
        return
    fi

    df_gib=$(df -BG . 2>/dev/null | awk 'NR==2 {gsub(/G/, "", $4); print $4}')
    if [[ -n "$df_gib" && "$df_gib" =~ ^[0-9]+$ ]]; then
        echo "$df_gib"
    else
        echo "200"
    fi
}

configure_microcloud_sizing() {
    local node_count="$1"
    local cpu_total="0"
    local ram_total_mb="0"
    local storage_available_gib="0"
    local reserve_cpu="0"
    local reserve_ram_mb="0"
    local usable_cpu="0"
    local usable_ram_mb="0"
    local usable_disk_gib="0"
    local conservative_cpu="1"
    local conservative_memory_mb="3072"
    local conservative_root_gib="30"
    local conservative_ceph_gib="20"
    local balanced_cpu="2"
    local balanced_memory_mb="4096"
    local balanced_root_gib="40"
    local balanced_ceph_gib="50"
    local balanced_memory_gb="4"
    local conservative_memory_gb="3"
    local performance_cpu="4"
    local performance_memory_mb="8192"
    local performance_root_gib="50"
    local performance_ceph_gib="80"
    local performance_memory_gb="8"
    local sizing_mode=""
    local host_ram_gb="0"
    local host_ram_per_node_gb="0"
    local raw_balanced_cpu="0"
    local raw_balanced_memory_gb="0"
    local raw_balanced_ceph_gib="0"
    local performance_cpu_limit="0"
    local performance_cpu_cap="0"
    local performance_memory_cap_gb="0"
    local performance_ceph_cap_gib="0"
    local selected_memory_gb="0"
    local selected_total_cpu="0"
    local selected_total_memory_mb="0"
    local selected_total_disk_gib="0"
    local per_node_extra_disk_gib="0"
    local sizing_budget=""
    local balanced_cpu_budget="0"
    local suggested_disk_gib="0"

    cpu_total=$(get_host_cpu_count)
    ram_total_mb=$(get_host_memory_mib)
    storage_available_gib=$(get_storage_available_gib)
    host_ram_gb=$(( (ram_total_mb + 1023) / 1024 ))
    host_ram_per_node_gb=$(( host_ram_gb / node_count ))

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        if sizing_budget=$(get_batch_sizing_budget); then
            read -r usable_cpu usable_ram_mb <<< "$sizing_budget"
        else
            log_warn "Soft CPU/RAM budget is already full; offering minimum workable MicroCloud sizing (2 vCPU / 4 GiB per node; overcommit requires confirmation)."
            usable_cpu=0
            usable_ram_mb=0
        fi
        balanced_cpu_budget=$(get_balanced_cpu_budget "$usable_cpu" "$node_count")
        (( balanced_cpu_budget < node_count * 2 )) && balanced_cpu_budget=$((node_count * 2))
    else
        reserve_cpu=$(( cpu_total / 5 ))
        if (( reserve_cpu < 2 )); then reserve_cpu=2; fi
        usable_cpu=$(( cpu_total - reserve_cpu ))

        reserve_ram_mb=$(( ram_total_mb / 5 ))
        if (( reserve_ram_mb < 4096 )); then reserve_ram_mb=4096; fi
        usable_ram_mb=$(( ram_total_mb - reserve_ram_mb ))
        balanced_cpu_budget="$usable_cpu"
    fi

    if (( storage_available_gib > 0 && storage_available_gib < HOST_MIN_FREE_DISK_GIB )); then
        log_warn "Storage pool '${LXD_STORAGE_POOL}' has only ${storage_available_gib} GiB free (minimum ${HOST_MIN_FREE_DISK_GIB} GiB required)."
        exit 1
    fi

    usable_disk_gib=$(( storage_available_gib - 20 ))
    if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
        per_node_extra_disk_gib="$MICROCLOUD_LOCAL_DISK_GIB"
    fi

    if (( usable_cpu < node_count * 2 )); then
        log_warn "Soft CPU budget (${usable_cpu} vCPU per lab) is below the workable ${node_count}x2 vCPU floor; offering 2 vCPU per node (overcommit requires confirmation)."
    fi

    if (( usable_ram_mb < node_count * 4096 )); then
        log_warn "Soft RAM budget ($((usable_ram_mb / 1024)) GiB per lab) is below the workable ${node_count}x4 GiB floor; offering 4 GiB per node (overcommit requires confirmation)."
    fi

    if (( usable_disk_gib < node_count * (20 + 10 + per_node_extra_disk_gib) )); then
        log_warn "Free disk after reserve (${usable_disk_gib} GiB) is below the logical disk of ${node_count} nodes; relying on thin/sparse volumes."
        usable_disk_gib=$((node_count * (30 + 20 + per_node_extra_disk_gib)))
    fi

    conservative_root_gib=30
    balanced_root_gib=40
    performance_root_gib=50

    # Enforce workable per-node CPU floor (2 vCPU) and sensible automatic caps
    # (conservative <= 4, balanced <= 8, performance <= 12; higher values remain available via custom).
    raw_balanced_cpu=$(( balanced_cpu_budget / node_count ))
    (( raw_balanced_cpu < 2 )) && raw_balanced_cpu=2
    balanced_cpu=$(round_down_even "$raw_balanced_cpu" 2)
    (( balanced_cpu > 8 )) && balanced_cpu=8
    conservative_cpu=$(( balanced_cpu - 2 ))
    (( conservative_cpu < 2 )) && conservative_cpu=2
    (( conservative_cpu > 4 )) && conservative_cpu=4
    local eff_usable_cpu_per_node=$(( usable_cpu / node_count ))
    (( eff_usable_cpu_per_node < balanced_cpu )) && eff_usable_cpu_per_node="$balanced_cpu"
    performance_cpu_limit=$(round_down_even "$eff_usable_cpu_per_node" "$balanced_cpu")
    performance_cpu=$(( balanced_cpu + 2 ))
    if (( performance_cpu > performance_cpu_limit )); then
        performance_cpu="$performance_cpu_limit"
    fi
    (( performance_cpu > 12 )) && performance_cpu=12

    local sizing_ram_mb="$usable_ram_mb"
    (( sizing_ram_mb < node_count * 4096 )) && sizing_ram_mb=$((node_count * 4096))
    raw_balanced_memory_gb=$(( sizing_ram_mb / (node_count * 1024) ))
    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        balanced_memory_gb=$(pick_floor_tier "$raw_balanced_memory_gb" 4 6 8 12 16 24 32 48 64 96 128)
        conservative_memory_gb=$(pick_previous_tier "$balanced_memory_gb" 4 6 8 12 16 24 32 48 64 96 128)
        performance_memory_cap_gb="$raw_balanced_memory_gb"
        performance_memory_gb=$(pick_next_tier "$balanced_memory_gb" "$performance_memory_cap_gb" 4 6 8 12 16 24 32 48 64 96 128)
        suggested_disk_gib=$((usable_disk_gib / BATCH_LAB_COUNT))
    else
        balanced_memory_gb=$(pick_floor_tier "$raw_balanced_memory_gb" 8 12 16 24 32 48 64 96 128)
        conservative_memory_gb=$(pick_previous_tier "$balanced_memory_gb" 4 8 12 16 24 32 48 64 96 128)
        performance_memory_cap_gb=$(pick_floor_tier "$host_ram_per_node_gb" 8 12 16 24 32 48 64 96 128)
        performance_memory_gb=$(pick_next_tier "$balanced_memory_gb" "$performance_memory_cap_gb" 4 8 12 16 24 32 48 64 96 128)
        suggested_disk_gib="$usable_disk_gib"
    fi

    raw_balanced_ceph_gib=$(( (suggested_disk_gib / node_count) - balanced_root_gib - per_node_extra_disk_gib ))
    if (( raw_balanced_ceph_gib < 20 )); then raw_balanced_ceph_gib=20; fi
    balanced_ceph_gib=$(pick_floor_tier "$raw_balanced_ceph_gib" 20 50 100 150 200 250 300 400 500)
    conservative_ceph_gib=$(pick_previous_tier "$balanced_ceph_gib" 20 50 100 150 200 250 300 400 500)
    performance_ceph_cap_gib=$(( (suggested_disk_gib / node_count) - performance_root_gib - per_node_extra_disk_gib ))
    if (( performance_ceph_cap_gib < 20 )); then performance_ceph_cap_gib=20; fi
    performance_cpu_cap=$(pick_floor_tier "$performance_ceph_cap_gib" 20 50 100 150 200 250 300 400 500)
    performance_ceph_gib=$(pick_next_tier "$balanced_ceph_gib" "$performance_cpu_cap" 20 50 100 150 200 250 300 400 500)

    balanced_memory_mb=$(( balanced_memory_gb * 1024 ))
    conservative_memory_mb=$(( conservative_memory_gb * 1024 ))
    performance_memory_mb=$(( performance_memory_gb * 1024 ))

    print_section "MicroCloud Sizing Advisor"
    print_kv "Node count" "${node_count}"
    print_kv "Host CPU cores" "${cpu_total}"
    print_kv "Host RAM" "${host_ram_gb} GB"
    print_kv "Storage (pool ${LXD_STORAGE_POOL})" "${storage_available_gib} GB"
    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        print_kv "Identical labs" "$BATCH_LAB_COUNT"
        print_kv "CPU budget per lab" "${usable_cpu} vCPU"
        print_kv "RAM budget per lab" "$((usable_ram_mb / 1024)) GiB"
    fi
    echo ""
    print_sizing_table_header
    print_sizing_table_row "balanced" "${balanced_cpu}" "${balanced_memory_gb} GB" "${balanced_root_gib} GB" "${balanced_ceph_gib} GB" "default" "$GREEN"
    print_sizing_table_row "conservative" "${conservative_cpu}" "${conservative_memory_gb} GB" "${conservative_root_gib} GB" "${conservative_ceph_gib} GB" "lower footprint" "$YELLOW"
    print_sizing_table_row "performance" "${performance_cpu}" "${performance_memory_gb} GB" "${performance_root_gib} GB" "${performance_ceph_gib} GB" "more headroom" "$BLUE"
    print_sizing_table_row "custom" "-" "-" "-" "-" "manual sizing" "$CYAN"

    echo ""
    read -p "MicroCloud sizing profile [conservative/balanced/performance/custom, default: balanced]: " sizing_mode
    sizing_mode="${sizing_mode:-balanced}"

    case "$sizing_mode" in
        balanced)
            MICROCLOUD_NODE_CPU="$balanced_cpu"
            MICROCLOUD_NODE_MEMORY_MB="$balanced_memory_mb"
            MICROCLOUD_ROOT_DISK_GIB="$balanced_root_gib"
            MICROCLOUD_CEPH_DISK_GIB="$balanced_ceph_gib"
            ;;
        conservative)
            MICROCLOUD_NODE_CPU="$conservative_cpu"
            MICROCLOUD_NODE_MEMORY_MB="$conservative_memory_mb"
            MICROCLOUD_ROOT_DISK_GIB="$conservative_root_gib"
            MICROCLOUD_CEPH_DISK_GIB="$conservative_ceph_gib"
            ;;
        performance)
            MICROCLOUD_NODE_CPU="$performance_cpu"
            MICROCLOUD_NODE_MEMORY_MB="$performance_memory_mb"
            MICROCLOUD_ROOT_DISK_GIB="$performance_root_gib"
            MICROCLOUD_CEPH_DISK_GIB="$performance_ceph_gib"
            ;;
        custom)
            print_section "Custom MicroCloud Sizing"
            print_kv "Input units" "memory and disks are entered in GB"
            echo ""
            read -p "Per-node vCPU [default: ${balanced_cpu}]: " MICROCLOUD_NODE_CPU_INPUT
            MICROCLOUD_NODE_CPU="${MICROCLOUD_NODE_CPU_INPUT:-$balanced_cpu}"

            echo ""
            read -p "Per-node memory in GB [default: ${balanced_memory_gb}]: " MICROCLOUD_NODE_MEMORY_GB_INPUT
            MICROCLOUD_NODE_MEMORY_GB="${MICROCLOUD_NODE_MEMORY_GB_INPUT:-$balanced_memory_gb}"
            if ! [[ "$MICROCLOUD_NODE_MEMORY_GB" =~ ^[0-9]+$ ]]; then
                echo "Invalid MicroCloud memory input. Enter memory as a whole number in GB."
                exit 1
            fi
            if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
                MICROCLOUD_NODE_MEMORY_GB=$(normalize_decimal "$MICROCLOUD_NODE_MEMORY_GB")
            fi
            MICROCLOUD_NODE_MEMORY_MB=$(( MICROCLOUD_NODE_MEMORY_GB * 1024 ))

            echo ""
            read -p "Per-node root disk in GB [default: ${balanced_root_gib}]: " MICROCLOUD_ROOT_DISK_GIB_INPUT
            MICROCLOUD_ROOT_DISK_GIB="${MICROCLOUD_ROOT_DISK_GIB_INPUT:-$balanced_root_gib}"

            echo ""
            read -p "Per-node Ceph disk in GB [default: ${balanced_ceph_gib}]: " MICROCLOUD_CEPH_DISK_GIB_INPUT
            MICROCLOUD_CEPH_DISK_GIB="${MICROCLOUD_CEPH_DISK_GIB_INPUT:-$balanced_ceph_gib}"
            ;;
        *)
            echo "Invalid sizing profile. Allowed values: conservative, balanced, performance, custom."
            exit 1
            ;;
    esac

    for val in "$MICROCLOUD_NODE_CPU" "$MICROCLOUD_NODE_MEMORY_MB" "$MICROCLOUD_ROOT_DISK_GIB" "$MICROCLOUD_CEPH_DISK_GIB"; do
        if ! [[ "$val" =~ ^[0-9]+$ ]]; then
            echo "Invalid MicroCloud sizing input. All values must be positive integers."
            exit 1
        fi
    done

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        MICROCLOUD_NODE_CPU=$(normalize_decimal "$MICROCLOUD_NODE_CPU")
        MICROCLOUD_ROOT_DISK_GIB=$(normalize_decimal "$MICROCLOUD_ROOT_DISK_GIB")
        MICROCLOUD_CEPH_DISK_GIB=$(normalize_decimal "$MICROCLOUD_CEPH_DISK_GIB")
    fi

    if (( MICROCLOUD_NODE_CPU < 2 || MICROCLOUD_NODE_MEMORY_MB < 4096 || MICROCLOUD_ROOT_DISK_GIB < 20 || MICROCLOUD_CEPH_DISK_GIB < 10 )); then
        echo "Invalid MicroCloud sizing bounds. Minimums: cpu>=2, memory>=4GB, root>=20GB, ceph>=10GB."
        exit 1
    fi
    selected_memory_gb=$(( (MICROCLOUD_NODE_MEMORY_MB + 1023) / 1024 ))
    selected_total_cpu=$(( node_count * MICROCLOUD_NODE_CPU ))
    selected_total_memory_mb=$(( node_count * MICROCLOUD_NODE_MEMORY_MB ))
    selected_total_disk_gib=$(( node_count * (MICROCLOUD_ROOT_DISK_GIB + MICROCLOUD_CEPH_DISK_GIB + per_node_extra_disk_gib) ))

    if (( MICROCLOUD_NODE_MEMORY_MB > ram_total_mb )); then
        log_warn "A single MicroCloud node (${selected_memory_gb} GiB) cannot exceed physical host memory (${host_ram_gb} GiB)."
        exit 1
    fi

    local sizing_overcommit=0
    if (( selected_total_cpu > usable_cpu )); then
        log_warn "Selected MicroCloud profile requires ${selected_total_cpu} vCPU per lab, but only ${usable_cpu} vCPU remain in the sizing budget."
        sizing_overcommit=1
    fi

    if (( selected_total_memory_mb > usable_ram_mb )); then
        log_warn "Selected MicroCloud profile requires ${selected_total_memory_mb} MiB RAM per lab, but only ${usable_ram_mb} MiB remain in the sizing budget."
        sizing_overcommit=1
    fi

    if (( selected_total_disk_gib > storage_available_gib )); then
        log_warn "Selected MicroCloud profile requests ${selected_total_disk_gib} GB logical storage (${storage_available_gib} GB physically free; relies on thin/sparse allocation)."
        sizing_overcommit=1
    fi

    if (( sizing_overcommit )); then
        if ! confirm_resource_overcommit "Continue anyway with overcommit?"; then
            exit 1
        fi
    fi

    print_section "Selected MicroCloud Sizing"
    print_sizing_table_header
    print_sizing_table_row "${sizing_mode}" "${MICROCLOUD_NODE_CPU}" "${selected_memory_gb} GB" "${MICROCLOUD_ROOT_DISK_GIB} GB" "${MICROCLOUD_CEPH_DISK_GIB} GB" "chosen" "$GREEN"
}

detect_lxd_defaults() {
    local detected_network=""
    local detected_pool=""
    local candidate_name=""
    local candidate_type=""
    local ipv4_addr=""
    local bridge_inventory=""
    local current_user=""
    local group_list=""

    if ! command -v lxc &> /dev/null; then
        log_warn "LXD CLI (lxc) not found. Run '${LAB_CLI_NAME} --prepare' first."
        exit 1
    fi

    if ! lxc info >/dev/null 2>&1; then
        current_user="${SUDO_USER:-${USER:-$(id -un)}}"
        group_list=$(id -nG "$current_user" 2>/dev/null || true)

        log_warn "LXD is not reachable for the current user (${current_user})."
        if [[ " $group_list " != *" lxd "* ]]; then
            log_warn "User is not in the 'lxd' group."
            log_warn "Run: sudo usermod -aG lxd ${current_user}"
            log_warn "Then re-login (or run: newgrp lxd) and retry."
        elif [[ " $(id -nG) " != *" lxd "* ]]; then
            log_warn "The user is registered in the 'lxd' group, but this shell has not activated it."
            log_warn "Run 'newgrp lxd' or open a new login session, then retry."
        fi

        if sudo -n lxc info >/dev/null 2>&1; then
            log_warn "LXD works with sudo, which indicates a user permission issue."
        fi

        log_warn "If needed, run '${LAB_CLI_NAME} --prepare' to prepare host prerequisites."
        exit 1
    fi

    while IFS= read -r candidate_name; do
        [[ -z "$candidate_name" ]] && continue

        candidate_type=$(lxc network show "$candidate_name" 2>/dev/null | awk -F': ' '$1=="type" {print $2; exit}')
        [[ "$candidate_type" != "bridge" ]] && continue

        ipv4_addr=$(lxc network get "$candidate_name" ipv4.address 2>/dev/null || true)
        bridge_inventory+="\n- ${candidate_name} (ipv4=${ipv4_addr:-unknown})"

        if [[ "$candidate_name" == "lxdbr0" && -n "$ipv4_addr" && "$ipv4_addr" != "none" ]]; then
            detected_network="$candidate_name"
            break
        fi

        if [[ -z "$detected_network" && -n "$ipv4_addr" && "$ipv4_addr" != "none" ]]; then
            detected_network="$candidate_name"
        fi
    done < <(lxc network list --format csv | awk -F',' 'NF>0 {print $1}')

    if [[ -z "$detected_network" ]]; then
        log_warn "No usable LXD bridge network found (requires IPv4 address not 'none')."
        if [[ -n "$bridge_inventory" ]]; then
            log_warn "Detected bridge networks:${bridge_inventory}"
        fi

        log_info "Attempting to create fallback LXD bridge network: labbr0"
        if ! lxc network show labbr0 >/dev/null 2>&1; then
            if sudo lxc network create labbr0 ipv4.address=auto ipv6.address=none >/dev/null 2>&1; then
                log_info "Created fallback bridge: labbr0"
            else
                log_warn "Could not create fallback bridge automatically."
            fi
        fi

        ipv4_addr=$(lxc network get labbr0 ipv4.address 2>/dev/null || true)
        if [[ -n "$ipv4_addr" && "$ipv4_addr" != "none" ]]; then
            detected_network="labbr0"
            log_info "Using fallback LXD network: ${detected_network}"
        else
            log_warn "Run '${LAB_CLI_NAME} --prepare' to create/prepare a usable LXD bridge network."
            exit 1
        fi
    fi

    if lxc storage show default >/dev/null 2>&1; then
        detected_pool="default"
    else
        detected_pool=$(lxc storage list --format csv | awk -F',' 'NR==1 {print $1}')
    fi

    if [[ -z "$detected_pool" ]]; then
        log_warn "No LXD storage pool found (expected default or another pool)."
        log_warn "Run '${LAB_CLI_NAME} --prepare' to initialize LXD storage."
        exit 1
    fi

    LXD_NETWORK_NAME="$detected_network"
    LXD_STORAGE_POOL="$detected_pool"

    export TF_VAR_lxd_network_name="$LXD_NETWORK_NAME"
    export TF_VAR_lxd_storage_pool="$LXD_STORAGE_POOL"
}

cidr_host_address() {
    local cidr="$1"
    local offset="$2"

    python3 - "$cidr" "$offset" <<'PY'
import ipaddress
import sys

network = ipaddress.ip_network(sys.argv[1], strict=True)
print(network[int(sys.argv[2])])
PY
}

validate_microcloud_cidr() {
    local cidr="$1"
    local node_count="$2"

    python3 - "$cidr" "$node_count" <<'PY'
import ipaddress
import sys

try:
    network = ipaddress.ip_network(sys.argv[1], strict=True)
except ValueError as exc:
    print(exc, file=sys.stderr)
    raise SystemExit(1)

node_count = int(sys.argv[2])
last_offset = node_count + 9
if network.version != 4:
    print("only IPv4 subnets are supported", file=sys.stderr)
    raise SystemExit(1)
if last_offset >= network.num_addresses - 1:
    print(
        f"{network} does not have enough usable addresses for {node_count} nodes "
        f"at offsets 10-{last_offset}",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY
}

subnets_overlap() {
    local first="$1"
    local second="$2"

    python3 - "$first" "$second" <<'PY'
import ipaddress
import sys

first = ipaddress.ip_network(sys.argv[1], strict=False)
second = ipaddress.ip_network(sys.argv[2], strict=False)
raise SystemExit(0 if first.overlaps(second) else 1)
PY
}

list_host_ipv4_subnets() {
    local network_name=""
    local network_cidr=""
    local tagged_cidr=""

    ip -o -4 route show table all 2>/dev/null \
        | awk '
            $1 == "default" { next }
            {
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) {
                        print $i
                        break
                    }
                }
            }
        '

    while IFS= read -r network_name; do
        [[ -z "$network_name" ]] && continue
        network_cidr=$(lxc network get "$network_name" ipv4.address 2>/dev/null || true)
        if [[ "$network_cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "$network_cidr"
        fi
        tagged_cidr=$(lxc network get "$network_name" user.lab-automation.cidr 2>/dev/null || true)
        if [[ "$tagged_cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            echo "$tagged_cidr"
        fi
    done < <(lxc network list --format csv | awk -F',' 'NF > 0 {print $1}')
}

assert_microcloud_subnet_available() {
    local candidate="$1"
    local plane_label="$2"
    local existing_subnet=""

    while IFS= read -r existing_subnet; do
        [[ -z "$existing_subnet" ]] && continue
        if subnets_overlap "$candidate" "$existing_subnet"; then
            log_warn "${plane_label} subnet ${candidate} overlaps host/LXD subnet ${existing_subnet}."
            return 1
        fi
    done < <(list_host_ipv4_subnets | sort -u)
}

configure_microcloud_network_mode() {
    local workspace_name="$1"
    local mode_choice=""
    local workspace_hash=""
    local subnet_slot="0"
    local default_ovn_cidr=""
    local default_ceph_cidr=""
    local ovn_cidr_input=""
    local ceph_cidr_input=""

    print_section "MicroCloud Network Mode"
    echo "  1) Standard - 2 NICs (default)"
    echo "     Management/cluster traffic plus a dedicated IP-free OVN uplink"
    echo "  2) Fully Segregated - 4 NICs (Dedicated OVN and Ceph Planes)"
    echo "     mgmt0, IP-free OVN uplink, OVN underlay, and Ceph general"
    echo ""
    read -p "Select network mode [default: 1]: " mode_choice

    case "${mode_choice:-1}" in
        1)
            MICROCLOUD_NETWORK_MODE="standard-2nic"
            MICROCLOUD_OVN_UNDERLAY_CIDR=""
            MICROCLOUD_CEPH_GENERAL_CIDR=""
            ;;
        2)
            MICROCLOUD_NETWORK_MODE="fully-segregated-4nic"
            workspace_hash=$(printf '%s' "$workspace_name" | md5sum | awk '{print $1}')
            subnet_slot=$((16#${workspace_hash:0:2} % 240 + 10))
            default_ovn_cidr="172.28.${subnet_slot}.0/24"
            default_ceph_cidr="172.29.${subnet_slot}.0/24"

            echo ""
            read -p "OVN underlay IPv4 CIDR [default: ${default_ovn_cidr}]: " ovn_cidr_input
            MICROCLOUD_OVN_UNDERLAY_CIDR="${ovn_cidr_input:-$default_ovn_cidr}"
            read -p "Ceph general IPv4 CIDR [default: ${default_ceph_cidr}]: " ceph_cidr_input
            MICROCLOUD_CEPH_GENERAL_CIDR="${ceph_cidr_input:-$default_ceph_cidr}"

            if ! validate_microcloud_cidr "$MICROCLOUD_OVN_UNDERLAY_CIDR" "$MICROCLOUD_NODE_COUNT"; then
                log_warn "Invalid OVN underlay CIDR: ${MICROCLOUD_OVN_UNDERLAY_CIDR}"
                exit 1
            fi
            if ! validate_microcloud_cidr "$MICROCLOUD_CEPH_GENERAL_CIDR" "$MICROCLOUD_NODE_COUNT"; then
                log_warn "Invalid Ceph general CIDR: ${MICROCLOUD_CEPH_GENERAL_CIDR}"
                exit 1
            fi
            if subnets_overlap "$MICROCLOUD_OVN_UNDERLAY_CIDR" "$MICROCLOUD_CEPH_GENERAL_CIDR"; then
                log_warn "OVN underlay and Ceph general subnets must not overlap."
                exit 1
            fi
            if subnets_overlap "$MICROCLOUD_OVN_UNDERLAY_CIDR" "$MICROCLOUD_UPLINK_POOL_CIDR" \
                || subnets_overlap "$MICROCLOUD_CEPH_GENERAL_CIDR" "$MICROCLOUD_UPLINK_POOL_CIDR"; then
                log_warn "Dedicated plane subnets must not overlap the OVN uplink pool ${MICROCLOUD_UPLINK_POOL_CIDR}."
                exit 1
            fi
            if ! assert_microcloud_subnet_available "$MICROCLOUD_OVN_UNDERLAY_CIDR" "OVN underlay"; then
                exit 1
            fi
            if ! assert_microcloud_subnet_available "$MICROCLOUD_CEPH_GENERAL_CIDR" "Ceph general"; then
                exit 1
            fi
            ;;
        *)
            echo "Invalid selection. Choose 1 or 2."
            exit 1
            ;;
    esac

    print_section "MicroCloud Network Plan"
    if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
        print_kv "Mode" "Fully Segregated - 4 NICs"
        print_kv "mgmt0" "SSH, MicroCloud, and LXD management"
        print_kv "ovn-uplink" "IP-free external OVN uplink"
        print_kv "OVN uplink subnet" "Per-lab /24 from ${MICROCLOUD_UPLINK_POOL_CIDR}, gateway on the host"
        print_kv "ovn-underlay" "${MICROCLOUD_OVN_UNDERLAY_CIDR} (OVN Geneve)"
        print_kv "ceph-general" "${MICROCLOUD_CEPH_GENERAL_CIDR} (Ceph public + cluster)"
    else
        print_kv "Mode" "Standard - 2 NICs"
        print_kv "eth0" "Management, SSH, and cluster traffic"
        print_kv "eth1" "IP-free external OVN uplink"
        print_kv "OVN uplink subnet" "Per-lab /24 from ${MICROCLOUD_UPLINK_POOL_CIDR}, gateway on the host"
    fi
}

generate_batch_lab_names() {
    local base_prefix="$1"
    local lab_count="$2"
    local workspace_suffix="$3"
    local width="${#lab_count}"
    local index=""
    local suffix=""
    local prefix=""

    if (( width < 2 )); then
        width=2
    fi

    for ((index = 1; index <= lab_count; index++)); do
        printf -v suffix "%0${width}d" "$index"
        prefix="${base_prefix}${suffix}"
        printf '%s %s %s\n' \
            "$prefix" \
            "${prefix}_${workspace_suffix}" \
            "inventory_${prefix}_${workspace_suffix}.yaml"
    done
}

normalize_decimal() {
    local raw_value="$1"

    [[ "$raw_value" =~ ^[0-9]+$ ]] || return 1
    echo $((10#$raw_value))
}

cpu_limit_to_count() {
    local raw_limit="$1"

    python3 - "$raw_limit" <<'PY'
import re
import sys

raw = sys.argv[1].strip()
if raw.isdigit():
    if int(raw) == 0:
        print("CPU limit must be positive", file=sys.stderr)
        raise SystemExit(1)
    print(int(raw))
    raise SystemExit

cpus = set()
try:
    for item in raw.split(","):
        item = item.strip()
        if not re.fullmatch(r"[0-9]+(?:-[0-9]+)?", item):
            raise ValueError("expected a positive CPU count or CPU set")
        if "-" in item:
            start, end = item.split("-", 1)
            if int(start) > int(end):
                raise ValueError("CPU range starts after it ends")
            cpus.update(range(int(start), int(end) + 1))
        else:
            cpus.add(int(item))
except ValueError as exc:
    print(f"Cannot interpret CPU limit {raw!r}: {exc}", file=sys.stderr)
    raise SystemExit(1)

print(len(cpus))
PY
}

memory_limit_to_mib() {
    local raw_limit="$1"

    python3 - "$raw_limit" <<'PY'
from decimal import Decimal, ROUND_CEILING
import re
import sys

raw = sys.argv[1].strip()
match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)([KMGTPE]?i?B)?", raw, re.IGNORECASE)
if not match:
    print(f"Cannot interpret memory limit {raw!r}", file=sys.stderr)
    raise SystemExit(1)

value = Decimal(match.group(1))
unit = (match.group(2) or "B").lower()
if value <= 0:
    print("Memory limit must be positive", file=sys.stderr)
    raise SystemExit(1)

factors = {"b": 1}
for exponent, prefix in enumerate("kmgtpe", start=1):
    factors[prefix + "b"] = 1000**exponent
    factors[prefix + "ib"] = 1024**exponent

mib = value * factors[unit] / (1024 * 1024)
print(int(mib.to_integral_value(rounding=ROUND_CEILING)))
PY
}

is_batch_target_instance() {
    local instance_name="$1"
    local workspace_name=""
    local lxd_prefix=""

    for workspace_name in "${BATCH_WORKSPACE_NAMES[@]}"; do
        lxd_prefix="${workspace_name//_/-}"
        if [[ "$instance_name" == "${lxd_prefix}-"* ]]; then
            return 0
        fi
    done

    return 1
}

get_existing_lxd_commitments() {
    local instance_name=""
    local instance_state=""
    local cpu_limit=""
    local memory_limit=""
    local cpu_count="0"
    local memory_mib="0"
    local total_cpu="0"
    local total_memory_mib="0"
    local instances=""

    if ! instances=$(lxc list --format csv -c ns); then
        log_warn "Could not list existing LXD instances for batch capacity accounting." >&2
        return 1
    fi

    while IFS=, read -r instance_name instance_state; do
        [[ -z "$instance_name" ]] && continue
        if [[ "$instance_state" == "STOPPED" || "$instance_state" == "FROZEN" ]]; then
            continue
        fi
        if is_batch_target_instance "$instance_name"; then
            continue
        fi

        if ! cpu_limit=$(lxc config get "$instance_name" limits.cpu --expanded) \
            || ! memory_limit=$(lxc config get "$instance_name" limits.memory --expanded); then
            log_warn "Could not read effective resource limits for ${instance_name}; batch sizing cannot safely continue." >&2
            return 1
        fi
        if ! cpu_count=$(cpu_limit_to_count "$cpu_limit") \
            || ! memory_mib=$(memory_limit_to_mib "$memory_limit"); then
            log_warn "Existing instance ${instance_name} needs explicit, readable CPU and memory limits before batch sizing." >&2
            return 1
        fi

        total_cpu=$((total_cpu + cpu_count))
        total_memory_mib=$((total_memory_mib + memory_mib))
    done <<< "$instances"

    echo "${total_cpu} ${total_memory_mib}"
}

get_batch_resource_request() {
    local lab_count="$1"
    local vm_count="0"
    local cpu_count="0"
    local memory_mib="0"
    local disk_gib="0"
    local per_lab_disk_gib="0"

    case "$scenario" in
        microcloud)
            vm_count=$((lab_count * MICROCLOUD_NODE_COUNT))
            cpu_count=$((vm_count * MICROCLOUD_NODE_CPU))
            memory_mib=$((vm_count * MICROCLOUD_NODE_MEMORY_MB))
            per_lab_disk_gib=$((MICROCLOUD_NODE_COUNT * (MICROCLOUD_ROOT_DISK_GIB + MICROCLOUD_CEPH_DISK_GIB)))
            if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                per_lab_disk_gib=$((per_lab_disk_gib + MICROCLOUD_NODE_COUNT * MICROCLOUD_LOCAL_DISK_GIB))
            fi
            disk_gib=$((lab_count * per_lab_disk_gib))
            ;;
        k8s-snap)
            vm_count=$((lab_count * (k8s_control_plane_count + k8s_worker_count)))
            cpu_count=$((lab_count * ((k8s_control_plane_count * K8S_CONTROL_PLANE_CPU) + (k8s_worker_count * K8S_WORKER_CPU))))
            memory_mib=$((lab_count * 1024 * ((k8s_control_plane_count * K8S_CONTROL_PLANE_MEMORY_GIB) + (k8s_worker_count * K8S_WORKER_MEMORY_GIB))))
            disk_gib=$((vm_count * MICROCLOUD_ROOT_DISK_GIB))
            ;;
        k8s-juju)
            vm_count=$((lab_count * (1 + k8s_juju_cp_count + k8s_juju_worker_count)))
            cpu_count=$((lab_count * (2 + (k8s_juju_cp_count * K8S_JUJU_CP_CPU) + (k8s_juju_worker_count * K8S_JUJU_WORKER_CPU))))
            memory_mib=$((lab_count * 1024 * (4 + (k8s_juju_cp_count * K8S_JUJU_CP_MEMORY_GIB) + (k8s_juju_worker_count * K8S_JUJU_WORKER_MEMORY_GIB))))
            disk_gib=$((vm_count * MICROCLOUD_ROOT_DISK_GIB))
            ;;
    esac

    echo "${vm_count} ${cpu_count} ${memory_mib} ${disk_gib}"
}

get_management_network_capacity() {
    local network_cidr=""
    local dhcp_ranges=""

    network_cidr=$(lxc network get "$LXD_NETWORK_NAME" ipv4.address 2>/dev/null || true)
    dhcp_ranges=$(lxc network get "$LXD_NETWORK_NAME" ipv4.dhcp.ranges 2>/dev/null || true)
    python3 - "$network_cidr" "$dhcp_ranges" <<'PY'
import ipaddress
import sys

try:
    network = ipaddress.ip_network(sys.argv[1], strict=False)
except ValueError:
    print(0)
    raise SystemExit

if network.version != 4:
    print(0)
    raise SystemExit

ranges = sys.argv[2].strip()
if ranges:
    total = 0
    try:
        for value in ranges.split(","):
            start, end = value.strip().split("-", 1)
            total += int(ipaddress.ip_address(end)) - int(ipaddress.ip_address(start)) + 1
    except ValueError:
        print(0)
        raise SystemExit
    print(total)
else:
    # Exclude the network, broadcast, and bridge gateway addresses.
    print(max(0, network.num_addresses - 3))
PY
}

count_management_network_instances() {
    local instance_name=""
    local count="0"

    while IFS= read -r instance_name; do
        [[ -z "$instance_name" ]] && continue
        if is_batch_target_instance "$instance_name"; then
            continue
        fi
        count=$((count + 1))
    done < <(
        lxc network show "$LXD_NETWORK_NAME" 2>/dev/null \
            | sed -n 's|^[[:space:]]*-[[:space:]]*/1.0/instances/\([^/?]*\).*|\1|p'
    )

    echo "$count"
}

get_host_cpu_count() {
    nproc
}

get_host_memory_mib() {
    awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo
}

get_batch_capacity() {
    local host_cpu=""
    local host_memory_mib=""
    local existing_cpu=""
    local existing_memory_mib=""
    local commitments=""
    local cpu_ceiling="0"
    local memory_budget_mib="0"

    if ! host_cpu=$(get_host_cpu_count) \
        || ! host_memory_mib=$(get_host_memory_mib); then
        log_warn "Could not read host CPU and memory capacity." >&2
        return 1
    fi
    if ! [[ "$host_cpu" =~ ^[0-9]+$ && "$host_memory_mib" =~ ^[0-9]+$ ]] \
        || (( host_cpu < 1 || host_memory_mib < 1 )); then
        log_warn "Invalid host capacity: cpu=${host_cpu:-missing}, memory=${host_memory_mib:-missing} MiB." >&2
        return 1
    fi

    if ! commitments=$(get_existing_lxd_commitments); then
        return 1
    fi
    if ! read -r existing_cpu existing_memory_mib <<< "$commitments" \
        || ! [[ "$existing_cpu" =~ ^[0-9]+$ && "$existing_memory_mib" =~ ^[0-9]+$ ]]; then
        log_warn "Could not interpret existing LXD resource commitments." >&2
        return 1
    fi
    existing_cpu=$((existing_cpu + ${BATCH_RESERVED_CPU:-0}))
    existing_memory_mib=$((existing_memory_mib + ${BATCH_RESERVED_MEMORY_MIB:-0}))

    cpu_ceiling=$((host_cpu * BATCH_CPU_OVERCOMMIT_LIMIT))
    memory_budget_mib=$((host_memory_mib * 100 / (100 + BATCH_RAM_OVERHEAD_PERCENT)))
    if (( host_memory_mib - memory_budget_mib < 4096 )); then
        memory_budget_mib=$((host_memory_mib - 4096))
    fi
    if (( memory_budget_mib < 0 )); then
        memory_budget_mib=0
    fi

    echo "${host_cpu} ${host_memory_mib} ${cpu_ceiling} ${memory_budget_mib} ${existing_cpu} ${existing_memory_mib}"
}

get_batch_sizing_budget() {
    local capacity=""
    local host_cpu=""
    local host_memory_mib=""
    local cpu_ceiling=""
    local memory_budget_mib=""
    local existing_cpu=""
    local existing_memory_mib=""
    local usable_cpu="0"
    local usable_memory_mib="0"

    if ! capacity=$(get_batch_capacity); then
        return 1
    fi
    read -r host_cpu host_memory_mib cpu_ceiling memory_budget_mib existing_cpu existing_memory_mib <<< "$capacity"

    if (( BATCH_LAB_COUNT < 1 || existing_cpu >= cpu_ceiling || existing_memory_mib >= memory_budget_mib )); then
        log_warn "No remaining host CPU/RAM budget for this batch after existing LXD commitments and host overhead." >&2
        return 1
    fi

    usable_cpu=$(((cpu_ceiling - existing_cpu) / BATCH_LAB_COUNT))
    usable_memory_mib=$(((memory_budget_mib - existing_memory_mib) / BATCH_LAB_COUNT))
    if [[ "$scenario" == "k8s-juju" ]]; then
        usable_cpu=$((usable_cpu - 2))
        usable_memory_mib=$((usable_memory_mib - 4096))
    fi
    if (( usable_cpu < 1 || usable_memory_mib < 1024 )); then
        log_warn "The remaining capacity cannot support ${BATCH_LAB_COUNT} labs, including any Juju controller overhead." >&2
        return 1
    fi

    echo "${usable_cpu} ${usable_memory_mib}"
}

print_batch_capacity_plan() {
    local existing_cpu="0"
    local existing_memory_mib="0"
    local requested_vms="0"
    local requested_cpu="0"
    local requested_memory_mib="0"
    local requested_disk_gib="0"
    local host_cpu="0"
    local host_memory_mib="0"
    local host_memory_gib="0"
    local host_reserve_mib="0"
    local memory_budget_mib="0"
    local cpu_ceiling="0"
    local after_cpu="0"
    local after_memory_mib="0"
    local management_capacity="0"
    local current_instances="0"
    local cpu_ratio=""
    local storage_available_gib="0"
    local capacity=""
    local resource_request=""

    if ! capacity=$(get_batch_capacity) \
        || ! resource_request=$(get_batch_resource_request "$BATCH_LAB_COUNT"); then
        return 1
    fi
    read -r host_cpu host_memory_mib cpu_ceiling memory_budget_mib existing_cpu existing_memory_mib <<< "$capacity"
    read -r requested_vms requested_cpu requested_memory_mib requested_disk_gib <<< "$resource_request"

    host_memory_gib=$(( (host_memory_mib + 1023) / 1024 ))
    host_reserve_mib=$((host_memory_mib - memory_budget_mib))
    after_cpu=$((existing_cpu + requested_cpu))
    after_memory_mib=$((existing_memory_mib + requested_memory_mib))
    cpu_ratio=$(awk -v committed="$after_cpu" -v physical="$host_cpu" 'BEGIN {printf "%.2f:1", committed / physical}')
    storage_available_gib=$(get_storage_available_gib)

    print_section "Batch Capacity Plan"
    ui_card_open "Host Capacity Assessment" "${BATCH_LAB_COUNT} labs · ${requested_vms} new VMs"
    ui_card_sub "CPU Commitment"
    ui_card_sub_kv "Physical threads" "$host_cpu"
    ui_card_sub_kv "CPU commit ceiling" "${cpu_ceiling} vCPU (${BATCH_CPU_OVERCOMMIT_LIMIT}:1 internal limit)"
    ui_card_sub_kv "Already committed" "${existing_cpu} vCPU"
    ui_card_sub_kv "Requested CPU" "${requested_cpu} vCPU"
    ui_card_sub_kv "CPU after deploy" "${after_cpu} vCPU (${cpu_ratio}) — shared lab CPU"
    ui_card_blank
    ui_card_sub "Memory Commitment"
    ui_card_sub_kv "Physical RAM" "${host_memory_gib} GiB (host reserve $(( (host_reserve_mib + 1023) / 1024 )) GiB)"
    ui_card_sub_kv "Already committed" "$(( (existing_memory_mib + 1023) / 1024 )) GiB"
    ui_card_sub_kv "Requested RAM" "$(( (requested_memory_mib + 1023) / 1024 )) GiB"
    ui_card_sub_kv "RAM after deploy" "$(( (after_memory_mib + 1023) / 1024 )) GiB"
    if (( requested_disk_gib > 0 )); then
        ui_card_blank
        ui_card_sub "Storage Pool (${LXD_STORAGE_POOL:-default})"
        ui_card_sub_kv "Logical requested" "${requested_disk_gib} GiB (thin/sparse volumes)"
        ui_card_sub_kv "Physical free" "${storage_available_gib} GiB"
    fi
    ui_card_close
    if (( requested_disk_gib > 0 && requested_disk_gib > storage_available_gib )); then
        log_warn "The batch requests more logical disk than current physical free space. This requires thin/sparse provisioning and active storage monitoring."
    fi

    local batch_overcommit=0
    local hard_cpu_ceiling=$((host_cpu * BATCH_CPU_HARD_LIMIT))
    local hard_memory_mib=$((host_memory_mib * BATCH_RAM_HARD_PERCENT / 100))

    if (( storage_available_gib > 0 && storage_available_gib < HOST_MIN_FREE_DISK_GIB )); then
        log_warn "Storage pool '${LXD_STORAGE_POOL}' has only ${storage_available_gib} GiB free (minimum ${HOST_MIN_FREE_DISK_GIB} GiB required)."
        return 1
    fi

    if (( after_cpu > hard_cpu_ceiling )); then
        log_warn "Batch CPU commitment (${after_cpu} vCPU) exceeds the hard ${BATCH_CPU_HARD_LIMIT}:1 safety limit (${hard_cpu_ceiling} vCPU). Reduce labs, services or node vCPUs."
        return 1
    fi

    if (( after_memory_mib > hard_memory_mib )); then
        log_warn "Batch RAM commitment ($(( (after_memory_mib + 1023) / 1024 )) GiB) exceeds ${BATCH_RAM_HARD_PERCENT}% of physical RAM ($(( (hard_memory_mib + 1023) / 1024 )) GiB). Reduce labs, services or node RAM."
        return 1
    fi

    if (( after_cpu > cpu_ceiling )); then
        log_warn "Batch CPU commitment (${after_cpu} vCPU) exceeds the internal ${BATCH_CPU_OVERCOMMIT_LIMIT}:1 ceiling (${cpu_ceiling} vCPU)."
        batch_overcommit=1
    fi

    if (( after_memory_mib > memory_budget_mib )); then
        log_warn "Batch RAM commitment ($(( (after_memory_mib + 1023) / 1024 )) GiB) exceeds the host VM budget ($(( (memory_budget_mib + 1023) / 1024 )) GiB)."
        batch_overcommit=1
    fi

    management_capacity=$(get_management_network_capacity)
    current_instances=$(( $(count_management_network_instances) + ${BATCH_RESERVED_MGMT_IPS:-0} ))
    if (( management_capacity > 0 && current_instances + requested_vms > management_capacity )); then
        log_warn "The management subnet has approximately ${management_capacity} usable addresses, but existing and requested instances total $((current_instances + requested_vms))."
        return 1
    fi

    if (( batch_overcommit )); then
        log_warn "Proceeding with overcommit can cause swap/OOM if all VMs peak simultaneously."
        confirm_resource_overcommit "Continue anyway with overcommit?" || return 1
        log_info "Continuing with confirmed resource overcommit."
        return 0
    fi

    log_success "Batch CPU, RAM, and management network admission checks passed."
}

confirm_batch_plan() {
    local confirmation=""

    echo ""
    read -p "Type 'yes' to start this sequential batch deployment: " confirmation
    if [[ "$confirmation" != "yes" ]]; then
        echo "Cancelled."
        return 1
    fi
}

cidr_overlaps_inventory() {
    local candidate="$1"
    shift
    local existing_subnet=""

    while IFS= read -r existing_subnet; do
        [[ -z "$existing_subnet" ]] && continue
        if subnets_overlap "$candidate" "$existing_subnet"; then
            return 0
        fi
    done < <(list_host_ipv4_subnets | sort -u)

    for existing_subnet in "$@"; do
        [[ -z "$existing_subnet" ]] && continue
        if subnets_overlap "$candidate" "$existing_subnet"; then
            return 0
        fi
    done

    return 1
}

allocate_batch_microcloud_cidrs() {
    local workspace_name=""
    local workspace_hash=""
    local start_slot="0"
    local offset="0"
    local slot="0"
    local ovn_cidr=""
    local ceph_cidr=""
    local ovn_network_name=""
    local ceph_network_name=""
    local existing_owner=""
    local allocated=false
    local -a reserved_cidrs=()

    BATCH_OVN_UNDERLAY_CIDRS=()
    BATCH_CEPH_GENERAL_CIDRS=()

    for workspace_name in "${BATCH_WORKSPACE_NAMES[@]}"; do
        ovn_network_name=$(resolve_microcloud_plane_network_name "$workspace_name" "ovn")
        ceph_network_name=$(resolve_microcloud_plane_network_name "$workspace_name" "ceph")
        existing_owner=$(lxc network get "$ovn_network_name" user.lab-automation.owner 2>/dev/null || true)

        if [[ "$existing_owner" == "$workspace_name" \
            && "$(lxc network get "$ceph_network_name" user.lab-automation.owner 2>/dev/null || true)" == "$workspace_name" ]]; then
            ovn_cidr=$(lxc network get "$ovn_network_name" user.lab-automation.cidr 2>/dev/null || true)
            ceph_cidr=$(lxc network get "$ceph_network_name" user.lab-automation.cidr 2>/dev/null || true)
            if validate_microcloud_cidr "$ovn_cidr" "$MICROCLOUD_NODE_COUNT" >/dev/null 2>&1 \
                && validate_microcloud_cidr "$ceph_cidr" "$MICROCLOUD_NODE_COUNT" >/dev/null 2>&1; then
                BATCH_OVN_UNDERLAY_CIDRS+=("$ovn_cidr")
                BATCH_CEPH_GENERAL_CIDRS+=("$ceph_cidr")
                reserved_cidrs+=("$ovn_cidr" "$ceph_cidr")
                continue
            fi
        fi

        workspace_hash=$(printf '%s' "$workspace_name" | md5sum | awk '{print $1}')
        start_slot=$((16#${workspace_hash:0:2} % 240 + 10))
        allocated=false

        for ((offset = 0; offset < 240; offset++)); do
            slot=$(( ((start_slot - 10 + offset) % 240) + 10 ))
            ovn_cidr="172.28.${slot}.0/24"
            ceph_cidr="172.29.${slot}.0/24"

            if cidr_overlaps_inventory "$ovn_cidr" "${reserved_cidrs[@]}"; then
                continue
            fi
            if cidr_overlaps_inventory "$ceph_cidr" "${reserved_cidrs[@]}"; then
                continue
            fi
            if subnets_overlap "$ovn_cidr" "$MICROCLOUD_UPLINK_POOL_CIDR" || subnets_overlap "$ceph_cidr" "$MICROCLOUD_UPLINK_POOL_CIDR"; then
                continue
            fi

            BATCH_OVN_UNDERLAY_CIDRS+=("$ovn_cidr")
            BATCH_CEPH_GENERAL_CIDRS+=("$ceph_cidr")
            reserved_cidrs+=("$ovn_cidr" "$ceph_cidr")
            allocated=true
            break
        done

        if [[ "$allocated" != true ]]; then
            log_warn "Could not allocate collision-free OVN and Ceph CIDRs for ${workspace_name}."
            return 1
        fi
    done
}

configure_microcloud_batch_network_mode() {
    local mode_choice=""
    local index=""

    print_section "MicroCloud Network Mode"
    echo "  1) Standard - 2 NICs (default)"
    echo "  2) Fully Segregated - 4 NICs (automatic per-lab CIDRs)"
    echo ""
    read -p "Select network mode [default: 1]: " mode_choice

    case "${mode_choice:-1}" in
        1)
            MICROCLOUD_NETWORK_MODE="standard-2nic"
            BATCH_OVN_UNDERLAY_CIDRS=()
            BATCH_CEPH_GENERAL_CIDRS=()
            ;;
        2)
            MICROCLOUD_NETWORK_MODE="fully-segregated-4nic"
            allocate_batch_microcloud_cidrs
            print_section "Batch Four-NIC Network Plan"
            printf '  %-28s %-20s %s\n' "Lab" "OVN underlay" "Ceph general"
            printf '  %-28s %-20s %s\n' "----------------------------" "--------------------" "--------------------"
            for index in "${!BATCH_WORKSPACE_NAMES[@]}"; do
                printf '  %-28s %-20s %s\n' \
                    "${BATCH_USER_PREFIXES[$index]}" \
                    "${BATCH_OVN_UNDERLAY_CIDRS[$index]}" \
                    "${BATCH_CEPH_GENERAL_CIDRS[$index]}"
            done
            ;;
        *)
            echo "Invalid selection. Choose 1 or 2."
            exit 1
            ;;
    esac
}

assert_instance_sizing_matches() {
    local instance_name="$1"
    local expected_cpu="$2"
    local expected_memory_mib="$3"
    local actual_cpu_raw=""
    local actual_memory_raw=""
    local actual_cpu="0"
    local actual_memory_mib="0"

    if ! lxc info "$instance_name" >/dev/null 2>&1; then
        return 0
    fi

    actual_cpu_raw=$(lxc config get "$instance_name" limits.cpu --expanded 2>/dev/null || true)
    actual_memory_raw=$(lxc config get "$instance_name" limits.memory --expanded 2>/dev/null || true)
    actual_cpu=$(cpu_limit_to_count "$actual_cpu_raw")
    actual_memory_mib=$(memory_limit_to_mib "$actual_memory_raw")

    if (( actual_cpu != expected_cpu || actual_memory_mib != expected_memory_mib )); then
        log_warn "Existing batch node ${instance_name} has ${actual_cpu} vCPU/${actual_memory_mib} MiB; expected ${expected_cpu} vCPU/${expected_memory_mib} MiB."
        return 1
    fi
}

validate_batch_existing_workspaces() {
    local workspace_name=""
    local lxd_prefix=""
    local first_node=""
    local current_count="0"
    local current_cp_count="0"
    local current_worker_count="0"
    local current_network_mode=""
    local eth2_network=""

    for workspace_name in "${BATCH_WORKSPACE_NAMES[@]}"; do
        workspace_exists "$workspace_name" || continue
        lxd_prefix="${workspace_name//_/-}"

        case "$scenario" in
            microcloud)
                current_count=$(list_lxd_instances_by_prefix "${lxd_prefix}-node-" | awk 'NF {count++} END {print count+0}')
                if (( current_count > MICROCLOUD_NODE_COUNT )); then
                    log_warn "Existing batch workspace ${workspace_name} has ${current_count} MicroCloud nodes; requested ${MICROCLOUD_NODE_COUNT}. Use the individual rebuild workflow to shrink it."
                    return 1
                fi

                first_node="${lxd_prefix}-node-1"
                if lxc info "$first_node" >/dev/null 2>&1; then
                    assert_instance_sizing_matches \
                        "$first_node" "$MICROCLOUD_NODE_CPU" "$MICROCLOUD_NODE_MEMORY_MB" \
                        || return 1
                    eth2_network=$(lxc config device get "$first_node" eth2 network 2>/dev/null || true)
                    if [[ -n "$eth2_network" ]]; then
                        current_network_mode="fully-segregated-4nic"
                    else
                        current_network_mode="standard-2nic"
                    fi
                    if [[ "$current_network_mode" != "$MICROCLOUD_NETWORK_MODE" ]]; then
                        log_warn "Existing batch workspace ${workspace_name} uses ${current_network_mode}, but this batch requests ${MICROCLOUD_NETWORK_MODE}. Network mode changes require an individual rebuild."
                        return 1
                    fi
                fi
                ;;
            k8s-snap)
                current_cp_count=$(list_lxd_instances_by_prefix "${lxd_prefix}-cp-" | awk 'NF {count++} END {print count+0}')
                current_worker_count=$(list_lxd_instances_by_prefix "${lxd_prefix}-worker-" | awk 'NF {count++} END {print count+0}')
                if (( current_cp_count > k8s_control_plane_count || current_worker_count > k8s_worker_count )); then
                    log_warn "Existing batch workspace ${workspace_name} is larger than the requested Kubernetes topology. Use the individual rebuild workflow to shrink it."
                    return 1
                fi
                assert_instance_sizing_matches \
                    "${lxd_prefix}-cp-1" "$K8S_CONTROL_PLANE_CPU" "$((K8S_CONTROL_PLANE_MEMORY_GIB * 1024))" \
                    || return 1
                if (( current_worker_count > 0 )); then
                    assert_instance_sizing_matches \
                        "${lxd_prefix}-worker-1" "$K8S_WORKER_CPU" "$((K8S_WORKER_MEMORY_GIB * 1024))" \
                        || return 1
                fi
                ;;
            k8s-juju)
                current_cp_count=$(list_lxd_instances_by_prefix "${lxd_prefix}-cp-" | awk 'NF {count++} END {print count+0}')
                current_worker_count=$(list_lxd_instances_by_prefix "${lxd_prefix}-worker-" | awk 'NF {count++} END {print count+0}')
                if (( current_cp_count > k8s_juju_cp_count || current_worker_count > k8s_juju_worker_count )); then
                    log_warn "Existing batch workspace ${workspace_name} is larger than the requested Juju Kubernetes topology. Use the individual rebuild workflow to shrink it."
                    return 1
                fi
                assert_instance_sizing_matches "${lxd_prefix}-ctrl" 2 4096 || return 1
                assert_instance_sizing_matches \
                    "${lxd_prefix}-cp-1" "$K8S_JUJU_CP_CPU" "$((K8S_JUJU_CP_MEMORY_GIB * 1024))" \
                    || return 1
                if (( current_worker_count > 0 )); then
                    assert_instance_sizing_matches \
                        "${lxd_prefix}-worker-1" "$K8S_JUJU_WORKER_CPU" "$((K8S_JUJU_WORKER_MEMORY_GIB * 1024))" \
                        || return 1
                fi
                ;;
        esac
    done
}

validate_batch_resource_names() {
    local workspace_name=""
    local lxd_prefix=""
    local resource_name=""
    local network_name=""
    local owner=""
    local -A planned_networks=()
    local -a workspace_networks=()

    for workspace_name in "${BATCH_WORKSPACE_NAMES[@]}"; do
        lxd_prefix="${workspace_name//_/-}"

        case "$scenario" in
            microcloud) resource_name="${lxd_prefix}-node-${MICROCLOUD_NODE_COUNT}" ;;
            k8s-snap) resource_name="${lxd_prefix}-cp-${k8s_control_plane_count}" ;;
            k8s-juju) resource_name="${lxd_prefix}-worker-${k8s_juju_worker_count}" ;;
        esac

        if (( ${#resource_name} > 63 )); then
            log_warn "Generated LXD resource name exceeds 63 characters: ${resource_name}"
            return 1
        fi

        if ! workspace_exists "$workspace_name" \
            && [[ -n "$(list_lxd_instances_by_prefix "${lxd_prefix}-" || true)" ]]; then
            log_warn "LXD resources already use prefix ${lxd_prefix}, but workspace ${workspace_name} does not exist. Refusing unsafe adoption."
            return 1
        fi

        [[ "$scenario" == "microcloud" ]] || continue

        workspace_networks=("$(resolve_microcloud_uplink_network_name "$workspace_name")")
        if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
            workspace_networks+=(
                "$(resolve_microcloud_plane_network_name "$workspace_name" "ovn")"
                "$(resolve_microcloud_plane_network_name "$workspace_name" "ceph")"
            )
        fi

        for network_name in "${workspace_networks[@]}"; do
            if [[ -n "${planned_networks[$network_name]:-}" \
                && "${planned_networks[$network_name]}" != "$workspace_name" ]]; then
                log_warn "Batch workspaces ${planned_networks[$network_name]} and ${workspace_name} resolve to the same LXD network name ${network_name}."
                return 1
            fi
            planned_networks["$network_name"]="$workspace_name"

            if lxc network show "$network_name" >/dev/null 2>&1; then
                owner=$(lxc network get "$network_name" user.lab-automation.owner 2>/dev/null || true)
                if [[ "$owner" != "$workspace_name" ]]; then
                    log_warn "Existing LXD network ${network_name} is owned by ${owner:-unknown}, not ${workspace_name}."
                    return 1
                fi
            fi
        done
    done
}

workspace_exists() {
    local workspace_name="$1"
    tofu workspace list | tr -d '* ' | grep -qx "$workspace_name"
}

delete_tofu_workspace() {
    local workspace_name="$1"

    if ! tofu workspace select default >/dev/null 2>&1; then
        log_warn "Could not switch to default workspace before deleting ${workspace_name}."
        return 1
    fi

    if ! tofu workspace delete -force "$workspace_name" >/dev/null 2>&1; then
        log_warn "Could not delete workspace ${workspace_name}. It may still contain state entries."
        return 1
    fi

    if workspace_exists "$workspace_name"; then
        log_warn "Workspace ${workspace_name} still exists after the delete command completed."
        return 1
    fi
}

get_workspace_suffix() {
    local scenario_name="$1"
    local deployment_mode="$2"

    if [[ "$deployment_mode" == "training" ]]; then
        echo "training-${scenario_name}"
    else
        echo "$scenario_name"
    fi
}

get_lab_prefix_from_workspace() {
    local workspace_name="$1"
    local scenario_name="$2"
    local deployment_mode="$3"
    local expected_suffix=""

    expected_suffix="$(get_workspace_suffix "$scenario_name" "$deployment_mode")"
    if [[ "$workspace_name" == *"_${expected_suffix}" ]]; then
        echo "${workspace_name%_${expected_suffix}}"
    else
        # Legacy MicroCloud infra-only workspaces used the full-deployment suffix.
        echo "${workspace_name%_${scenario_name}}"
    fi
}

workspace_is_legacy_microcloud_training() {
    local workspace_name="$1"
    local previous_workspace=""
    local result=1

    [[ "$workspace_name" == *"_microcloud" ]] || return 1

    previous_workspace=$(tofu workspace show 2>/dev/null || echo "default")
    if tofu workspace select "$workspace_name" >/dev/null 2>&1; then
        if tofu state list 2>/dev/null | grep -q '^lxd_volume\.microcloud_local_disks\['; then
            result=0
        fi
        tofu workspace select "$previous_workspace" >/dev/null 2>&1 || true
    fi

    return "$result"
}

list_existing_labs_for_scenario() {
    local scenario_name="$1"
    local deployment_mode="$2"
    local expected_suffix=""
    local workspace_name=""

    expected_suffix="$(get_workspace_suffix "$scenario_name" "$deployment_mode")"

    while IFS= read -r workspace_name; do
        [[ -z "$workspace_name" || "$workspace_name" == "default" ]] && continue

        if [[ "$workspace_name" == *"_${expected_suffix}" ]]; then
            if [[ "$scenario_name" == "microcloud" && "$deployment_mode" == "full" ]] \
                && workspace_is_legacy_microcloud_training "$workspace_name"; then
                continue
            fi
            echo "$workspace_name"
            continue
        fi

        if [[ "$scenario_name" == "microcloud" && "$deployment_mode" == "training" ]] \
            && workspace_is_legacy_microcloud_training "$workspace_name"; then
            echo "$workspace_name"
        fi
    done < <(tofu workspace list | tr -d '* ')
}

parse_workspace_metadata() {
    local workspace_name="$1"
    local workspace_suffix="${workspace_name#*_}"
    local parsed_scenario=""
    local parsed_mode="full"

    if [[ "$workspace_suffix" == training-* ]]; then
        parsed_mode="training"
        workspace_suffix="${workspace_suffix#training-}"
    fi

    case "$workspace_suffix" in
        microcloud|k8s-snap|k8s-juju)
            parsed_scenario="$workspace_suffix"
            ;;
        *)
            return 1
            ;;
    esac

    if [[ "$parsed_scenario" == "microcloud" && "$parsed_mode" == "full" ]] \
        && workspace_is_legacy_microcloud_training "$workspace_name"; then
        parsed_mode="training"
    fi

    printf '%s %s %s\n' "${workspace_name%_*}" "$parsed_scenario" "$parsed_mode"
}

normalize_lab_prefix_input() {
    local raw_input="$1"
    local scenario_name="$2"
    local normalized_input="$raw_input"

    if [[ "$normalized_input" == *"_${scenario_name}" ]]; then
        normalized_input="${normalized_input%_${scenario_name}}"
    fi

    echo "$normalized_input"
}

get_k8s_sizing_from_state() {
    local workspace_name="$1"
    local lxd_prefix="${workspace_name//_/-}"
    local cp_node="${lxd_prefix}-cp-1"
    local worker_node="${lxd_prefix}-worker-1"
    local cp_cpu="2"
    local cp_mem_gib="4"
    local worker_cpu="2"
    local worker_mem_gib="4"
    local mem_raw=""

    cp_cpu=$(lxc config get "$cp_node" limits.cpu 2>/dev/null || echo 2)
    mem_raw=$(lxc config get "$cp_node" limits.memory 2>/dev/null || echo "4GiB")
    cp_mem_gib=$(echo "$mem_raw" | grep -Eo '[0-9]+')

    if lxc info "$worker_node" >/dev/null 2>&1; then
        worker_cpu=$(lxc config get "$worker_node" limits.cpu 2>/dev/null || echo 2)
        mem_raw=$(lxc config get "$worker_node" limits.memory 2>/dev/null || echo "4GiB")
        worker_mem_gib=$(echo "$mem_raw" | grep -Eo '[0-9]+')
    fi

    echo "${cp_cpu} ${cp_mem_gib} ${worker_cpu} ${worker_mem_gib}"
}

get_k8s_topology_from_state() {
    local workspace_name="$1"
    local previous_workspace=""
    local cp_count="0"
    local worker_count="0"

    previous_workspace=$(tofu workspace show 2>/dev/null || echo "default")
    tofu workspace select "$workspace_name" >/dev/null 2>&1

    cp_count=$(tofu state list 2>/dev/null | grep -c '^lxd_instance\.k8s_control_plane_nodes\[' || true)
    worker_count=$(tofu state list 2>/dev/null | grep -c '^lxd_instance\.k8s_worker_nodes\[' || true)

    tofu workspace select "$previous_workspace" >/dev/null 2>&1
    echo "${cp_count} ${worker_count}"
}

get_k8s_juju_topology_from_state() {
    local workspace_name="$1"
    local previous_workspace=""
    local cp_count="0"
    local worker_count="0"

    previous_workspace=$(tofu workspace show 2>/dev/null || echo "default")
    tofu workspace select "$workspace_name" >/dev/null 2>&1

    cp_count=$(tofu state list 2>/dev/null | grep -c '^lxd_instance\.k8s_juju_cp_nodes\[' || true)
    worker_count=$(tofu state list 2>/dev/null | grep -c '^lxd_instance\.k8s_juju_worker_nodes\[' || true)

    tofu workspace select "$previous_workspace" >/dev/null 2>&1
    echo "${cp_count} ${worker_count}"
}

get_microcloud_node_count_from_state() {
    local workspace_name="$1"
    local previous_workspace=""
    local node_count="0"

    previous_workspace=$(tofu workspace show 2>/dev/null || echo "default")
    tofu workspace select "$workspace_name" >/dev/null 2>&1
    node_count=$(tofu state list 2>/dev/null | grep -c '^lxd_instance\.microcloud_nodes\[' || true)
    tofu workspace select "$previous_workspace" >/dev/null 2>&1

    echo "$node_count"
}

# Prints "<cpu>|<memory_mb>|<root_gib>|<ceph_gib>|<local_gib>|<network_mode>|<ovn_cidr>|<ceph_cidr>"
# read from the existing MicroCloud lab's LXD resources so in-place node additions never alter
# existing VMs or disks.
get_microcloud_config_from_state() {
    local workspace_name="$1"
    local lxd_prefix="${workspace_name//_/-}"
    local node1="${lxd_prefix}-node-1"
    local profile_name="${lxd_prefix}-iac-base"
    local ceph1="${lxd_prefix}-ceph-1"
    local local1="${lxd_prefix}-local-1"
    local cpu_raw="" mem_raw="" root_raw="" ceph_raw="" local_raw=""
    local cpu="2" memory_mb="4096" root_gib="40" ceph_gib="50" local_gib="20"
    local eth2_net="" ovn_net="" ceph_net="" network_mode="standard-2nic" ovn_cidr="" ceph_cidr=""

    cpu_raw="$(lxc config get "$node1" limits.cpu 2>/dev/null || true)"
    if [[ -n "$cpu_raw" ]]; then
        cpu="$(cpu_limit_to_count "$cpu_raw" 2>/dev/null || echo 2)"
    fi
    mem_raw="$(lxc config get "$node1" limits.memory 2>/dev/null || true)"
    if [[ -n "$mem_raw" ]]; then
        memory_mb="$(memory_limit_to_mib "$mem_raw" 2>/dev/null || echo 4096)"
    fi
    root_raw="$(lxc profile device get "$profile_name" root size 2>/dev/null || true)"
    if [[ "$root_raw" =~ ^([1-9][0-9]*) ]]; then
        root_gib="${BASH_REMATCH[1]}"
    fi
    if [[ -n "${LXD_STORAGE_POOL:-}" ]]; then
        ceph_raw="$(lxc storage volume get "$LXD_STORAGE_POOL" "$ceph1" size 2>/dev/null || true)"
        if [[ "$ceph_raw" =~ ^([1-9][0-9]*) ]]; then
            ceph_gib="${BASH_REMATCH[1]}"
        fi
        local_raw="$(lxc storage volume get "$LXD_STORAGE_POOL" "$local1" size 2>/dev/null || true)"
        if [[ "$local_raw" =~ ^([1-9][0-9]*) ]]; then
            local_gib="${BASH_REMATCH[1]}"
        fi
    fi

    eth2_net="$(lxc config device get "$node1" eth2 network 2>/dev/null || true)"
    ovn_net="$(resolve_microcloud_plane_network_name "$workspace_name" "ovn")"
    ceph_net="$(resolve_microcloud_plane_network_name "$workspace_name" "ceph")"
    if [[ -n "$eth2_net" ]] || {
        [[ "$(lxc network get "$ovn_net" user.lab-automation.owner 2>/dev/null || true)" == "$workspace_name" ]] &&
        [[ "$(lxc network get "$ceph_net" user.lab-automation.owner 2>/dev/null || true)" == "$workspace_name" ]]
    }; then
        network_mode="fully-segregated-4nic"
        ovn_cidr="$(lxc network get "$ovn_net" user.lab-automation.cidr 2>/dev/null || true)"
        ceph_cidr="$(lxc network get "$ceph_net" user.lab-automation.cidr 2>/dev/null || true)"
    fi

    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$cpu" "$memory_mb" "$root_gib" "$ceph_gib" "$local_gib" \
        "$network_mode" "$ovn_cidr" "$ceph_cidr"
}

LAB_PRO_DETACH_PY='
import json, shutil, subprocess, sys
if shutil.which("pro") is None:
    print("no-pro")
    sys.exit(0)
try:
    p = subprocess.run(["pro", "api", "u.pro.status.is_attached.v1"], capture_output=True, text=True, timeout=15)
except subprocess.TimeoutExpired:
    print("timeout")
    sys.exit(1)
if p.returncode != 0:
    print("no-pro")
    sys.exit(0)
try:
    attached = bool(json.loads(p.stdout)["data"]["attributes"]["is_attached"])
except Exception:
    print("no-pro")
    sys.exit(0)
if not attached:
    print("not attached")
    sys.exit(0)
try:
    d = subprocess.run(["pro", "detach", "--assume-yes"], capture_output=True, text=True, timeout=25)
except subprocess.TimeoutExpired:
    print("timeout")
    sys.exit(1)
print("detached" if d.returncode == 0 else "detach-failed")
sys.exit(0 if d.returncode == 0 else 1)
'

# Best-effort Ubuntu Pro detach across running VMs of a workspace before teardown or rebuild,
# preventing destroyed training/demo nodes from holding onto Ubuntu Pro token seats.
detach_ubuntu_pro_from_workspace() {
    local env_name="$1"
    local lxd_prefix="${env_name//_/-}-"
    local line="" inst="" status="" result=""
    local -a vm_lines=()

    command -v lxc >/dev/null 2>&1 || return 0
    mapfile -t vm_lines < <(lxc list "local:^${lxd_prefix}" -c ns -f csv 2>/dev/null || true)
    for line in "${vm_lines[@]}"; do
        IFS=, read -r inst status <<< "$line"
        [[ -n "$inst" && "$status" == "RUNNING" ]] || continue
        result="$(lxc exec "local:${inst}" -- python3 -c "$LAB_PRO_DETACH_PY" </dev/null 2>/dev/null | cat)" || true
        case "$result" in
            detached)
                log_info "Ubuntu Pro detached from ${inst}."
                ;;
            "not attached" | "no-pro" | "")
                ;;
            detach-failed)
                log_warn "Could not detach Ubuntu Pro from ${inst}; check https://ubuntu.com/pro/dashboard."
                ;;
            timeout)
                log_warn "Timed out detaching Ubuntu Pro on ${inst}; if it was attached, check https://ubuntu.com/pro/dashboard."
                ;;
        esac
    done
}

destroy_environment() {
    local env_name="$1"
    local env_prefix="$2"
    local env_scenario="$3"
    local env_k8s_cp_count="${4:-3}"
    local env_k8s_worker_count="${5:-1}"
    local env_deployment_mode="${6:-full}"
    local env_microcloud_node_count="${7:-3}"
    local env_microcloud_infra_only="false"
    local env_microcloud_network_mode="standard-2nic"
    local env_ovn_underlay_network_name=""
    local env_ceph_network_name=""
    local env_ovn_underlay_cidr=""
    local env_ceph_general_cidr=""

    if [[ "$env_deployment_mode" == "training" ]]; then
        env_microcloud_infra_only="true"
    fi

    tofu workspace select "$env_name" >/dev/null 2>&1

    if [[ "$env_scenario" == "microcloud" ]]; then
        tag_legacy_microcloud_uplink_if_safe "$env_name"
        env_ovn_underlay_network_name=$(resolve_microcloud_plane_network_name "$env_name" "ovn")
        env_ceph_network_name=$(resolve_microcloud_plane_network_name "$env_name" "ceph")
        if [[ "$(lxc network get "$env_ovn_underlay_network_name" user.lab-automation.owner 2>/dev/null || true)" == "$env_name" \
            && "$(lxc network get "$env_ceph_network_name" user.lab-automation.owner 2>/dev/null || true)" == "$env_name" ]]; then
            env_ovn_underlay_cidr=$(lxc network get "$env_ovn_underlay_network_name" user.lab-automation.cidr 2>/dev/null || true)
            env_ceph_general_cidr=$(lxc network get "$env_ceph_network_name" user.lab-automation.cidr 2>/dev/null || true)
            if validate_microcloud_cidr "$env_ovn_underlay_cidr" "$env_microcloud_node_count" >/dev/null 2>&1 \
                && validate_microcloud_cidr "$env_ceph_general_cidr" "$env_microcloud_node_count" >/dev/null 2>&1; then
                env_microcloud_network_mode="fully-segregated-4nic"
            else
                log_warn "Four-NIC network metadata for ${env_name} is incomplete; using compatibility defaults for destroy."
                env_ovn_underlay_cidr=""
                env_ceph_general_cidr=""
            fi
        fi
    fi

    destroy_args=(
        -auto-approve
        -var="user_prefix=${env_prefix}"
        -var="scenario=${env_scenario}"
    )

    if [[ "$env_scenario" == "k8s-snap" ]]; then
        destroy_args+=(
            -var="k8s_control_plane_count=${env_k8s_cp_count}"
            -var="k8s_worker_count=${env_k8s_worker_count}"
        )
    fi

    if [[ "$env_scenario" == "k8s-juju" ]]; then
        destroy_args+=(
            -var="k8s_juju_cp_count=${env_k8s_cp_count}"
            -var="k8s_juju_worker_count=${env_k8s_worker_count}"
        )
    fi

    if [[ "$env_scenario" == "microcloud" ]]; then
        destroy_args+=(
            -var="microcloud_node_count=${env_microcloud_node_count}"
            -var="microcloud_infra_only=${env_microcloud_infra_only}"
            -var="microcloud_uplink_network_name=$(resolve_microcloud_uplink_network_name "$env_name")"
            -var="microcloud_network_mode=${env_microcloud_network_mode}"
            -var="microcloud_ovn_underlay_network_name=${env_ovn_underlay_network_name}"
            -var="microcloud_ceph_network_name=${env_ceph_network_name}"
            -var="microcloud_ovn_underlay_cidr=${env_ovn_underlay_cidr}"
            -var="microcloud_ceph_general_cidr=${env_ceph_general_cidr}"
        )
    fi

    detach_ubuntu_pro_from_workspace "$env_name"

    tofu destroy "${destroy_args[@]}"

    if [[ "$env_scenario" == "microcloud" ]]; then
        cleanup_microcloud_orphans "$env_name"
    fi

    if ! delete_tofu_workspace "$env_name"; then
        return 1
    fi

    rm -f "inventory_${env_name}.yaml"
}

cleanup_microcloud_orphans() {
    local env_name="$1"
    local lxd_prefix="${env_name//_/-}"
    local uplink_network_legacy="mc-${lxd_prefix:0:8}-up"
    local uplink_network_name=""
    local ovn_underlay_network_name=""
    local ceph_network_name=""
    local profile_name="${lxd_prefix}-iac-base"
    local storage_pool="${LXD_STORAGE_POOL}"

    uplink_network_name=$(resolve_microcloud_uplink_network_name "$env_name")
    ovn_underlay_network_name=$(resolve_microcloud_plane_network_name "$env_name" "ovn")
    ceph_network_name=$(resolve_microcloud_plane_network_name "$env_name" "ceph")

    # If provider state is inconsistent, these resources can remain orphaned.
    for ((i = 1; i <= MICROCLOUD_MAX_NODES; i++)); do
        lxc delete -f "${lxd_prefix}-node-${i}" >/dev/null 2>&1 || true
    done

    for ((i = 1; i <= MICROCLOUD_MAX_NODES; i++)); do
        lxc storage volume delete "$storage_pool" "${lxd_prefix}-ceph-${i}" >/dev/null 2>&1 || true
    done

    for ((i = 1; i <= MICROCLOUD_MAX_NODES; i++)); do
        lxc storage volume delete "$storage_pool" "${lxd_prefix}-local-${i}" >/dev/null 2>&1 || true
    done

    delete_owned_microcloud_network "$uplink_network_name" "$env_name"
    delete_owned_microcloud_network "$uplink_network_legacy" "$env_name"
    delete_owned_microcloud_network "$ovn_underlay_network_name" "$env_name"
    delete_owned_microcloud_network "$ceph_network_name" "$env_name"
    lxc profile delete "$profile_name" >/dev/null 2>&1 || true
}

reconcile_microcloud_orphans_with_state() {
    local env_name="$1"
    local lxd_prefix="${env_name//_/-}"
    local profile_name="${lxd_prefix}-iac-base"
    local storage_pool="${LXD_STORAGE_POOL}"
    local state_list=""

    state_list=$(tofu state list 2>/dev/null || true)

    # Never auto-delete networks when not tracked in state.
    # Name-based deletion can remove another lab's live network.

    if ! grep -q '^lxd_profile\.lab_base$' <<< "$state_list"; then
        if lxc profile show "$profile_name" >/dev/null 2>&1; then
            log_warn "Removing orphan profile not tracked in state: ${profile_name}"
            lxc profile delete "$profile_name" >/dev/null 2>&1 || true
        fi
    fi

    for ((i = 0; i < MICROCLOUD_MAX_NODES; i++)); do
        local idx=$((i + 1))
        local vol_name="${lxd_prefix}-ceph-${idx}"
        local local_vol_name="${lxd_prefix}-local-${idx}"
        local node_name="${lxd_prefix}-node-${idx}"

        if ! grep -q "^lxd_volume\\.microcloud_ceph_disks\\[${i}\\]$" <<< "$state_list"; then
            if lxc storage volume show "$storage_pool" "$vol_name" >/dev/null 2>&1; then
                log_warn "Removing orphan volume not tracked in state: ${storage_pool}/${vol_name}"
                lxc storage volume delete "$storage_pool" "$vol_name" >/dev/null 2>&1 || true
            fi
        fi

        if ! grep -q "^lxd_volume\\.microcloud_local_disks\\[${i}\\]$" <<< "$state_list"; then
            if lxc storage volume show "$storage_pool" "$local_vol_name" >/dev/null 2>&1; then
                log_warn "Removing orphan volume not tracked in state: ${storage_pool}/${local_vol_name}"
                lxc storage volume delete "$storage_pool" "$local_vol_name" >/dev/null 2>&1 || true
            fi
        fi

        if ! grep -q "^lxd_instance\\.microcloud_nodes\\[${i}\\]$" <<< "$state_list"; then
            if lxc info "$node_name" >/dev/null 2>&1; then
                log_warn "Removing orphan instance not tracked in state: ${node_name}"
                lxc delete -f "$node_name" >/dev/null 2>&1 || true
            fi
        fi
    done
}

get_node_primary_ip() {
    local node="$1"
    local ip=""
    local lxc_row=""

    ip=$(lxc exec "$node" -- sh -c "ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if(\$i==\"src\") {print \$(i+1); exit}}'" 2>/dev/null || true)
    ip="$(echo "$ip" | tr -d '[:space:]')"

    if [[ -z "$ip" ]]; then
        lxc_row=$(lxc list --format csv 2>/dev/null | awk -F',' -v node="$node" '$1==node {print; exit}')
        ip=$(echo "$lxc_row" | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1)
    fi

    echo "$ip"
}

list_lxd_instances_by_prefix() {
    local prefix="$1"

    lxc list --format csv 2>/dev/null | awk -F',' -v prefix="$prefix" 'index($1, prefix) == 1 {print $1}'
}

resolve_microcloud_uplink_network_name() {
    local ws_name="$1"
    local lxd_prefix="${ws_name//_/-}"
    local uplink_hash=""

    uplink_hash=$(printf '%s' "$lxd_prefix" | md5sum | awk '{print $1}')
    echo "mc-${lxd_prefix:0:4}-${uplink_hash:0:4}-up"
}

resolve_microcloud_plane_network_name() {
    local ws_name="$1"
    local plane="$2"
    local plane_suffix=""
    local lxd_prefix="${ws_name//_/-}"
    local network_hash=""

    case "$plane" in
        ovn) plane_suffix="ov" ;;
        ceph) plane_suffix="ce" ;;
        *)
            log_warn "Unknown MicroCloud network plane: ${plane}"
            return 1
            ;;
    esac

    network_hash=$(printf '%s' "$lxd_prefix" | md5sum | awk '{print $1}')
    echo "mc-${lxd_prefix:0:4}-${network_hash:0:4}-${plane_suffix}"
}

microcloud_uplink_gateway() {
    local cidr="$1"

    echo "$(cidr_host_address "$cidr" 1)/${cidr#*/}"
}

microcloud_uplink_ovn_range() {
    local cidr="$1"

    echo "$(cidr_host_address "$cidr" 100)-$(cidr_host_address "$cidr" 200)"
}

# Addresses that network forwards and load balancers may use (UPLINK ipv4.routes).
microcloud_uplink_forward_routes() {
    local cidr="$1"

    echo "$(cidr_host_address "$cidr" 224)/27"
}

get_microcloud_uplink_cidr() {
    local ws_name="$1"

    lxc network get "$(resolve_microcloud_uplink_network_name "$ws_name")" user.lab-automation.cidr 2>/dev/null || true
}

resolve_microcloud_uplink_cidr() {
    local ws_name="$1"
    shift
    local network_name=""
    local owner=""
    local workspace_hash=""
    local start_slot="0"
    local offset="0"
    local candidate=""

    network_name="$(resolve_microcloud_uplink_network_name "$ws_name")"
    if lxc network show "$network_name" >/dev/null 2>&1; then
        owner=$(lxc network get "$network_name" user.lab-automation.owner 2>/dev/null || true)
        if [[ "$owner" == "$ws_name" ]]; then
            # Reuse the recorded subnet. Labs created before per-lab uplink
            # subnets have none and keep their IP-free uplink bridge.
            lxc network get "$network_name" user.lab-automation.cidr 2>/dev/null || true
            return 0
        fi
    fi

    workspace_hash=$(printf '%s' "$ws_name" | md5sum | awk '{print $1}')
    start_slot=$((16#${workspace_hash:0:2}))
    for ((offset = 0; offset < 256; offset++)); do
        candidate="${MICROCLOUD_UPLINK_POOL_PREFIX}.$(( (start_slot + offset) % 256 )).0/24"
        if cidr_overlaps_inventory "$candidate" "$@"; then
            continue
        fi
        echo "$candidate"
        return 0
    done

    log_warn "No free /24 left in the OVN uplink pool ${MICROCLOUD_UPLINK_POOL_CIDR}." >&2
    return 1
}

ensure_owned_microcloud_network() {
    local network_name="$1"
    local env_name="$2"
    local network_role="$3"
    local network_cidr="${4:-}"
    local owner=""
    local existing_role=""
    local network_type=""
    local ipv4_address=""
    local ipv6_address=""
    local existing_cidr=""
    local expected_ipv4="none"
    local -a create_args=()

    if [[ "$network_role" == "ovn-uplink" && -n "$network_cidr" ]]; then
        expected_ipv4="$(microcloud_uplink_gateway "$network_cidr")"
    fi

    if lxc network show "$network_name" >/dev/null 2>&1; then
        owner=$(lxc network get "$network_name" user.lab-automation.owner 2>/dev/null || true)
        existing_role=$(lxc network get "$network_name" user.lab-automation.role 2>/dev/null || true)
        network_type=$(lxc network show "$network_name" 2>/dev/null | awk -F': ' '$1 == "type" {print $2; exit}')
        ipv4_address=$(lxc network get "$network_name" ipv4.address 2>/dev/null || true)
        ipv6_address=$(lxc network get "$network_name" ipv6.address 2>/dev/null || true)
        existing_cidr=$(lxc network get "$network_name" user.lab-automation.cidr 2>/dev/null || true)

        if [[ "$owner" != "$env_name" || "$existing_role" != "$network_role" ]]; then
            log_warn "Refusing to reuse unowned LXD network ${network_name}."
            log_warn "Expected owner=${env_name}, role=${network_role}; found owner=${owner:-unset}, role=${existing_role:-unset}."
            exit 1
        fi
        if [[ "$network_type" != "bridge" || "$ipv4_address" != "$expected_ipv4" || "$ipv6_address" != "none" ]]; then
            if [[ "$expected_ipv4" == "none" ]]; then
                log_warn "Owned network ${network_name} is not an IP-free LXD bridge."
            else
                log_warn "Owned network ${network_name} is not an LXD bridge with gateway ${expected_ipv4}."
            fi
            exit 1
        fi
        if [[ "$existing_cidr" != "$network_cidr" ]]; then
            log_warn "Owned network ${network_name} has CIDR metadata ${existing_cidr:-unset}; expected ${network_cidr:-unset}."
            exit 1
        fi
        return
    fi

    create_args=(
        --type=bridge
        "ipv4.address=${expected_ipv4}"
        ipv6.address=none
        "user.lab-automation.owner=${env_name}"
        "user.lab-automation.role=${network_role}"
    )
    if [[ "$expected_ipv4" != "none" ]]; then
        log_info "Creating MicroCloud ${network_role} network: ${network_name} (gateway ${expected_ipv4} with NAT)"
        create_args+=(ipv4.nat=true ipv4.dhcp=false)
    else
        log_info "Creating MicroCloud ${network_role} network: ${network_name}"
    fi
    if [[ -n "$network_cidr" ]]; then
        create_args+=("user.lab-automation.cidr=${network_cidr}")
    fi
    lxc network create "$network_name" "${create_args[@]}"
}

tag_legacy_microcloud_uplink_if_safe() {
    local env_name="$1"
    local lxd_prefix="${env_name//_/-}"
    local current_name=""
    local legacy_name="mc-${lxd_prefix:0:8}-up"
    local network_name=""
    local owner=""
    local network_type=""
    local ipv4_address=""
    local ipv6_address=""
    local attached_node=""
    local attached_count="0"
    local safe_to_tag=true

    current_name=$(resolve_microcloud_uplink_network_name "$env_name")

    for network_name in "$current_name" "$legacy_name"; do
        [[ "$network_name" == "$current_name" || "$legacy_name" != "$current_name" ]] || continue
        lxc network show "$network_name" >/dev/null 2>&1 || continue

        owner=$(lxc network get "$network_name" user.lab-automation.owner 2>/dev/null || true)
        [[ "$owner" == "$env_name" ]] && continue
        if [[ -n "$owner" ]]; then
            log_warn "Network ${network_name} is owned by ${owner}; it will not be adopted or removed."
            continue
        fi

        network_type=$(lxc network show "$network_name" 2>/dev/null | awk -F': ' '$1 == "type" {print $2; exit}')
        ipv4_address=$(lxc network get "$network_name" ipv4.address 2>/dev/null || true)
        ipv6_address=$(lxc network get "$network_name" ipv6.address 2>/dev/null || true)
        if [[ "$network_type" != "bridge" || "$ipv4_address" != "none" || "$ipv6_address" != "none" ]]; then
            log_warn "Legacy network ${network_name} does not match the expected IP-free bridge shape; leaving it untouched."
            continue
        fi

        attached_count=0
        safe_to_tag=true
        while IFS= read -r attached_node; do
            [[ -z "$attached_node" ]] && continue
            attached_count=$((attached_count + 1))
            if [[ "$attached_node" != "${lxd_prefix}-node-"* ]]; then
                safe_to_tag=false
            fi
        done < <(
            lxc network show "$network_name" 2>/dev/null \
                | sed -n 's|^[[:space:]]*-[[:space:]]*/1.0/instances/\([^/?]*\).*|\1|p'
        )

        if [[ "$safe_to_tag" == true && "$attached_count" -gt 0 ]]; then
            log_info "Tagging legacy MicroCloud uplink network for safe cleanup: ${network_name}"
            lxc network set "$network_name" user.lab-automation.owner "$env_name"
            lxc network set "$network_name" user.lab-automation.role "ovn-uplink"
        else
            log_warn "Legacy network ${network_name} cannot be safely attributed to ${env_name}; leaving it untouched."
        fi
    done
}

delete_owned_microcloud_network() {
    local network_name="$1"
    local env_name="$2"
    local owner=""

    if ! lxc network show "$network_name" >/dev/null 2>&1; then
        return 0
    fi

    owner=$(lxc network get "$network_name" user.lab-automation.owner 2>/dev/null || true)
    if [[ "$owner" != "$env_name" ]]; then
        log_warn "Skipping network cleanup for ${network_name}: owner is ${owner:-unset}, expected ${env_name}."
        return 0
    fi

    if lxc network delete "$network_name" >/dev/null 2>&1; then
        log_info "Removed owned MicroCloud network: ${network_name}"
    else
        log_warn "Could not remove owned MicroCloud network ${network_name}; check whether it is still in use."
    fi

    return 0
}

microcloud_network_mode_label() {
    if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
        echo "Fully Segregated - 4 NICs"
    else
        echo "Standard - 2 NICs"
    fi
}

get_guest_interface_for_device() {
    local node="$1"
    local device="$2"
    local mac=""

    mac=$(lxc config device get "$node" "$device" hwaddr 2>/dev/null || true)
    if [[ -z "$mac" ]]; then
        echo ""
        return
    fi

    lxc exec "$node" -- ip -o link show 2>/dev/null \
        | awk -F': ' -v mac="$mac" 'tolower($0) ~ tolower(mac) {print $2; exit}' \
        || true
}

verify_microcloud_network_planes() {
    local ws_name="$1"
    local node_count="$2"
    local start_node="${3:-${MICROCLOUD_VERIFY_START_NODE:-1}}"
    local lxd_prefix="${ws_name//_/-}"
    local node=""
    local iface=""
    local plane=""
    local cidr=""
    local expected_ip=""
    local actual_ip=""
    local peer_ip=""
    local route=""
    local default_route=""
    local management_iface=""
    local uplink_iface=""
    local uplink_state=""

    (( start_node < 1 )) && start_node=1

    print_section "MicroCloud Network Validation"
    if (( start_node > node_count )); then
        log_info "Existing MicroCloud node count is unchanged (${node_count} nodes); skipping raw pre-OVN interface checks."
    fi
    for ((i = start_node; i <= node_count; i++)); do
        node="${lxd_prefix}-node-${i}"
        log_info "Waiting for $(microcloud_network_mode_label) configuration on ${node}..."
        if ! lxc exec "$node" -- cloud-init status --wait >/dev/null; then
            log_warn "cloud-init did not complete successfully on ${node}."
            exit 1
        fi

        management_iface=$(get_guest_interface_for_device "$node" "eth0")
        uplink_iface=$(get_guest_interface_for_device "$node" "eth1")
        if [[ -z "$management_iface" || -z "$uplink_iface" ]]; then
            log_warn "Could not map the management and OVN uplink devices by MAC address on ${node}."
            exit 1
        fi

        if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
            for iface in ovn-underlay ceph-general; do
                if ! lxc exec "$node" -- ip link show dev "$iface" >/dev/null 2>&1; then
                    log_warn "Expected interface ${iface} is missing on ${node}."
                    exit 1
                fi
            done
        fi

        for iface in "$management_iface" "$uplink_iface"; do
            if ! lxc exec "$node" -- ip link show dev "$iface" >/dev/null 2>&1; then
                log_warn "Expected interface ${iface} is missing on ${node}."
                exit 1
            fi
        done

        uplink_state=$(lxc exec "$node" -- ip -br link show dev "$uplink_iface" 2>/dev/null | awk '{print $2}')
        if [[ "$uplink_state" != "UP" ]]; then
            log_warn "OVN uplink ${uplink_iface} is ${uplink_state:-unavailable}, expected UP on ${node}."
            exit 1
        fi

        if lxc exec "$node" -- ip -o addr show dev "$uplink_iface" | grep -Eq 'inet6? '; then
            log_warn "OVN uplink ${uplink_iface} unexpectedly has an IP address on ${node}."
            exit 1
        fi

        default_route=$(lxc exec "$node" -- ip -4 route show default 2>/dev/null || true)
        if [[ "$default_route" != *" dev ${management_iface}"* ]]; then
            log_warn "The default route on ${node} is not carried by ${management_iface}."
            exit 1
        fi

        [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]] || continue

        for plane in ovn-underlay ceph-general; do
            if [[ "$plane" == "ovn-underlay" ]]; then
                cidr="$MICROCLOUD_OVN_UNDERLAY_CIDR"
            else
                cidr="$MICROCLOUD_CEPH_GENERAL_CIDR"
            fi

            expected_ip=$(cidr_host_address "$cidr" $((i + 9)))
            actual_ip=$(
                lxc exec "$node" -- ip -4 -o addr show dev "$plane" scope global 2>/dev/null \
                    | awk '{split($4, address, "/"); print address[1]; exit}'
            )
            if [[ "$actual_ip" != "$expected_ip" ]]; then
                log_warn "${node} ${plane} has ${actual_ip:-no IPv4 address}; expected ${expected_ip}."
                exit 1
            fi
        done
    done

    if [[ "$MICROCLOUD_NETWORK_MODE" == "standard-2nic" ]]; then
        log_success "All MicroCloud nodes have an UP, IP-free Standard OVN uplink and a management default route."
        return
    fi

    for ((i = 1; i <= node_count; i++)); do
        node="${lxd_prefix}-node-${i}"
        for plane in ovn-underlay ceph-general; do
            if [[ "$plane" == "ovn-underlay" ]]; then
                cidr="$MICROCLOUD_OVN_UNDERLAY_CIDR"
            else
                cidr="$MICROCLOUD_CEPH_GENERAL_CIDR"
            fi
            expected_ip=$(cidr_host_address "$cidr" $((i + 9)))

            for ((j = 1; j <= node_count; j++)); do
                ((i == j)) && continue
                peer_ip=$(cidr_host_address "$cidr" $((j + 9)))
                route=$(lxc exec "$node" -- ip -4 route get "$peer_ip" 2>/dev/null || true)
                if [[ "$route" != *" dev ${plane}"* || "$route" != *" src ${expected_ip}"* ]]; then
                    log_warn "${node} has no ${plane} route to ${peer_ip} with source ${expected_ip}."
                    exit 1
                fi
                if ! lxc exec "$node" -- ping -I "$plane" -c 1 -W 2 "$peer_ip" >/dev/null; then
                    log_warn "${node} cannot reach ${peer_ip} over ${plane}."
                    exit 1
                fi
            done
        done
    done

    log_success "All MicroCloud nodes have persistent four-NIC addressing and all-to-all plane connectivity."
}

print_microcloud_summary() {
    local ws_name="$1"
    local lxd_prefix="${ws_name//_/-}"
    local uplink_cidr=""
    local first_node=""
    local health="UNKNOWN"
    local ip=""

    mapfile -t nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-node-" || true)

    if [[ ${#nodes[@]} -eq 0 ]]; then
        log_warn "Could not find MicroCloud nodes for summary output."
        return
    fi

    first_node="${nodes[0]}"
    health=$(lxc exec "$first_node" -- microcloud status 2>/dev/null | awk '/Status:/ {print $2; exit}')
    health="${health:-UNKNOWN}"

    print_section "MicroCloud Deployment Summary"
    ui_card_open "$ws_name" "MicroCloud · ${#nodes[@]} nodes · ${health}"
    ui_card_kv "Cluster health" "$health"
    ui_card_kv "Node count" "${#nodes[@]}"
    ui_card_kv "Network mode" "$(microcloud_network_mode_label)"
    if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
        ui_card_kv "OVN underlay" "$MICROCLOUD_OVN_UNDERLAY_CIDR"
        ui_card_kv "Ceph general" "$MICROCLOUD_CEPH_GENERAL_CIDR"
    fi
    uplink_cidr="$(get_microcloud_uplink_cidr "$ws_name")"
    if [[ -n "$uplink_cidr" ]]; then
        ui_card_kv "OVN uplink subnet" "${uplink_cidr} (gw $(microcloud_uplink_gateway "$uplink_cidr"))"
        ui_card_kv "Forward/LB routes" "$(microcloud_uplink_forward_routes "$uplink_cidr") (UPLINK ipv4.routes)"
    fi
    ui_card_kv "UI port" "8443"
    ui_card_blank
    ui_card_sub "Cluster Nodes"
    if ui_tty; then
        printf '  %b│%b    %b%-26s %-16s %s%b\n' "$CYAN" "$NC" "$DIM" "NODE" "IP" "UI" "$NC"
    else
        printf '  │    %-26s %-16s %s\n' "NODE" "IP" "UI"
    fi

    for node in "${nodes[@]}"; do
        ip=$(get_node_primary_ip "$node")
        ip="${ip:-N/A}"
        if [[ "$ip" == "N/A" ]]; then
            if ui_tty; then
                printf '  %b│%b    %-26s %-16s %s\n' "$CYAN" "$NC" "$node" "$ip" "-"
            else
                printf '  │    %-26s %-16s %s\n' "$node" "$ip" "-"
            fi
        else
            if ui_tty; then
                printf '  %b│%b    %-26s %-16s %b%s%b\n' "$CYAN" "$NC" "$node" "$ip" "$CYAN" "https://${ip}:8443" "$NC"
            else
                printf '  │    %-26s %-16s %s\n' "$node" "$ip" "https://${ip}:8443"
            fi
        fi
    done
    ui_card_close
}

print_microcloud_infra_summary() {
    local ws_name="$1"
    local lxd_prefix="${ws_name//_/-}"
    local uplink_cidr=""
    local ip=""

    mapfile -t nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-node-" || true)

    if [[ ${#nodes[@]} -eq 0 ]]; then
        log_warn "Could not find MicroCloud nodes for summary output."
        return
    fi

    print_section "MicroCloud Training Lab Summary"
    ui_card_open "$ws_name" "MicroCloud training · ${#nodes[@]} nodes"
    ui_card_kv "Deployment type" "Training / Infrastructure Only"
    ui_card_kv "Node count" "${#nodes[@]}"
    ui_card_kv "Network mode" "$(microcloud_network_mode_label)"
    if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
        ui_card_kv "OVN underlay" "$MICROCLOUD_OVN_UNDERLAY_CIDR"
        ui_card_kv "Ceph general" "$MICROCLOUD_CEPH_GENERAL_CIDR"
    fi
    ui_card_kv "MicroCloud snaps" "Not installed (student task)"
    ui_card_kv "Cluster init" "Not performed (student task)"
    ui_card_kv "Local storage disk" "${MICROCLOUD_LOCAL_DISK_GIB} GB per node (third disk)"
    uplink_cidr="$(get_microcloud_uplink_cidr "$ws_name")"
    if [[ -n "$uplink_cidr" ]]; then
        ui_card_blank
        ui_card_sub "OVN Uplink Values (for 'microcloud init')"
        ui_card_sub_kv "Gateway (CIDR)" "$(microcloud_uplink_gateway "$uplink_cidr")"
        ui_card_sub_kv "First IPv4" "$(microcloud_uplink_ovn_range "$uplink_cidr" | cut -d- -f1)"
        ui_card_sub_kv "Last IPv4" "$(microcloud_uplink_ovn_range "$uplink_cidr" | cut -d- -f2)"
        ui_card_sub_kv "DNS server" "$MICROCLOUD_UPLINK_DNS"
        ui_card_blank
        ui_card_sub "Network Forwards (after 'microcloud init')"
        ui_card_sub_kv "Command" "lxc network set UPLINK ipv4.routes=$(microcloud_uplink_forward_routes "$uplink_cidr")"
    fi
    ui_card_blank
    ui_card_sub "Prepared Lab Nodes"
    if ui_tty; then
        printf '  %b│%b    %b%-26s %-16s %s%b\n' "$CYAN" "$NC" "$DIM" "NODE" "IP" "NEXT STEP" "$NC"
    else
        printf '  │    %-26s %-16s %s\n' "NODE" "IP" "NEXT STEP"
    fi

    for node in "${nodes[@]}"; do
        ip=$(get_node_primary_ip "$node")
        ip="${ip:-N/A}"
        if ui_tty; then
            printf '  %b│%b    %-26s %-16s %s\n' "$CYAN" "$NC" "$node" "$ip" "SSH and install MicroCloud"
        else
            printf '  │    %-26s %-16s %s\n' "$node" "$ip" "SSH and install MicroCloud"
        fi
    done
    ui_card_close
}

list_training_nodes() {
    local ws_name="$1"
    local scenario_name="$2"
    local lxd_prefix="${ws_name//_/-}"

    case "$scenario_name" in
        microcloud)
            list_lxd_instances_by_prefix "${lxd_prefix}-node-"
            ;;
        k8s-snap)
            list_lxd_instances_by_prefix "${lxd_prefix}-cp-"
            list_lxd_instances_by_prefix "${lxd_prefix}-worker-"
            ;;
        k8s-juju)
            if lxc info "${lxd_prefix}-ctrl" >/dev/null 2>&1; then
                echo "${lxd_prefix}-ctrl"
            fi
            list_lxd_instances_by_prefix "${lxd_prefix}-cp-"
            list_lxd_instances_by_prefix "${lxd_prefix}-worker-"
            ;;
    esac
}

verify_training_environment() {
    local ws_name="$1"
    local scenario_name="$2"
    local node=""
    local ip=""
    local attempt="0"
    local ssh_ready=false
    local -a training_nodes=()

    mapfile -t training_nodes < <(list_training_nodes "$ws_name" "$scenario_name")
    if [[ ${#training_nodes[@]} -eq 0 ]]; then
        log_warn "No training nodes were found after infrastructure provisioning."
        exit 1
    fi

    print_section "Training Infrastructure Validation"
    for node in "${training_nodes[@]}"; do
        log_info "Waiting for cloud-init on ${node}..."
        if ! lxc exec "$node" -- cloud-init status --wait >/dev/null; then
            log_warn "cloud-init did not complete successfully on ${node}."
            exit 1
        fi

        ssh_ready=false
        for ((attempt = 1; attempt <= 24; attempt++)); do
            ip=$(get_node_primary_ip "$node")
            if [[ -n "$ip" ]] && ssh \
                -i "$SSH_KEY_PATH" \
                -o BatchMode=yes \
                -o ConnectTimeout=5 \
                -o IdentitiesOnly=yes \
                -o StrictHostKeyChecking=no \
                -o UserKnownHostsFile=/dev/null \
                -o LogLevel=ERROR \
                "ubuntu@${ip}" true; then
                ssh_ready=true
                break
            fi
            sleep 5
        done

        if [[ "$ssh_ready" != true ]]; then
            log_warn "SSH validation failed for ${node} (${ip:-no IP})."
            exit 1
        fi
        log_success "${node} is ready for training access (${ip})."
    done
}

print_k8s_training_summary() {
    local ws_name="$1"
    local scenario_name="$2"
    local lxd_prefix="${ws_name//_/-}"
    local title=""
    local next_step=""
    local node=""
    local role=""
    local ip=""
    local -a training_nodes=()

    if [[ "$scenario_name" == "k8s-snap" ]]; then
        title="Canonical K8s Snap Training Lab Summary"
        next_step="Install Canonical K8s"
    else
        title="Canonical K8s Juju Training Lab Summary"
        next_step="Install Juju and deploy K8s"
    fi

    mapfile -t training_nodes < <(list_training_nodes "$ws_name" "$scenario_name")

    print_section "$title"
    print_kv "Deployment type" "Training / Infrastructure Only"
    print_kv "Node count" "${#training_nodes[@]}"
    print_kv "Kubernetes packages" "Not installed (student task)"
    print_kv "Cluster bootstrap" "Not performed (student task)"
    if [[ "$scenario_name" == "k8s-juju" ]]; then
        print_kv "Juju packages/bootstrap" "Not installed or performed (student task)"
    fi
    echo ""
    printf '  %-34s %-18s %-16s %s\n' "Node" "Role" "IP" "Next Step"
    printf '  %-34s %-18s %-16s %s\n' "----------------------------------" "------------------" "----------------" "------------------------------"

    for node in "${training_nodes[@]}"; do
        case "$node" in
            "${lxd_prefix}-ctrl") role="Juju controller" ;;
            *-cp-*) role="Control plane" ;;
            *-worker-*) role="Worker" ;;
            *) role="Training node" ;;
        esac
        ip=$(get_node_primary_ip "$node")
        printf '  %-34s %-18s %-16s %s\n' "$node" "$role" "${ip:-N/A}" "$next_step"
    done
}

print_k8s_summary() {
    local ws_name="$1"
    local lxd_prefix="${ws_name//_/-}"
    local first_cp=""
    local api_ip=""

    mapfile -t cp_nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-cp-" || true)
    mapfile -t worker_nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-worker-" || true)

    if [[ ${#cp_nodes[@]} -eq 0 ]]; then
        log_warn "Could not find K8s control-plane nodes for summary output."
        return
    fi

    first_cp="${cp_nodes[0]}"
    api_ip="$(get_node_primary_ip "$first_cp")"
    api_ip="${api_ip:-N/A}"

    print_section "Kubernetes Deployment Summary"
    ui_card_open "$ws_name" "Canonical K8s Snap · ${#cp_nodes[@]}cp + ${#worker_nodes[@]}w"
    ui_card_kv "Control-plane nodes" "${#cp_nodes[@]}"
    ui_card_kv "Worker nodes" "${#worker_nodes[@]}"
    ui_card_kv "Kube API endpoint" "https://${api_ip}:6443"
    ui_card_blank
    ui_card_sub "Control-Plane Nodes"

    for node in "${cp_nodes[@]}"; do
        ip=$(get_node_primary_ip "$node")
        ip="${ip:-N/A}"
        ui_card_line "  - ${node} (${ip})"
    done

    if [[ ${#worker_nodes[@]} -gt 0 ]]; then
        ui_card_blank
        ui_card_sub "Worker Nodes"
        for node in "${worker_nodes[@]}"; do
            ip=$(get_node_primary_ip "$node")
            ip="${ip:-N/A}"
            ui_card_line "  - ${node} (${ip})"
        done
    fi

    ui_card_blank
    ui_card_sub "Cluster Node Status"
    if ui_tty; then
        printf '  %b│%b    %b%-30s %-10s %-20s %-15s %s%b\n' \
            "$CYAN" "$NC" "$DIM" "NAME" "STATUS" "ROLES" "INTERNAL IP" "VERSION" "$NC"
    else
        printf '  │    %-30s %-10s %-20s %-15s %s\n' \
            "NAME" "STATUS" "ROLES" "INTERNAL IP" "VERSION"
    fi
    while read -r name status roles age version internal_ip _; do
        [[ -z "${name:-}" ]] && continue
        if ui_tty; then
            printf '  %b│%b    %-30s ' "$CYAN" "$NC" "$name"
            ui_format_state "$status" 10
            printf ' %-20s %-15s %s\n' "$roles" "$internal_ip" "$version"
        else
            printf '  │    %-30s %-10s %-20s %-15s %s\n' "$name" "$status" "$roles" "$internal_ip" "$version"
        fi
    done < <(lxc exec "$first_cp" -- k8s kubectl get nodes -o wide --no-headers)
    ui_card_close
}

print_k8s_juju_summary() {
    local ws_name="$1"
    local lxd_prefix="${ws_name//_/-}"
    local ctrl_node="${lxd_prefix}-ctrl"
    local first_cp=""
    local api_ip=""

    mapfile -t cp_nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-cp-" || true)
    mapfile -t worker_nodes < <(list_lxd_instances_by_prefix "${lxd_prefix}-worker-" || true)

    ctrl_ip=$(get_node_primary_ip "$ctrl_node")
    print_section "K8s Juju Deployment Summary"
    ui_card_open "$ws_name" "Canonical K8s Juju · 1 ctrl + ${#cp_nodes[@]}cp + ${#worker_nodes[@]}w"
    ui_card_kv "Juju controller VM" "$ctrl_node"
    ui_card_kv "Juju controller IP" "${ctrl_ip:-N/A}"
    ui_card_kv "Control-plane nodes" "${#cp_nodes[@]}"
    ui_card_kv "Worker nodes" "${#worker_nodes[@]}"
    ui_card_blank
    ui_card_sub "Control-Plane Nodes"
    for node in "${cp_nodes[@]}"; do
        ip=$(get_node_primary_ip "$node")
        ui_card_line "  - ${node} (${ip:-N/A})"
    done

    if [[ ${#worker_nodes[@]} -gt 0 ]]; then
        ui_card_blank
        ui_card_sub "Worker Nodes"
        for node in "${worker_nodes[@]}"; do
            ip=$(get_node_primary_ip "$node")
            ui_card_line "  - ${node} (${ip:-N/A})"
        done
    fi
    ui_card_close
}

ensure_tools() {
    if ! command -v tofu &> /dev/null; then
        log_info "Installing OpenTofu (${HOST_OPENTOFU_CHANNEL})..."
        sudo snap install --classic opentofu --channel="$HOST_OPENTOFU_CHANNEL"
    fi
    if ! command -v ansible &> /dev/null; then
        log_info "Installing Ansible..."
        sudo apt update && sudo apt install -y ansible
    fi
    if ! command -v python3 &> /dev/null; then
        log_warn "Python 3 is required for MicroCloud subnet validation."
        exit 1
    fi
    
    # Install LXD connection plugin for Ansible
    ansible-galaxy collection install community.general >/dev/null 2>&1

    # Ensure Lab SSH Key exists for VM Access
    mkdir -p "$(dirname "$SSH_KEY_PATH")"
    chmod 0700 "$(dirname "$SSH_KEY_PATH")"
    if [ ! -f "$SSH_KEY_PATH" ]; then
        log_info "Lab SSH key not found. Generating one at $SSH_KEY_PATH..."
        ssh-keygen -t rsa -b 4096 -f "$SSH_KEY_PATH" -N "" -q
    fi
    if [[ ! -s "${SSH_KEY_PATH}.pub" ]]; then
        log_info "Lab SSH public key not found. Rebuilding it from the private key..."
        ssh-keygen -y -f "$SSH_KEY_PATH" > "${SSH_KEY_PATH}.pub"
        chmod 0644 "${SSH_KEY_PATH}.pub"
    fi
    export TF_VAR_ssh_public_key
    TF_VAR_ssh_public_key=$(cat "${SSH_KEY_PATH}.pub")
}

deploy_lab() {
    local user_prefix="$1"
    local workspace_name="$2"
    local inventory_file="$3"
    local microcloud_ovn_underlay_cidr="${4:-$MICROCLOUD_OVN_UNDERLAY_CIDR}"
    local microcloud_ceph_general_cidr="${5:-$MICROCLOUD_CEPH_GENERAL_CIDR}"
    local microcloud_infra_only_tf="false"
    local microcloud_uplink_network_name=""
    local microcloud_uplink_cidr=""
    local microcloud_ovn_underlay_network_name=""
    local microcloud_ceph_network_name=""
    local -a tofu_apply_args=()

    log_info "Setting up OpenTofu workspace: ${workspace_name}..."
    if ! tofu workspace select "$workspace_name" 2>/dev/null; then
        tofu workspace new "$workspace_name" || return $?
    fi

    if [[ "$scenario" == "microcloud" ]]; then
        reconcile_microcloud_orphans_with_state "$workspace_name" || return $?
    fi

    if [[ "$scenario" == "microcloud" && "$DEPLOYMENT_MODE" == "training" ]]; then
        microcloud_infra_only_tf="true"
    fi

    if [[ "$scenario" == "microcloud" ]]; then
        microcloud_uplink_network_name="$(resolve_microcloud_uplink_network_name "$workspace_name")" || return $?
        microcloud_ovn_underlay_network_name="$(resolve_microcloud_plane_network_name "$workspace_name" "ovn")" || return $?
        microcloud_ceph_network_name="$(resolve_microcloud_plane_network_name "$workspace_name" "ceph")" || return $?

        if ! microcloud_uplink_cidr="$(resolve_microcloud_uplink_cidr "$workspace_name" \
            "$microcloud_ovn_underlay_cidr" "$microcloud_ceph_general_cidr")"; then
            return 1
        fi
        ensure_owned_microcloud_network "$microcloud_uplink_network_name" "$workspace_name" "ovn-uplink" "$microcloud_uplink_cidr" || return $?
        if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
            ensure_owned_microcloud_network \
                "$microcloud_ovn_underlay_network_name" "$workspace_name" \
                "ovn-underlay" "$microcloud_ovn_underlay_cidr" || return $?
            ensure_owned_microcloud_network \
                "$microcloud_ceph_network_name" "$workspace_name" \
                "ceph-general" "$microcloud_ceph_general_cidr" || return $?
        fi
    fi

    log_info "Provisioning infrastructure with OpenTofu..."
    tofu_apply_args=(
        -auto-approve
        -var="user_prefix=${user_prefix}"
        -var="scenario=${scenario}"
    )

    if [[ "$scenario" == "k8s-snap" ]]; then
        tofu_apply_args+=(
            -var="k8s_control_plane_count=${k8s_control_plane_count}"
            -var="k8s_worker_count=${k8s_worker_count}"
            -var="k8s_control_plane_cpu=${K8S_CONTROL_PLANE_CPU}"
            -var="k8s_control_plane_memory_gib=${K8S_CONTROL_PLANE_MEMORY_GIB}"
            -var="k8s_worker_cpu=${K8S_WORKER_CPU}"
            -var="k8s_worker_memory_gib=${K8S_WORKER_MEMORY_GIB}"
        )
        log_info "K8s topology: ${k8s_control_plane_count} control-plane node(s), ${k8s_worker_count} worker-only node(s)"
        log_info "K8s sizing: cp=${K8S_CONTROL_PLANE_CPU}vCPU/${K8S_CONTROL_PLANE_MEMORY_GIB}GB, worker=${K8S_WORKER_CPU}vCPU/${K8S_WORKER_MEMORY_GIB}GB"
    elif [[ "$scenario" == "microcloud" ]]; then
        tofu_apply_args+=(
            -var="microcloud_node_count=${MICROCLOUD_NODE_COUNT}"
            -var="microcloud_node_cpu=${MICROCLOUD_NODE_CPU}"
            -var="microcloud_node_memory_mb=${MICROCLOUD_NODE_MEMORY_MB}"
            -var="microcloud_root_disk_size_gib=${MICROCLOUD_ROOT_DISK_GIB}"
            -var="microcloud_ceph_disk_size_gib=${MICROCLOUD_CEPH_DISK_GIB}"
            -var="microcloud_local_disk_size_gib=${MICROCLOUD_LOCAL_DISK_GIB}"
            -var="microcloud_infra_only=${microcloud_infra_only_tf}"
            -var="microcloud_uplink_network_name=${microcloud_uplink_network_name}"
            -var="microcloud_uplink_cidr=${microcloud_uplink_cidr}"
            -var="microcloud_network_mode=${MICROCLOUD_NETWORK_MODE}"
            -var="microcloud_ovn_underlay_network_name=${microcloud_ovn_underlay_network_name}"
            -var="microcloud_ceph_network_name=${microcloud_ceph_network_name}"
            -var="microcloud_ovn_underlay_cidr=${microcloud_ovn_underlay_cidr}"
            -var="microcloud_ceph_general_cidr=${microcloud_ceph_general_cidr}"
            -parallelism=1
        )
        log_info "MicroCloud topology: ${MICROCLOUD_NODE_COUNT} node(s), deployment mode=${DEPLOYMENT_MODE}"
        log_info "MicroCloud network mode: $(microcloud_network_mode_label)"
        if [[ -n "$microcloud_uplink_cidr" ]]; then
            log_info "MicroCloud OVN uplink subnet: ${microcloud_uplink_cidr} (host gateway $(microcloud_uplink_gateway "$microcloud_uplink_cidr"))"
        else
            log_warn "Existing lab without a per-lab uplink subnet: the OVN uplink stays IP-free and has no gateway on the host."
        fi
        log_info "MicroCloud sizing: ${MICROCLOUD_NODE_CPU}vCPU/$((MICROCLOUD_NODE_MEMORY_MB / 1024))GB per node"
    elif [[ "$scenario" == "k8s-juju" ]]; then
        tofu_apply_args+=(
            -var="k8s_juju_cp_count=${k8s_juju_cp_count}"
            -var="k8s_juju_worker_count=${k8s_juju_worker_count}"
            -var="k8s_juju_cp_cpu=${K8S_JUJU_CP_CPU}"
            -var="k8s_juju_cp_memory_gib=${K8S_JUJU_CP_MEMORY_GIB}"
            -var="k8s_juju_worker_cpu=${K8S_JUJU_WORKER_CPU}"
            -var="k8s_juju_worker_memory_gib=${K8S_JUJU_WORKER_MEMORY_GIB}"
        )
        log_info "K8s Juju topology: 1 Juju controller, ${k8s_juju_cp_count} control-plane node(s), ${k8s_juju_worker_count} worker node(s)"
        log_info "K8s Juju sizing: cp=${K8S_JUJU_CP_CPU}vCPU/${K8S_JUJU_CP_MEMORY_GIB}GB, worker=${K8S_JUJU_WORKER_CPU}vCPU/${K8S_JUJU_WORKER_MEMORY_GIB}GB"
    fi

    tofu apply "${tofu_apply_args[@]}" || return $?

    if [[ "$scenario" == "microcloud" ]]; then
        MICROCLOUD_OVN_UNDERLAY_CIDR="$microcloud_ovn_underlay_cidr"
        MICROCLOUD_CEPH_GENERAL_CIDR="$microcloud_ceph_general_cidr"
        MICROCLOUD_UPLINK_CIDR="$microcloud_uplink_cidr"
        verify_microcloud_network_planes "$workspace_name" "$MICROCLOUD_NODE_COUNT" || return $?
    fi

    if [[ "$scenario" == "k8s-snap" ]]; then
        if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
            log_info "Skipping Canonical K8s installation and cluster bootstrap (training mode)..."
            verify_training_environment "$workspace_name" "$scenario" || return $?
            pkg_cache_configure_workspace_vms "$workspace_name"
            log_success "Canonical K8s Snap Training Lab Deployed Successfully!"
            print_k8s_training_summary "$workspace_name" "$scenario"
        else
            pkg_cache_configure_workspace_vms "$workspace_name"
            pkg_cache_stage_snaps_to_lab "$workspace_name" "$scenario"
            log_info "Running Ansible Orchestration for K8s..."
            ansible-playbook -i "$inventory_file" "${VERSION_EXTRA_VARS[@]}" playbooks/k8s_snap.yml || return $?
            log_success "K8s Lab Deployed Successfully!"
            print_k8s_summary "$workspace_name"
        fi
        print_section "Access"
        print_kv "SSH" "ssh -i $SSH_KEY_PATH ubuntu@<VM_IP>"
    elif [[ "$scenario" == "microcloud" ]]; then
        if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
            log_info "Skipping MicroCloud package installation and cluster bootstrap (training mode)..."
            verify_training_environment "$workspace_name" "$scenario" || return $?
            pkg_cache_configure_workspace_vms "$workspace_name"
            log_success "MicroCloud Training Lab Deployed Successfully!"
            print_microcloud_infra_summary "$workspace_name"
        else
            pkg_cache_configure_workspace_vms "$workspace_name"
            pkg_cache_stage_snaps_to_lab "$workspace_name" "$scenario"
            log_info "Running Ansible Orchestration for MicroCloud..."
            ansible-playbook -i "$inventory_file" "${VERSION_EXTRA_VARS[@]}" playbooks/microcloud.yml || return $?
            log_success "MicroCloud Lab Deployed Successfully!"
            print_microcloud_summary "$workspace_name"
        fi
        print_section "Access"
        print_kv "SSH" "ssh -i $SSH_KEY_PATH ubuntu@<VM_IP>"
    elif [[ "$scenario" == "k8s-juju" ]]; then
        if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
            log_info "Skipping Juju and Canonical K8s installation/bootstrap (training mode)..."
            verify_training_environment "$workspace_name" "$scenario" || return $?
            pkg_cache_configure_workspace_vms "$workspace_name"
            log_success "Canonical K8s Juju Training Lab Deployed Successfully!"
            print_k8s_training_summary "$workspace_name" "$scenario"
        else
            pkg_cache_configure_workspace_vms "$workspace_name"
            pkg_cache_stage_snaps_to_lab "$workspace_name" "$scenario"
            log_info "Running Ansible Orchestration for K8s (Juju)..."
            ansible-playbook -i "$inventory_file" "${VERSION_EXTRA_VARS[@]}" playbooks/k8s_juju.yml || return $?
            log_success "K8s Juju Lab Deployed Successfully!"
            print_k8s_juju_summary "$workspace_name"
        fi
        print_section "Access"
        print_kv "SSH" "ssh -i $SSH_KEY_PATH ubuntu@<VM_IP>"
        if [[ "$DEPLOYMENT_MODE" == "full" ]]; then
            print_kv "Kubeconfig" "lxc exec <prefix>-ctrl -- sudo -u ubuntu -H juju run k8s/leader get-kubeconfig -m lab-controller:k8s-lab"
        fi
    fi
    if [[ "${DEPLOYMENT_SCOPE:-single}" != "batch" && "$scenario" != "microcloud" ]]; then
        print_remote_tunnel_hint
    fi
}

run_batch_deployments() {
    local index=""
    local rc="0"
    local status=""
    local successful="0"
    local failed="0"
    local not_started="0"
    local ovn_cidr=""
    local ceph_cidr=""
    local uplink_cidr=""
    local uplink_info=""
    local -a results=()
    local -a failed_labs=()

    if (( BATCH_LAB_COUNT >= 2 )); then
        pkg_cache_auto_prepare_batch "$DEPLOYMENT_MODE" "$scenario"
    fi

    for index in "${!BATCH_WORKSPACE_NAMES[@]}"; do
        print_section "Batch Lab $((index + 1)) of ${BATCH_LAB_COUNT}: ${BATCH_USER_PREFIXES[$index]}"
        ovn_cidr="${BATCH_OVN_UNDERLAY_CIDRS[$index]:-}"
        ceph_cidr="${BATCH_CEPH_GENERAL_CIDRS[$index]:-}"

        set +e
        (
            set -e
            deploy_lab \
                "${BATCH_USER_PREFIXES[$index]}" \
                "${BATCH_WORKSPACE_NAMES[$index]}" \
                "${BATCH_INVENTORY_FILES[$index]}" \
                "$ovn_cidr" \
                "$ceph_cidr"
        )
        rc=$?
        set -e

        if (( rc == 0 )); then
            results+=("SUCCESS")
            successful=$((successful + 1))
        else
            results+=("FAILED")
            failed_labs+=("${BATCH_USER_PREFIXES[$index]}")
            failed=$((failed + 1))
            log_warn "Batch lab ${BATCH_USER_PREFIXES[$index]} failed (exit status ${rc}); continuing with remaining labs..."
        fi
    done

    tofu workspace select default >/dev/null 2>&1 || true

    print_section "Batch Deployment Summary"
    ui_card_open "Batch Run Results" "${successful}/${BATCH_LAB_COUNT} succeeded"
    if ui_tty; then
        printf '  %b│%b  %b%-22s %-12s %s%b\n' "$CYAN" "$NC" "$DIM" "LAB" "RESULT" "OVN UPLINK (MICROCLOUD INIT)" "$NC"
    else
        printf '  │  %-22s %-12s %s\n' "LAB" "RESULT" "OVN UPLINK (MICROCLOUD INIT)"
    fi
    for index in "${!BATCH_WORKSPACE_NAMES[@]}"; do
        status="${results[$index]:-NOT STARTED}"
        uplink_info="-"
        if [[ "$scenario" == "microcloud" && "$status" == "SUCCESS" ]]; then
            uplink_cidr="$(get_microcloud_uplink_cidr "${BATCH_WORKSPACE_NAMES[$index]}")"
            if [[ "$uplink_cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
                uplink_info="$(microcloud_uplink_gateway "$uplink_cidr"), range $(microcloud_uplink_ovn_range "$uplink_cidr")"
            fi
        fi
        if ui_tty; then
            printf '  %b│%b  %-22s ' "$CYAN" "$NC" "${BATCH_USER_PREFIXES[$index]}"
            ui_format_state "$status" 12
            printf ' %s\n' "$uplink_info"
        else
            printf '  │  %-22s %-12s %s\n' "${BATCH_USER_PREFIXES[$index]}" "$status" "$uplink_info"
        fi
    done
    ui_card_close
    echo ""
    print_kv "Requested labs" "$BATCH_LAB_COUNT"
    print_kv "Successful" "$successful"
    print_kv "Failed" "$failed"
    if (( not_started > 0 )); then
        print_kv "Not started" "$not_started"
    fi

    if (( failed > 0 )); then
        log_warn "Batch completed with ${failed} failed lab(s): ${failed_labs[*]}. Rerun the same batch to reconcile and retry only the unfinished workspaces."
        return 1
    fi

    log_success "All ${BATCH_LAB_COUNT} labs deployed successfully."
}

destroy_workspace_by_name() {
    local selected_env="$1"
    local env_prefix="" env_scenario="" env_deployment_mode=""
    local current_k8s_cp_count=3 current_k8s_worker_count=1 current_microcloud_node_count=3

    if ! read -r env_prefix env_scenario env_deployment_mode < <(parse_workspace_metadata "$selected_env"); then
        log_warn "Workspace name is not recognized as a managed lab: ${selected_env}"
        return 1
    fi

    if [[ "$env_scenario" == "k8s-snap" ]]; then
        read -r current_k8s_cp_count current_k8s_worker_count < <(get_k8s_topology_from_state "$selected_env")
    fi

    if [[ "$env_scenario" == "k8s-juju" ]]; then
        read -r current_k8s_cp_count current_k8s_worker_count < <(get_k8s_juju_topology_from_state "$selected_env")
    fi

    if [[ "$env_scenario" == "microcloud" ]]; then
        current_microcloud_node_count=$(get_microcloud_node_count_from_state "$selected_env")
        if (( current_microcloud_node_count < 3 )); then
            current_microcloud_node_count=3
        fi
    fi

    log_warn "Destroying environment: ${selected_env}..."
    destroy_environment \
        "$selected_env" "$env_prefix" "$env_scenario" \
        "$current_k8s_cp_count" "$current_k8s_worker_count" \
        "$env_deployment_mode" "$current_microcloud_node_count" || return 1

    if [[ "$env_deployment_mode" == "training" ]]; then
        if tofu workspace list 2>/dev/null | sed 's/^[*[:space:]]*//' | grep -Eq "^${env_prefix}_training-"; then
            if [[ -n "${TRAINING_CARDS_DIR:-}" && -d "$TRAINING_CARDS_DIR" ]]; then
                tb_write_access_cards || log_warn "Could not refresh access card for ${env_prefix}."
            fi
        else
            if [[ -n "${TRAINING_CARDS_DIR:-}" && -d "$TRAINING_CARDS_DIR" ]]; then
                rm -f -- "${TRAINING_CARDS_DIR}/${env_prefix}.txt" "$(tb_kits_dir)/${env_prefix}-kit.zip"
            fi
            if declare -F tunnel_users_is_managed >/dev/null 2>&1 && tunnel_users_is_managed "$env_prefix"; then
                tunnel_users_remove_one "$env_prefix" || log_warn "Could not remove managed tunnel account '${env_prefix}'."
            fi
        fi
    fi

    if [[ "$selected_env" == "${DR_SITE_A_WS:-sitea_microcloud}" || "$selected_env" == "${DR_SITE_B_WS:-siteb_microcloud}" ]]; then
        if ! dr_demo_installed && [[ -n "${DR_DEMO_GUIDE:-}" ]]; then
            rm -f -- "$DR_DEMO_GUIDE"
        fi
    fi

    log_success "Environment ${selected_env} successfully destroyed and cleaned up!"
}

destroy_menu() {
    local ws_envs=() envs=() matched_ws=() i="" ws="" ws_prefix="" match_prefix=""
    local env_idx="" selected_env="" destroy_confirm=""
    local cm_index=0 landscape_index=0 cos_index=0 maas_index=0 landscape_instances_found="" landscape_profile="" cos_profile="" maas_profile=""

    # The list is shown again after every destroy; 0 returns to the previous menu.
    while true; do
        # Get active workspaces (ignoring default)
        mapfile -t ws_envs < <(
            tofu workspace list \
                | sed 's/^\*\s*//' \
                | sed 's/^\s*//' \
                | awk 'NF' \
                | grep -v '^default$'
        )
        envs=("${ws_envs[@]}")

        cm_index=0 landscape_index=0 cos_index=0 maas_index=0 landscape_instances_found=""
        if cm_installed; then
            envs+=("Cluster Manager (${CM_VM} + ${CM_NETWORK})")
            cm_index=${#envs[@]}
        fi
        landscape_instances_found="$(landscape_instances 2>/dev/null)" || landscape_instances_found=""
        if [[ -n "$landscape_instances_found" || -f "$LANDSCAPE_SETTINGS" ]]; then
            landscape_profile="$(landscape_saved_profile)"
            if [[ "$landscape_profile" == "training" ]]; then
                envs+=("Landscape training (${LANDSCAPE_VM})")
            else
                landscape_profile="demo"
                envs+=("Landscape demo (${LANDSCAPE_VM} + clients)")
            fi
            landscape_index=${#envs[@]}
        fi
        if cos_installed; then
            cos_profile="$(cos_saved_profile)"
            [[ "$cos_profile" == "training" ]] || cos_profile="demo"
            envs+=("COS Lite ${cos_profile} (${COS_VM} + ${COS_NETWORK})")
            cos_index=${#envs[@]}
        fi
        if maas_installed; then
            maas_profile="$(maas_saved_profile)"
            [[ "$maas_profile" == "training" ]] || maas_profile="demo"
            envs+=("MAAS ${maas_profile} (${MAAS_VM} + ${MAAS_NETWORK})")
            maas_index=${#envs[@]}
        fi

        local -a managed_tunnels=()
        if declare -F tunnel_users_list >/dev/null 2>&1; then
            mapfile -t managed_tunnels < <(tunnel_users_list)
        fi
        local tunnel_users_index=0
        if (( ${#managed_tunnels[@]} > 0 )); then
            envs+=("Student SSH tunnel accounts (${#managed_tunnels[@]} OS accounts: ${managed_tunnels[0]}..${managed_tunnels[$((${#managed_tunnels[@]} - 1))]})")
            tunnel_users_index=${#envs[@]}
        fi

        if [ ${#envs[@]} -eq 0 ]; then
            echo -e "${YELLOW}No active lab environments (workspaces) found to delete.${NC}"
            return 0
        fi

        print_section "ACTIVE ENVIRONMENTS (DESTROY)"
        ui_card_open "Installed Environments" "${#envs[@]} active"
        if (( ${#ws_envs[@]} > 0 )); then
            ui_card_sub "Participant & Demo Labs"
            for i in "${!ws_envs[@]}"; do
                ui_card_line "$(printf '%2d) %s' "$((i + 1))" "${ws_envs[$i]}")"
            done
        fi
        if (( ${#envs[@]} > ${#ws_envs[@]} )); then
            (( ${#ws_envs[@]} > 0 )) && ui_card_blank
            ui_card_sub "Shared & Demo Services"
            for (( i = ${#ws_envs[@]}; i < ${#envs[@]}; i++ )); do
                ui_card_line "$(printf '%2d) %s' "$((i + 1))" "${envs[$i]}")"
            done
        fi
        ui_card_close
        echo ""
        if (( ${#ws_envs[@]} > 0 )); then
            echo "   p) Destroy labs matching a prefix (e.g., student)"
        fi
        echo "   a) Destroy ALL active environments & access cards"
        echo "   0) Back to the main menu"
        echo ""
        read -r -p "Select the environment number to destroy: " env_idx || { echo ""; return 0; }
        env_idx="${env_idx//[[:space:]]/}"

        if [[ "$env_idx" == "0" || -z "$env_idx" ]]; then
            echo "Cancelled."
            return 0
        fi

        if [[ "${env_idx,,}" == "p" || "${env_idx,,}" == "prefix" ]] && (( ${#ws_envs[@]} > 0 )); then
            read -r -p "Enter lab prefix to match (e.g., student, or press Enter to cancel): " match_prefix || match_prefix=""
            match_prefix="${match_prefix//[[:space:]]/}"
            if [[ -z "$match_prefix" ]]; then
                echo "Cancelled."
                continue
            fi
            if [[ ! "$match_prefix" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
                echo "Invalid prefix. Use lowercase letters, digits and hyphens."
                continue
            fi
            matched_ws=()
            for ws in "${ws_envs[@]}"; do
                if read -r ws_prefix _ _ < <(parse_workspace_metadata "$ws" 2>/dev/null); then
                    if [[ "$ws_prefix" == "${match_prefix}"* ]]; then
                        matched_ws+=("$ws")
                    fi
                fi
            done
            if (( ${#matched_ws[@]} == 0 )); then
                log_warn "No active lab environments match prefix '${match_prefix}'."
                continue
            fi
            log_warn "Matched ${#matched_ws[@]} lab environment(s) for prefix '${match_prefix}':"
            for ws in "${matched_ws[@]}"; do
                echo "  - ${ws}"
            done
            echo ""
            read -r -p "Type 'yes' to destroy these ${#matched_ws[@]} lab environment(s): " destroy_confirm || destroy_confirm=""
            if [[ "$destroy_confirm" != "yes" ]]; then
                echo "Cancelled."
                continue
            fi
            for ws in "${matched_ws[@]}"; do
                destroy_workspace_by_name "$ws" || return 1
            done
            continue
        fi

        if [[ "${env_idx,,}" == "a" || "${env_idx,,}" == "all" ]]; then
            log_warn "This permanently destroys ALL ${#envs[@]} active environment(s) on this host:"
            for ws in "${envs[@]}"; do
                echo "  - ${ws}"
            done
            if [[ -n "${TRAINING_ACCESS_DIR:-}" && -d "$TRAINING_ACCESS_DIR" ]]; then
                echo "  - Saved lab output & participant access files ($(lab_display_path "$TRAINING_ACCESS_DIR"))"
            fi
            echo ""
            read -r -p "Type 'yes' to destroy ALL ${#envs[@]} active environment(s): " destroy_confirm || destroy_confirm=""
            if [[ "$destroy_confirm" != "yes" ]]; then
                echo "Cancelled."
                continue
            fi
            for ws in "${ws_envs[@]}"; do
                destroy_workspace_by_name "$ws" || return 1
            done
            if (( maas_index > 0 )); then
                maas_destroy || return 1
            fi
            if (( cos_index > 0 )); then
                cos_destroy || return 1
            fi
            if (( landscape_index > 0 )); then
                landscape_destroy || return 1
            fi
            if (( cm_index > 0 )); then
                cm_remove || return 1
            fi
            if pkg_cache_installed; then
                pkg_cache_destroy 0 || return 1
            fi
            if declare -F tunnel_users_remove_all >/dev/null 2>&1; then
                tunnel_users_remove_all quiet || return 1
            fi
            if [[ -n "${TRAINING_ACCESS_DIR:-}" && ( "$TRAINING_ACCESS_DIR" == *"/lab-automation/"* || "$TRAINING_ACCESS_DIR" == "${LAB_OUTPUT_DIR:-}" ) ]]; then
                rm -rf -- "$TRAINING_ACCESS_DIR"
            fi
            log_success "All active environments and saved training access cards removed."
            continue
        fi

        if ! [[ "$env_idx" =~ ^[0-9]+$ ]] || (( env_idx < 1 || env_idx > ${#envs[@]} )); then
            echo "Invalid selection."
            continue
        fi

        selected_env=${envs[$((env_idx-1))]}
        if (( env_idx == cm_index )); then
            cm_destroy_warning
            read -r -p "Type 'yes' to destroy the Cluster Manager service: " destroy_confirm || destroy_confirm=""
            [[ "$destroy_confirm" == "yes" ]] || { echo "Cancelled."; continue; }
            cm_remove || return 1
            continue
        fi
        if (( env_idx == landscape_index )); then
            if [[ "$landscape_profile" == "training" ]]; then
                log_warn "This deletes ${LANDSCAPE_VM} and the saved Landscape training files."
                read -r -p "Type 'yes' to destroy the Landscape training environment: " destroy_confirm || destroy_confirm=""
            else
                read -r -p "Type 'yes' to destroy the Landscape demo: " destroy_confirm || destroy_confirm=""
            fi
            [[ "$destroy_confirm" == "yes" ]] || { echo "Cancelled."; continue; }
            landscape_destroy || return 1
            continue
        fi
        if (( env_idx == cos_index )); then
            if [[ "$cos_profile" == "training" ]]; then
                log_warn "This deletes ${COS_VM}, ${COS_NETWORK} and the saved COS training files; host LXD settings are not touched."
                read -r -p "Type 'yes' to destroy the COS Lite training environment: " destroy_confirm || destroy_confirm=""
            else
                log_warn "This deletes ${COS_VM} and ${COS_NETWORK}, and resets only unchanged host LXD settings recorded by this demo."
                read -r -p "Type 'yes' to destroy the COS Lite demo: " destroy_confirm || destroy_confirm=""
            fi
            [[ "$destroy_confirm" == "yes" ]] || { echo "Cancelled."; continue; }
            cos_destroy || return 1
            continue
        fi
        if (( env_idx == maas_index )); then
            if [[ "$maas_profile" == "training" ]]; then
                log_warn "This deletes ${MAAS_VM}, ${MAAS_NETWORK} and the saved MAAS training files; the training machines inside the VM are deleted with it."
                read -r -p "Type 'yes' to destroy the MAAS training environment: " destroy_confirm || destroy_confirm=""
            else
                log_warn "This deletes ${MAAS_VM} and ${MAAS_NETWORK}; the demo machines inside the VM are deleted with it."
                read -r -p "Type 'yes' to destroy the MAAS demo: " destroy_confirm || destroy_confirm=""
            fi
            [[ "$destroy_confirm" == "yes" ]] || { echo "Cancelled."; continue; }
            maas_destroy || return 1
            continue
        fi

        if (( env_idx == tunnel_users_index && tunnel_users_index > 0 )); then
            log_warn "This removes ${#managed_tunnels[@]} managed student OS tunnel account(s): ${managed_tunnels[*]}"
            read -r -p "Type 'yes' to remove all managed student tunnel accounts: " destroy_confirm || destroy_confirm=""
            [[ "$destroy_confirm" == "yes" ]] || { echo "Cancelled."; continue; }
            tunnel_users_remove_all || return 1
            if tofu workspace list 2>/dev/null | grep -q '_training-'; then
                tb_write_access_cards || log_warn "Could not refresh participant access cards."
            fi
            continue
        fi

        if ! parse_workspace_metadata "$selected_env" >/dev/null; then
            log_warn "Workspace name is not recognized as a managed lab: ${selected_env}"
            return 1
        fi

        log_warn "Selected environment for destruction: ${selected_env}"
        echo ""
        read -r -p "Type 'yes' to destroy ${selected_env}: " destroy_confirm || destroy_confirm=""

        if [[ "$destroy_confirm" != "yes" ]]; then
            echo "Cancelled."
            continue
        fi

        destroy_workspace_by_name "$selected_env" || return 1
    done
}

print_menu_group() {
    local title="$1"
    if ui_tty; then
        printf '  %b▸ %s%b\n' "$BOLD_CYAN" "$title" "$NC"
    else
        printf '  ▸ %s\n' "$title"
    fi
}

environment_management_menu() {
    local choice=""
    while true; do
        print_section "ENVIRONMENT MANAGEMENT"
        print_menu_group "Status & Visibility"
        echo "    1) Environment details & access (nodes, logins, tunnel commands, CSV)"
        echo "    2) Student lab status & progress (cluster health, DR, CM, Ubuntu Pro)"
        echo ""
        print_menu_group "Power & Demo Lifecycle"
        echo "    3) Start / Stop environments (per-lab, prefix, service or all)"
        echo "    4) Reset demo environments (restore MAAS, COS, Landscape & DR demos)"
        echo ""
        print_menu_group "Classroom & Host Readiness"
        echo "    5) Regenerate participant cards & kits (SSH tunnels & optional Pro tokens)"
        echo "    6) Host & network preflight check (KVM, LXD, firewall & allowlist)"
        echo "    8) Student SSH tunnel accounts (create/sync/remove isolated OS logins)"
        echo ""
        print_menu_group "Teardown"
        echo "    7) Destroy environments (single, prefix 'p', or destroy ALL 'a')"
        echo ""
        echo "    0) Back to the main menu"
        echo ""
        read -r -p "Select management action: " choice || { echo ""; return 0; }
        choice="${choice//[[:space:]]/}"
        case "$choice" in
            1) lab_overview || return $? ;;
            2) lab_student_progress || return $? ;;
            3) power_management_menu || return $? ;;
            4) reset_all_demos || return $? ;;
            5)
                tb_write_access_cards || return $?
                log_success "Participant access cards & kits written to $(lab_display_path "$TRAINING_CARDS_DIR") and $(lab_display_path "$(tb_kits_dir)")"
                ;;
            6) run_preflight || return $? ;;
            7) destroy_menu || return $? ;;
            8) tunnel_users_menu || return $? ;;
            0 | "")
                echo "Cancelled."
                return 0
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid management selection '${choice}'. Enter a number from 0 to 8."
                    return 1
                fi
                echo "Invalid selection. Enter a number from 0 to 8."
                ;;
        esac
    done
}

MAIN_MENU_LAST_OPTION=13

print_banner() {
    echo -e "${CYAN}==========================================================${NC}"
    echo -e "${CYAN}         CANONICAL LAB DEPLOYMENT ENGINE                  ${NC}"
    echo -e "${CYAN}==========================================================${NC}"
}

clear_screen() {
    if [[ -t 1 ]]; then
        clear -x 2>/dev/null || clear 2>/dev/null || true
    fi
}

stdin_is_tty() {
    [[ -t 0 ]]
}

# Drops keystrokes typed while an action was running, so a stray Enter cannot skip the pause.
discard_pending_input() {
    local _
    while read -r -t 0; do
        read -r -t 0.1 _ || break
    done
}

# Keeps the output of an action on screen until the user asks for the menu, which would
# otherwise push it out of the window. Only an interactive session waits; piped input is
# left for the menu prompt. Returns 1 when the input ends.
pause_before_menu() {
    local _

    echo ""
    stdin_is_tty || return 0
    discard_pending_input
    printf 'Press Enter to return to the main menu...' >&2
    read -r _ || return 1
    clear_screen
}

# The OpenTofu output is only shown when the initialization fails.
init_opentofu() {
    local init_output=""

    if [[ ! -d "${SCRIPT_DIR}/.terraform/providers" ]]; then
        log_info "Downloading the OpenTofu providers (first run only)..."
    fi
    if ! init_output="$(tofu init -input=false 2>&1)"; then
        echo "$init_output"
        log_warn "OpenTofu initialization failed. Script cannot continue."
        log_warn "Please fix the error above and rerun '${LAB_CLI_NAME}'."
        exit 1
    fi
}

print_main_menu() {
    print_section "AUTOMATED DEPLOYMENTS (READY TO USE)"
    echo "  1) MicroCloud (automated deployment)"
    echo "  2) MicroCloud 2-Site DR Demo (sitea + siteb, optional Cluster Manager)"
    echo "  3) Canonical K8s - Snap (automated deployment)"
    echo "  4) Canonical K8s - Juju (automated deployment)"
    print_section "TRAINING LABS (INFRASTRUCTURE ONLY)"
    echo "  5) MicroCloud Training"
    echo "  6) Canonical K8s - Snap Training"
    echo "  7) Canonical K8s - Juju Training"
    echo "  8) MicroCloud Classroom Bundle (labs + shared services in one step)"
    print_section "SHARED & DEMO SERVICES"
    echo "  9) Cluster Manager (demo or training)"
    echo " 10) Landscape ${LANDSCAPE_RELEASE} (demo or training)"
    echo " 11) COS Lite (Grafana, Prometheus, Loki; demo or training)"
    echo " 12) MAAS ${MAAS_CHANNEL%%/*} (demo or training)"
    print_section "ENVIRONMENT MANAGEMENT"
    echo " 13) Manage Environments (overview, progress, start/stop, reset demos, destroy)"
    echo ""
    echo "  0) Exit"
    echo ""
}

# Prompts until a valid menu number is entered and stores it in MENU_CHOICE.
# Returns 1 when the input ends.
read_menu_choice() {
    local reply=""

    while true; do
        read -r -p "Select action: " reply || return 1
        if [[ "$reply" =~ ^[0-9]{1,2}$ ]] && (( 10#$reply <= MAIN_MENU_LAST_OPTION )); then
            MENU_CHOICE=$((10#$reply))
            return 0
        fi
        [[ -z "$reply" ]] || echo "Invalid selection. Enter a number from 0 to ${MAIN_MENU_LAST_OPTION}."
    done
}

run_menu_action() {
    local action="$1"

if [[ "$action" == "2" ]]; then
    dr_demo_menu
    exit $?
fi

if [[ "$action" == "8" ]]; then
    training_bundle_install
    exit $?
fi

if [[ "$action" == "9" ]]; then
    cluster_manager_menu
    exit $?
fi

if [[ "$action" == "10" ]]; then
    landscape_install
    exit $?
fi

if [[ "$action" == "11" ]]; then
    cos_install
    exit $?
fi

if [[ "$action" == "12" ]]; then
    maas_install
    exit $?
fi

if [[ "$action" == "13" ]]; then
    environment_management_menu
    exit $?
fi

case $action in
    1)
        scenario="microcloud"
        DEPLOYMENT_MODE="full"
        ;;
    3) scenario="k8s-snap"; DEPLOYMENT_MODE="full" ;;
    4) scenario="k8s-juju"; DEPLOYMENT_MODE="full" ;;
    5)
        scenario="microcloud"
        DEPLOYMENT_MODE="training"
        ;;
    6) scenario="k8s-snap"; DEPLOYMENT_MODE="training" ;;
    7) scenario="k8s-juju"; DEPLOYMENT_MODE="training" ;;
    *) echo "Invalid selection."; exit 1 ;;
esac

# --- Lab selection menu ---
mapfile -t existing_labs < <(list_existing_labs_for_scenario "$scenario" "$DEPLOYMENT_MODE")

if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
    print_section "Existing Training Labs"
else
    print_section "Existing Full Labs"
fi
if [[ ${#existing_labs[@]} -eq 0 ]]; then
    echo "  No existing labs."
else
    if [[ "$scenario" == "k8s-snap" ]]; then
        printf '  %-20s %s\n' "Lab" "Topology"
        printf '  %-20s %s\n' "--------------------" "--------"
        for lab in "${existing_labs[@]}"; do
            lab_prefix="$(get_lab_prefix_from_workspace "$lab" "$scenario" "$DEPLOYMENT_MODE")"
            read -r _cp _w < <(get_k8s_topology_from_state "$lab")
            printf '  %-20s %s CP / %s worker\n' "$lab_prefix" "$_cp" "$_w"
        done
    elif [[ "$scenario" == "k8s-juju" ]]; then
        printf '  %-20s %s\n' "Lab" "Topology"
        printf '  %-20s %s\n' "--------------------" "--------"
        for lab in "${existing_labs[@]}"; do
            lab_prefix="$(get_lab_prefix_from_workspace "$lab" "$scenario" "$DEPLOYMENT_MODE")"
            read -r _cp _w < <(get_k8s_juju_topology_from_state "$lab")
            printf '  %-20s %s CP / %s worker\n' "$lab_prefix" "$_cp" "$_w"
        done
    else
        for lab in "${existing_labs[@]}"; do
            lab_prefix="$(get_lab_prefix_from_workspace "$lab" "$scenario" "$DEPLOYMENT_MODE")"
            _nodes="$(get_microcloud_node_count_from_state "$lab")"
            printf '  - %s (%s nodes)\n' "$lab_prefix" "$_nodes"
        done
    fi
fi

echo ""
if [[ ${#existing_labs[@]} -gt 0 ]]; then
    echo "  1) Deploy a new lab"
    echo "  2) Manage an existing lab"
    echo "  0) Cancel"
    echo ""
    read -p "Select: " lab_action_choice
else
    echo "  1) Deploy a new lab"
    echo "  0) Cancel"
    echo ""
    read -p "Select: " lab_action_choice
fi

case "$lab_action_choice" in
    0) echo "Cancelled."; exit 0 ;;
    1) lab_intent="new" ;;
    2)
        if [[ ${#existing_labs[@]} -eq 0 ]]; then
            echo "Invalid selection."; exit 1
        fi
        lab_intent="manage"
        ;;
    *) echo "Invalid selection."; exit 1 ;;
esac

# --- Resolve workspace ---
k8s_update_action="new"
k8s_juju_update_action="new"
current_k8s_cp_count=0
current_k8s_worker_count=0
k8s_control_plane_count=3
k8s_worker_count=1
k8s_juju_cp_count=1
k8s_juju_worker_count=1
K8S_JUJU_CP_CPU=2
K8S_JUJU_CP_MEMORY_GIB=4
K8S_JUJU_WORKER_CPU=2
K8S_JUJU_WORKER_MEMORY_GIB=4
user_prefix=""
workspace_name=""
workspace_suffix="$(get_workspace_suffix "$scenario" "$DEPLOYMENT_MODE")"
inventory_file=""
existing_workspace=false
BATCH_USER_PREFIXES=()
BATCH_WORKSPACE_NAMES=()
BATCH_INVENTORY_FILES=()
BATCH_OVN_UNDERLAY_CIDRS=()
BATCH_CEPH_GENERAL_CIDRS=()

if [[ "$lab_intent" == "new" ]]; then
    print_section "Deployment Scope"
    echo "  1) Single lab (default)"
    echo "  2) Multiple identical labs (sequential batch)"
    echo ""
    read -p "Select deployment scope [default: 1]: " deployment_scope_choice

    case "${deployment_scope_choice:-1}" in
        1)
            DEPLOYMENT_SCOPE="single"
            BATCH_LAB_COUNT=1
            ;;
        2)
            DEPLOYMENT_SCOPE="batch"
            echo ""
            read -p "Number of labs [allowed: 2-${BATCH_MAX_LABS}]: " batch_lab_count_input
            BATCH_LAB_COUNT="$batch_lab_count_input"
            if ! BATCH_LAB_COUNT=$(normalize_decimal "$BATCH_LAB_COUNT"); then
                echo "Invalid lab count. Enter a value from 2 to ${BATCH_MAX_LABS}."
                exit 1
            fi
            if (( BATCH_LAB_COUNT < 2 || BATCH_LAB_COUNT > BATCH_MAX_LABS )); then
                echo "Invalid lab count. Enter a value from 2 to ${BATCH_MAX_LABS}."
                exit 1
            fi

            ;;
        *)
            echo "Invalid selection. Choose 1 or 2."
            exit 1
            ;;
    esac

    echo ""
    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        read -p "Enter a base name for the labs (example: student): " user_prefix_input
    else
        read -p "Enter a name for your new lab (e.g., your name): " user_prefix_input
    fi
    user_prefix=$(echo "$user_prefix_input" | tr -cd '[:alnum:]' | tr '[:upper:]' '[:lower:]')
    if [[ -z "$user_prefix" ]]; then
        echo "Invalid lab name. Use letters and/or numbers."
        exit 1
    fi

    if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
        while read -r batch_prefix batch_workspace batch_inventory; do
            BATCH_USER_PREFIXES+=("$batch_prefix")
            BATCH_WORKSPACE_NAMES+=("$batch_workspace")
            BATCH_INVENTORY_FILES+=("$batch_inventory")
        done < <(generate_batch_lab_names "$user_prefix" "$BATCH_LAB_COUNT" "$workspace_suffix")

        user_prefix="${BATCH_USER_PREFIXES[0]}"
        workspace_name="${BATCH_WORKSPACE_NAMES[0]}"
        inventory_file="${BATCH_INVENTORY_FILES[0]}"

        print_section "Batch Lab Names"
        for i in "${!BATCH_WORKSPACE_NAMES[@]}"; do
            if workspace_exists "${BATCH_WORKSPACE_NAMES[$i]}"; then
                printf '  %-28s %s\n' "${BATCH_USER_PREFIXES[$i]}" "existing workspace (will reconcile)"
            else
                printf '  %-28s %s\n' "${BATCH_USER_PREFIXES[$i]}" "new"
            fi
        done
    else
        workspace_name="${user_prefix}_${workspace_suffix}"
        inventory_file="inventory_${workspace_name}.yaml"
        if workspace_exists "$workspace_name"; then
            echo "A lab named '${user_prefix}' already exists. Choose 'Manage an existing lab' to work with it."
            exit 1
        fi
    fi
else
    # Manage: show numbered list and let user pick
    print_section "Select a lab to manage"
    for i in "${!existing_labs[@]}"; do
        lab="${existing_labs[$i]}"
        lab_prefix="$(get_lab_prefix_from_workspace "$lab" "$scenario" "$DEPLOYMENT_MODE")"
        if [[ "$scenario" == "k8s-snap" ]]; then
            read -r _cp _w < <(get_k8s_topology_from_state "$lab")
            printf '  %d) %-20s %s CP / %s worker\n' "$((i+1))" "$lab_prefix" "$_cp" "$_w"
        elif [[ "$scenario" == "k8s-juju" ]]; then
            read -r _cp _w < <(get_k8s_juju_topology_from_state "$lab")
            printf '  %d) %-20s %s CP / %s worker\n' "$((i+1))" "$lab_prefix" "$_cp" "$_w"
        else
            _nodes="$(get_microcloud_node_count_from_state "$lab")"
            printf '  %d) %s (%s nodes)\n' "$((i+1))" "$lab_prefix" "$_nodes"
        fi
    done
    echo "  0) Cancel"
    echo ""
    read -p "Select: " lab_idx
    if [[ "$lab_idx" == "0" || -z "$lab_idx" ]]; then
        echo "Cancelled."; exit 0
    fi
    if ! [[ "$lab_idx" =~ ^[0-9]+$ ]] || (( lab_idx < 1 || lab_idx > ${#existing_labs[@]} )); then
        echo "Invalid selection."; exit 1
    fi
    selected_lab="${existing_labs[$((lab_idx-1))]}"
    user_prefix="$(get_lab_prefix_from_workspace "$selected_lab" "$scenario" "$DEPLOYMENT_MODE")"
    workspace_name="$selected_lab"
    inventory_file="inventory_${workspace_name}.yaml"
    existing_workspace=true

    if [[ "$scenario" == "k8s-snap" ]]; then
        read -r current_k8s_cp_count current_k8s_worker_count < <(get_k8s_topology_from_state "$workspace_name")
        print_section "Managing: ${user_prefix} (K8s Snap)"
        print_kv "Current topology" "${current_k8s_cp_count} CP / ${current_k8s_worker_count} worker"
        echo ""
        echo "  1) Add nodes / reconcile in place (preserve existing nodes)"
        echo "  2) Rebuild  (destroy and redeploy from scratch)"
        echo "  3) Delete lab and exit"
        echo "  0) Cancel"
        echo ""
        read -p "Select: " existing_lab_action
        case "${existing_lab_action,,}" in
            1|add)
                k8s_update_action="add"
                if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                    log_info "Update mode: add nodes to existing training infrastructure."
                else
                    log_info "Update mode: add nodes to existing cluster."
                fi
                ;;
            2|rebuild)
                k8s_update_action="rebuild"
                log_warn "Rebuilding existing lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    "$current_k8s_cp_count" "$current_k8s_worker_count" "$DEPLOYMENT_MODE"
                existing_workspace=false
                ;;
            3|delete)
                log_warn "Deleting K8s Snap lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    "$current_k8s_cp_count" "$current_k8s_worker_count" "$DEPLOYMENT_MODE"
                log_success "K8s Snap lab deleted."
                exit 0
                ;;
            0|""|cancel)
                echo "Cancelled."; exit 0
                ;;
            *)
                echo "Invalid selection."
                exit 1
                ;;
        esac
    elif [[ "$scenario" == "k8s-juju" ]]; then
        read -r current_k8s_cp_count current_k8s_worker_count < <(get_k8s_juju_topology_from_state "$workspace_name")
        print_section "Managing: ${user_prefix} (K8s Juju)"
        print_kv "Current topology" "${current_k8s_cp_count} CP / ${current_k8s_worker_count} worker"
        echo ""
        echo "  1) Update in place (expand/reconcile)"
        echo "  2) Rebuild  (destroy and redeploy from scratch)"
        echo "  3) Delete lab and exit"
        echo "  0) Cancel"
        echo ""
        read -p "Select: " juju_manage_action
        case "$juju_manage_action" in
            1|"")
                k8s_juju_update_action="add"
                if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                    log_info "Update mode: expand existing K8s Juju training infrastructure."
                else
                    log_info "Update mode: reconcile/expand existing K8s Juju lab."
                fi
                ;;
            2)
                k8s_juju_update_action="rebuild"
                log_warn "Rebuilding K8s Juju lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    "$current_k8s_cp_count" "$current_k8s_worker_count" "$DEPLOYMENT_MODE"
                existing_workspace=false
                ;;
            3)
                log_warn "Deleting K8s Juju lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    "$current_k8s_cp_count" "$current_k8s_worker_count" "$DEPLOYMENT_MODE"
                log_success "K8s Juju lab deleted."
                exit 0
                ;;
            0)
                echo "Cancelled."; exit 0
                ;;
            *)
                echo "Invalid selection."; exit 1
                ;;
        esac
    else
        # MicroCloud manage menu
        current_microcloud_node_count=$(get_microcloud_node_count_from_state "$workspace_name")
        if (( current_microcloud_node_count < 3 )); then
            current_microcloud_node_count=3
        fi
        print_section "Managing: ${user_prefix} (MicroCloud)"
        print_kv "Current topology" "${current_microcloud_node_count} nodes"
        echo ""
        echo "  1) Add nodes / reconcile in place (preserve existing nodes)"
        echo "  2) Rebuild  (destroy and redeploy from scratch)"
        echo "  3) Delete lab and exit"
        echo "  0) Cancel"
        echo ""
        read -p "Select: " mc_manage_action
        case "${mc_manage_action,,}" in
            1|add)
                microcloud_update_action="add"
                if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                    log_info "Update mode: add node(s) to existing MicroCloud training infrastructure (student joins them)."
                else
                    log_info "Update mode: add and automatically join node(s) to the existing MicroCloud cluster."
                fi
                ;;
            2|rebuild)
                microcloud_update_action="rebuild"
                log_warn "Rebuilding MicroCloud lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    3 1 "$DEPLOYMENT_MODE" "$current_microcloud_node_count"
                existing_workspace=false
                ;;
            3|delete)
                log_warn "Deleting MicroCloud lab: ${workspace_name}"
                destroy_environment \
                    "$workspace_name" "$user_prefix" "$scenario" \
                    3 1 "$DEPLOYMENT_MODE" "$current_microcloud_node_count"
                log_success "MicroCloud lab deleted."
                exit 0
                ;;
            0|""|cancel)
                echo "Cancelled."; exit 0
                ;;
            *)
                echo "Invalid selection."; exit 1
                ;;
        esac
    fi
fi

if [[ "$scenario" == "k8s-snap" ]]; then
    if [[ "$existing_workspace" == true && "$k8s_update_action" == "add" ]]; then
        echo ""
        read -p "Target control-plane nodes [default: ${current_k8s_cp_count}, allowed: 1 or 3, must be >= current]: " k8s_control_plane_count_input
        k8s_control_plane_count="${k8s_control_plane_count_input:-$current_k8s_cp_count}"

        if [[ "$k8s_control_plane_count" != "1" && "$k8s_control_plane_count" != "3" ]]; then
            echo "Invalid control-plane count. Allowed values: 1 or 3."
            exit 1
        fi

        if (( k8s_control_plane_count < current_k8s_cp_count )); then
            echo "Shrinking control-plane nodes in add mode is not supported. Choose rebuild to shrink."
            exit 1
        fi

        echo ""
        read -p "Target worker-only nodes [default: ${current_k8s_worker_count}, enter 0 for none, must be >= current]: " k8s_worker_count_input
        k8s_worker_count="${k8s_worker_count_input:-$current_k8s_worker_count}"

        if ! [[ "$k8s_worker_count" =~ ^[0-9]+$ ]]; then
            echo "Invalid worker count. It must be 0 or greater."
            exit 1
        fi

        if (( k8s_worker_count < current_k8s_worker_count )); then
            echo "Shrinking worker-only nodes in add mode is not supported. Choose rebuild to shrink."
            exit 1
        fi

        if [[ "$k8s_control_plane_count" == "$current_k8s_cp_count" && "$k8s_worker_count" == "$current_k8s_worker_count" ]]; then
            if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                log_info "Topology is unchanged. The training infrastructure will be validated in place."
            else
                log_info "Topology is unchanged. The existing lab will be checked and reconciled in place."
            fi
        else
            log_info "The existing lab will be expanded in place."
        fi
    else
        echo ""
        read -p "Number of control-plane nodes [default: 3, allowed: 1 or 3]: " k8s_control_plane_count_input
        k8s_control_plane_count="${k8s_control_plane_count_input:-3}"

        if [[ "$k8s_control_plane_count" != "1" && "$k8s_control_plane_count" != "3" ]]; then
            echo "Invalid control-plane count. Allowed values: 1 or 3."
            exit 1
        fi

        echo ""
        read -p "Number of worker-only nodes [default: 1, enter 0 for none]: " k8s_worker_count_input
        k8s_worker_count="${k8s_worker_count_input:-1}"

        if ! [[ "$k8s_worker_count" =~ ^[0-9]+$ ]]; then
            echo "Invalid worker count. It must be 0 or greater."
            exit 1
        fi
    fi

    if [[ "$k8s_update_action" == "add" ]]; then
        read -r K8S_CONTROL_PLANE_CPU K8S_CONTROL_PLANE_MEMORY_GIB K8S_WORKER_CPU K8S_WORKER_MEMORY_GIB < <(
            get_k8s_sizing_from_state "$workspace_name"
        )
        print_section "K8s Sizing (preserved from existing nodes)"
        print_kv "Control-plane" "${K8S_CONTROL_PLANE_CPU} vCPU / ${K8S_CONTROL_PLANE_MEMORY_GIB} GB"
        print_kv "Worker" "${K8S_WORKER_CPU} vCPU / ${K8S_WORKER_MEMORY_GIB} GB"
        print_kv "Note" "New nodes will be created with the same sizing as existing nodes"
    else
        configure_k8s_sizing "$k8s_control_plane_count" "$k8s_worker_count"
    fi
fi

if [[ "$scenario" == "microcloud" ]]; then
    MICROCLOUD_VERIFY_START_NODE=1
    if [[ "${existing_workspace:-false}" == true && "${microcloud_update_action:-}" == "add" ]]; then
        default_target_mc_nodes=$(( current_microcloud_node_count < MICROCLOUD_MAX_NODES ? current_microcloud_node_count + 1 : current_microcloud_node_count ))
        echo ""
        read -p "Target MicroCloud node count [default: ${default_target_mc_nodes}, allowed: ${current_microcloud_node_count}-${MICROCLOUD_MAX_NODES}, must be >= current]: " microcloud_node_count_input
        MICROCLOUD_NODE_COUNT="${microcloud_node_count_input:-$default_target_mc_nodes}"

        if ! [[ "$MICROCLOUD_NODE_COUNT" =~ ^[0-9]+$ ]] || (( MICROCLOUD_NODE_COUNT > MICROCLOUD_MAX_NODES )); then
            echo "Invalid MicroCloud node count. Enter a value from ${current_microcloud_node_count} to ${MICROCLOUD_MAX_NODES}."
            exit 1
        fi
        if (( MICROCLOUD_NODE_COUNT < current_microcloud_node_count )); then
            echo "Shrinking MicroCloud nodes in add mode is not supported. Choose rebuild to shrink."
            exit 1
        fi

        IFS='|' read -r MICROCLOUD_NODE_CPU MICROCLOUD_NODE_MEMORY_MB \
            MICROCLOUD_ROOT_DISK_GIB MICROCLOUD_CEPH_DISK_GIB MICROCLOUD_LOCAL_DISK_GIB \
            MICROCLOUD_NETWORK_MODE MICROCLOUD_OVN_UNDERLAY_CIDR MICROCLOUD_CEPH_GENERAL_CIDR \
            < <(get_microcloud_config_from_state "$workspace_name")

        if [[ "$MICROCLOUD_NETWORK_MODE" == "fully-segregated-4nic" ]]; then
            if ! validate_microcloud_cidr "$MICROCLOUD_OVN_UNDERLAY_CIDR" "$MICROCLOUD_NODE_COUNT" >/dev/null \
                || ! validate_microcloud_cidr "$MICROCLOUD_CEPH_GENERAL_CIDR" "$MICROCLOUD_NODE_COUNT" >/dev/null; then
                log_warn "Existing 4-NIC subnets (${MICROCLOUD_OVN_UNDERLAY_CIDR}, ${MICROCLOUD_CEPH_GENERAL_CIDR}) cannot fit ${MICROCLOUD_NODE_COUNT} nodes."
                exit 1
            fi
        fi

        print_section "MicroCloud Sizing (preserved from existing nodes)"
        print_kv "Node sizing" "${MICROCLOUD_NODE_CPU} vCPU / $((MICROCLOUD_NODE_MEMORY_MB / 1024)) GB RAM"
        print_kv "Disks per node" "root=${MICROCLOUD_ROOT_DISK_GIB} GB, ceph=${MICROCLOUD_CEPH_DISK_GIB} GB$( [[ "$DEPLOYMENT_MODE" == "training" ]] && printf ', local=%s GB' "$MICROCLOUD_LOCAL_DISK_GIB" )"
        print_kv "Network mode" "$(microcloud_network_mode_label)"
        print_kv "Note" "New nodes will be created with the exact same sizing and network layout"

        added_mc_nodes=$(( MICROCLOUD_NODE_COUNT - current_microcloud_node_count ))
        if (( added_mc_nodes > 0 )); then
            added_mc_ram_gib=$(( (added_mc_nodes * MICROCLOUD_NODE_MEMORY_MB + 1023) / 1024 ))
            per_node_disk_gib=$(( MICROCLOUD_ROOT_DISK_GIB + MICROCLOUD_CEPH_DISK_GIB ))
            if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                per_node_disk_gib=$(( per_node_disk_gib + MICROCLOUD_LOCAL_DISK_GIB ))
            fi
            added_mc_disk_gib=$(( added_mc_nodes * per_node_disk_gib ))
            check_service_resources "MicroCloud scale-out (+${added_mc_nodes} node)" "$added_mc_ram_gib" "$added_mc_disk_gib" || exit 1
            log_info "Expanding MicroCloud lab from ${current_microcloud_node_count} to ${MICROCLOUD_NODE_COUNT} nodes."
        else
            if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                log_info "Node count is unchanged (${MICROCLOUD_NODE_COUNT}). Training infrastructure will be validated in place."
            else
                log_info "Node count is unchanged (${MICROCLOUD_NODE_COUNT}). Existing MicroCloud cluster will be reconciled in place."
            fi
        fi
        MICROCLOUD_VERIFY_START_NODE=$(( current_microcloud_node_count + 1 ))
    else
        echo ""
        read -p "MicroCloud node count [default: 3, allowed: 3-${MICROCLOUD_MAX_NODES}]: " microcloud_node_count_input
        MICROCLOUD_NODE_COUNT="${microcloud_node_count_input:-3}"

        if ! [[ "$MICROCLOUD_NODE_COUNT" =~ ^[0-9]+$ ]] \
            || (( MICROCLOUD_NODE_COUNT < 3 || MICROCLOUD_NODE_COUNT > MICROCLOUD_MAX_NODES )); then
            echo "Invalid MicroCloud node count. Enter a value from 3 to ${MICROCLOUD_MAX_NODES}."
            exit 1
        fi

        if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
            configure_microcloud_batch_network_mode
        else
            configure_microcloud_network_mode "$workspace_name"
        fi
        configure_microcloud_sizing "$MICROCLOUD_NODE_COUNT"
    fi
fi

if [[ "$scenario" == "k8s-juju" ]]; then
    if [[ "$existing_workspace" == true && "$k8s_juju_update_action" == "add" ]]; then
        echo ""
        read -p "Target control-plane nodes [default: ${current_k8s_cp_count}, allowed: 1 or 3, must be >= current]: " k8s_juju_cp_count_input
        k8s_juju_cp_count="${k8s_juju_cp_count_input:-$current_k8s_cp_count}"
    else
        echo ""
        read -p "Number of control-plane nodes [default: 1, allowed: 1 or 3]: " k8s_juju_cp_count_input
        k8s_juju_cp_count="${k8s_juju_cp_count_input:-1}"
    fi

    if [[ "$k8s_juju_cp_count" != "1" && "$k8s_juju_cp_count" != "3" ]]; then
        echo "Invalid control-plane count. Allowed values: 1 or 3."
        exit 1
    fi

    if [[ "$existing_workspace" == true && "$k8s_juju_update_action" == "add" ]] && (( k8s_juju_cp_count < current_k8s_cp_count )); then
        echo "Shrinking control-plane nodes in update mode is not supported. Choose rebuild to shrink."
        exit 1
    fi

    if [[ "$existing_workspace" == true && "$k8s_juju_update_action" == "add" ]]; then
        echo ""
        read -p "Target worker nodes [default: ${current_k8s_worker_count}, enter 1 or more, must be >= current]: " k8s_juju_worker_count_input
        k8s_juju_worker_count="${k8s_juju_worker_count_input:-$current_k8s_worker_count}"
    else
        echo ""
        read -p "Number of worker nodes [default: 1, enter 1 or more]: " k8s_juju_worker_count_input
        k8s_juju_worker_count="${k8s_juju_worker_count_input:-1}"
    fi

    if ! [[ "$k8s_juju_worker_count" =~ ^[0-9]+$ ]] || (( k8s_juju_worker_count < 1 )); then
        echo "Invalid worker count. It must be 1 or greater."
        exit 1
    fi

    if [[ "$existing_workspace" == true && "$k8s_juju_update_action" == "add" ]] && (( k8s_juju_worker_count < current_k8s_worker_count )); then
        echo "Shrinking worker nodes in update mode is not supported. Choose rebuild to shrink."
        exit 1
    fi

    if [[ "$existing_workspace" == true && "$k8s_juju_update_action" == "add" ]]; then
        if [[ "$k8s_juju_cp_count" == "$current_k8s_cp_count" && "$k8s_juju_worker_count" == "$current_k8s_worker_count" ]]; then
            if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
                log_info "Topology is unchanged. The K8s Juju training infrastructure will be validated in place."
            else
                log_info "Topology is unchanged. The existing K8s Juju lab will be reconciled in place."
            fi
        else
            log_info "The existing K8s Juju lab will be expanded in place."
        fi

        read -r K8S_JUJU_CP_CPU K8S_JUJU_CP_MEMORY_GIB K8S_JUJU_WORKER_CPU K8S_JUJU_WORKER_MEMORY_GIB < <(
            get_k8s_sizing_from_state "$workspace_name"
        )
        print_section "K8s Juju Sizing (preserved from existing nodes)"
        print_kv "Control-plane" "${K8S_JUJU_CP_CPU} vCPU / ${K8S_JUJU_CP_MEMORY_GIB} GB"
        print_kv "Worker" "${K8S_JUJU_WORKER_CPU} vCPU / ${K8S_JUJU_WORKER_MEMORY_GIB} GB"
        print_kv "Note" "New nodes will be created with the same sizing as existing nodes"
    else
        configure_k8s_sizing "$k8s_juju_cp_count" "$k8s_juju_worker_count"
        K8S_JUJU_CP_CPU="$K8S_CONTROL_PLANE_CPU"
        K8S_JUJU_CP_MEMORY_GIB="$K8S_CONTROL_PLANE_MEMORY_GIB"
        K8S_JUJU_WORKER_CPU="$K8S_WORKER_CPU"
        K8S_JUJU_WORKER_MEMORY_GIB="$K8S_WORKER_MEMORY_GIB"
    fi
fi

local batch_rc=0
if [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
    validate_batch_resource_names
    validate_batch_existing_workspaces
    print_batch_capacity_plan
    confirm_batch_plan
    run_batch_deployments || batch_rc=$?
else
    deploy_lab \
        "$user_prefix" \
        "$workspace_name" \
        "$inventory_file" \
        "$MICROCLOUD_OVN_UNDERLAY_CIDR" \
        "$MICROCLOUD_CEPH_GENERAL_CIDR"
fi

if [[ "$DEPLOYMENT_MODE" == "training" ]]; then
    if tb_write_access_cards; then
        print_section "Participant Access Cards"
        print_kv "Cards directory" "$(lab_display_path "$TRAINING_CARDS_DIR")"
        print_kv "Participant kits" "$(lab_display_path "$(tb_kits_dir)")"
        print_kv "Instructor summary" "$(lab_display_path "$TRAINING_INSTRUCTOR_SUMMARY")"
    else
        log_warn "Could not update participant access cards. Run '${LAB_CLI_NAME} --cards' to retry."
    fi
fi

if [[ "$scenario" == "microcloud" ]]; then
    lab_overview || log_warn "Could not show the lab overview. Run menu 13 > Environment details to retry."
elif [[ "$DEPLOYMENT_SCOPE" == "batch" ]]; then
    print_remote_tunnel_hint
fi

(( batch_rc == 0 )) || exit "$batch_rc"

}

print_cli_usage() {
    local cmd="${LAB_CLI_NAME:-./orchestrate.sh}"
    cat <<EOF
Usage:
  ${cmd}                          Start the interactive lab deployment menu
  ${cmd} --prepare                Install/verify host tools, LXD defaults & SSH key
  ${cmd} --preflight [--skip-network]
                                  Run read-only host, KVM, firewall & allowlist checks
  ${cmd} --overview               Show environment details, service logins & OVN values
  ${cmd} --progress               Show live student lab status & readiness table
  ${cmd} --cards [--pro-tokens FILE] [--host-address HOST]
                                  Generate/refresh participant cards & zip kits
  ${cmd} --tunnel-users [status|sync|create <pfx> <N>|remove]
                                  Manage isolated student OS SSH tunnel accounts
  ${cmd} --start <target>         Start <lab>, <prefix>, service, or 'all'
  ${cmd} --stop <target>          Stop <lab>, <prefix>, service, or 'all'
  ${cmd} --reset-demos            Reset installed MAAS, COS, Landscape & DR demos
  ${cmd} --cache [status|enable|warm|warm-snaps|disable|purge]
                                  Manage host APT cacher, image & snap cache
  ${cmd} --remote [user@]host[:port] [remote-opts] [args...]
                                  Push to a remote Ubuntu server, run there & pull ./output/
  ${cmd} --update [ref]           Update code in place (preserves all VMs, state & ./output/)
  ${cmd} --uninstall              Remove global 'lab-automation' launcher (keeps lab state)
  ${cmd} --version                Show installed version and path
  ${cmd} -h, --help               Show this help message
EOF
}

main() {
    local rc=0 last_rc=0

    if (( $# > 0 )); then
        case "$1" in
            --prepare | --prep | --prepare-host)
                shift
                "${SCRIPT_DIR}/prep_host.sh" "$@"
                exit $?
                ;;
            --remote)
                shift
                run_remote_orchestrate "$@"
                exit $?
                ;;
            --update)
                shift
                run_self_update "$@"
                exit $?
                ;;
            --uninstall)
                shift
                run_self_uninstall "$@"
                exit $?
                ;;
            --version | -v)
                shift
                if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
                    echo "Usage: ${LAB_CLI_NAME} --version"
                    echo "Prints the installed Canonical Lab Automation version and directory."
                    exit 0
                fi
                print_lab_automation_version
                exit 0
                ;;
            --preflight | --check)
                shift
                run_preflight "$@"
                exit $?
                ;;
            --overview)
                shift
                if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
                    echo "Usage: ${LAB_CLI_NAME} --overview"
                    echo "Shows environment details, shared-service logins, DR pairs, and OVN uplink values."
                    exit 0
                fi
                lab_overview
                exit $?
                ;;
            --progress)
                shift
                if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
                    echo "Usage: ${LAB_CLI_NAME} --progress"
                    echo "Probes student labs in parallel and writes ./output/instructor/student-progress.csv."
                    exit 0
                fi
                lab_student_progress
                exit $?
                ;;
            --cards)
                shift
                tb_cli_main --cards "$@"
                exit $?
                ;;
            --tunnel-users)
                shift
                tunnel_users_cli "$@"
                exit $?
                ;;
            --cache)
                shift
                pkg_cache_cli "${1:-status}"
                exit $?
                ;;
            --reset-demos)
                shift
                if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
                    echo "Usage: ${LAB_CLI_NAME} --reset-demos"
                    echo "Resets installed MAAS, COS Lite, Landscape, and 2-Site DR demo environments in place."
                    exit 0
                fi
                reset_all_demos
                exit $?
                ;;
            --start)
                shift
                power_cli_control "start" "${1:-}"
                exit $?
                ;;
            --stop)
                shift
                power_cli_control "stop" "${1:-}"
                exit $?
                ;;
            -h | --help)
                print_cli_usage
                exit 0
                ;;
            *)
                log_warn "Unknown argument: $1"
                print_cli_usage
                exit 1
                ;;
        esac
    fi

    if (( EUID == 0 )); then
        log_warn "Do not run ${LAB_CLI_NAME:-orchestrate.sh} as root or with sudo."
        log_warn "Run '${LAB_CLI_NAME:-./orchestrate.sh} --prepare' as your regular user, then run '${LAB_CLI_NAME:-./orchestrate.sh}'."
        exit 1
    fi

    cd "$SCRIPT_DIR"
    clear_screen
    print_banner

    ensure_tools
    detect_lxd_defaults
    init_opentofu

    while true; do
        print_main_menu
        if ! read_menu_choice; then
            echo ""
            exit "$last_rc"
        fi
        if [[ "$MENU_CHOICE" == "0" ]]; then
            echo "Exiting."
            exit 0
        fi

        # Every action runs in its own subshell, so the exit calls inside the lab flows
        # end only that action and the menu comes back. errexit is enabled again inside
        # because bash ignores it in a subshell that is part of an if/||/&& list.
        set +e
        ( set -e; run_menu_action "$MENU_CHOICE" )
        rc=$?
        set -e
        last_rc=$rc
        if (( rc != 0 )); then
            log_warn "The action ended with exit status ${rc}; see the output above."
        fi

        if ! pause_before_menu; then
            echo ""
            exit "$last_rc"
        fi
        print_banner
    done
}

source "${SCRIPT_DIR}/scripts/cluster_manager.sh"
source "${SCRIPT_DIR}/scripts/landscape.sh"
source "${SCRIPT_DIR}/scripts/cos.sh"
source "${SCRIPT_DIR}/scripts/maas.sh"
source "${SCRIPT_DIR}/scripts/lab_overview.sh"
source "${SCRIPT_DIR}/scripts/tunnel_users.sh"
source "${SCRIPT_DIR}/scripts/training_bundle.sh"
source "${SCRIPT_DIR}/scripts/preflight.sh"
source "${SCRIPT_DIR}/scripts/power_management.sh"
source "${SCRIPT_DIR}/scripts/pkg_cache.sh"
source "${SCRIPT_DIR}/scripts/dr_demo.sh"
source "${SCRIPT_DIR}/scripts/remote.sh"
source "${SCRIPT_DIR}/scripts/self_update.sh"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi