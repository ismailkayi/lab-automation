#!/bin/bash
# MAAS service (menu 12); sourced by orchestrate.sh. Supports two profiles:
#   - demo:     2 Ready demo machines (maas-demo-01..02) for instructor walkthroughs;
#   - training: instructor-chosen number of Ready machines (maas-lab-01..NN), each
#               in its own resource pool with a dedicated non-admin account.

MAAS_VM="lab-maas"
MAAS_NETWORK="lab-maasbr0"
MAAS_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/lab-automation/maas"
MAAS_SETTINGS="${MAAS_STATE_DIR}/settings.env"
MAAS_ACCESS="${MAAS_STATE_DIR}/access.env"
MAAS_OUTPUT_DIR="${LAB_OUTPUT_DIR:-${SCRIPT_DIR:-.}/output}/shared-services/maas"
MAAS_PARTICIPANT_CSV="${MAAS_OUTPUT_DIR}/participant-access.csv"
MAAS_PARTICIPANT_GUIDE="${MAAS_OUTPUT_DIR}/participant-instructions.txt"
MAAS_WEB_PORT=5240

# Remember whether sizing or machine count was explicitly provided via the environment.
MAAS_CPU_OVERRIDDEN="${MAAS_VM_CPU:+1}"
MAAS_MEMORY_OVERRIDDEN="${MAAS_VM_MEMORY_GIB:+1}"
MAAS_DISK_OVERRIDDEN="${MAAS_VM_DISK_GIB:+1}"
MAAS_COUNT_OVERRIDDEN="${MAAS_TARGET_COUNT:+1}"

# Sizes can be overridden from the environment before starting; versions come from versions.env.
MAAS_VM_CPU="${MAAS_VM_CPU:-6}"
MAAS_VM_MEMORY_GIB="${MAAS_VM_MEMORY_GIB:-10}"
MAAS_VM_DISK_GIB="${MAAS_VM_DISK_GIB:-100}"
MAAS_TARGET_COUNT="${MAAS_TARGET_COUNT:-2}"

maas_lxc() { lxc --project default "$@" </dev/null; }

maas_component_for_profile() {
    if [[ "${1:-demo}" == "training" ]]; then
        echo "maas-training"
    else
        echo "maas-demo"
    fi
}

maas_saved_profile() {
    local owner=""
    if [[ -f "$MAAS_SETTINGS" ]]; then
        (
            # shellcheck source=/dev/null
            source "$MAAS_SETTINGS"
            echo "${PROFILE:-demo}"
        )
        return 0
    fi
    owner="$(maas_lxc config get "local:${MAAS_VM}" user.lab-automation.component 2>/dev/null)" || owner=""
    if [[ -z "$owner" ]]; then
        owner="$(maas_lxc network get "local:${MAAS_NETWORK}" user.lab-automation.component 2>/dev/null)" || owner=""
    fi
    case "$owner" in
        maas-training) echo "training" ;;
        maas-demo) echo "demo" ;;
    esac
}

maas_owned() {
    local kind="$1" name="$2" expected="${3:-}" owner=""
    if [[ "$kind" == "network" ]]; then
        owner="$(maas_lxc network get "local:${name}" user.lab-automation.component)" || return 1
    else
        owner="$(maas_lxc config get "local:${name}" user.lab-automation.component)" || return 1
    fi
    if [[ -n "$expected" ]]; then
        [[ "$owner" == "$expected" ]] && return 0
        if [[ "$owner" == "maas-demo" && "$expected" == "maas-training" ]]; then
            log_warn "${name} belongs to the MAAS demo profile; destroy it from menu 13 before installing the training profile."
            return 1
        fi
        if [[ "$owner" == "maas-training" && "$expected" == "maas-demo" ]]; then
            log_warn "${name} belongs to the MAAS training profile; destroy it from menu 13 before installing the demo profile."
            return 1
        fi
        log_warn "${name} is not owned by the MAAS ${PROFILE:-demo}; refusing to change it."
        return 1
    fi
    if [[ "$owner" != "maas-demo" && "$owner" != "maas-training" ]]; then
        log_warn "${name} is not owned by the MAAS demo; refusing to change it."
        return 1
    fi
}

