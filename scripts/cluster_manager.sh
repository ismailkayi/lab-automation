#!/bin/bash
# Instructor Cluster Manager service. Sourced by orchestrate.sh, which provides
# log_info/log_warn/log_success/print_section/print_kv.

CM_VM="lab-cluster-manager"
CM_NETWORK="lab-cmbr0"
CM_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/cluster-manager"
CM_SETTINGS="${CM_STATE_DIR}/settings.env"
CM_PARTICIPANT_CSV="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/shared-services/cluster-manager/participant-access.csv"
CM_GUEST_SCRIPT="${SCRIPT_DIR}/scripts/cluster_manager_guest.sh"

cm_lxc() { lxc --project default "$@" </dev/null; }

# Prints the first 172.31.X.0/24 prefix (e.g. 172.31.0) that does not overlap
# host routes or LXD networks. 172.30.0.0/16 is used by MicroCloud uplinks.
# Extra arguments are CIDRs that must be avoided as well, for subnets that are
# chosen together but not created yet.
# shellcheck disable=SC2120
cm_pick_subnet_prefix() {
    local routes networks
    routes="$(ip -j -4 route show table all)" || return 1
    networks="$(lxc network list local: --all-projects --format json)" || return 1
    python3 - "$routes" "$networks" "$@" <<'PY'
import ipaddress, json, sys
used = [ipaddress.ip_network(extra, strict=False) for extra in sys.argv[3:]]
for route in json.loads(sys.argv[1]):
    if route.get("dst", "default") != "default":
        used.append(ipaddress.ip_network(route["dst"], strict=False))
for network in json.loads(sys.argv[2]):
    config = network.get("config") or {}
    for key in ("ipv4.address", "ipv4.routes", "user.lab-automation.cidr"):
        for value in config.get(key, "").split(","):
            try:
                used.append(ipaddress.ip_network(value.strip(), strict=False))
            except ValueError:
                pass
for third in range(256):
    candidate = ipaddress.ip_network(f"172.31.{third}.0/24")
    if not any(candidate.overlaps(net) for net in used if net.version == 4):
        print(f"172.31.{third}")
        break
else:
    sys.exit("No free 172.31.X.0/24 subnet found")
PY
}

# Letters and digits only: a leading "-" would be parsed as an option by kcadm.
cm_random_password() {
    python3 -c 'import secrets, string; a = string.ascii_letters + string.digits; print("".join(secrets.choice(a) for _ in range(24)))'
}

# shellcheck disable=SC2120
cm_saved_profile() {
    local file="${1:-$CM_SETTINGS}"
    [[ -f "$file" ]] || return 0
    (
        # shellcheck source=/dev/null
        source "$file"
        if [[ -n "${PROFILE:-}" ]]; then
            echo "$PROFILE"
        elif [[ "${PARTICIPANT_COUNT:-}" == "0" ]]; then
            echo "demo"
        else
            echo "training"
        fi
    )
}

# Chooses Demo vs Training profile on first install unless CM_PROFILE or CM_PARTICIPANT_* was set.
# Returns 2 on cancel.
cm_read_profile() {
    local reply=""
    if [[ -f "$CM_SETTINGS" ]]; then
        CM_PROFILE="$(cm_saved_profile)"
        return 0
    fi
    if [[ -n "${CM_PARTICIPANT_PREFIX:-}" || -n "${CM_PARTICIPANT_COUNT:-}" ]]; then
        CM_PROFILE="${CM_PROFILE:-training}"
        return 0
    fi
    if [[ -n "${CM_PROFILE:-}" ]]; then
        case "$CM_PROFILE" in
            demo | training) return 0 ;;
            *)
                log_warn "CM_PROFILE must be 'demo' or 'training' (got '${CM_PROFILE}')."
                return 1
                ;;
        esac
    fi

    print_section "Cluster Manager Profile"
    echo "  1) Demo (instructor-only login; no student accounts)"
    echo "  2) Training (creates participant accounts student01..NN)"
    echo "  0) Cancel"
    echo ""
    while true; do
        if ! read -r -p "Select profile [2]: " reply; then
            CM_PROFILE="training"
            return 0
        fi
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            1 | demo)
                CM_PROFILE="demo"
                return 0
                ;;
            "" | 2 | training)
                CM_PROFILE="training"
                return 0
                ;;
            0)
                echo "Cancelled."
                return 2
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid Cluster Manager profile '${reply}'. Enter 1 (demo) or 2 (training)."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2 or 0."
                ;;
        esac
    done
}