# Chooses the profile on first install; reruns reuse the saved profile without asking.
# Returns 2 when the user chooses 0 (Cancel).
maas_read_profile() {
    local saved="" reply=""
    if [[ -f "$MAAS_SETTINGS" ]]; then
        saved="$(maas_saved_profile)" || return 1
        if [[ -n "${MAAS_PROFILE:-}" && "$MAAS_PROFILE" != "$saved" ]]; then
            log_warn "MAAS is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${MAAS_PROFILE}'."
            return 1
        fi
        MAAS_PROFILE="$saved"
        return 0
    fi

    if [[ -n "${MAAS_PROFILE:-}" ]]; then
        case "$MAAS_PROFILE" in
            demo | training) return 0 ;;
            *)
                log_warn "MAAS_PROFILE must be 'demo' or 'training' (got '${MAAS_PROFILE}')."
                return 1
                ;;
        esac
    fi

    print_section "MAAS Profile"
    echo "  1) Demo (2 ready demo machines; instructor walkthrough)"
    echo "  2) Training (custom number of ready machines with isolated accounts)"
    echo "  0) Cancel"
    echo ""
    while true; do
        if ! read -r -p "Select profile [1]: " reply; then
            MAAS_PROFILE="demo"
            return 0
        fi
        reply="${reply//[[:space:]]/}"
        case "$reply" in
            "" | 1 | demo)
                MAAS_PROFILE="demo"
                return 0
                ;;
            2 | training)
                MAAS_PROFILE="training"
                return 0
                ;;
            0)
                echo "Cancelled."
                return 2
                ;;
            *)
                if ! stdin_is_tty; then
                    log_warn "Invalid MAAS profile '${reply}'. Enter 1 (demo) or 2 (training)."
                    return 1
                fi
                echo "Invalid selection. Enter 1, 2 or 0."
                ;;
        esac
    done
}

# Asks how many training machines to prepare on first install unless MAAS_TARGET_COUNT was exported.
maas_read_training_count() {
    local reply=""
    if [[ -f "$MAAS_SETTINGS" ]]; then
        return 0
    fi
    if [[ -n "$MAAS_COUNT_OVERRIDDEN" ]]; then
        return 0
    fi
    while true; do
        if ! read -r -p "Number of training machines [2] (1-20): " reply; then
            MAAS_TARGET_COUNT=2
            return 0
        fi
        reply="${reply//[[:space:]]/}"
        [[ -z "$reply" ]] && reply="2"
        if [[ "$reply" =~ ^[1-9][0-9]*$ ]] && (( reply <= 20 )); then
            MAAS_TARGET_COUNT="$reply"
            return 0
        fi
        if ! stdin_is_tty; then
            log_warn "Invalid machine count '${reply}'. Enter a whole number from 1 to 20."
            return 1
        fi
        echo "Enter a whole number from 1 to 20."
    done
}

# Scales lab-maas VM resources for the chosen training machine count when not overridden.
maas_apply_training_sizing() {
    local count="$1" mem disk cpu
    mem=$(( 8 + 2 * count ))
    (( mem < 10 )) && mem=10
    disk=$(( 60 + 20 * count ))
    (( disk < 100 )) && disk=100
    cpu=6
    (( count > 4 )) && cpu=8
    [[ -z "$MAAS_MEMORY_OVERRIDDEN" ]] && MAAS_VM_MEMORY_GIB="$mem"
    [[ -z "$MAAS_DISK_OVERRIDDEN" ]] && MAAS_VM_DISK_GIB="$disk"
    [[ -z "$MAAS_CPU_OVERRIDDEN" ]] && MAAS_VM_CPU="$cpu"
}

maas_require_number() {
    if ! [[ "$2" =~ ^[1-9][0-9]*$ ]]; then
        log_warn "$1 must be a positive whole number (got '$2')."
        return 1
    fi
}

maas_validate_sizing() {
    maas_require_number MAAS_VM_CPU "$MAAS_VM_CPU" || return 1
    maas_require_number MAAS_VM_MEMORY_GIB "$MAAS_VM_MEMORY_GIB" || return 1
    maas_require_number MAAS_VM_DISK_GIB "$MAAS_VM_DISK_GIB" || return 1
    maas_require_number MAAS_TARGET_COUNT "$MAAS_TARGET_COUNT" || return 1
}