# Creates the settings file on first use; afterwards only the participant count can grow.
# When CM_PROFILE=demo, creates 0 participant accounts; when CM_PARTICIPANT_* is set, runs non-interactively.
cm_prepare_settings() {
    local prefix count current subnet rc=0 profile=""
    mkdir -p "$CM_STATE_DIR"
    chmod 700 "$CM_STATE_DIR"
    if [[ -f "$CM_SETTINGS" ]]; then
        # shellcheck source=/dev/null
        source "$CM_SETTINGS"
        profile="${PROFILE:-$(cm_saved_profile)}"
        current="${PARTICIPANT_COUNT:-0}"
        if [[ "$profile" == "demo" && -z "${CM_PARTICIPANT_COUNT:-}" && "${CM_PROFILE:-demo}" == "demo" ]]; then
            return 0
        fi
        if [[ -n "${CM_PARTICIPANT_COUNT:-}" ]]; then
            count="$CM_PARTICIPANT_COUNT"
            if ! [[ "$count" =~ ^[0-9]+$ ]] || (( count < 0 || count > 50 )); then
                log_warn "CM_PARTICIPANT_COUNT must be a number between 0 and 50 (got '${count}')."
                return 1
            fi
            # Existing accounts are never removed; keep the higher count.
            (( count < current )) && count="$current"
        else
            read -r -p "Number of participant accounts [current: ${current}]: " count
            count="${count:-$current}"
            if ! [[ "$count" =~ ^[0-9]+$ ]] || (( count < current || count > 50 )); then
                log_warn "Enter a number between ${current} and 50; existing accounts are never removed."
                return 1
            fi
        fi
        sed -i "s/^PARTICIPANT_COUNT=.*/PARTICIPANT_COUNT=${count}/" "$CM_SETTINGS"
        if (( count > 0 )) && grep -q '^PROFILE=demo$' "$CM_SETTINGS"; then
            sed -i 's/^PROFILE=.*/PROFILE=training/' "$CM_SETTINGS"
        fi
        return 0
    fi

    cm_read_profile || rc=$?
    (( rc == 0 )) || return "$rc"

    if [[ "$CM_PROFILE" == "demo" ]]; then
        prefix="demo"
        count=0
    elif [[ -n "${CM_PARTICIPANT_PREFIX:-}" || -n "${CM_PARTICIPANT_COUNT:-}" ]]; then
        prefix="${CM_PARTICIPANT_PREFIX:-student}"
        count="${CM_PARTICIPANT_COUNT:-12}"
    else
        read -r -p "Participant username prefix [student]: " prefix
        prefix="${prefix:-student}"
        read -r -p "Number of participant accounts [12]: " count
        count="${count:-12}"
    fi
    if ! [[ "$prefix" =~ ^[a-z][a-z0-9-]{0,20}$ ]]; then
        log_warn "Use lowercase letters, digits and hyphens, starting with a letter."
        return 1
    fi
    if [[ "$CM_PROFILE" == "demo" ]]; then
        count=0
    elif ! [[ "$count" =~ ^[0-9]+$ ]] || (( count < 1 || count > 50 )); then
        log_warn "Enter a number between 1 and 50."
        return 1
    fi
    subnet="$(cm_pick_subnet_prefix)" || { log_warn "Could not choose a free service subnet."; return 1; }
    (
        umask 077
        cat > "$CM_SETTINGS" <<EOF
PROFILE=${CM_PROFILE}
SUBNET_PREFIX=${subnet}
PARTICIPANT_PREFIX=${prefix}
PARTICIPANT_COUNT=${count}
INSTRUCTOR_PASSWORD=$(cm_random_password)
KEYCLOAK_ADMIN_PASSWORD=$(cm_random_password)
OIDC_CLIENT_SECRET=$(cm_random_password)
EOF
    )
}

cm_ensure_infrastructure() {
    local -a storage_args=()
    # shellcheck source=/dev/null
    source "$CM_SETTINGS"
    if ! cm_lxc network show "local:${CM_NETWORK}" >/dev/null 2>&1; then
        log_info "Creating bridge ${CM_NETWORK} (${SUBNET_PREFIX}.0/24)."
        cm_lxc network create "local:${CM_NETWORK}" \
            ipv4.address="${SUBNET_PREFIX}.1/24" ipv4.nat=true ipv6.address=none \
            ipv4.dhcp.ranges="${SUBNET_PREFIX}.10-${SUBNET_PREFIX}.99" \
            user.lab-automation.component=cluster-manager || return 1
    elif [[ "$(cm_lxc network get "local:${CM_NETWORK}" ipv4.address)" != "${SUBNET_PREFIX}.1/24" ]]; then
        log_warn "Bridge ${CM_NETWORK} exists with a different subnet; refusing to continue."
        return 1
    fi

    if ! cm_lxc info "local:${CM_VM}" >/dev/null 2>&1; then
        local available_gib
        available_gib=$(awk '/MemAvailable:/ {print int($2 / 1048576)}' /proc/meminfo)
        if (( available_gib < 16 )) && [[ "${CM_SKIP_RAM_PROMPT:-0}" != "1" && "${SKIP_RESOURCE_PROMPT:-0}" != "1" ]]; then
            log_warn "Only ${available_gib} GiB RAM is currently available; the service VM uses 12 GiB."
            confirm_resource_overcommit "Continue anyway?" || return 1
        fi
        [[ -n "${LXD_STORAGE_POOL:-}" ]] && storage_args=(--storage "$LXD_STORAGE_POOL")
        log_info "Creating VM ${CM_VM} (6 vCPU, 12 GiB RAM, 80 GiB disk)."
        cm_lxc launch "$CM_VM_IMAGE" "local:${CM_VM}" --vm --network "$CM_NETWORK" \
            "${storage_args[@]}" -c limits.cpu=6 -c limits.memory=12GiB -d root,size=80GiB \
            -c user.lab-automation.component=cluster-manager || return 1
    elif [[ "$(cm_lxc list "local:${CM_VM}" -c s -f csv)" != "RUNNING" ]]; then
        cm_lxc start "local:${CM_VM}" || return 1
    fi

    log_info "Waiting for the VM agent."
    local _
    for _ in $(seq 1 60); do
        cm_lxc exec "local:${CM_VM}" -- true >/dev/null 2>&1 && return 0
        sleep 5
    done
    log_warn "The VM agent did not start within 5 minutes."
    return 1
}