# The demo machines are VMs inside the MAAS VM, so the host must offer nested KVM.
maas_check_kvm() {
    local file value
    if [[ ! -e /dev/kvm ]]; then
        log_warn "/dev/kvm is missing on this host; the MAAS demo machines are VMs and need KVM."
        return 1
    fi
    for file in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
        [[ -r "$file" ]] || continue
        value="$(<"$file")"
        [[ "$value" == "Y" || "$value" == "1" ]] && return 0
        log_warn "Nested virtualization is disabled on this host (${file} is ${value}); the MAAS demo needs it."
        return 1
    done
}

maas_check_memory() {
    local available_kib needed_kib host_ram_mib
    host_ram_mib="$(get_host_memory_mib 2>/dev/null || echo 0)"
    if [[ "$host_ram_mib" =~ ^[1-9][0-9]*$ ]] && (( MAAS_VM_MEMORY_GIB * 1024 > host_ram_mib )); then
        log_warn "MAAS VM memory (${MAAS_VM_MEMORY_GIB} GiB) exceeds total physical host memory ($(( (host_ram_mib + 1023) / 1024 )) GiB)."
        return 1
    fi
    available_kib="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)" || return 1
    needed_kib=$(( (MAAS_VM_MEMORY_GIB + 1) * 1024 * 1024 ))
    if (( available_kib < needed_kib )); then
        log_warn "Only $((available_kib / 1024 / 1024)) GiB of host memory is available; the MAAS VM needs ${MAAS_VM_MEMORY_GIB} GiB plus 1 GiB of headroom."
        confirm_resource_overcommit "Continue anyway?" || return 1
    fi
}

maas_prepare_settings() {
    local profile="${MAAS_PROFILE:-demo}" saved="" subnet pxe admin_password db_password
    case "$profile" in
        demo | training) ;;
        *)
            log_warn "Unsupported MAAS profile '${profile}'."
            return 1
            ;;
    esac
    mkdir -p "$MAAS_STATE_DIR" || return 1
    chmod 700 "$MAAS_STATE_DIR" || return 1
    if [[ -f "$MAAS_SETTINGS" ]]; then
        saved="$(maas_saved_profile)" || return 1
        if [[ -n "${MAAS_PROFILE:-}" && "$MAAS_PROFILE" != "$saved" ]]; then
            log_warn "MAAS is already configured for the '${saved}' profile; destroy it from menu 13 before switching to '${MAAS_PROFILE}'."
            return 1
        fi
        return 0
    fi
    # SUBNET_PREFIX is the VM's uplink; PXE_PREFIX is the machine network that
    # only exists inside the VM. The uplink bridge records it so that other
    # services never choose it.
    subnet="$(cm_pick_subnet_prefix)" || { log_warn "Could not choose a free subnet for ${MAAS_NETWORK}."; return 1; }
    pxe="$(cm_pick_subnet_prefix "${subnet}.0/24")" || { log_warn "Could not choose a free subnet for the MAAS machine network."; return 1; }
    admin_password="$(cm_random_password)" || return 1
    db_password="$(cm_random_password)" || return 1
    if [[ "$profile" == "training" ]]; then
        (
            umask 077
            printf 'PROFILE=%q\nTARGET_COUNT=%q\nSUBNET_PREFIX=%q\nPXE_PREFIX=%q\nADMIN_PASSWORD=%q\nDB_PASSWORD=%q\n' \
                "$profile" "$MAAS_TARGET_COUNT" "$subnet" "$pxe" "$admin_password" "$db_password" > "$MAAS_SETTINGS"
        )
    else
        (
            umask 077
            printf 'PROFILE=%q\nSUBNET_PREFIX=%q\nPXE_PREFIX=%q\nADMIN_PASSWORD=%q\nDB_PASSWORD=%q\n' \
                "$profile" "$subnet" "$pxe" "$admin_password" "$db_password" > "$MAAS_SETTINGS"
        )
    fi
}

maas_ip() {
    maas_lxc list "local:${MAAS_VM}" --format json | python3 -c '
import json, sys
instances = [i for i in json.load(sys.stdin) if i["name"] == sys.argv[1]]
for instance in instances:
    for nic, data in ((instance.get("state") or {}).get("network") or {}).items():
        if nic == "lo":
            continue
        for address in data.get("addresses", []):
            if address.get("family") == "inet" and address.get("scope") == "global":
                print(address["address"])
                sys.exit(0)
sys.exit("No global IPv4 address found for " + sys.argv[1])
' "$MAAS_VM"
}