cm_write_access_files() {
    # shellcheck source=/dev/null
    source "$CM_SETTINGS"
    local number username csv="${CM_STATE_DIR}/participant-access.csv"
    local manager="https://${SUBNET_PREFIX}.220" keycloak="http://${SUBNET_PREFIX}.210:8080"
    (
        umask 077
        echo "username,password,cluster_manager_url,keycloak_url" > "$csv"
        if (( PARTICIPANT_COUNT > 0 )); then
            for number in $(seq 1 "$PARTICIPANT_COUNT"); do
                username="$(printf '%s%02d' "$PARTICIPANT_PREFIX" "$number")"
                echo "${username},admingroup${number},${manager},${keycloak}" >> "$csv"
            done
        fi
        cat > "${CM_STATE_DIR}/instructor-access.txt" <<EOF
Profile:          ${PROFILE:-training}
Cluster Manager:  ${manager}
Instructor login: instructor / ${INSTRUCTOR_PASSWORD}
Keycloak admin:   ${keycloak}/admin/  lab-admin / ${KEYCLOAK_ADMIN_PASSWORD}
EOF
        if (( PARTICIPANT_COUNT > 0 )) && [[ "$CM_STATE_DIR" == *"/lab-automation/cluster-manager" ]]; then
            mkdir -p "$(dirname "$CM_PARTICIPANT_CSV")"
            chmod 700 "$(dirname "$CM_PARTICIPANT_CSV")"
            cp -f "$csv" "$CM_PARTICIPANT_CSV"
            chmod 600 "$CM_PARTICIPANT_CSV"
        fi
    )
}

cm_install() {
    local -a versions=()
    local rc=0
    version_env_args versions CM_
    cm_prepare_settings || rc=$?
    if (( rc == 2 )); then
        return 0
    fi
    (( rc == 0 )) || return 1
    cm_ensure_infrastructure || return 1
    cm_lxc file push "$CM_SETTINGS" "local:${CM_VM}/root/cluster-manager.env" --mode 0600 || return 1
    cm_lxc file push "$CM_GUEST_SCRIPT" "local:${CM_VM}/root/cluster-manager-setup.sh" --mode 0700 || return 1

    log_info "Installing inside the VM; output is also saved to ${CM_STATE_DIR}/setup.log"
    if ! cm_lxc exec "local:${CM_VM}" "${versions[@]}" -- bash /root/cluster-manager-setup.sh 2>&1 \
        | tee -a "${CM_STATE_DIR}/setup.log"; then
        log_warn "Installation stopped. Rerun 'Install / resume' after fixing the reported problem."
        return 1
    fi
    cm_write_access_files
    log_success "Cluster Manager is ready."
    cm_show_access
}

# Generates a single-use enrollment token for CLUSTER_NAME via the Juju action inside lab-cluster-manager.
cm_generate_join_token() {
    local cluster_name="$1" raw=""
    raw="$(cm_lxc exec "local:${CM_VM}" -- juju run -m lab-cm:cluster-manager \
        microcloud-cluster-manager-k8s/leader enroll-cluster "cluster=${cluster_name}" --format json 2>/dev/null | cat)" || return 1
    python3 - "$raw" <<'PY'
import json, re, sys
data = json.loads(sys.argv[1])
def walk(obj):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k in ("token", "join-token", "join_token") and isinstance(v, str) and v.strip():
                return v.strip()
            found = walk(v)
            if found:
                return found
    elif isinstance(obj, list):
        for item in obj:
            found = walk(item)
            if found:
                return found
    elif isinstance(obj, str):
        m = re.search(r"join\s+([A-Za-z0-9+/=_-]{24,})", obj)
        if m:
            return m.group(1)
    return ""
tok = walk(data)
if not tok:
    sys.exit(1)
print(tok)
PY
}