maas_ensure_infrastructure() {
    local _ pinned component
    component="$(maas_component_for_profile "${PROFILE:-demo}")"
    if ! maas_lxc network show "local:${MAAS_NETWORK}" >/dev/null 2>&1; then
        log_info "Creating bridge ${MAAS_NETWORK} (${SUBNET_PREFIX}.0/24; ${PXE_PREFIX}.0/24 is reserved for the machine network inside the VM)."
        maas_lxc network create "local:${MAAS_NETWORK}" \
            ipv4.address="${SUBNET_PREFIX}.1/24" ipv4.nat=true ipv6.address=none \
            ipv4.dhcp.ranges="${SUBNET_PREFIX}.10-${SUBNET_PREFIX}.99" \
            "user.lab-automation.component=${component}" \
            user.lab-automation.cidr="${PXE_PREFIX}.0/24" || return 1
    else
        maas_owned network "$MAAS_NETWORK" "$component" || return 1
    fi

    if ! maas_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
        [[ -n "$LXD_STORAGE_POOL" ]] || { log_warn "No LXD storage pool selected. Run through ${LAB_CLI_NAME:-./orchestrate.sh}."; return 1; }
        maas_check_kvm || return 1
        maas_check_memory || return 1
        log_info "Creating VM ${MAAS_VM} (${MAAS_VM_CPU} vCPU, ${MAAS_VM_MEMORY_GIB} GiB RAM, ${MAAS_VM_DISK_GIB} GiB disk)."
        maas_lxc launch "$MAAS_VM_IMAGE" "local:${MAAS_VM}" --vm --network "$MAAS_NETWORK" \
            --storage "$LXD_STORAGE_POOL" -c "limits.cpu=${MAAS_VM_CPU}" \
            -c "limits.memory=${MAAS_VM_MEMORY_GIB}GiB" -d "root,size=${MAAS_VM_DISK_GIB}GiB" \
            -c "user.lab-automation.component=${component}" || return 1
    else
        maas_owned instance "$MAAS_VM" "$component" || return 1
        if [[ "$(maas_lxc list "local:^${MAAS_VM}$" -c s -f csv)" != "RUNNING" ]]; then
            maas_check_memory || return 1
            maas_lxc start "local:${MAAS_VM}" || return 1
        fi
    fi

    for _ in {1..60}; do
        maas_lxc exec "local:${MAAS_VM}" -- true >/dev/null 2>&1 && break
        sleep 5
    done
    maas_lxc exec "local:${MAAS_VM}" -- true >/dev/null 2>&1 || {
        log_warn "The LXD agent in ${MAAS_VM} did not start within 5 minutes."
        return 1
    }

    MAAS_IP=""
    for _ in {1..60}; do
        MAAS_IP="$(maas_ip 2>/dev/null)" && break
        MAAS_IP=""
        sleep 2
    done
    [[ -n "$MAAS_IP" ]] || { log_warn "No IPv4 address for ${MAAS_VM}."; return 1; }
    # MAAS is initialised with this address, so it must not change on restarts.
    pinned="$(maas_lxc config device get "local:${MAAS_VM}" eth0 ipv4.address)" || return 1
    if [[ -z "$pinned" ]]; then
        maas_lxc config device set "local:${MAAS_VM}" eth0 ipv4.address="$MAAS_IP" || return 1
    elif [[ "$pinned" != "$MAAS_IP" ]]; then
        log_warn "${MAAS_VM} is pinned to ${pinned} but currently uses ${MAAS_IP}; restart it and rerun."
        return 1
    fi
}

maas_run_setup() {
    local -a versions=()
    version_env_args versions MAAS_
    maas_lxc file push "$MAAS_SETTINGS" "local:${MAAS_VM}/root/maas.env" --mode 0600 || return 1
    maas_lxc file push "${SCRIPT_DIR}/scripts/maas_guest.sh" "local:${MAAS_VM}/root/maas-setup.sh" --mode 0700 || return 1
    log_info "Installing MAAS inside ${MAAS_VM}; this usually takes 10-15 minutes, longer on a slow connection. Output is also saved to ${MAAS_STATE_DIR}/setup.log"
    maas_lxc exec "local:${MAAS_VM}" \
        --env "MAAS_IP=${MAAS_IP}" --env "MAAS_TARGET_COUNT=${MAAS_TARGET_COUNT}" "${versions[@]}" \
        -- bash /root/maas-setup.sh 2>&1 | tee -a "${MAAS_STATE_DIR}/setup.log"
    local -a status=("${PIPESTATUS[@]}")
    if (( status[0] != 0 || status[1] != 0 )); then
        log_warn "MAAS setup or writing setup.log failed."
        return 1
    fi
    maas_lxc file pull "local:${MAAS_VM}/root/maas-access.env" "$MAAS_ACCESS" || return 1
    chmod 600 "$MAAS_ACCESS"
}

maas_check_web() {
    local code
    code="$(curl -sS --noproxy '*' --max-time 10 --location -o /dev/null -w '%{http_code}' \
        "http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS/")" || code="unreachable"
    if [[ "$code" != "200" ]]; then
        log_warn "http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS/ is not reachable from this host (HTTP ${code})."
        return 1
    fi
}

maas_write_training_files() {
    local count="${TARGET_COUNT:-$MAAS_TARGET_COUNT}" index slot url="http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS"
    mkdir -p "$(dirname "$MAAS_PARTICIPANT_CSV")" "$(dirname "$MAAS_PARTICIPANT_GUIDE")" || return 1
    chmod 700 "$(dirname "$MAAS_PARTICIPANT_CSV")" || return 1
    (
        umask 077
        echo "username,password,maas_url,pool,machine" > "$MAAS_PARTICIPANT_CSV"
        for index in $(seq 1 "$count"); do
            slot="$(printf '%02d' "$index")"
            echo "lab${slot},admingroup${index},${url},lab-${slot},maas-lab-${slot}" >> "$MAAS_PARTICIPANT_CSV"
        done
        cat > "$MAAS_PARTICIPANT_GUIDE" <<EOF
MAAS ${MAAS_VERSION} Training — Participant Quick Guide
============================================

MAAS Web UI:       ${url}
Accounts & pools:  ${MAAS_PARTICIPANT_CSV}   (lab01..lab$(printf '%02d' "$count") / admingroup1..admingroup${count})

Follow the "Optional Lab: MAAS Bare-Metal Provisioning" tasks in the training document.
Log in with the account assigned to you (or your pair). You will see only the Ready
machine in your own pool.

Cloud-init snippet for Task 1 (paste into "Cloud-init user-data" when deploying):

#cloud-config
package_update: false
write_files:
  - path: /etc/maas-training.txt
    content: |
      Provisioned by MAAS training lab
runcmd:
  - echo "MAAS training deployment complete on \$(hostname)" | tee /var/log/maas-training.log
EOF
    )
}

maas_print_access() {
    if [[ "${PROFILE:-demo}" == "training" ]]; then
        print_section "MAAS training"
        ui_card_open "MAAS ${MAAS_VERSION}" "training · RUNNING"
        ui_card_kv "Web UI" "http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS"
        ui_card_kv "Admin login" "admin / ${ADMIN_PASSWORD}"
        ui_card_kv "Version" "MAAS ${MAAS_VERSION} (snap channel ${MAAS_CHANNEL})"
        ui_card_kv "Machines" "${MACHINES}"
        ui_card_kv "Participant CSV" "$(lab_display_path "$MAAS_PARTICIPANT_CSV")"
        ui_card_kv "Participant guide" "$(lab_display_path "$MAAS_PARTICIPANT_GUIDE")"
        ui_card_kv "Instructor shell" "lxc exec ${MAAS_VM} -- bash  (CLI profile 'admin')"
        ui_card_kv "Access" "Browsers on this host; remote browsers need route to ${SUBNET_PREFIX}.0/24"
        ui_card_close
        print_remote_tunnel_hint "172.31.0.0/16"
        return 0
    fi
    print_section "MAAS demo"
    ui_card_open "MAAS ${MAAS_VERSION}" "demo · RUNNING"
    ui_card_kv "Web UI" "http://${MAAS_IP}:${MAAS_WEB_PORT}/MAAS"
    ui_card_kv "Login" "admin / ${ADMIN_PASSWORD}"
    ui_card_kv "Version" "MAAS ${MAAS_VERSION} (snap channel ${MAAS_CHANNEL})"
    ui_card_kv "Machines" "${MACHINES}"
    ui_card_kv "Instructor shell" "lxc exec ${MAAS_VM} -- bash  (CLI profile 'admin')"
    ui_card_kv "Access" "Browsers on this host; remote browsers need route to ${SUBNET_PREFIX}.0/24"
    ui_card_close
    print_remote_tunnel_hint "172.31.0.0/16"
}