# Enrolls an initialized full MicroCloud workspace into the local Cluster Manager service (idempotent).
cm_enroll_microcloud_workspace() {
    local ws_name="$1" cluster_label="${2:-}"
    local node1="${ws_name//_/-}-node-1" manager_ip="" current_cm="" token=""

    if [[ ! -f "$CM_SETTINGS" ]]; then
        log_warn "Cluster Manager is not installed yet. Install it from menu 9 first."
        return 1
    fi
    manager_ip="$(
        # shellcheck source=/dev/null
        source "$CM_SETTINGS"
        echo "${SUBNET_PREFIX}.220"
    )"
    [[ -n "$cluster_label" ]] || cluster_label="${ws_name%_microcloud}"

    if ! lxc info "local:${node1}" >/dev/null 2>&1; then
        log_warn "MicroCloud node ${node1} was not found."
        return 1
    fi

    current_cm="$(lxc exec "local:${node1}" -- microcloud cluster-manager show 2>/dev/null | cat || true)"
    if [[ "$current_cm" == *"${manager_ip}"* ]]; then
        log_info "${ws_name} is already enrolled in Cluster Manager (${manager_ip})."
        return 0
    fi

    log_info "Generating Cluster Manager join token for '${cluster_label}'..."
    if ! token="$(cm_generate_join_token "$cluster_label")" || [[ -z "$token" ]]; then
        log_warn "Could not generate an enrollment token for '${cluster_label}' (if the name is already registered, remove it in the Cluster Manager UI first)."
        return 1
    fi

    log_info "Enrolling ${ws_name} (${node1}) into Cluster Manager..."
    lxc exec "local:${node1}" -- microcloud cluster-manager join "$token" 2>&1 | cat
    if (( PIPESTATUS[0] != 0 )); then
        log_warn "Failed to enroll ${ws_name} into Cluster Manager."
        return 1
    fi
    log_success "Enrolled ${ws_name} as '${cluster_label}' in Cluster Manager (https://${manager_ip})."
}

cm_enroll_menu() {
    local -a full_mc_labs=()
    local i=0 choice="" ws=""
    if ! cm_installed || [[ ! -f "${CM_STATE_DIR}/instructor-access.txt" ]]; then
        log_warn "Install Cluster Manager first (option 1)."
        return 1
    fi
    mapfile -t full_mc_labs < <(list_existing_labs_for_scenario "microcloud" "full")
    if (( ${#full_mc_labs[@]} == 0 )); then
        log_warn "No full MicroCloud deployments found on this host (deploy one with menu 1 or menu 2 first)."
        return 0
    fi

    print_section "Enroll Full MicroCloud Labs in Cluster Manager"
    for i in "${!full_mc_labs[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${full_mc_labs[$i]}"
    done
    echo "  a) Enroll ALL full MicroCloud labs above"
    echo "  0) Cancel"
    echo ""
    read -r -p "Select: " choice || return 0
    choice="${choice//[[:space:]]/}"
    case "${choice,,}" in
        0 | "")
            echo "Cancelled."
            return 0
            ;;
        a | all)
            for ws in "${full_mc_labs[@]}"; do
                cm_enroll_microcloud_workspace "$ws" || return 1
            done
            ;;
        *)
            if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#full_mc_labs[@]} )); then
                cm_enroll_microcloud_workspace "${full_mc_labs[$((choice - 1))]}"
            else
                echo "Invalid selection."
                return 1
            fi
            ;;
    esac
}

cm_show_access() {
    if [[ ! -f "${CM_STATE_DIR}/instructor-access.txt" ]]; then
        log_warn "Cluster Manager has not completed installation yet."
        return 1
    fi
    print_section "Cluster Manager access"
    if [[ -f "$CM_SETTINGS" ]]; then
        local vm_state=""
        vm_state="$(cm_lxc list "local:${CM_VM}" --format csv -c s 2>/dev/null | head -n 1)"
        (
            # shellcheck source=/dev/null
            source "$CM_SETTINGS"
            ui_card_open "Cluster Manager" "${PROFILE:-training} · ${vm_state:-RUNNING}"
            ui_card_kv "Cluster Manager" "https://${SUBNET_PREFIX}.220"
            ui_card_kv "Instructor login" "instructor / ${INSTRUCTOR_PASSWORD}"
            ui_card_kv "Keycloak admin" "http://${SUBNET_PREFIX}.210:8080/admin/  (lab-admin / ${KEYCLOAK_ADMIN_PASSWORD})"
            if (( ${PARTICIPANT_COUNT:-0} > 0 )); then
                local shown_csv="${CM_STATE_DIR}/participant-access.csv"
                [[ -f "${CM_PARTICIPANT_CSV:-}" ]] && shown_csv="$(lab_display_path "$CM_PARTICIPANT_CSV")"
                ui_card_kv "Participant list" "${shown_csv} (${PARTICIPANT_COUNT} accounts)"
            else
                ui_card_kv "Participant list" "none (demo profile)"
            fi
            ui_card_close
        )
    else
        cat "${CM_STATE_DIR}/instructor-access.txt"
        echo ""
        print_kv "Participant list" "${CM_STATE_DIR}/participant-access.csv"
    fi
    echo ""
    log_warn "HTTP Keycloak and simple passwords: use only on the private lab network/VPN."
    print_remote_tunnel_hint "172.31.0.0/16"
}