maas_install() {
    local rc=0 already_configured=false
    if [[ ! -f "$MAAS_SETTINGS" ]] && maas_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
        log_warn "${MAAS_VM} exists but its saved settings are missing; destroy it from menu 13 first."
        return 1
    fi
    if [[ ! -f "$MAAS_SETTINGS" ]] && maas_lxc network show "local:${MAAS_NETWORK}" >/dev/null 2>&1; then
        log_warn "${MAAS_NETWORK} exists but saved MAAS settings are missing; destroy it from menu 13 first."
        return 1
    fi
    [[ -f "$MAAS_SETTINGS" ]] && already_configured=true
    maas_read_profile || rc=$?
    if (( rc == 2 )); then
        return 0
    fi
    (( rc == 0 )) || return 1
    if [[ "$already_configured" == "true" ]]; then
        log_info "Using saved MAAS profile: ${MAAS_PROFILE} (destroy from menu 13 to switch profiles)."
    fi
    if [[ "$MAAS_PROFILE" == "training" ]]; then
        maas_read_training_count || return 1
    fi
    maas_validate_sizing || return 1
    maas_prepare_settings || return 1
    # shellcheck source=/dev/null
    source "$MAAS_SETTINGS"
    PROFILE="${PROFILE:-${MAAS_PROFILE:-demo}}"
    if [[ "$PROFILE" == "training" ]]; then
        [[ -n "${TARGET_COUNT:-}" && -z "$MAAS_COUNT_OVERRIDDEN" ]] && MAAS_TARGET_COUNT="$TARGET_COUNT"
        maas_apply_training_sizing "$MAAS_TARGET_COUNT"
        maas_validate_sizing || return 1
    fi
    maas_ensure_infrastructure || return 1
    if ! maas_run_setup; then
        log_warn "Fix the reported problem and rerun menu 12; existing resources are kept."
        return 1
    fi
    # shellcheck source=/dev/null
    source "$MAAS_ACCESS"
    if [[ "$PROFILE" == "training" ]]; then
        maas_write_training_files || return 1
    fi
    maas_check_web || return 1
    if [[ "$PROFILE" == "training" ]]; then
        log_success "MAAS training is ready."
    else
        log_success "MAAS demo is ready."
    fi
    maas_print_access
}

maas_installed() {
    [[ -f "$MAAS_SETTINGS" ]] \
        || maas_lxc info "local:${MAAS_VM}" >/dev/null 2>&1 \
        || maas_lxc network show "local:${MAAS_NETWORK}" >/dev/null 2>&1
}

maas_destroy() {
    local vm_exists=false network_exists=false profile=""
    if ! maas_lxc info local: >/dev/null 2>&1; then
        log_warn "Local LXD is unavailable; the MAAS demo was not removed."
        return 1
    fi
    profile="$(maas_saved_profile)"
    if maas_lxc info "local:${MAAS_VM}" >/dev/null 2>&1; then
        vm_exists=true
        maas_owned instance "$MAAS_VM" || return 1
    fi
    if maas_lxc network show "local:${MAAS_NETWORK}" >/dev/null 2>&1; then
        network_exists=true
        maas_owned network "$MAAS_NETWORK" || return 1
    fi
    if [[ "$vm_exists" == "true" ]]; then
        maas_lxc delete --force "local:${MAAS_VM}" || return 1
    fi
    if [[ "$network_exists" == "true" ]]; then
        maas_lxc network delete "local:${MAAS_NETWORK}" || return 1
    fi
    rm -f -- "$MAAS_SETTINGS" "$MAAS_ACCESS" "$MAAS_PARTICIPANT_CSV" \
        "$MAAS_PARTICIPANT_GUIDE" "${MAAS_STATE_DIR}/setup.log" || return 1
    if [[ "$profile" == "training" ]]; then
        log_success "MAAS training removed (VM, bridge and saved settings; the training machines inside the VM went with it)."
    else
        log_success "MAAS demo removed (VM, bridge and saved settings; the machines inside the VM went with it)."
    fi
}