cm_installed() {
    [[ -f "$CM_SETTINGS" ]] || cm_lxc info "local:${CM_VM}" >/dev/null 2>&1 \
        || cm_lxc network show "local:${CM_NETWORK}" >/dev/null 2>&1
}

cm_remove() {
    local vm_exists=false network_exists=false
    if ! cm_lxc info local: >/dev/null 2>&1; then
        log_warn "Local LXD is unavailable; Cluster Manager resources and credentials were not removed."
        return 1
    fi
    if cm_lxc info "local:${CM_VM}" >/dev/null 2>&1; then
        vm_exists=true
        if [[ "$(cm_lxc config get "local:${CM_VM}" user.lab-automation.component)" != "cluster-manager" ]]; then
            log_warn "${CM_VM} is not owned by the Cluster Manager deployment; nothing was removed."
            return 1
        fi
    fi
    if cm_lxc network show "local:${CM_NETWORK}" >/dev/null 2>&1; then
        network_exists=true
        if [[ "$(cm_lxc network get "local:${CM_NETWORK}" user.lab-automation.component)" != "cluster-manager" ]]; then
            log_warn "${CM_NETWORK} is not owned by the Cluster Manager deployment; nothing was removed."
            return 1
        fi
    fi
    if [[ "$vm_exists" == "true" ]]; then
        cm_lxc delete --force "local:${CM_VM}" || return 1
    fi
    if [[ "$network_exists" == "true" ]]; then
        cm_lxc network delete "local:${CM_NETWORK}" || return 1
    fi
    rm -f -- "$CM_SETTINGS" "${CM_STATE_DIR}/participant-access.csv" "${CM_PARTICIPANT_CSV:-}" \
        "${CM_STATE_DIR}/instructor-access.txt" "${CM_STATE_DIR}/setup.log" || return 1
    log_success "Cluster Manager service removed."
}

cm_destroy_warning() {
    log_warn "This deletes ${CM_VM}, bridge ${CM_NETWORK} and the stored credentials."
    log_warn "Participant labs are not touched, but their Cluster Manager registration stops working."
}

cm_destroy() {
    local answer
    cm_destroy_warning
    read -r -p "Type 'destroy' to continue: " answer
    [[ "$answer" == "destroy" ]] || { echo "Cancelled."; return 0; }
    cm_remove
}

cluster_manager_menu() {
    local choice=""
    if [[ ! -f "${CM_STATE_DIR}/instructor-access.txt" ]]; then
        cm_install
        return $?
    fi
    print_section "Cluster Manager ($(cm_saved_profile) profile)"
    echo "  1) Resume / verify installation (or add participant accounts in training mode)"
    echo "  2) Show access"
    echo "  3) Enroll full MicroCloud lab(s) automatically"
    echo "  0) Back to the main menu   (use menu 13 > Destroy environments to remove)"
    echo ""
    read -r -p "Select: " choice || return 0
    case "${choice//[[:space:]]/}" in
        1) cm_install ;;
        2) cm_show_access ;;
        3) cm_enroll_menu ;;
        0 | "") echo "Cancelled." ;;
        *) echo "Invalid selection."; return 1 ;;
    esac
}
